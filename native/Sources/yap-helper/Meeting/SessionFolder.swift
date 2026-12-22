import Foundation

// MARK: - A session folder, reached by descriptor

/// One session folder, opened as itself and never through a link left in its place. Files are
/// then reached by bare name from that descriptor, again without following a link, so nothing
/// written, read or removed here can be anywhere but in the folder that was opened.
final class SessionFolder {
    enum Failure: LocalizedError, Equatable {
        /// The path has a `..` component or a NUL byte.
        case unsafePath
        /// The name is empty, `.` or `..`, or has a `/` or NUL byte.
        case unsafeName
        /// Something other than a plain file stands where one was expected.
        case notAFile
        case io(Int32)

        /// A fixed label, safe to log: never a path, a file name or anything a file holds.
        var code: String {
            switch self {
            case .unsafePath: return "unsafe-path"
            case .unsafeName: return "unsafe-name"
            case .notAFile: return "not-a-file"
            case .io(let number): return "io-\(number)"
            }
        }

        var errorDescription: String? { "Could not use the session folder (\(code))." }
    }

    private let fd: Int32

    init(_ directory: URL) throws {
        let path = directory.path
        guard Self.isSafePath(path) else { throw Failure.unsafePath }
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.io(errno) }
        fd = descriptor
    }

    private init(descriptor: Int32) { fd = descriptor }

    deinit { close(fd) }

    // MARK: Names

    /// Compared as UTF-8 bytes: a `Character` comparison misses a `/` with a combining mark on it,
    /// which the file system still reads as a separator.
    static func isSafeName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        return !bytes.isEmpty && !bytes.contains(0x2F) && !bytes.contains(0)
            && bytes != [0x2E] && bytes != [0x2E, 0x2E]
    }

    static func isSafePath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        return !bytes.isEmpty && !bytes.contains(0)
            && !bytes.split(separator: 0x2F).contains { Array($0) == [0x2E, 0x2E] }
    }

    // MARK: Looking

    /// What `name` is; a link is reported as a link. Nil when nothing is there.
    private func mode(_ name: String) throws -> mode_t? {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info.st_mode & S_IFMT }
        guard errno == ENOENT else { throw Failure.io(errno) }
        return nil
    }

    func exists(_ name: String) throws -> Bool { try mode(name) != nil }
    func isLink(_ name: String) throws -> Bool { try mode(name) == S_IFLNK }

    func names() throws -> [String] {
        // A descriptor of its own: a `dup` would share the read position with every other listing.
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw Failure.io(errno) }
        guard let stream = fdopendir(copy) else {
            let number = errno
            close(copy)
            throw Failure.io(number)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    /// The folder called `name` in this one, or nil when there is no real folder of that name.
    func subfolder(_ name: String) -> SessionFolder? {
        guard Self.isSafeName(name) else { return nil }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return child >= 0 ? SessionFolder(descriptor: child) : nil
    }

    // MARK: Reading and writing

    func read(_ name: String) throws -> Data {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        // Non-blocking, so a pipe left under the name cannot hang the caller.
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Failure.io(errno) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.notAFile }
        do { return try handle.readToEnd() ?? Data() } catch { throw Failure.io(EIO) }
    }

    /// Replaces `name` in one step with a file only this user can read. On failure whatever had
    /// the name keeps it, and nothing of the new file is left.
    func write(_ data: Data, to name: String) throws {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        let staged = ".\(name).\(UUID().uuidString.prefix(8).lowercased()).tmp"
        let file = openat(fd, staged, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.io(errno) }
        var failure: Int32 = 0
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(file, raw.baseAddress! + offset, raw.count - offset)
                if count > 0 {
                    offset += count
                } else if count == 0 || errno != EINTR {
                    failure = count == 0 ? EIO : errno
                    return
                }
            }
        }
        // On disk before it takes the name: a readable copy may be removed on the strength of it.
        if failure == 0, fsync(file) != 0 { failure = errno }
        if close(file) != 0, failure == 0 { failure = errno }
        if failure == 0, renameat(fd, staged, fd, name) != 0 { failure = errno }
        guard failure == 0 else {
            unlinkat(fd, staged, 0)
            throw Failure.io(failure)
        }
    }

    /// Adds `data` to the end of `name` in a single `write`, which the kernel positions as one, so
    /// several queues can add lines to the same file without a lock.
    func append(_ data: Data, to name: String, sync: Bool) throws {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        let file = openat(fd, name, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.io(errno) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.notAFile }
        let written = data.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
        guard written == data.count else { throw Failure.io(written < 0 ? errno : EIO) }
        if sync { _ = fsync(file) }
    }

    // MARK: Removing

    /// Removes the name. A link goes; what it points at is not touched. Nothing there is fine.
    func remove(_ name: String) throws {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else { throw Failure.io(errno) }
    }

    /// Empties the folder, going into real folders only.
    private func removeContents() throws {
        for name in try names() {
            if let child = subfolder(name) {
                try child.removeContents()
                guard unlinkat(fd, name, AT_REMOVEDIR) == 0 || errno == ENOENT else { throw Failure.io(errno) }
            } else {
                try remove(name)
            }
        }
    }

    /// Permanently removes `directory` and everything in it.
    static func removeTree(at directory: URL) throws {
        try SessionFolder(directory).removeContents()
        guard rmdir(directory.path) == 0 || errno == ENOENT else { throw Failure.io(errno) }
    }
}
