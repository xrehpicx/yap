import Foundation

// The iPhone and the Mac keep their files the same way, so this file exists twice, byte for byte:
//   ios/YapCore/Sources/YapCore/PureYap/YapNoFollowFolder.swift
//   native/Sources/yap-helper/PureYap/YapNoFollowFolder.swift
// The two packages do not depend on each other. A test in native/ compares the copies:
// change one, copy it over the other.

/// A folder that was opened without following a symbolic link, and the small files in it.
///
/// A link is refused wherever it is: on the way to the folder, or in the place of a file. What
/// it points to is not read, written or deleted, whether or not anything is there. Files are
/// named inside the open folder, so nothing changes when its path leads elsewhere later.
final class YapNoFollowFolder {
    enum Failure: Error, Equatable {
        /// There is no such folder.
        case missing
        /// A link, something that is not a plain file, a path with `..`, or a file that is
        /// larger than it may be.
        case refused
        /// Somebody else held the lock for as long as this could wait. Nothing was done.
        case lockTimeout
        /// It cannot be opened, read or written now.
        case unavailable
    }

    /// Protection classes, as the kernel numbers them.
    static let completeUnlessOpen: Int32 = 2
    static let noProtection: Int32 = 4

    /// How long to wait for a lock that is held for one small read and write.
    static let lockTimeout: TimeInterval = 2
    /// Nobody waits longer than this, whatever they ask for.
    static let maxLockTimeout: TimeInterval = 30

    private let descriptor: Int32

    convenience init(_ url: URL, creating: Bool) throws {
        guard let path = Self.checkedPath(url) else { throw Failure.refused }
        try self.init(path: path, creating: creating)
    }

    /// The folder the file `url` is in, and the file's name there. The whole of `url` is checked
    /// before it is taken apart: a folder and a name can each look fine without the other.
    static func containing(_ url: URL, creating: Bool) throws -> (folder: YapNoFollowFolder, name: String) {
        guard let path = checkedPath(url), let (above, name) = split(path), isFileName(name) else { throw Failure.refused }
        return (try YapNoFollowFolder(path: above, creating: creating), name)
    }

    private init(path: String, creating: Bool) throws {
        let opened = Self.openFolder(path, creating: creating)
        guard opened >= 0 else { throw Self.failure(errno) }
        descriptor = opened
    }

    deinit {
        close(descriptor)
    }

    // MARK: Files

    /// `nil` when there is no such file.
    func contents(of name: String, maxBytes: Int) throws -> Data? {
        guard let file = try openExisting(name, maxBytes: maxBytes) else { return nil }
        defer { close(file) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: maxBytes + 1) ?? Data() else { throw Failure.unavailable }
        // It can have grown since its size was checked.
        guard data.count <= maxBytes else { throw Failure.refused }
        return data
    }

    /// Writes the file whole or not at all. What is there and cannot be read is not replaced.
    ///
    /// - Parameter temporaryName: where the write is prepared. Two that run at once need two names.
    func replace(
        _ name: String, with data: Data, maxBytes: Int, temporaryName: String, protectionClass: Int32? = nil
    ) throws {
        guard data.count <= maxBytes else { throw Failure.refused }
        if let existing = try openExisting(name, maxBytes: maxBytes) { close(existing) }
        // What a write that was cut short left behind.
        try remove(temporaryName)
        let file = Self.retrying {
            openat(descriptor, temporaryName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard file >= 0 else { throw Self.failure(errno) }
        defer { close(file) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        // Protected before there is anything in it.
        guard Self.protect(file, protectionClass), (try? handle.write(contentsOf: data)) != nil, fsync(file) == 0,
              renameat(descriptor, temporaryName, descriptor, name) == 0 else {
            unlinkat(descriptor, temporaryName, 0)
            throw Failure.unavailable
        }
    }

    /// Fine when there is no such file. A link stays where it is, and so does what it points to.
    func remove(_ name: String) throws {
        guard Self.isFileName(name) else { throw Failure.refused }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw Self.failure(errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.refused }
        guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else { throw Self.failure(errno) }
    }

    /// Runs `body` while nobody else, in this process or another, holds the lock file `name`.
    /// Throws `lockTimeout`, without running it, when the lock is not free within `timeout`
    /// seconds: whoever holds it may be suspended, and never let go.
    func holdingLock<T>(_ name: String, timeout: TimeInterval = lockTimeout, _ body: () throws -> T) throws -> T {
        let lock = try openLock(name)
        defer { close(lock) }
        try Self.acquire(lock, within: min(timeout, Self.maxLockTimeout))
        defer { flock(lock, LOCK_UN) }
        return try body()
    }

    /// Asks at least once, then again after 1, 2, 4... and at most 50 ms, until the time is up.
    private static func acquire(_ lock: Int32, within timeout: TimeInterval) throws {
        // Not the time of day, which can be set back.
        let start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        var pause: TimeInterval = 0.001
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw Failure.unavailable }
            let left = timeout - TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start) / 1_000_000_000
            guard left > 0 else { throw Failure.lockTimeout }
            usleep(useconds_t(min(pause, left) * 1_000_000))
            pause = min(pause * 2, 0.05)
        }
    }

