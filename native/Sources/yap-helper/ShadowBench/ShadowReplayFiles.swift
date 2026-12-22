import Darwin
import Foundation

/// Why a replay stopped. The cases carry no path, name or text, so an error can be printed.
enum ShadowReplayError: String, LocalizedError, Equatable, Sendable {
    case notAFileURL = "not_a_file_url"
    case unsafePath = "unsafe_path"
    case linkRefused = "link_refused"
    case notFound = "not_found"
    case notAFolder = "not_a_folder"
    case notARegularFile = "not_a_regular_file"
    case notOwned = "not_owned_by_this_user"
    case notOnThisMac = "not_downloaded_to_this_mac"
    case fileTooLarge = "file_too_large"
    case tooManyEntries = "too_many_entries"
    case tooManyFixtures = "too_many_fixtures"
    case tooMuchData = "too_much_data"
    case malformedFixture = "malformed_fixture"
    case noFixtures = "no_fixtures"
    case unreadable = "unreadable"
    case lockTimedOut = "lock_timed_out"
    case writeFailed = "write_failed"
    case audioUnreadable = "audio_unreadable"
    case noAudio = "no_audio"
    case engineUnavailable = "engine_unavailable"

    var errorDescription: String? { rawValue }
}

// MARK: - Paths

/// An absolute path as the names between its slashes, checked byte by byte.
///
/// Swift's own view of a path cannot be trusted to find the slashes: a slash followed by a
/// combining mark is one `Character`, `URL.path` leaves some escapes as they are, and resolving a
/// URL quietly drops a `..`. So everything here is done on UTF-8, before anything is resolved.
struct ShadowReplayPath: Equatable, Sendable {
    let names: [[UInt8]]

    private static let maxBytes = 1023
    private static let maxNameBytes = 255

    init(_ url: URL) throws {
        // Each URL a relative one hangs off is looked at as it was written.
        var link: URL? = url
        var depth = 0
        while let current = link {
            depth += 1
            guard depth <= 8 else { throw ShadowReplayError.unsafePath }
            _ = try Self.names(ofRaw: current.relativeString, isRelative: current.baseURL != nil)
            link = current.baseURL
        }
        guard url.isFileURL else { throw ShadowReplayError.notAFileURL }
        names = try Self.names(ofRaw: url.absoluteString, isRelative: false)
    }

    /// A path as typed: nothing in it is an escape.
    init(absolutePath path: String) throws {
        let bytes = Array(path.utf8)
        guard bytes.first == 0x2F else { throw ShadowReplayError.unsafePath }
        names = try Self.split(bytes)
    }

    private static func names(ofRaw raw: String, isRelative: Bool) throws -> [[UInt8]] {
        var bytes = Array(raw.utf8)
        let scheme = Array("file:".utf8)
        if bytes.count >= scheme.count, zip(bytes, scheme).allSatisfy({ $0 | 0x20 == $1 | 0x20 }) {
            bytes.removeFirst(scheme.count)
            if bytes.starts(with: [0x2F, 0x2F]) {
                bytes.removeFirst(2)
                let host = Array(bytes.prefix { $0 != 0x2F })
                guard host.isEmpty || String(decoding: host, as: UTF8.self).lowercased() == "localhost" else {
                    throw ShadowReplayError.notAFileURL
                }
                bytes.removeFirst(host.count)
            }
            guard bytes.first == 0x2F else { throw ShadowReplayError.unsafePath }
        } else if !isRelative {
            throw ShadowReplayError.notAFileURL
        }
        return try split(try unescaped(bytes))
    }

