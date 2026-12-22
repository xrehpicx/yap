import Foundation

// The folders the keyboard's drawers keep their files in, inside the App Group. Yap and Yap
// Keyboard both read and write them, so every change is made by one of them at a time, and
// nothing is ever looked up by a path that a link could have been put in.

/// Why something the keyboard's drawers keep could not be read or kept.
public enum YapDrawerStorageError: Error, Equatable, Sendable {
    /// It is there and cannot be read: the iPhone is locked, say, or there is a link where
    /// the file or its folder belongs. Nothing is written over it.
    case unreadable
    /// The file can be read and makes no sense. Nothing is written over it, until the user
    /// clears what it holds.
    case corrupt
    /// The file is larger than anything the drawers write, or would have become so. It was
    /// not read, and nothing is written over it.
    case oversized
    /// Yap or Yap Keyboard was busy with the same files for too long. Nothing was changed.
    case busy
    /// The disk would not take the file, or would not keep it protected.
    case notSaved
}

/// Puts an open file or folder under data protection, and says whether it is. The folder asks
/// this and not the disk itself, so that a disk that refuses can be tested.
struct YapDrawerProtector: Sendable {
    /// `FileProtectionType.completeUnlessOpen`, as the system calls it on an open file: it
    /// cannot be opened while the iPhone is locked.
    static let completeUnlessOpen: Int32 = 2

    /// Whether files may be kept on a disk that has no protection classes. A Mac's may have
    /// none, and a Simulator's is a Mac's. An iPhone's always has them, so there every error
    /// is one.
    #if os(macOS) || targetEnvironment(simulator)
    static let allowsDisksWithoutClasses = true
    #else
    static let allowsDisksWithoutClasses = false
    #endif

    /// What the system says when asked for a class or to set one.
    enum Answer: Equatable {
        case value(Int32)
        /// Its `errno`.
        case error(Int32)

        init(_ result: Int32) { self = result < 0 ? .error(errno) : .value(result) }
    }

    var protect: @Sendable (Int32) -> Bool

    /// By descriptor, so that it is the file that was opened and no other. A Simulator only
    /// answers this way as well.
    static let disk = YapDrawerProtector { file in
        isProtected(
            current: { Answer(fcntl(file, F_GETPROTECTIONCLASS)) },
            set: { Answer(fcntl(file, F_SETPROTECTIONCLASS, completeUnlessOpen)) },
            allowsDisksWithoutClasses: allowsDisksWithoutClasses
        )
    }

    /// Leaves a new file in the class its folder gives it. For the shared store's own files,
    /// which Yap reads and writes in the background while the iPhone is locked.
    static let sameAsFolder = YapDrawerProtector { _ in true }

    /// Sets the class where it is another, and then asks for it: that the system took it is
    /// not enough.
    static func isProtected(current: () -> Answer, set: () -> Answer, allowsDisksWithoutClasses: Bool) -> Bool {
        if current() == .value(completeUnlessOpen) { return true }
        var answer = set()
        if case .value = answer { answer = current() }
        switch answer {
        case .value(let value): return value == completeUnlessOpen
        case .error(let code): return allowsDisksWithoutClasses && meansNoClasses(code)
        }
    }

    /// `EINVAL` is what an APFS disk that is not encrypted says.
    private static func meansNoClasses(_ code: Int32) -> Bool {
        [ENOTSUP, EOPNOTSUPP, ENOTTY, EINVAL].contains(code)
    }
}

/// One folder of the drawers, directly in the shared store's.
struct YapDrawerFolder: Sendable {
    /// Never deleted, not even when all else in the folder is: a process waiting on the old
    /// one and a process that made a new one would both have the lock.
    static let lockName = ".lock"
    /// Changes take a few milliseconds.
    static let defaultLockWait: TimeInterval = 2

    let root: URL
    let name: String
    var protector: YapDrawerProtector = .disk
    var isExcludedFromBackup = false
    var lockWait: TimeInterval = YapDrawerFolder.defaultLockWait

    var url: URL { root.appendingPathComponent(name, isDirectory: true) }

    /// Does `work` while no other thread and no other process does anything here. Returns
    /// `nil`, with nothing done, when there is no folder and `creating` is off.
    ///
    /// The lock is an `flock` on an empty file. The system lets go of it when a process
    /// ends, however it ends. iOS ends an app that is suspended while it has one, so nothing
    /// slow belongs in `work`.
    func withLock<Result>(creating: Bool, _ work: (YapDrawerDirectory) throws -> Result) throws -> Result? {
        let end = ProcessInfo.processInfo.systemUptime + lockWait
        guard yapDrawerFilesLock.lock(before: Date(timeIntervalSinceNow: lockWait)) else {
            throw YapDrawerStorageError.busy
        }
        defer { yapDrawerFilesLock.unlock() }
        return try withDirectory(creating: creating) { directory in
            let lock = try directory.lock(until: end)
            // Closing it is what lets go of the lock.
            defer { close(lock) }
            if creating { directory.removeUnfinished() }
            return try work(directory)
        }
    }

