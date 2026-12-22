import Foundation

/// Why a store would not read or write. None of these carries a path or any contents.
public enum YapProtectedStoreError: Error, Equatable, Sendable {
    /// Not a plain file name, a folder path with `..` or a zero byte in it, or a limit that is
    /// not one.
    case invalidConfiguration
    /// A symbolic link stands where one of the files belongs, or anywhere on the way to the
    /// folder, live or dangling.
    case symbolicLink
    /// Something else that is not a file, or not a folder, stands there.
    case unexpectedFileType
    case tooLarge
    /// The file is there and is not what this store writes. It is left alone until `reset()`.
    case corrupt
    /// The store was reset since the caller last read it.
    case superseded
    /// Somebody else had the store for as long as this was willing to wait. Nothing was read
    /// or written, and it is fine to try again.
    case lockTimedOut
    case couldNotEncode
    /// The file could not be protected, so nothing was written.
    case couldNotProtect
    /// The system said no, for example because the device is locked. Holds `errno`.
    case system(Int32)
}

/// One value in one JSON file, shared safely by the app and its extensions.
///
/// - Every read and write holds a `flock` on a file next to it, so two processes, or two
///   threads, never work on it at the same time. The lock file is never removed.
/// - The folder is opened once, with no link followed anywhere on the way there, and
///   everything else is opened relative to it. Nothing can be swapped underneath between a
///   check and its use.
/// - The size is checked before anything is read into memory.
/// - A file is replaced whole, by a rename.
/// - Each reset leaves a new random stamp. A value read before the reset cannot be written
///   back after it, and a data file left behind by a reset that was cut short is ignored.
///
/// Only "there is no file" reads as empty. Everything else that is wrong throws, so that
/// trouble reading is never answered by writing over what is there.
///
/// Calls wait for the lock, but never longer than `lockTimeout`. Keep `transform` short, and do
/// not use the same store inside it: that only waits for itself and times out.
public final class YapAtomicProtectedStore<Value: Codable>: @unchecked Sendable {
    public struct Snapshot {
        public let value: Value?
        /// Hand this back to `save`. Nil if nothing was ever stored.
        public let stamp: UUID?
    }

    /// The most a store takes, whatever limit it is given.
    public static var largestAllowedSize: Int { 64 * 1_024 * 1_024 }
    /// The longest a store waits for its lock, whatever it is given.
    public static var longestLockTimeout: TimeInterval { 60 }

    public let maximumBytes: Int
    /// In seconds.
    public let lockTimeout: TimeInterval
    /// What to go through from `/` to reach the folder.
    private let folders: [String]
    private let threads = NSLock()
    private let dataName: String
    private let stampName: String
    private let lockName: String
    private let temporaryName: String

    /// Throws `invalidConfiguration` unless `directory` is a full path without `..` or a zero byte,
    /// `fileName` is a plain name, `maximumBytes` is above zero and `lockTimeout` is not below it.
    public init(directory: URL, fileName: String, maximumBytes: Int, lockTimeout: TimeInterval = 2) throws {
        guard let folders = Self.folders(to: directory),
              // By bytes, for the reason given at `folders(to:)`.
              let first = fileName.utf8.first, first != UInt8(ascii: "."), fileName.utf8.count <= 200,
              !fileName.utf8.contains(Self.slash), !fileName.utf8.contains(0),
              maximumBytes > 0, lockTimeout.isFinite, lockTimeout >= 0
        else { throw YapProtectedStoreError.invalidConfiguration }
        self.folders = folders
        self.lockTimeout = min(lockTimeout, Self.longestLockTimeout)
        self.maximumBytes = min(maximumBytes, Self.largestAllowedSize)
        dataName = fileName
        stampName = ".\(fileName).stamp"
        lockName = ".\(fileName).lock"
        temporaryName = ".\(fileName).new"
    }

    // MARK: Using it

    public func load() throws -> Snapshot {
        guard let folder = try openFolder(create: false) else { return Snapshot(value: nil, stamp: nil) }
        defer { close(folder) }
        return try withLock(in: folder) { try readSnapshot(in: folder) }
    }

    /// Reads, changes and writes under one lock. Nothing is written if `transform` throws.
    @discardableResult
    public func update(_ transform: (Value?) throws -> Value) throws -> Snapshot {
        try withLockedFolder { folder in
            let current = try readSnapshot(in: folder)
            let value = try transform(current.value)
            return try writeSnapshot(value, stamp: current.stamp, in: folder)
        }
    }