    /// Undoes percent-encoding, once. What it would hide (a slash, a NUL) is refused, as are a
    /// broken escape and a query or fragment, which no file has.
    private static func unescaped(_ bytes: [UInt8]) throws -> [UInt8] {
        func digit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: return byte - 0x30
            case 0x41...0x46: return byte - 0x37
            case 0x61...0x66: return byte - 0x57
            default: return nil
            }
        }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case 0x25:
                guard index + 2 < bytes.count, let high = digit(bytes[index + 1]), let low = digit(bytes[index + 2])
                else { throw ShadowReplayError.unsafePath }
                let value = high << 4 | low
                guard value != 0, value != 0x2F else { throw ShadowReplayError.unsafePath }
                out.append(value)
                index += 3
            case 0x3F, 0x23:
                throw ShadowReplayError.unsafePath
            default:
                out.append(byte)
                index += 1
            }
        }
        return out
    }

    private static func split(_ bytes: [UInt8]) throws -> [[UInt8]] {
        guard bytes.count <= maxBytes else { throw ShadowReplayError.unsafePath }
        let names = bytes.split(separator: 0x2F).map(Array.init)
        guard names.allSatisfy(isSafeName) else { throw ShadowReplayError.unsafePath }
        return names
    }

    /// Whether `name` can only mean one entry of the folder it is looked up in.
    static func isSafeName(_ name: [UInt8]) -> Bool {
        guard (1...maxNameBytes).contains(name.count),
              name.allSatisfy({ $0 != 0x2F && $0 >= 0x20 && $0 != 0x7F }),
              let text = String(bytes: name, encoding: .utf8), Array(text.utf8) == name,
              let first = text.unicodeScalars.first, !isInvisible(first)
        else { return false }
        // "." and "..", also dressed up with marks that hide them from a reader.
        let bare = text.unicodeScalars.filter { !isInvisible($0) }.map(\.value)
        return bare != [0x2E] && bare != [0x2E, 0x2E]
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format, .control: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}

// MARK: - Folders and files

/// A folder held open. What is in it is reached by name from the descriptor and never through a
/// link, so what was checked is what is used, whatever is moved into its place meanwhile.
final class ShadowReplayFolder {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { close(descriptor) }

