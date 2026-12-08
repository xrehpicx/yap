import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Sidecar locks & atomic writes (shared with the meeting agent panel store)

/// A POSIX `flock` held on a separate, never-unlinked lock file next to the data file, so every
/// writer (app, CLI, several CLIs) serializes on the same inode. Never unlinking it avoids the
/// classic unlink-while-locked race.
enum SidecarFileLock {
    struct LockError: LocalizedError {
        let path: String
        let code: Int32
        var errorDescription: String? { "could not lock \(path) (\(String(cString: strerror(code))))" }
    }

    static func withExclusiveLock<T>(at lockURL: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LockError(path: lockURL.path, code: errno) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw LockError(path: lockURL.path, code: errno)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

enum AtomicFileWriter {
    struct WriteError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Writes `data` to a uniquely named temp file in the destination folder (mode `mode`), fsyncs
    /// it, then `rename()`s it over `url`, so readers only ever see a whole old or whole new file.
    static func write(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        let fd = open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw WriteError(message: "could not create \(tmp.path) (\(String(cString: strerror(errno))))")
        }
        var ok = true
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    ok = false
                    return
                }
                remaining -= n
                base = base.advanced(by: n)
            }
        }
        fchmod(fd, mode)
        fsync(fd)
        close(fd)
        guard ok else {
            unlink(tmp.path)
            throw WriteError(message: "could not write \(tmp.path)")
        }
        guard rename(tmp.path, url.path) == 0 else {
            let code = errno
            unlink(tmp.path)
            throw WriteError(message: "could not replace \(url.path) (\(String(cString: strerror(code))))")
        }
    }
}

// MARK: - Approval key

/// Source of the 256-bit key that seals approved hooks. Production keeps it in the login Keychain;
/// tests use an in-memory key so `swift test` never touches the Keychain.
protocol HookHMACKeyProvider: Sendable {
    func key() throws -> SymmetricKey
}

final class InMemoryHookKeyProvider: HookHMACKeyProvider, @unchecked Sendable {
    private let stored: SymmetricKey

    init(key: SymmetricKey = SymmetricKey(size: .bits256)) { stored = key }

    func key() throws -> SymmetricKey { stored }
}

final class KeychainHookKeyProvider: HookHMACKeyProvider, @unchecked Sendable {
    static let shared = KeychainHookKeyProvider()
    static let service = "com.yap-dictate.app.hooks"
    static let account = "approval-hmac-key"

    struct KeychainError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain: \(message)"
        }
    }

    private let lock = NSLock()
    private var cached: SymmetricKey?

    func key() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            let key = SymmetricKey(data: data)
            cached = key
            return key
        }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw KeychainError(status: errSecAllocate)
        }
        var add = base
        add[kSecValueData as String] = Data(bytes)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "Yap event hook approvals"
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            // Another Yap process created it first; read theirs.
            var again: CFTypeRef?
            let s = SecItemCopyMatching(query as CFDictionary, &again)
            guard s == errSecSuccess, let data = again as? Data, data.count == 32 else { throw KeychainError(status: s) }
            let key = SymmetricKey(data: data)
            cached = key
            return key
        }
        guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        let key = SymmetricKey(data: Data(bytes))
        cached = key
        return key
    }
}

// MARK: - hooks.json

struct HookStoreError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// The result of reading `hooks.json`. When `failedClosed` is set, hooks must not run and the
/// file must not be overwritten (the user has to fix it by hand).
struct HookStoreLoadResult: Equatable, Sendable {
    var document: HookStoreDocument
    var failedClosed: Bool = false
    var error: String?
    /// Entries that could not be decoded (kept verbatim on disk, never run).
    var invalidEntryCount: Int = 0
    var fileExists: Bool = false
}

struct HookStore: Sendable {
    let url: URL
    let lockURL: URL
    let keyProvider: HookHMACKeyProvider

    init(
        url: URL = Paths.hooks,
        lockURL: URL? = nil,
        keyProvider: HookHMACKeyProvider = KeychainHookKeyProvider.shared
    ) {
        self.url = url
        self.lockURL = lockURL ?? url.deletingLastPathComponent().appendingPathComponent(".hooks.lock")
        self.keyProvider = keyProvider
    }

