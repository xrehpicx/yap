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
        /// The file has another name somewhere else, or belongs to someone else.
        case shared
        /// The lock file is not the empty, private file Yap makes.
        case notALock
        /// Something else took the folder's name while it was being removed.
        case replaced
        case io(Int32)

        /// A fixed label, safe to log: never a path, a file name or anything a file holds.
        var code: String {
            switch self {
            case .unsafePath: return "unsafe-path"
            case .unsafeName: return "unsafe-name"
            case .notAFile: return "not-a-file"
            case .shared: return "shared-file"
            case .notALock: return "not-a-lock"
            case .replaced: return "replaced"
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

    // MARK: Making

    /// Opens `directory`, made first when it is not there. Either way only this user can enter it,
    /// whatever the process umask says.
    static func create(at directory: URL) throws -> SessionFolder {
        let path = directory.path
        guard isSafePath(path) else { throw Failure.unsafePath }
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            guard errno == ENOENT else { throw Failure.io(errno) }
            try FileManager.default.createDirectory(
                at: directory.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw Failure.io(errno) }
        }
        let folder = try SessionFolder(directory)
        try folder.makePrivate()
        return folder
    }

    /// The folder called `name` in this one, made if needed, and private in the same way.
    @discardableResult
    func makeSubfolder(_ name: String) throws -> SessionFolder {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw Failure.io(errno) }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw Failure.io(errno) }
        let folder = SessionFolder(descriptor: child)
        try folder.makePrivate()
        return folder
    }

    private func makePrivate() throws {
        guard fchmod(fd, 0o700) == 0 else { throw Failure.io(errno) }
    }

    // MARK: Names

    /// Compared as UTF-8 bytes: a `Character` comparison misses a `/` with a combining mark on it,
    /// which the file system still reads as a separator.
    static func isSafeName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        return !bytes.isEmpty && !bytes.contains(0x2F) && !bytes.contains(0)
            && !readsAsDots(name)
    }

    /// Whether `name` is `.` or `..`, or only looks different from them (or from nothing) by
    /// combining marks and characters that do not show.
    private static func readsAsDots(_ name: String) -> Bool {
        let visible = name.unicodeScalars.filter { scalar in
            if scalar.properties.isDefaultIgnorableCodePoint { return false }
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark, .format, .control: return false
            default: return true
            }
        }
        return visible.count <= 2 && visible.allSatisfy { $0 == "." }
    }

    static func isSafePath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        return !bytes.isEmpty && !bytes.contains(0)
            && !bytes.split(separator: 0x2F).contains {
                // A plain `.` stays where it is.
                Array($0) != [0x2E] && readsAsDots(String(decoding: $0, as: UTF8.self))
            }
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
        Self.isSafeName(name) ? listedSubfolder(name) : nil
    }

    /// `subfolder` for a name that came from `names()`: an entry of this folder whatever it looks like.
    private func listedSubfolder(_ name: String) -> SessionFolder? {
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return child >= 0 ? SessionFolder(descriptor: child) : nil
    }

    /// Checks that an open file is a plain one of this user's with no other name, so changing it
    /// changes nothing outside the folder. `O_NOFOLLOW` does not notice a hard link.
    @discardableResult
    private static func checkOwn(_ file: Int32) throws -> stat {
        var info = stat()
        guard fstat(file, &info) == 0 else { throw Failure.io(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.notAFile }
        guard info.st_uid == geteuid(), info.st_nlink == 1 else { throw Failure.shared }
        return info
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
        try Self.checkOwn(file)
        let written = data.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
        guard written == data.count else { throw Failure.io(written < 0 ? errno : EIO) }
        if sync { _ = fsync(file) }
    }

    // MARK: Locking

    private static func checkLock(_ file: Int32) throws {
        let info = try checkOwn(file)
        guard info.st_size == 0, info.st_mode & 0o7777 == 0o600 else { throw Failure.notALock }
    }

    /// Takes the lock file `name`, made if needed, and returns the descriptor that holds it, or
    /// nil when someone else does. Only an empty file of this user's under this one name will do.
    func lock(_ name: String) throws -> Int32? {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        let file = openat(fd, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.io(errno) }
        do {
            // One of ours that others may read is made private rather than refused.
            if try Self.checkOwn(file).st_size == 0 { _ = fchmod(file, 0o600) }
            try Self.checkLock(file)
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
                close(file)
                return nil
            }
            // Its last holder may have removed it before letting go: then it locks nothing.
            try Self.checkLock(file)
            return file
        } catch {
            close(file)
            throw error
        }
    }

    /// Whether someone holds the lock file `name`. A link or anything but a plain file is not a
    /// lock, as `lock` never takes one. A plain file that is held counts even if `lock` would
    /// refuse it: the answer decides whether a recording may be deleted.
    func isLocked(_ name: String) -> Bool {
        guard Self.isSafeName(name) else { return false }
        let file = openat(fd, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { return false }
        if flock(file, LOCK_EX | LOCK_NB) != 0 { return errno == EWOULDBLOCK }
        _ = flock(file, LOCK_UN)
        return false
    }

    // MARK: Removing

    /// Removes the name. A link goes; what it points at is not touched. Nothing there is fine.
    func remove(_ name: String) throws {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        try removeListed(name)
    }

    private func removeListed(_ name: String) throws {
        guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else { throw Failure.io(errno) }
    }

    /// Removes the files `matches` accepts, here and in every real folder below. One that cannot be
    /// removed does not keep the others; the first failure is thrown at the end.
    func removeFiles(where matches: (String) -> Bool) throws { try sweep(matches, folders: false) }

    private func sweep(_ matches: (String) -> Bool, folders: Bool) throws {
        var failure: Error?
        for name in try names() {
            do {
                if let child = listedSubfolder(name) {
                    try child.sweep(matches, folders: folders)
                    if folders { try removeEmptied(child, named: name) }
                } else if matches(name) {
                    try removeListed(name)
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// Removes the emptied folder `child` by its name in this one, and only if the name is still
    /// that folder's: another one put in its place stays. Nothing there is fine.
    func removeEmptied(_ child: SessionFolder, named name: String) throws {
        var emptied = stat(), named = stat()
        guard fstat(child.fd, &emptied) == 0 else { throw Failure.io(errno) }
        guard fstatat(fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw Failure.io(errno)
        }
        guard named.st_dev == emptied.st_dev, named.st_ino == emptied.st_ino else { throw Failure.replaced }
        guard unlinkat(fd, name, AT_REMOVEDIR) == 0 || errno == ENOENT else { throw Failure.io(errno) }
    }

    /// Permanently removes `directory` and everything in it.
    static func removeTree(at directory: URL) throws {
        let name = directory.lastPathComponent
        guard isSafeName(name) else { throw Failure.unsafeName }
        let folder = try SessionFolder(directory)
        // Emptied first, so nothing readable stays even if the folder itself cannot go.
        try folder.sweep({ _ in true }, folders: true)
        try SessionFolder(directory.deletingLastPathComponent()).removeEmptied(folder, named: name)
    }
}