    /// Writes a value worked out from an earlier `load`. Throws `superseded`, and writes
    /// nothing, if the store has been reset since.
    @discardableResult
    public func save(_ value: Value, readWith stamp: UUID?) throws -> Snapshot {
        try withLockedFolder { folder in
            let current = try readSnapshot(in: folder)
            guard current.stamp == stamp else { throw YapProtectedStoreError.superseded }
            return try writeSnapshot(value, stamp: current.stamp, in: folder)
        }
    }

    /// Forgets the value, and whatever was still going to be written from before now. This
    /// also clears a file that is corrupt or too large. It does not touch a link.
    @discardableResult
    public func reset() throws -> UUID {
        try withLockedFolder { folder in
            try requireFileOrNothing(dataName, in: folder)
            // The stamp first: from here on the old data no longer counts, even if the
            // process ends before it is removed.
            let stamp = UUID()
            try replace(stampName, with: Data(stamp.uuidString.utf8), in: folder)
            if unlinkat(folder, dataName, 0) != 0, errno != ENOENT { throw YapProtectedStoreError.system(errno) }
            fsync(folder)
            return stamp
        }
    }

    // MARK: The value

    private struct Envelope<Content: Codable>: Codable {
        var stamp: UUID
        var value: Content
    }

    private func readSnapshot(in folder: Int32) throws -> Snapshot {
        let stampData = try contents(of: stampName, in: folder, limit: 64)
        let data = try contents(of: dataName, in: folder, limit: maximumBytes)
        guard let stampData else {
            // The stamp is written first, so data without one was not left by this store.
            guard data == nil else { throw YapProtectedStoreError.corrupt }
            return Snapshot(value: nil, stamp: nil)
        }
        guard let text = String(data: stampData, encoding: .utf8), let stamp = UUID(uuidString: text) else {
            throw YapProtectedStoreError.corrupt
        }
        guard let data else { return Snapshot(value: nil, stamp: stamp) }
        guard let envelope = try? JSONDecoder().decode(Envelope<Value>.self, from: data) else {
            throw YapProtectedStoreError.corrupt
        }
        return Snapshot(value: envelope.stamp == stamp ? envelope.value : nil, stamp: stamp)
    }

