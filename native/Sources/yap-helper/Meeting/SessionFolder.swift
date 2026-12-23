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
        /// Something else took the name of the folder or lock file in the meantime.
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
        guard isSafePath(directory.path) else { throw Failure.unsafePath }
        let parent = directory.deletingLastPathComponent()
        // Only the folder itself has to be a real one: the Meetings folder may be a link to
        // another disk.
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 || errno == ENOENT else { throw Failure.io(errno) }
        let container = descriptor >= 0 ? SessionFolder(descriptor: descriptor) : try create(at: parent)
        return try container.makeSubfolder(directory.lastPathComponent)
    }

    /// The folder called `name` in this one, made if needed, and private in the same way.
    @discardableResult
    func makeSubfolder(_ name: String) throws -> SessionFolder {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw Failure.io(errno) }
        var child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if child < 0, errno == EACCES { child = try openUnreadable(name) }
        guard child >= 0 else { throw Failure.io(errno) }
        let folder = SessionFolder(descriptor: child)
        guard fchmod(child, 0o700) == 0 else { throw Failure.io(errno) }
        return folder
    }

    /// Opens this user's own folder `name` when its mode keeps even its owner out, as a strict umask
    /// leaves a new one. Such a folder cannot be opened at all, not even with `O_EVTONLY`, so the
    /// mode is changed by name, without following a link.
    private func openUnreadable(_ name: String) throws -> Int32 {
        var before = stat(), after = stat()
        guard fstatat(fd, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.io(errno) }
        guard before.st_mode & S_IFMT == S_IFDIR, before.st_uid == geteuid() else { throw Failure.io(EACCES) }
        guard fchmodat(fd, name, 0o700, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.io(errno) }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw Failure.io(errno) }
        guard fstat(child, &after) == 0, Self.isSame(before, after) else {
            close(child)
            throw Failure.replaced
        }
        return child
    }

    private static func isSame(_ one: stat, _ other: stat) -> Bool {
        one.st_dev == other.st_dev && one.st_ino == other.st_ino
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
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                // The end, or as far as it got: half a list must not pass for all of it.
                guard errno == 0 else { throw Failure.io(errno) }
                break
            }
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

    /// `subfolder` that says why there is none to open.
    func openSubfolder(_ name: String) throws -> SessionFolder {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw Failure.io(errno) }
        return SessionFolder(descriptor: child)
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

    /// Opens `name` to be changed in place, made first if `create` says so. A link, a file with
    /// another name or anything else that `checkOwn` refuses is left as it is.
    func openForUpdating(_ name: String, create: Bool = false) throws -> FileHandle {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (create ? O_CREAT : 0)
        let file = openat(fd, name, flags, 0o600)
        guard file >= 0 else { throw Failure.io(errno) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try Self.checkOwn(file)
        // The umask may have taken the owner's own access from a new file.
        if create, fchmod(file, 0o600) != 0 { throw Failure.io(errno) }
        return handle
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
        // The umask may have taken the owner's own access.
        if failure == 0, fchmod(file, 0o600) != 0 { failure = errno }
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
        if try Self.checkOwn(file).st_mode & 0o7777 != 0o600 { _ = fchmod(file, 0o600) }
        let written = data.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
        guard written == data.count else { throw Failure.io(written < 0 ? errno : EIO) }
        if sync { _ = fsync(file) }
    }

    /// How many bytes the plain file `name` has. Nil when there is no such file.
    func size(of name: String) throws -> Int64? {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            guard errno == ENOENT else { throw Failure.io(errno) }
            return nil
        }
        return info.st_mode & S_IFMT == S_IFREG ? info.st_size : nil
    }

    /// Takes back what was appended to `name` since it had `size` bytes. Nil: it was not there.
    func cutBack(_ name: String, to size: Int64?) throws {
        guard let now = try self.size(of: name), now > size ?? -1 else { return }
        guard let size else { return try remove(name) }
        let handle = try openForUpdating(name)
        guard ftruncate(handle.fileDescriptor, size) == 0, fsync(handle.fileDescriptor) == 0 else { throw Failure.io(errno) }
    }

    // MARK: Locking

    /// A lock file that is held. It keeps the folder it was taken in open, so letting go reaches
    /// that folder wherever it has been moved, and never one that now has its path.
    final class Lock {
        private let folder: SessionFolder
        private let name: String
        private let identity: stat
        private var file: Int32

        fileprivate init(folder: SessionFolder, name: String, identity: stat, file: Int32) {
            self.folder = folder
            self.name = name
            self.identity = identity
            self.file = file
        }

        /// Removes the lock file, if the name is still that file's, and lets go. The file goes while
        /// it is still held, so the next holder's cannot be the one removed. Harmless to repeat.
        /// Returns whether this call removed the file.
        @discardableResult
        func release() -> Bool {
            guard file >= 0 else { return false }
            var named = stat()
            let removed = fstatat(folder.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0
                && SessionFolder.isSame(named, identity)
                && unlinkat(folder.fd, name, 0) == 0
            _ = flock(file, LOCK_UN)
            close(file)
            file = -1
            return removed
        }

        deinit { release() }
    }

    @discardableResult
    private static func checkLock(_ file: Int32) throws -> stat {
        let info = try checkOwn(file)
        guard info.st_size == 0, info.st_mode & 0o7777 == 0o600 else { throw Failure.notALock }
        return info
    }

    /// Checks that `name` is still the file behind `info`. Asked while that file is locked: whoever
    /// follows the protocol removes a lock file only while holding it, so the answer then stands
    /// until the lock is let go. A file moved aside keeps its one link, which `checkOwn` cannot tell.
    private func checkStillNamed(_ name: String, _ info: stat) throws {
        var named = stat()
        guard fstatat(fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.io(errno) }
        guard Self.isSame(named, info) else { throw Failure.replaced }
    }

    /// Takes the lock file `name`, made if needed, or returns nil when someone else holds it. Only
    /// an empty file of this user's under this one name will do. `opened` is for tests: it runs
    /// between opening the file and locking it.
    func lock(_ name: String, opened: () -> Void = {}) throws -> Lock? {
        try lock(name, create: true, opened: opened)
    }

    private func lock(_ name: String, create: Bool, opened: () -> Void) throws -> Lock? {
        guard Self.isSafeName(name) else { throw Failure.unsafeName }
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (create ? O_CREAT : 0)
        let file = openat(fd, name, flags, 0o600)
        guard file >= 0 else { throw Failure.io(errno) }
        do {
            // One of ours that others may read is made private rather than refused.
            if try Self.checkOwn(file).st_size == 0 { _ = fchmod(file, 0o600) }
            try Self.checkLock(file)
            opened()
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
                close(file)
                return nil
            }
            // It may have been removed or replaced before it was locked: then it locks nothing.
            let info = try Self.checkLock(file)
            try checkStillNamed(name, info)
            return Lock(folder: self, name: name, identity: info, file: file)
        } catch {
            close(file)
            throw error
        }
    }

    /// Removes the lock file a crash left, after taking it as `lock` would. True only when there is
    /// none, or it was taken and removed. False when someone holds it or it could not be removed;
    /// throws for anything `lock` refuses, which stays as it is.
    func clearLock(_ name: String, opened: () -> Void = {}) throws -> Bool {
        guard try exists(name) else { return true }
        return try lock(name, create: false, opened: opened)?.release() ?? false
    }

    /// Whether the lock file `name` is held, or might be. The answer decides whether a recording may
    /// be deleted or sealed, so false is only for a name with nothing there, or an empty file of this
    /// user's that could be locked just now and still had the name then. A link, a file `lock` would
    /// refuse, one that cannot be opened and one replaced on the way all count as held. Nothing is
    /// changed. `opened` is for tests, as in `lock`.
    func isLocked(_ name: String, opened: () -> Void = {}) -> Bool {
        guard Self.isSafeName(name) else { return true }
        let file = openat(fd, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return errno != ENOENT }
        defer { close(file) }
        opened()
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else { return true }
        defer { _ = flock(file, LOCK_UN) }
        // Checked while it is held: a file removed or replaced before then does not speak for the name.
        guard let info = try? Self.checkOwn(file), info.st_size == 0 else { return true }
        return (try? checkStillNamed(name, info)) == nil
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
        guard Self.isSame(named, emptied) else { throw Failure.replaced }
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