    // MARK: Reading

    func load() -> HookStoreLoadResult {
        switch readRaw() {
        case .missing:
            return HookStoreLoadResult(document: HookStoreDocument(), fileExists: false)
        case .failed(let message):
            Log.info("hooks: \(message); event hooks are disabled until hooks.json is fixed")
            return HookStoreLoadResult(
                document: HookStoreDocument(enabled: false), failedClosed: true, error: message, fileExists: true)
        case .parsed(let parsed):
            return HookStoreLoadResult(
                document: parsed.document, invalidEntryCount: parsed.invalidRaw.count, fileExists: true)
        }
    }

    private struct Parsed {
        var document: HookStoreDocument
        /// Raw JSON objects that failed to decode, preserved verbatim on rewrite.
        var invalidRaw: [Any]
        /// Unknown top-level keys, preserved verbatim on rewrite.
        var extraTopLevel: [String: Any]
    }

    private enum RawRead {
        case missing
        case failed(String)
        case parsed(Parsed)
    }

    private func readRaw() -> RawRead {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            return errno == ENOENT ? .missing : .failed("cannot read \(url.path) (\(String(cString: strerror(errno))))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .failed("\(url.path) is not a regular file")
        }
        guard st.st_uid == getuid() else {
            return .failed("\(url.path) is not owned by the current user")
        }
        guard (st.st_mode & 0o077) == 0 else {
            return .failed(
                "\(url.path) is readable or writable by other users (mode \(String(st.st_mode & 0o777, radix: 8))); run `chmod 600 \(url.path)`"
            )
        }
        guard let data = FileManager.default.contents(atPath: url.path) else {
            return .failed("cannot read \(url.path)")
        }
        if data.isEmpty || data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x09 || $0 == 0x0D }) {
            return .parsed(Parsed(document: HookStoreDocument(), invalidRaw: [], extraTopLevel: [:]))
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let top = object as? [String: Any]
        else {
            return .failed("\(url.path) is not valid JSON")
        }
        var doc = HookStoreDocument()
        if let version = top["schemaVersion"] {
            guard let v = version as? Int else { return .failed("schemaVersion in \(url.path) is not a number") }
            guard v <= HookStoreDocument.currentSchemaVersion else {
                return .failed("\(url.path) uses schemaVersion \(v); update Yap to use it")
            }
            doc.schemaVersion = HookStoreDocument.currentSchemaVersion
        }
        if let enabled = top["enabled"] {
            // A kill switch we cannot read must never be treated as "on".
            guard let b = enabled as? Bool else { return .failed("\"enabled\" in \(url.path) is not true/false") }
            doc.enabled = b
        }
        var invalid: [Any] = []
        if let rawHooks = top["hooks"] {
            guard let list = rawHooks as? [Any] else { return .failed("\"hooks\" in \(url.path) is not an array") }
            let decoder = JSONDecoder()
            var seen = Set<String>()
            for element in list {
                guard let dict = element as? [String: Any], JSONSerialization.isValidJSONObject(dict),
                      let elementData = try? JSONSerialization.data(withJSONObject: dict),
                      let hook = try? decoder.decode(EventHook.self, from: elementData),
                      !seen.contains(hook.id)
                else {
                    invalid.append(element)
                    continue
                }
                seen.insert(hook.id)
                doc.hooks.append(hook)
            }
            if !invalid.isEmpty {
                Log.info("hooks: ignoring \(invalid.count) malformed hook entr\(invalid.count == 1 ? "y" : "ies") in \(url.path)")
            }
        }
        var extra = top
        for key in ["schemaVersion", "enabled", "hooks"] { extra.removeValue(forKey: key) }
        return .parsed(Parsed(document: doc, invalidRaw: invalid, extraTopLevel: extra))
    }

    // MARK: Writing

    /// Reads, mutates and atomically rewrites `hooks.json` under the sidecar lock. Refuses (throws)
    /// when the file fails the parse or permission checks, so a broken file is never clobbered.
    @discardableResult
    func mutate<T>(_ body: (inout HookStoreDocument) throws -> T) throws -> T {
        try SidecarFileLock.withExclusiveLock(at: lockURL) {
            var parsed: Parsed
            switch readRaw() {
            case .missing:
                parsed = Parsed(document: HookStoreDocument(), invalidRaw: [], extraTopLevel: [:])
            case .failed(let message):
                throw HookStoreError(message: "\(message). Fix or remove it, then try again.")
            case .parsed(let p):
                parsed = p
            }
            let result = try body(&parsed.document)
            try write(parsed)
            return result
        }
    }

    private func write(_ parsed: Parsed) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var hooks: [Any] = []
        for hook in parsed.document.hooks {
            let data = try encoder.encode(hook)
            hooks.append(try JSONSerialization.jsonObject(with: data))
        }
        hooks.append(contentsOf: parsed.invalidRaw)
        var top = parsed.extraTopLevel
        top["schemaVersion"] = HookStoreDocument.currentSchemaVersion
        top["enabled"] = parsed.document.enabled
        top["hooks"] = hooks
        var data = try JSONSerialization.data(
            withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        try AtomicFileWriter.write(data, to: url, mode: 0o600)
    }

    // MARK: Approval seals

    func canonicalSigningData(for hook: EventHook) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(hook.securityFields)
    }

    func seal(for hook: EventHook) throws -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: try canonicalSigningData(for: hook), using: try keyProvider.key())
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    func approvalStatus(for hook: EventHook) -> HookApprovalStatus {
        guard let stored = hook.approvalSeal?.lowercased(), !stored.isEmpty else { return .pending }
        guard let expected = try? seal(for: hook) else { return .invalidSeal }
        // Constant-time compare.
        let a = Array(stored.utf8)
        let b = Array(expected.utf8)
        guard a.count == b.count else { return .invalidSeal }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0 ? .approved : .invalidSeal
    }

    /// Seals one hook as approved by the user. Only Yap's own UI calls this.
    func approve(id: String) throws {
        try mutate { doc in
            guard let idx = doc.hooks.firstIndex(where: { $0.id == id }) else {
                throw HookStoreError(message: "no hook with id \"\(id)\"")
            }
            doc.hooks[idx].approvalSeal = try seal(for: doc.hooks[idx])
        }
    }
}