    /// With `O_CREAT` alone, APFS can say there is no such folder when several create the file
    /// at once. So: open it, or be the one who creates it, or go round again.
    private func openLock(_ name: String) throws -> Int32 {
        guard Self.isFileName(name) else { throw Failure.refused }
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        for _ in 0..<100 {
            var file = Self.retrying { openat(descriptor, name, flags) }
            if file < 0, errno == ENOENT {
                file = Self.retrying { openat(descriptor, name, flags | O_CREAT | O_EXCL, 0o600) }
                if file < 0, errno == EEXIST || errno == ENOENT { continue }
            }
            guard file >= 0 else { throw Self.failure(errno) }
            guard Self.size(ofFile: file) != nil else {
                close(file)
                throw Failure.refused
            }
            // It is empty, and has to open while the iPhone is locked.
            _ = Self.protect(file, Self.noProtection)
            return file
        }
        throw Failure.unavailable
    }

    private func openExisting(_ name: String, maxBytes: Int) throws -> Int32? {
        guard Self.isFileName(name) else { throw Failure.refused }
        // Without O_NONBLOCK a pipe in the file's place would hold up whoever opens it.
        let file = Self.retrying { openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw Self.failure(errno)
        }
        guard let size = Self.size(ofFile: file), size <= maxBytes else {
            close(file)
            throw Failure.refused
        }
        return file
    }

    // MARK: Paths

    /// The path to open, or `nil` for one that is never opened.
    static func checkedPath(_ url: URL) -> String? {
        guard url.isFileURL else { return nil }
        // As it was written, and what it was written relative to: resolving one against the
        // other takes a `..` away.
        var written: URL? = url
        while let part = written {
            guard isPlain(part.relativeString) else { return nil }
            written = part.baseURL
        }
        // `url.path` will not do. It leaves `%00` and `%2F` as they are, as if that was the name.
        var path = url.path(percentEncoded: false)
        guard path.utf8.first == slash, isPlain(url.absoluteString), !hasParentOrNul(path.utf8) else { return nil }
        while path.utf8.count > 1, path.utf8.last == slash { path.unicodeScalars.removeLast() }
        let bytes = Array(path.utf8)
        // The system's own links, and the only ones there may be: temporary folders and some
        // containers are named by way of them.
        for alias in ["/var", "/tmp"] where bytes.elementsEqual(alias.utf8) || bytes.starts(with: (alias + "/").utf8) {
            return "/private" + path
        }
        return path
    }

    private static let slash = UInt8(ascii: "/")

    /// Bytes, not characters: an accent after a slash makes the two one character.
    private static func hasParentOrNul<Bytes: Collection>(_ bytes: Bytes) -> Bool where Bytes.Element == UInt8 {
        bytes.contains(0) || bytes.split(separator: slash).contains { $0.elementsEqual("..".utf8) }
    }

    /// `false` for a URL that says, or hides behind `%`, something no path of ours has: `..`, a
    /// zero, a slash inside a name, or bytes that are not text.
    private static func isPlain(_ urlString: String) -> Bool {
        let coded = Array(urlString.utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(coded.count)
        var index = 0
        while index < coded.count {
            guard coded[index] == UInt8(ascii: "%") else {
                bytes.append(coded[index])
                index += 1
                continue
            }
            guard index + 2 < coded.count, let high = hexDigit(coded[index + 1]), let low = hexDigit(coded[index + 2]),
                  high << 4 | low != slash else { return false }
            bytes.append(high << 4 | low)
            index += 3
        }
        return !hasParentOrNul(bytes) && String(validatingUTF8: bytes.map { CChar(bitPattern: $0) } + [0]) != nil
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    /// The folder above, and the last name. `nil` for the topmost folder.
    private static func split(_ path: String) -> (above: String, name: String)? {
        let bytes = Array(path.utf8)
        guard let cut = bytes.lastIndex(of: slash), cut + 1 < bytes.count else { return nil }
        return (cut == 0 ? "/" : String(decoding: bytes[..<cut], as: UTF8.self), String(decoding: bytes[(cut + 1)...], as: UTF8.self))
    }

    /// -1 with `errno` when it cannot be had. `O_NOFOLLOW_ANY` has the kernel refuse a link in
    /// any part of the path. Opening the folders above one after another would not do: an app
    /// may not open those that hold its container.
    private static func openFolder(_ path: String, creating: Bool) -> Int32 {
        let found = retrying { open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
        guard found < 0, errno == ENOENT, creating else { return found }
        guard let (above, name) = split(path) else {
            errno = ENOENT
            return -1
        }
        let parent = openFolder(above, creating: true)
        guard parent >= 0 else { return -1 }
        var folder: Int32 = -1
        if mkdirat(parent, name, 0o700) == 0 || errno == EEXIST {
            folder = retrying { openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        }
        let code = errno
        close(parent)
        errno = code
        return folder
    }

    private static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(UInt8(ascii: "/")) && !name.utf8.contains(0)
    }

    // MARK: Calls

    /// `nil` when it is not a plain file.
    private static func size(ofFile file: Int32) -> Int? {
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int(info.st_size)
    }

    /// `true` as well on a disk that has no protection classes, as a Mac's may not.
    private static func protect(_ file: Int32, _ protectionClass: Int32?) -> Bool {
        guard let protectionClass else { return true }
        return fcntl(file, F_SETPROTECTIONCLASS, protectionClass) == 0 || errno == ENOTSUP || errno == ENOTTY
    }

    private static func retrying(_ call: () -> Int32) -> Int32 {
        while true {
            let result = call()
            if result != -1 || errno != EINTR { return result }
        }
    }

    private static func failure(_ code: Int32) -> Failure {
        switch code {
        case ENOENT: return .missing
        case ELOOP, ENOTDIR, ENAMETOOLONG: return .refused
        default: return .unavailable
        }
    }
}
