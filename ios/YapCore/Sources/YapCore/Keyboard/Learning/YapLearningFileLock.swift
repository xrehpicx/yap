import Foundation

/// Keeps the app and the keyboard, or two models in one process, from reading and writing
/// the learned files at the same time.
///
/// It is an advisory `flock` on a file of its own. The model file cannot carry the lock,
/// because an atomic write puts a new file in its place. The lock file is empty and is never
/// deleted: a process waiting on a deleted one would hold a lock nobody else can see. The
/// system lets go of the lock if its holder dies.
///
/// Nothing here follows a symbolic link. Where a link, or anything else that is not a plain
/// file, stands in the place of one of the files, or a link in the place of any folder above
/// them, the work is not done and nothing is made at the far end of the link.
enum YapLearningFileLock {
    /// Runs `work` with the lock held.
    ///
    /// - Parameters:
    ///   - storageURL: The model file. The lock file goes beside it.
    ///   - others: More files that `work` uses, beside it too.
    ///   - timeout: How long to wait for another holder, in seconds. Holders take
    ///     milliseconds; the limit is there so that a stuck one cannot hang the keyboard.
    ///   - setUpFolder: Called with the folder if there was none and it has just been made.
    /// - Throws: `StorageError.unreadable` or `.busy` without having run `work`, or what
    ///   `work` throws.
    static func withLock<T>(
        for storageURL: URL,
        and others: [URL],
        timeout: TimeInterval,
        setUpFolder: (URL) -> Void,
        _ work: () throws -> T
    ) throws -> T {
        let folderURL = storageURL.deletingLastPathComponent()
        let folder = try openFolder(folderURL, setUpFolder: setUpFolder)
        defer { close(folder) }

        let name = storageURL.lastPathComponent + ".lock"
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(timeout, 0) * 1e9)
        while true {
            let file = try openLockFile(name, in: folder)
            defer { close(file) }
            try acquire(file, before: deadline)
            // Deleted or replaced while this waited: the lock is on a file nobody else opens.
            guard isStill(file, at: name, in: folder) else {
                guard DispatchTime.now().uptimeNanoseconds < deadline else {
                    throw YapPersonalKeyboardModel.StorageError.busy
                }
                continue
            }
            for url in [storageURL] + others {
                try requirePlainFileOrNothing(url.lastPathComponent, in: folder)
            }
            // Closing the file lets go of the lock.
            return try work()
        }
    }

    /// Opens the folder, and makes it and any folder missing above it.
    ///
    /// The whole path is opened at once with `O_NOFOLLOW_ANY`, which refuses a link anywhere
    /// in it. Opening one folder after another from `/` down would refuse the same links, but
    /// the sandbox on a device does not let an app open the folders above its container.
    private static func openFolder(_ url: URL, setUpFolder: (URL) -> Void) throws -> Int32 {
        var parts = try partsWithoutSystemLinks(of: url)
        var missing: [String] = []
        var folder = openWhole(parts)
        // A link that leads nowhere is refused like any other; it does not count as missing.
        while folder < 0, errno == ENOENT, let last = parts.popLast() {
            missing.append(last)
            folder = openWhole(parts)
        }
        guard folder >= 0 else { throw YapPersonalKeyboardModel.StorageError.unreadable }
        guard !missing.isEmpty else { return folder }

        // Each is made inside the one already open, so a link put in the path now is not
        // followed either.
        while let name = missing.popLast() {
            let parent = folder
            defer { close(parent) }
            guard retrying({ mkdirat(parent, name, S_IRWXU) }) == 0 || errno == EEXIST else {
                throw YapPersonalKeyboardModel.StorageError.unreadable
            }
            folder = retrying { openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard folder >= 0 else { throw YapPersonalKeyboardModel.StorageError.unreadable }
        }
        setUpFolder(url)
        return folder
    }

    private static func openWhole(_ parts: [String]) -> Int32 {
        let path = "/" + parts.joined(separator: "/")
        return retrying { open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
    }

    /// The names in the path. `/var` and `/tmp` are links the system itself puts there, and
    /// many of the paths it gives out start with one, so those two are written out in full.
    /// Only a whole first name counts: `/varfoo` and `/data/var` are left alone.
    private static func partsWithoutSystemLinks(of url: URL) throws -> [String] {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw YapPersonalKeyboardModel.StorageError.unreadable
        }
        let parts = url.path.split(separator: "/").map(String.init)
        return parts.first == "var" || parts.first == "tmp" ? ["private"] + parts : parts
    }

    private static func openLockFile(_ name: String, in folder: Int32) throws -> Int32 {
        // Read-only is enough for a lock, and all a keyboard without Full Access may have.
        // Without O_NONBLOCK, opening a pipe put in its place would never return.
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        var file = retrying { openat(folder, name, flags) }
        if file < 0, errno == ENOENT {
            file = retrying { openat(folder, name, flags | O_CREAT, S_IRUSR | S_IWUSR) }
        }
        guard file >= 0 else { throw YapPersonalKeyboardModel.StorageError.unreadable }
        var found = stat()
        guard fstat(file, &found) == 0, found.st_mode & S_IFMT == S_IFREG else {
            close(file)
            throw YapPersonalKeyboardModel.StorageError.unreadable
        }
        return file
    }

    private static func acquire(_ file: Int32, before deadline: UInt64) throws {
        while retrying({ flock(file, LOCK_EX | LOCK_NB) }) != 0 {
            guard errno == EWOULDBLOCK else { throw YapPersonalKeyboardModel.StorageError.unreadable }
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                throw YapPersonalKeyboardModel.StorageError.busy
            }
            usleep(1_000)
        }
    }

    private static func isStill(_ file: Int32, at name: String, in folder: Int32) -> Bool {
        var held = stat(), found = stat()
        return fstat(file, &held) == 0 && fstatat(folder, name, &found, AT_SYMLINK_NOFOLLOW) == 0
            && held.st_ino == found.st_ino && held.st_dev == found.st_dev
    }

    private static func requirePlainFileOrNothing(_ name: String, in folder: Int32) throws {
        var found = stat()
        if fstatat(folder, name, &found, AT_SYMLINK_NOFOLLOW) == 0 {
            guard found.st_mode & S_IFMT == S_IFREG else { throw YapPersonalKeyboardModel.StorageError.unreadable }
        } else if errno != ENOENT {
            throw YapPersonalKeyboardModel.StorageError.unreadable
        }
    }

    /// Again, for as long as a signal is all that stopped it.
    private static func retrying(_ call: () -> Int32) -> Int32 {
        while true {
            let result = call()
            if result != -1 || errno != EINTR { return result }
        }
    }
}