    private func withDirectory<Result>(
        creating: Bool, _ work: (YapDrawerDirectory) throws -> Result
    ) throws -> Result? {
        guard let parent = try Self.descriptor(of: root, creating: creating) else { return nil }
        defer { close(parent) }
        guard let folder = try Self.child(name, of: parent, creating: creating) else { return nil }
        defer { close(folder) }
        if creating {
            // What is made in it starts out in the same class.
            guard protector.protect(folder) else { throw YapDrawerStorageError.notSaved }
            if isExcludedFromBackup { Self.excludeFromBackup(folder) }
        }
        return try work(YapDrawerDirectory(descriptor: folder, protector: protector))
    }

    // MARK: Opening Folders

    /// The folder at `url`, opened. `nil` when there is none and `creating` is off. A link
    /// anywhere on the way to it is an error, and nothing is made behind one.
    static func descriptor(of url: URL, creating: Bool = false) throws -> Int32? {
        var there = try names(of: url)
        var missing: [String] = []
        while true {
            // The kernel refuses a link in any part of the path, in one step. Opening the
            // parts one by one would not do: an app may not open the folders above its own.
            let path = "/" + there.joined(separator: "/")
            let folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            if folder >= 0 { return try descend(from: folder, to: missing.reversed()) }
            guard errno == ENOENT else { throw YapDrawerStorageError.unreadable }
            guard creating, let last = there.popLast() else { return nil }
            missing.append(last)
        }
    }

    /// The names on the way to a folder. `/var` and `/tmp` are links of the system's own, and
    /// the paths it gives to apps begin with them, so those two are written out. No other
    /// link is allowed for, and neither is `..`, which leads elsewhere behind one.
    static func names(of url: URL) throws -> [String] {
        // By its bytes, as the system does: to Swift a "/" with an accent after it is another
        // character, and what is on both sides of it one name.
        func parts(_ path: String) -> [String] { path.utf8.split(separator: 0x2F).map { String(Substring($0)) } }
        guard url.isFileURL else { throw YapDrawerStorageError.unreadable }
        // As it was given, and what it is relative to: making it absolute can take a `..` out
        // of either. Decoded, because `path` leaves a NUL as "%00" and a "/" as "%2F".
        for given in sequence(first: url, next: \.baseURL) {
            guard let text = given.relativeString.removingPercentEncoding, !text.utf8.contains(0),
                  !parts(text).contains("..") else { throw YapDrawerStorageError.unreadable }
        }
        let absolute = url.absoluteURL
        let path = absolute.path(percentEncoded: false)
        var names = parts(path)
        // C would take the path to end at a NUL. Where `path` says something else, the rest
        // of Yap would go to another folder than this.
        guard !path.utf8.contains(0), names == parts(absolute.path), !names.contains("..") else {
            throw YapDrawerStorageError.unreadable
        }
        names.removeAll { $0 == "." }
        // No names at all is the top of the disk, which is also what a path that is not text
        // comes out as.
        guard let first = names.first else { throw YapDrawerStorageError.unreadable }
        if first == "var" || first == "tmp" { names.insert("private", at: 0) }
        return names
    }

    /// Goes down from an open folder, which it closes, and makes each one on the way.
    private static func descend(from top: Int32, to names: [String]) throws -> Int32 {
        var folder = top
        for name in names {
            let parent = folder
            defer { close(parent) }
            // Gone again right after it was made.
            guard let next = try child(name, of: parent, creating: true) else { throw YapDrawerStorageError.notSaved }
            folder = next
        }
        return folder
    }

    /// The folder `name` in an open one. `nil` when there is none.
    static func child(_ name: String, of parent: Int32, creating: Bool) throws -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var folder = openat(parent, name, flags)
        // Only where the name is free: a link to a folder that is gone is not ENOENT.
        if folder < 0, errno == ENOENT, creating {
            // The other process may have made it since.
            guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw YapDrawerStorageError.notSaved }
            folder = openat(parent, name, flags)
        }
        if folder >= 0 { return folder }
        guard errno == ENOENT else { throw YapDrawerStorageError.unreadable }
        return nil
    }

    /// What `URLResourceValues.isExcludedFromBackup` sets, which only takes a path.
    private static func excludeFromBackup(_ folder: Int32) {
        guard let mark = try? PropertyListSerialization.data(
            fromPropertyList: "com.apple.backupd", format: .binary, options: 0
        ) else { return }
        _ = mark.withUnsafeBytes {
            fsetxattr(folder, "com.apple.metadata:com_apple_backup_excludeItem", $0.baseAddress, $0.count, 0, 0)
        }
    }
}

