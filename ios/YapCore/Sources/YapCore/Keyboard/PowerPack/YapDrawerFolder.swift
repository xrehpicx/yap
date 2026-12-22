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

/// Puts an open file under data protection, and says whether it is. The folder asks this and
/// not the disk itself, so that a disk that refuses can be tested.
struct YapDrawerProtector: Sendable {
    /// `FileProtectionType.completeUnlessOpen`, as the system calls it on an open file: it
    /// cannot be opened while the iPhone is locked.
    static let completeUnlessOpen: Int32 = 2

    var protect: @Sendable (Int32) -> Bool

    /// By descriptor, so that it is the file that was opened and no other. A Simulator only
    /// answers this way as well.
    static let disk = YapDrawerProtector { file in
        fcntl(file, F_SETPROTECTIONCLASS, completeUnlessOpen) == 0
            && fcntl(file, F_GETPROTECTIONCLASS) == completeUnlessOpen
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
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var folder = openat(parent, name, flags)
        // Only where the name is free: a link to a folder that is gone is not ENOENT.
        if folder < 0, errno == ENOENT {
            guard creating else { return nil }
            guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw YapDrawerStorageError.notSaved }
            folder = openat(parent, name, flags)
        }
        guard folder >= 0 else { throw YapDrawerStorageError.unreadable }
        defer { close(folder) }
        if creating {
            // What is made in it starts out in the same class.
            _ = protector.protect(folder)
            if isExcludedFromBackup { Self.excludeFromBackup(folder) }
        }
        return try work(YapDrawerDirectory(descriptor: folder, protector: protector))
    }

    /// The folder at `url`, opened. `nil` when there is none. A link in its place is not
    /// followed; links further up are fine, as `/var` is one.
    static func descriptor(of url: URL, creating: Bool = false) throws -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var folder = open(url.path, flags)
        if folder < 0, errno == ENOENT {
            guard creating else { return nil }
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                throw YapDrawerStorageError.notSaved
            }
            folder = open(url.path, flags)
        }
        guard folder >= 0 else { throw YapDrawerStorageError.unreadable }
        return folder
    }

    /// By the path the system gives for the folder that is open.
    private static func excludeFromBackup(_ folder: Int32) {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(folder, F_GETPATH, &path) == 0 else { return }
        var url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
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
    }

    // MARK: Reading

    /// `nil` when there is no such file. Throws `oversized` before any of a file that is
    /// longer than `maximumBytes` is read.
    func data(of name: String, maximumBytes: Int) throws -> Data? {
        // O_NONBLOCK: a pipe in the file's place would be waited for.
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw YapDrawerStorageError.unreadable
        }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw YapDrawerStorageError.unreadable
        }
        guard info.st_size <= maximumBytes else { throw YapDrawerStorageError.oversized }
        return try Self.bytes(of: file, maximumBytes: maximumBytes)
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

    /// Everything in the folder but the lock.
    func entries() throws -> [Entry] {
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
            guard ![".", "..", YapDrawerFolder.lockName].contains(name) else { continue }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            entries.append(Entry(
                name: name, isRegularFile: kind == S_IFREG, isDirectory: kind == S_IFDIR, byteCount: Int(info.st_size)
            ))
        }
        return entries
    }

    // MARK: Changing

    /// Replaces the file `name` in one step with one that was protected before its first
    /// byte. Throws `notSaved`, with what was there still there, and `unreadable` when what
    /// is there is not a file.
    func save(_ data: Data, as name: String) throws {
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { throw YapDrawerStorageError.unreadable }
        }
        let unfinished = Self.unfinishedPrefix + UUID().uuidString
        let file = openat(descriptor, unfinished, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw YapDrawerStorageError.notSaved }
        let isWritten = protector.protect(file) && Self.writeAll(data, to: file) && fsync(file) == 0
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

    /// The lock file, open and locked. Read-only is enough to lock it.
    func lock(until end: TimeInterval) throws -> Int32 {
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var file = openat(descriptor, YapDrawerFolder.lockName, flags)
        // More than once: when two processes make the file at the same moment, the system
        // can tell one of them that there is none, though it was asked to make it.
        var attempts = 0
        while file < 0, errno == ENOENT, attempts < 100 {
            attempts += 1
            file = openat(descriptor, YapDrawerFolder.lockName, flags | O_CREAT, 0o600)
            // As the files, so that it can be opened whenever they can. There is nothing in it.
            if file >= 0 { _ = protector.protect(file) }
        }
        guard file >= 0 else { throw YapDrawerStorageError.unreadable }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(file)
            throw YapDrawerStorageError.unreadable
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
}