// MARK: - Run history (`hooks-history.jsonl`)

final class HookRunHistory: @unchecked Sendable {
    static let maxBytes: UInt64 = 2 * 1024 * 1024
    let url: URL
    private let lock = NSLock()

    init(url: URL = Paths.hookHistory) {
        self.url = url
    }

    var rotatedURL: URL { url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".1") }

    func append(_ record: HookRunRecord) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(record) else { return }
        data.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber, size.uint64Value >= Self.maxBytes
        {
            try? fm.removeItem(at: rotatedURL)
            try? fm.moveItem(at: url, to: rotatedURL)
        }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Darwin.write(fd, base, raw.count)
        }
    }

    /// Newest first. Reads only the tail of the file.
    func recent(limit: Int = 30, hookId: String? = nil) -> [HookRunRecord] {
        guard limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let decoder = JSONDecoder()
        // Filtering by hook may need to look further back than `limit` lines.
        let lines = Self.tailLines(of: url, limit: hookId == nil ? limit : max(limit * 20, 400))
        var out: [HookRunRecord] = []
        for line in lines.reversed() {
            guard let record = try? decoder.decode(HookRunRecord.self, from: Data(line.utf8)) else { continue }
            if let hookId, record.hookId != hookId { continue }
            out.append(record)
            if out.count >= limit { break }
        }
        return out
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: rotatedURL)
    }

    private static func tailLines(of url: URL, limit: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return [] }
        let chunk: UInt64 = 64 * 1024
        var offset = size
        var buffer = Data()
        var newlines = 0
        while offset > 0 && newlines <= limit {
            let n = min(chunk, offset)
            offset -= n
            guard (try? handle.seek(toOffset: offset)) != nil, let part = try? handle.read(upToCount: Int(n)),
                  !part.isEmpty
            else { break }
            newlines += part.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
            buffer = part + buffer
        }
        if offset > 0, let first = buffer.firstIndex(of: 0x0A) {
            buffer = buffer.subdata(in: buffer.index(after: first)..<buffer.endIndex)
        }
        return String(decoding: buffer, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true).suffix(limit).map(String.init)
    }
}
