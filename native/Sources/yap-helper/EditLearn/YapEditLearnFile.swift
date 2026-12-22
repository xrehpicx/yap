import Foundation

// The path checks and the locked, private file behind the learned vocabulary.
//
// This file is the same in `ios/YapCore/Sources/YapCore/EditLearn` and in
// `native/Sources/yap-helper/EditLearn`. Change both: a test compares them.

public enum YapEditLearnStorageError: Error, Equatable, Sendable {
    /// Not a path to a folder of Yap's: it goes back up, has a NUL in it or is not text.
    case badPath
    /// A link, a folder or a device where a file or folder of Yap's own should be.
    case notAPlainFile
    /// Somebody else held the lock for the whole time.
    case busy
    /// It is there and cannot be read or written now, as while the iPhone is locked. It is not
    /// empty and nothing was replaced.
    case unavailable
    /// Written by a newer Yap.
    case tooNew
    case tooLarge
}

enum YapEditLearnPath {
    private static let slash: UInt8 = 0x2F

    /// By its bytes, as the kernel does: to Swift a "/" with an accent after it is another
    /// character, and what is on both sides of it one name.
    static func parts(_ path: String) -> [String] {
        path.utf8.split(separator: slash).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The names on the way to `url`, from the top of the disk. `/var` and `/tmp`, which the
    /// system itself links and gives to apps, are written out.
    static func names(of url: URL) throws -> [String] {
        guard url.isFileURL else { throw YapEditLearnStorageError.badPath }
        // As it was given, and what it is relative to: making it absolute can take a ".." out of
        // either. Decoded, because `path` leaves a NUL as "%00" and a "/" as "%2F". One that is
        // not UTF-8 ("%FF") cannot be decoded.
        for given in sequence(first: url, next: \.baseURL) {
            guard let text = given.relativeString.removingPercentEncoding, !text.utf8.contains(0),
                  !parts(text).contains("..") else { throw YapEditLearnStorageError.badPath }
        }
        let absolute = url.absoluteURL
        let path = absolute.path(percentEncoded: false)
        var names = parts(path)
        // Where `path` says something else, the rest of Yap would go to another folder.
        guard path.utf8.first == slash, !path.utf8.contains(0), names == parts(absolute.path),
              !names.contains("..") else { throw YapEditLearnStorageError.badPath }
        names.removeAll { $0 == "." }
        guard let first = names.first else { throw YapEditLearnStorageError.badPath }
        if first == "var" || first == "tmp" { names.insert("private", at: 0) }
        return names
    }

    /// Opens a folder with no link anywhere on the way to it. `nil` when there is none.
    static func openFolder(_ names: [String]) throws -> Int32? {
        try YapEditLearnCall.attempt(orNil: ENOENT) {
            open("/" + names.joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        }
    }
}

/// A C call that gives -1 when it fails, made again when a signal cut it short.
enum YapEditLearnCall {
    @discardableResult
    static func require(_ body: () -> Int32) throws -> Int32 {
        while true {
            let result = body()
            if result >= 0 { return result }
            switch errno {
            case EINTR: continue
            // What `O_NOFOLLOW` and `O_DIRECTORY` say of a link.
            case ELOOP, ENOTDIR: throw YapEditLearnStorageError.notAPlainFile
            default: throw YapEditLearnStorageError.unavailable
            }
        }
    }

    /// `nil` when it fails for one of `reasons`.
    @discardableResult
    static func attempt(orNil reasons: Int32..., body: () -> Int32) throws -> Int32? {
        var isExpected = false
        do {
            return try require {
                let result = body()
                isExpected = result < 0 && reasons.contains(errno)
                return result
            }
        } catch {
            if isExpected { return nil }
            throw error
        }
    }
}

/// One file in a folder of Yap's own, written whole or not at all. The folder is opened once and
/// everything after that is done by name in the open folder: a path could lead somewhere else by
/// then.
struct YapEditLearnFile: Sendable {
    /// The kernel's number for `FileProtectionType.completeUnlessOpen` (`PROTECTION_CLASS_B`).
    static let protectionClass: Int32 = 2

    let directory: URL
    let name: String
    let maximumBytes: Int
    /// Short, because iOS ends an app that is suspended while it holds a lock in the App Group.
    var lockTimeout: TimeInterval = 0.5

    /// Runs `body` while nobody else, in this process or another, is in here for the same file.
    /// `nil` when there is no folder and it was not to be made.
    func withLock<T>(creating: Bool, _ body: (Folder) throws -> T) throws -> T? {
        guard let folder = try openFolder(creating: creating) else { return nil }
        defer { close(folder) }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, lockTimeout) * 1e9)
        while true {
            if let lock = try openLock(in: folder) {
                defer { close(lock) }
                try requirePlainFile(lock)
                while try YapEditLearnCall.attempt(orNil: EWOULDBLOCK, body: { flock(lock, LOCK_EX | LOCK_NB) }) == nil {
                    guard DispatchTime.now().uptimeNanoseconds < deadline else { throw YapEditLearnStorageError.busy }
                    usleep(2_000)
                }
                // Replaced while this waited: the lock is on a file nobody else opens. Closing
                // the file lets go of the lock.
                if isStill(lock, in: folder) { return try body(Folder(file: self, descriptor: folder)) }
            }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw YapEditLearnStorageError.busy }
            usleep(2_000)
        }
    }

    // MARK: Opening

    private var lockName: String { name + ".lock" }

    private func openFolder(creating: Bool) throws -> Int32? {
        var names = try YapEditLearnPath.names(of: directory), missing: [String] = []
        while true {
            // At once and not one by one from the top: an app may not open the folders above
            // its own container.
            if var folder = try YapEditLearnPath.openFolder(names) {
                for name in missing.reversed() {
                    let parent = folder
                    defer { close(parent) }
                    try YapEditLearnCall.attempt(orNil: EEXIST) { mkdirat(parent, name, 0o700) }
                    folder = try YapEditLearnCall.require {
                        openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                }
                return folder
            }
            guard creating, let last = names.popLast() else { return nil }
            missing.append(last)
        }
    }

    /// Not with `O_CREAT` alone: when several make a file at the same moment, APFS tells some of
    /// them that it does not exist.
    private func openLock(in folder: Int32) throws -> Int32? {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        if let lock = try YapEditLearnCall.attempt(orNil: ENOENT, body: { openat(folder, lockName, flags) }) { return lock }
        return try YapEditLearnCall.attempt(orNil: EEXIST, ENOENT) {
            openat(folder, lockName, flags | O_CREAT | O_EXCL, 0o600)
        }
    }

    private func requirePlainFile(_ descriptor: Int32) throws {
        var info = stat()
        try YapEditLearnCall.require { fstat(descriptor, &info) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { throw YapEditLearnStorageError.notAPlainFile }
    }

    private func isStill(_ lock: Int32, in folder: Int32) -> Bool {
        var held = stat(), found = stat()
        return fstat(lock, &held) == 0 && fstatat(folder, lockName, &found, AT_SYMLINK_NOFOLLOW) == 0
            && held.st_ino == found.st_ino && held.st_dev == found.st_dev
    }

    // MARK: With the lock held

    struct Folder {
        fileprivate let file: YapEditLearnFile
        fileprivate let descriptor: Int32

        /// `nil` when there is no file.
        func read() throws -> Data? {
            guard let opened = try YapEditLearnCall.attempt(orNil: ENOENT, body: {
                openat(descriptor, file.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }) else { return nil }
            defer { close(opened) }
            try file.requirePlainFile(opened)
            let handle = FileHandle(fileDescriptor: opened, closeOnDealloc: false)
            guard let data = try? handle.read(upToCount: file.maximumBytes + 1) ?? Data() else {
                throw YapEditLearnStorageError.unavailable
            }
            guard data.count <= file.maximumBytes else { throw YapEditLearnStorageError.tooLarge }
            return data
        }

        func write(_ data: Data) throws {
            guard data.count <= file.maximumBytes else { throw YapEditLearnStorageError.tooLarge }
            try requireNothingOrPlainFile()
            // Always the same name, so one that was cut short does not stay. There is only one
            // writer.
            let draft = file.name + ".tmp"
            try YapEditLearnCall.attempt(orNil: ENOENT) { unlinkat(descriptor, draft, 0) }
            let opened = try YapEditLearnCall.require {
                openat(descriptor, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            defer { close(opened) }
            do {
                // Before there is anything in it.
                try Self.protect(opened)
                try FileHandle(fileDescriptor: opened, closeOnDealloc: false).write(contentsOf: data)
                try YapEditLearnCall.require { fsync(opened) }
                try YapEditLearnCall.require { renameat(descriptor, draft, descriptor, file.name) }
            } catch {
                unlinkat(descriptor, draft, 0)
                throw error as? YapEditLearnStorageError ?? .unavailable
            }
        }

        private static func protect(_ descriptor: Int32) throws {
            func set() -> Int32 { fcntl(descriptor, F_SETPROTECTIONCLASS, YapEditLearnFile.protectionClass) }
            #if os(iOS) && !targetEnvironment(simulator)
            try YapEditLearnCall.require(set)
            #else
            // A Mac's disk may have no classes, and macOS sometimes refuses to change one (EBUSY).
            // The file is still this user's alone.
            _ = set()
            #endif
        }

        /// Keeps a file that is not one of Yap's under another name.
        func setAside() throws {
            try YapEditLearnCall.require { renameat(descriptor, file.name, descriptor, file.name + ".damaged") }
        }

        func removeSetAside() throws {
            try YapEditLearnCall.attempt(orNil: ENOENT) { unlinkat(descriptor, file.name + ".damaged", 0) }
        }

        private func requireNothingOrPlainFile() throws {
            var info = stat()
            guard try YapEditLearnCall.attempt(orNil: ENOENT, body: {
                fstatat(descriptor, file.name, &info, AT_SYMLINK_NOFOLLOW)
            }) != nil else { return }
            guard info.st_mode & S_IFMT == S_IFREG else { throw YapEditLearnStorageError.notAPlainFile }
        }
    }
}