    private func writeSnapshot(_ value: Value, stamp current: UUID?, in folder: Int32) throws -> Snapshot {
        let stamp = current ?? UUID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Envelope(stamp: stamp, value: value)) else {
            throw YapProtectedStoreError.couldNotEncode
        }
        guard data.count <= maximumBytes else { throw YapProtectedStoreError.tooLarge }
        if current == nil { try replace(stampName, with: Data(stamp.uuidString.utf8), in: folder) }
        try replace(dataName, with: data, in: folder)
        return Snapshot(value: value, stamp: stamp)
    }

    // MARK: Folder and lock

    /// The names on the way to `directory`, or nil for a path this will not use.
    ///
    /// Nothing here looks at the disk or tidies the path up. `link/../x` is not `x`, so a path
    /// with `..` in it is refused as it stands.
    ///
    /// Everything is compared byte by byte, as the system does. To Swift a slash with an accent
    /// after it is one character and no slash, and `URL.path` leaves `%00` standing as if it
    /// were three letters of a name.
    private static func folders(to directory: URL) -> [String]? {
        guard directory.isFileURL else { return nil }
        // Each part as it was given. A URL made relative to another one has by now taken the
        // `..` out of its full path.
        var part: URL? = directory
        while let url = part {
            var raw = Substring(url.relativeString)
            if raw.lowercased().hasPrefix("file:") { raw = raw.dropFirst(5) }
            guard names(inEncoded: raw) != nil else { return nil }
            part = url.baseURL
        }
        let encoded = directory.path(percentEncoded: true)
        guard encoded.utf8.first == slash, var names = names(inEncoded: encoded[...]),
              // Foundation has to read the same path in it.
              directory.path(percentEncoded: false).utf8.split(separator: slash).elementsEqual(names, by: { $0.elementsEqual($1.utf8) })
        else { return nil }
        names.removeAll { $0 == "." }
        // The two links the system itself puts at the front of ordinary paths.
        if names.first == "var" || names.first == "tmp" { names.insert("private", at: 0) }
        return names
    }

    private static var slash: UInt8 { 0x2F }

    /// The names in a path that still has its percent signs, or nil if any of it is not plainly
    /// a name: a zero byte, a slash written as `%2F`, bytes that are no text, or `..`.
    private static func names(inEncoded path: Substring) -> [String]? {
        var names: [String] = []
        for piece in path.utf8.split(separator: slash) {
            var bytes: [UInt8] = []
            var rest = piece
            while let byte = rest.popFirst() {
                // A `?` or `#` that belongs to a name comes as a percent sign and two digits.
                guard byte != UInt8(ascii: "?"), byte != UInt8(ascii: "#") else { return nil }
                guard byte == UInt8(ascii: "%") else { bytes.append(byte); continue }
                guard let high = rest.popFirst().flatMap(hexDigit), let low = rest.popFirst().flatMap(hexDigit) else { return nil }
                bytes.append(high << 4 | low)
            }
            guard !bytes.contains(0), !bytes.contains(slash) else { return nil }
            let name = String(decoding: bytes, as: UTF8.self)
            // Bytes that are not UTF-8 would have been replaced.
            guard name.utf8.elementsEqual(bytes), !leadsUp(name) else { return nil }
            names.append(name)
        }
        return names
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        Character(Unicode.Scalar(byte)).hexDigitValue.map(UInt8.init)
    }

    /// `..`, also with accents or invisible characters on it. To the disk that is some other
    /// name, but nobody means to give a folder one that looks like this.
    private static func leadsUp(_ name: String) -> Bool {
        name.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .spacingMark, .format, .control: return false
            default: return !scalar.properties.isDefaultIgnorableCodePoint
            }
        }.elementsEqual("..".unicodeScalars)
    }

    private static var folderFlags: Int32 { O_RDONLY | O_DIRECTORY | O_CLOEXEC }

    /// Nil if the folder is not there and `create` is false.
    private func openFolder(create: Bool) throws -> Int32? {
        // As much of the way as there is. The system refuses a link at any point of it.
        var depth = folders.count
        var folder: Int32
        while true {
            let path = "/" + folders[..<depth].joined(separator: "/")
            folder = Self.retrying { open(path, Self.folderFlags | O_NOFOLLOW_ANY) }
            if folder >= 0 { break }
            let code = errno
            guard code == ENOENT, depth > 0 else { throw Self.openError(code) }
            guard create else { return nil }
            depth -= 1
        }
        // The rest is made one folder at a time, each inside the one just opened.
        for name in folders[depth...] {
            let parent = folder
            defer { close(parent) }
            if mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw YapProtectedStoreError.system(errno) }
            folder = Self.retrying { openat(parent, name, Self.folderFlags | O_NOFOLLOW) }
            guard folder >= 0 else {
                let code = errno
                // For a link put there just now the system only says that it is not a folder.
                var info = stat()
                if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFLNK {
                    throw YapProtectedStoreError.symbolicLink
                }
                throw Self.openError(code)
            }
        }
        return folder
    }

    private func withLockedFolder<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        guard let folder = try openFolder(create: true) else { throw YapProtectedStoreError.system(ENOENT) }
        defer { close(folder) }
        return try withLock(in: folder) { try body(folder) }
    }

    /// How long is left to wait. Runs on a clock that nobody can set.
    private struct Patience {
        private let end: TimeInterval
        private var pause: TimeInterval = 0.001

        init(_ seconds: TimeInterval) { end = ProcessInfo.processInfo.systemUptime + seconds }

        /// Waits a moment, or throws if there is no time left.
        mutating func wait() throws {
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { throw YapProtectedStoreError.lockTimedOut }
            usleep(useconds_t(max(1, min(pause, left) * 1_000_000)))
            pause = min(pause * 2, 0.02)
        }
    }

    private func withLock<Result>(in folder: Int32, _ body: () throws -> Result) throws -> Result {
        var patience = Patience(lockTimeout)
        while !threads.try() { try patience.wait() }
        defer { threads.unlock() }
        while true {
            let file = try openLockFile(in: folder, &patience)
            defer { close(file) }
            while flock(file, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else { throw YapProtectedStoreError.system(errno) }
                try patience.wait()
            }
            defer { _ = flock(file, LOCK_UN) }
            // This never removes the lock file. If something else did while this waited, others
            // are locking a new one.
            var held = stat(), named = stat()
            guard fstat(file, &held) == 0 else { throw YapProtectedStoreError.system(errno) }
            guard fstatat(folder, lockName, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_ino == named.st_ino, held.st_dev == named.st_dev else {
                try patience.wait()
                continue
            }
            try Self.protect(file)
            return try body()
        }
    }

    /// Opens the lock file, and makes it only when it is not there. Several callers making the
    /// same file at once with a plain `O_CREAT` can be told on APFS that it does not exist.
    private func openLockFile(in folder: Int32, _ patience: inout Patience) throws -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var code = ENOENT
        for _ in 0..<64 {
            try requireFileOrNothing(lockName, in: folder)
            var file = Self.retrying { openat(folder, lockName, flags) }
            if file < 0, errno == ENOENT {
                file = Self.retrying { openat(folder, lockName, flags | O_CREAT | O_EXCL, 0o600) }
            }
            if file >= 0 {
                var info = stat()
                if fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG { return file }
                close(file)
                throw YapProtectedStoreError.unexpectedFileType
            }
            code = errno
            // Somebody else was making it at the same moment.
            guard code == EEXIST || code == ENOENT else { throw Self.openError(code) }
            try patience.wait()
        }
        throw YapProtectedStoreError.system(code)
    }

    // MARK: Files

    /// Nil only when there is no file at all.
    private func contents(of name: String, in folder: Int32, limit: Int) throws -> Data? {
        try requireFileOrNothing(name, in: folder)
        // Not blocking, or a pipe put in place of the file would hold this up for good.
        let file = Self.retrying { openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw Self.openError(errno) }
        defer { close(file) }

        var info = stat()
        guard fstat(file, &info) == 0 else { throw YapProtectedStoreError.system(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw YapProtectedStoreError.unexpectedFileType }
        guard info.st_size <= Int64(limit) else { throw YapProtectedStoreError.tooLarge }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Self.retrying { read(file, &buffer, buffer.count) }
            guard count >= 0 else { throw YapProtectedStoreError.system(errno) }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
            // It may have grown since it was measured.
            guard data.count <= limit else { throw YapProtectedStoreError.tooLarge }
        }
    }

    /// Puts `data` in place of the file `name`, or leaves everything as it was. Only called
    /// while holding the lock, so the one temporary name is enough.
    private func replace(_ name: String, with data: Data, in folder: Int32) throws {
        try requireFileOrNothing(name, in: folder)
        // One left by a process that ended halfway. This removes a link, never what it leads to.
        if unlinkat(folder, temporaryName, 0) != 0, errno != ENOENT { throw YapProtectedStoreError.system(errno) }
        let file = Self.retrying {
            openat(folder, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard file >= 0 else { throw Self.openError(errno) }
        var isInPlace = false
        defer {
            close(file)
            if !isInPlace { unlinkat(folder, temporaryName, 0) }
        }
        // While it is still empty, so that nothing is ever on disk without protection.
        try Self.protect(file)
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Self.retrying {
                    write(file, bytes.baseAddress! + written, bytes.count - written)
                }
                guard count > 0 else { throw YapProtectedStoreError.system(count < 0 ? errno : EIO) }
                written += count
            }
        }
        guard Self.retrying({ fsync(file) }) == 0 else { throw YapProtectedStoreError.system(errno) }
        try requireFileOrNothing(name, in: folder)
        guard renameat(folder, temporaryName, folder, name) == 0 else { throw YapProtectedStoreError.system(errno) }
        isInPlace = true
        fsync(folder)
    }

    private func requireFileOrNothing(_ name: String, in folder: Int32) throws {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw YapProtectedStoreError.system(errno)
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return
        case S_IFLNK: throw YapProtectedStoreError.symbolicLink
        default: throw YapProtectedStoreError.unexpectedFileType
        }
    }

    /// Gives an open file the protection Foundation calls `.completeUnlessOpen`. Set on the
    /// descriptor, not the path, so that it cannot land on another file.
    private static func protect(_ file: Int32) throws {
        let completeUnlessOpen: Int32 = 2 // PROTECTION_CLASS_B
        if fcntl(file, F_GETPROTECTIONCLASS) == completeUnlessOpen { return }
        guard fcntl(file, F_SETPROTECTIONCLASS, completeUnlessOpen) != 0 else { return }
        #if os(iOS) && !targetEnvironment(simulator)
        throw YapProtectedStoreError.couldNotProtect
        #endif
        // A Mac's disk, and so the Simulator's, need not support protection classes.
    }

    private static func openError(_ code: Int32) -> YapProtectedStoreError {
        switch code {
        case ELOOP: return .symbolicLink
        case ENOTDIR, EISDIR, ENXIO, EOPNOTSUPP: return .unexpectedFileType
        default: return .system(code)
        }
    }

    private static func retrying<Number: SignedInteger>(_ call: () -> Number) -> Number {
        while true {
            let result = call()
            if result != -1 || errno != EINTR { return result }
        }
    }
}

extension YapAtomicProtectedStore.Snapshot: YapRedactedDebugOutput {
    public var redactedSummary: String { "Snapshot(\(value == nil ? "empty" : "holds a value"))" }
}