    /// Walks from `/` one folder at a time. A link anywhere on the way is refused, even one macOS
    /// itself put there: `/tmp` has to be given as `/private/tmp`.
    static func open(_ path: ShadowReplayPath) throws -> ShadowReplayFolder {
        let root = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw ShadowReplayError.unreadable }
        var folder = ShadowReplayFolder(descriptor: root)
        for name in path.names { folder = try folder.child(name) }
        guard try folder.info().st_uid == getuid() else { throw ShadowReplayError.notOwned }
        return folder
    }

    func child(_ name: [UInt8]) throws -> ShadowReplayFolder {
        ShadowReplayFolder(descriptor: try open(name, O_RDONLY | O_DIRECTORY))
    }

    /// What goes by `name`, a link reported as a link; nil when nothing does.
    func info(_ name: [UInt8]) throws -> stat? {
        guard ShadowReplayPath.isSafeName(name) else { throw ShadowReplayError.unsafePath }
        var info = stat()
        if Self.withCString(name, { fstatat(descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 { return info }
        guard errno == ENOENT else { throw ShadowReplayError.unreadable }
        return nil
    }

    private func info() throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw ShadowReplayError.unreadable }
        return info
    }

    /// The names in the folder, in byte order so that a run can be repeated.
    func names(limit: Int) throws -> [[UInt8]] {
        // Opened again rather than duplicated: a duplicate would share the reading position.
        let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw ShadowReplayError.unreadable }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw ShadowReplayError.unreadable
        }
        defer { closedir(stream) }
        var names: [[UInt8]] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { Array($0.prefix(Int(entry.pointee.d_namlen))) }
            if name == [0x2E] || name == [0x2E, 0x2E] { continue }
            guard names.count < limit else { throw ShadowReplayError.tooManyEntries }
            names.append(name)
            errno = 0
        }
        guard errno == 0 else { throw ShadowReplayError.unreadable }
        return names.sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// The whole of a regular file of this user's, of at most `limit` bytes.
    func read(_ name: [UInt8], limit: Int) throws -> Data {
        // Non-blocking, so that a pipe under the name cannot hang the run.
        let file = try open(name, O_RDONLY | O_NONBLOCK)
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw ShadowReplayError.unreadable }
        guard info.st_mode & S_IFMT == S_IFREG else { throw ShadowReplayError.notARegularFile }
        guard info.st_uid == getuid() else { throw ShadowReplayError.notOwned }
        // Reading a file iCloud has taken off this Mac would go and fetch it.
        guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw ShadowReplayError.notOnThisMac }
        guard info.st_size <= limit else { throw ShadowReplayError.fileTooLarge }

        // The size was only true for a moment: a file being written can have grown since.
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(file, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw ShadowReplayError.unreadable
            }
            if count == 0 { return data }
            guard data.count + count <= limit else { throw ShadowReplayError.fileTooLarge }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    private func open(_ name: [UInt8], _ flags: Int32) throws -> Int32 {
        guard ShadowReplayPath.isSafeName(name) else { throw ShadowReplayError.unsafePath }
        while true {
            let opened = Self.withCString(name) { openat(descriptor, $0, flags | O_NOFOLLOW | O_CLOEXEC) }
            if opened >= 0 { return opened }
            let reason = errno
            if reason == EINTR { continue }
            // With O_DIRECTORY a link can be reported as "not a directory".
            if reason == ELOOP || ((try? info(name))?.map { $0.st_mode & S_IFMT == S_IFLNK } ?? false) {
                throw ShadowReplayError.linkRefused
            }
            switch reason {
            case ENOENT: throw ShadowReplayError.notFound
            case ENOTDIR: throw ShadowReplayError.notAFolder
            default: throw ShadowReplayError.unreadable
            }
        }
    }

    private static func withCString<T>(_ name: [UInt8], _ body: (UnsafePointer<CChar>) -> T) -> T {
        (name.map { CChar(bitPattern: $0) } + [0]).withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    // MARK: - Writing

    /// Runs `body` while no other process holds the lock file `name`. Waits for at most `timeout`
    /// seconds. The lock file stays: removing it would let two processes lock two files.
    func locked<T>(_ name: String, timeout: Double, _ body: () throws -> T) throws -> T {
        let file = try openLock(name)
        defer { close(file) }
        let limit = timeout.isFinite ? min(max(timeout, 0), 60) : 0
        let started = DispatchTime.now().uptimeNanoseconds
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw ShadowReplayError.writeFailed }
            let waited = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
            guard waited < limit else { throw ShadowReplayError.lockTimedOut }
            usleep(20_000)
        }
        defer { flock(file, LOCK_UN) }
        return try body()
    }

    private func openLock(_ name: String) throws -> Int32 {
        // Made with O_EXCL and otherwise opened: with plain O_CREAT, several processes making it
        // at once can be told that it does not exist.
        for _ in 0..<20 {
            let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            var file = openat(descriptor, name, flags | O_CREAT | O_EXCL, 0o600)
            if file < 0, errno == EEXIST { file = openat(descriptor, name, flags) }
            if file < 0, errno == ENOENT || errno == EINTR { continue }
            guard file >= 0 else { throw errno == ELOOP ? ShadowReplayError.linkRefused : ShadowReplayError.writeFailed }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
                close(file)
                throw ShadowReplayError.writeFailed
            }
            return file
        }
        throw ShadowReplayError.writeFailed
    }

    /// Puts `data` under `name` in one step, readable by this user only. A link there is replaced,
    /// and what it points at is not touched.
    func replace(_ name: String, with data: Data) throws {
        let partial = ".\(name).\(UUID().uuidString)"
        let file = openat(descriptor, partial, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw ShadowReplayError.writeFailed }
        var isOpen = true, isPlaced = false
        defer {
            if isOpen { close(file) }
            if !isPlaced { unlinkat(descriptor, partial, 0) }
        }
        let written = data.withUnsafeBytes { bytes -> Bool in
            var offset = 0
            while offset < bytes.count {
                let count = write(file, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard written, fchmod(file, 0o600) == 0, fsync(file) == 0 else { throw ShadowReplayError.writeFailed }
        isOpen = false
        guard close(file) == 0, renameat(descriptor, partial, descriptor, name) == 0 else {
            throw ShadowReplayError.writeFailed
        }
        isPlaced = true
        // The rename is in place whatever this says; it only decides when it reaches the disk.
        _ = fsync(descriptor)
    }
}

// MARK: - Reports on disk

enum ShadowReplayReportWriter {
    static let jsonName = "shadow-replay-report.json"
    static let markdownName = "shadow-replay-report.md"
    static let lockName = ".shadow-replay-report.lock"

    /// Writes both forms of `report` into `folder`, which has to exist.
    static func write(_ report: ShadowReplayReport, to folder: ShadowReplayPath, lockTimeout: Double = 5) throws {
        let json = try report.json()
        let markdown = Data(report.markdown().utf8)
        let folder = try ShadowReplayFolder.open(folder)
        try folder.locked(lockName, timeout: lockTimeout) {
            try folder.replace(jsonName, with: json)
            try folder.replace(markdownName, with: markdown)
        }
    }
}