/// One at a time across every drawer store in the process, before the lock between processes
/// is asked for: threads wait here without polling.
private let yapDrawerFilesLock = NSLock()

/// A folder that is open. Files are named, never given by path, and a link is never followed:
/// not to read, not to write, and not to delete.
struct YapDrawerDirectory {
    private static let unfinishedPrefix = ".unfinished-"

    let descriptor: Int32
    let protector: YapDrawerProtector

    struct Entry: Equatable {
        var name: String
        var isRegularFile: Bool
        var isDirectory: Bool
        var byteCount: Int
        var modifiedAt: Date
    }

    // MARK: Reading

    /// `nil` when there is no such file. Throws `oversized` before any of a file that is
    /// longer than `maximumBytes` is read.
    func data(of name: String, maximumBytes: Int) throws -> Data? {
        guard let (file, size) = try openFile(name) else { return nil }
        defer { close(file) }
        guard size <= maximumBytes else { throw YapDrawerStorageError.oversized }
        return try Self.bytes(of: file, maximumBytes: maximumBytes)
    }

    /// The file `name`, open, and its size. `nil` when there is none, and `unreadable` when it
    /// is a link or anything else that is not a file. The caller closes it.
    private func openFile(_ name: String) throws -> (descriptor: Int32, size: off_t)? {
        // O_NONBLOCK: a pipe in the file's place would be waited for.
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw YapDrawerStorageError.unreadable
        }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(file)
            throw YapDrawerStorageError.unreadable
        }
        return (file, info.st_size)
    }

    /// Copies the file `name` to a new file in another open folder, from the file that was
    /// opened and looked at here. Returns `false` when there is none. A failed copy leaves
    /// nothing behind.
    func copyOut(
        _ name: String, to folder: YapDrawerDirectory, as copy: String, sharingBytes: Bool = true
    ) throws -> Bool {
        guard let (source, _) = try openFile(name) else { return false }
        defer { close(source) }
        // On the same disk the two share their bytes: a long clip is there at once, and takes
        // no more room.
        if sharingBytes, fclonefileat(source, folder.descriptor, copy, 0) == 0 { return true }
        let file = openat(folder.descriptor, copy, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw YapDrawerStorageError.notSaved }
        let isCopied = fcopyfile(source, file, nil, copyfile_flags_t(COPYFILE_DATA)) == 0
        close(file)
        guard isCopied else {
            unlinkat(folder.descriptor, copy, 0)
            throw YapDrawerStorageError.notSaved
        }
        return true
    }

    /// Reads to the end, and no more than one byte past `maximumBytes`: the file can have
    /// grown since it was measured.
    static func bytes(of file: Int32, maximumBytes: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 32 * 1_024)
        while true {
            let count = read(file, &buffer, min(buffer.count, maximumBytes + 1 - data.count))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw YapDrawerStorageError.unreadable }
            if count == 0 { return data }
            data.append(contentsOf: buffer[..<count])
            guard data.count <= maximumBytes else { throw YapDrawerStorageError.oversized }
        }
    }

    /// Whether there is a file of this name. A link is not one, wherever it leads.
    func hasFile(_ name: String) -> Bool {
        var info = stat()
        return fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Everything in the folder, and the lock only when it is asked for.
    func entries(includingLock: Bool = false) throws -> [Entry] {
        // Opened again, as reading a folder moves its descriptor along.
        let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else { throw YapDrawerStorageError.unreadable }
        guard let stream = fdopendir(listing) else {
            close(listing)
            throw YapDrawerStorageError.unreadable
        }
        defer { closedir(stream) }
        var entries: [Entry] = []
        while let next = readdir(stream) {
            let name = withUnsafePointer(to: &next.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(next.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard name != ".", name != "..", includingLock || name != YapDrawerFolder.lockName else { continue }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            entries.append(Entry(
                name: name, isRegularFile: kind == S_IFREG, isDirectory: kind == S_IFDIR, byteCount: Int(info.st_size),
                modifiedAt: Date(timeIntervalSince1970:
                    TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            ))
        }
        return entries
    }

    // MARK: Changing

    /// Replaces the file `name` in one step with one that was protected before its first
    /// byte. Throws `notSaved`, with what was there still there, and `unreadable` when what
    /// is there is not a file. With `replacingLinks` a link is replaced as a file is, and
    /// what it leads to is left alone.
    func save(_ data: Data, as name: String, replacingLinks: Bool = false) throws {
        var info = stat()
        if !replacingLinks, fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { throw YapDrawerStorageError.unreadable }
        }
        try replace(name) { Self.writeAll(data, to: $0) }
    }

    /// Puts a new file, filled by `fill`, in the place of `name` in one step.
    private func replace(_ name: String, _ fill: (Int32) -> Bool) throws {
        let unfinished = Self.unfinishedPrefix + UUID().uuidString
        let file = openat(descriptor, unfinished, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw YapDrawerStorageError.notSaved }
        let isWritten = protector.protect(file) && fill(file) && fsync(file) == 0
        close(file)
        guard isWritten, renameat(descriptor, unfinished, descriptor, name) == 0 else {
            unlinkat(descriptor, unfinished, 0)
            throw YapDrawerStorageError.notSaved
        }
    }

    /// Deletes a file, or a link in its place and not what it leads to. One that is not
    /// there is fine.
    func remove(_ name: String) throws {
        guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else { throw YapDrawerStorageError.notSaved }
    }

    /// Deletes whatever has this name: a file, a link and not what it leads to, or a folder
    /// with all that is in it. Nothing there is fine.
    func removeAll(_ name: String) throws {
        if unlinkat(descriptor, name, 0) == 0 || errno == ENOENT { return }
        guard let folder = try YapDrawerFolder.child(name, of: descriptor, creating: false) else { return }
        defer { close(folder) }
        let inside = YapDrawerDirectory(descriptor: folder, protector: protector)
        for entry in try inside.entries(includingLock: true) { try inside.removeAll(entry.name) }
        guard unlinkat(descriptor, name, AT_REMOVEDIR) == 0 || errno == ENOENT else {
            throw YapDrawerStorageError.notSaved
        }
    }

    /// Marks a file as changed now. A link in its place is marked, and not what it leads to.
    func touch(_ name: String) {
        utimensat(descriptor, name, nil, AT_SYMLINK_NOFOLLOW)
    }

    /// Moves the file at `path` here, in place of any of the same name. It keeps the
    /// protection it has. Throws when it is not a file, a link to one included.
    func moveIn(fileAt path: String, as name: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw YapDrawerStorageError.unreadable }
        if renameat(AT_FDCWD, path, descriptor, name) == 0 {
            // Something else may have been put there since it was looked at.
            guard hasFile(name) else {
                try? removeAll(name)
                throw YapDrawerStorageError.unreadable
            }
            return
        }
        // On another disk it can only be copied.
        guard errno == EXDEV else { throw YapDrawerStorageError.notSaved }
        try copyIn(fileAt: path, as: name)
        unlink(path)
    }

    /// Copies the file at `path` here in one step, without holding it in memory.
    func copyIn(fileAt path: String, as name: String) throws {
        let source = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { throw YapDrawerStorageError.unreadable }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw YapDrawerStorageError.unreadable
        }
        try replace(name) { fcopyfile(source, $0, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 }
    }

    /// Deletes what a process that was ended in the middle of `save` left. With the lock
    /// held there is no other in the middle of one.
    func removeUnfinished() {
        for entry in (try? entries()) ?? [] where entry.name.hasPrefix(Self.unfinishedPrefix) {
            unlinkat(descriptor, entry.name, 0)
        }
    }

    private static func writeAll(_ data: Data, to file: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(file, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    // MARK: Locking

    /// The lock file, open, protected and locked.
    func lock(until end: TimeInterval) throws -> Int32 {
        let file = try openLock()
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(file)
            throw YapDrawerStorageError.unreadable
        }
        // As the files, so that it can be opened whenever they can. One that was there too:
        // whoever made it may have been ended before this.
        guard protector.protect(file) else {
            close(file)
            throw YapDrawerStorageError.notSaved
        }
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ProcessInfo.processInfo.systemUptime < end else {
                close(file)
                throw YapDrawerStorageError.busy
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return file
    }

    /// Opens the lock file, and makes it where there is none.
    ///
    /// Not with `O_CREAT` alone: when several processes make a file at the same moment, APFS
    /// tells some of them that it does not exist. Nobody deletes it, so the next time round
    /// it is there.
    private func openLock() throws -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        for _ in 0..<100 {
            var file = openat(descriptor, YapDrawerFolder.lockName, flags)
            if file < 0, errno == ENOENT {
                file = openat(descriptor, YapDrawerFolder.lockName, flags | O_CREAT | O_EXCL, 0o600)
            }
            if file >= 0 { return file }
            guard errno == ENOENT || errno == EEXIST else { break }
        }
        throw YapDrawerStorageError.unreadable
    }
}
