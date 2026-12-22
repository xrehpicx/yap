import Foundation

// Trips on disk. The folder may be shared with an extension, so every step holds a lock
// other processes respect, and nothing is followed that points somewhere else.

/// Why a trip could not be read or written. Carries no names, amounts or paths, so it is
/// safe to log.
public enum YapTripLedgerStoreError: Error, Equatable, Sendable {
    /// A symbolic link, or something that is not a plain file, where the folder or one of
    /// its files should be.
    case unsafeLocation
    case fileTooLarge
    /// The trip in a file is not the one the file is named after.
    case identifierMismatch
    /// Another process kept the folder locked for too long.
    case busy
    /// What the system said, as in `errno`.
    case system(Int32)
}

/// Trips on disk, one JSON file each, replaced in one step so that a crash leaves either
/// the old trip or the new one.
///
/// One change happens at a time, among the threads of this process and among processes: all
/// of them take `flock` on `lockName`, a file that stays in the folder for good. The folder
/// is opened once for each step with no symbolic link anywhere in its path, and its files
/// are then reached through that open folder and never by path.
public final class YapTripLedgerStore: @unchecked Sendable {
    /// Every file is encrypted while the iPhone is locked: a trip cannot be opened then, and
    /// one that is being written when it locks still gets finished.
    public static let protection = FileProtectionType.completeUnlessOpen
    /// The largest file that is read, and the largest that is written.
    public static let maximumFileBytes = 4 * 1_024 * 1_024
    static let lockName = ".trips.lock"

    /// `protection` as the file system counts it: class B.
    private static let protectionClass: Int32 = 2

    public let directory: URL
    private let lockTimeout: TimeInterval
    private let lock = NSRecursiveLock()
    /// The open folder while this store holds the lock. Only read and set under `lock`.
    private var lockedFolder: Int32?

    public convenience init(directory: URL) {
        self.init(directory: directory, lockTimeout: 5)
    }

    /// - Parameter lockTimeout: how long to wait for another process. Not for ever: one that
    ///   was suspended with the lock would take this one down with it.
    init(directory: URL, lockTimeout: TimeInterval) {
        self.directory = directory
        self.lockTimeout = lockTimeout
    }

    // MARK: Trips

    public func save(_ ledger: YapTripLedger) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(ledger)
        // It could never be opened again.
        guard data.count <= Self.maximumFileBytes else { throw YapTripLedgerStoreError.fileTooLarge }
        _ = try locked(creatingFolder: true) { try write(data, for: ledger.id, in: $0) }
    }

    /// `nil` when there is no such trip. Throws when there is one that cannot be read.
    public func load(id: UUID) throws -> YapTripLedger? {
        try locked { try read(id, in: $0) } ?? nil
    }

    /// Every trip, newest first, and how many files could not be read. Those are left where
    /// they are.
    public func loadAll() throws -> (ledgers: [YapTripLedger], unreadable: Int) {
        try locked { folder in
            let ids = try names(in: folder).filter { $0.hasSuffix(".json") }
                .compactMap { UUID(uuidString: String($0.dropLast(".json".count))) }
            let ledgers = ids.compactMap { try? read($0, in: folder) }
                .sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
            return (ledgers, ids.count - ledgers.count)
        } ?? ([], 0)
    }

    /// Reads a trip, changes it and saves it, with no other change in between, not even by
    /// another process. Nothing is saved when `change` throws. `nil` when there is no such
    /// trip.
    @discardableResult
    public func update(id: UUID, _ change: (inout YapTripLedger) throws -> Void) throws -> YapTripLedger? {
        try locked { folder -> YapTripLedger? in
            guard var ledger = try read(id, in: folder) else { return nil }
            try change(&ledger)
            guard ledger.id == id else { throw YapTripLedgerStoreError.identifierMismatch }
            try save(ledger)
            return ledger
        } ?? nil
    }

    public func delete(id: UUID) throws {
        _ = try locked { folder in
            let name = Self.fileName(id)
            guard try isPlainFile(name, in: folder) else { return }
            guard unlinkat(folder, name, 0) == 0 || errno == ENOENT else { throw Self.failure() }
        }
    }

    private static func fileName(_ id: UUID) -> String { id.uuidString + ".json" }

    // MARK: The Lock

    /// Runs `body` with the open folder while nobody else can change it. `nil` when there is
    /// no folder and none is to be made.
    private func locked<Value>(creatingFolder: Bool = false, _ body: (Int32) throws -> Value) throws -> Value? {
        lock.lock()
        defer { lock.unlock() }
        // Inside `update`: this store has the lock already.
        if let lockedFolder { return try body(lockedFolder) }

        guard let folder = try openFolder(creating: creatingFolder) else { return nil }
        defer { close(folder) }
        let lockFile = try takeLock(in: folder)
        // Closing the file gives the lock back.
        defer { close(lockFile) }
        lockedFolder = folder
        defer { lockedFolder = nil }
        return try body(folder)
    }

    private func takeLock(in folder: Int32) throws -> Int32 {
        let deadline = Date(timeIntervalSinceNow: lockTimeout)
        while true {
            let file = openat(
                folder, Self.lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600
            )
            guard file >= 0 else { throw Self.failure() }
            do {
                try Self.requirePlainFile(file)
                while flock(file, LOCK_EX | LOCK_NB) != 0 {
                    guard errno == EWOULDBLOCK || errno == EINTR else { throw Self.failure() }
                    guard Date() < deadline else { throw YapTripLedgerStoreError.busy }
                    usleep(5_000)
                }
                // Somebody may have deleted the file while this waited, and a lock on a
                // deleted file keeps nobody out.
                if try isSameFile(file, as: Self.lockName, in: folder) {
                    // Tried again next time if another process that waits is in the way: the
                    // file is empty, and no reason to refuse a trip.
                    try? Self.protect(file)
                    return file
                }
                close(file)
            } catch {
                close(file)
                throw error
            }
        }
    }

    // MARK: The Folder

    /// The folder, opened without following a symbolic link anywhere on the way.
    private func openFolder(creating: Bool) throws -> Int32? {
        let path = try Self.resolvingSystemLinks(in: directory.absoluteURL.standardizedFileURL.path)
        return try Self.openFolder(path, creating: creating)
    }

    private static func openFolder(_ path: String, creating: Bool) throws -> Int32? {
        let folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if folder >= 0 { return folder }
        guard errno == ENOENT else { throw failure() }
        guard creating, path != "/" else { return nil }
        // Made inside the open parent, so nothing can be swapped in on the way.
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let parent = try openFolder(url.deletingLastPathComponent().path, creating: true) else { return nil }
        defer { close(parent) }
        guard mkdirat(parent, url.lastPathComponent, 0o700) == 0 || errno == EEXIST else { throw failure() }
        let made = openat(parent, url.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard made >= 0 else { throw failure() }
        return made
    }

    /// `path` with the links that belong to the system replaced by where they lead, such as
    /// `/var`, which every app's own folder is under. Only root can have made those. Refuses
    /// any other link; one put there after this is refused when the folder is opened.
    private static func resolvingSystemLinks(in path: String) throws -> String {
        var resolved = ""
        for part in path.split(separator: "/") {
            resolved += "/" + part
            var info = stat()
            // What cannot be looked at, or is not there yet, is for opening it to find out.
            guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { continue }
            guard info.st_uid == 0, let target = realpath(resolved, nil) else {
                throw YapTripLedgerStoreError.unsafeLocation
            }
            resolved = String(cString: target)
            free(target)
        }
        return resolved.isEmpty ? "/" : resolved
    }

    private func names(in folder: Int32) throws -> [String] {
        // Listing closes what it lists.
        let copy = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw Self.failure() }
        guard let listing = fdopendir(copy) else {
            let error = Self.failure()
            close(copy)
            throw error
        }
        defer { closedir(listing) }
        var names: [String] = []
        while let entry = readdir(listing) {
            names.append(withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            })
        }
        return names
    }

    // MARK: Files

    private func read(_ id: UUID, in folder: Int32) throws -> YapTripLedger? {
        // Without waiting: opening a pipe would, for somebody to write to it.
        let file = openat(folder, Self.fileName(id), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw Self.failure()
        }
        defer { close(file) }
        let ledger = try JSONDecoder().decode(YapTripLedger.self, from: Self.contents(of: file))
        guard ledger.id == id else { throw YapTripLedgerStoreError.identifierMismatch }
        return ledger
    }

    /// Everything in an open file, which is measured before anything is read. It is still
    /// read no further than one byte past the limit, in case it is growing.
    private static func contents(of file: Int32) throws -> Data {
        let size = try requirePlainFile(file).st_size
        guard size <= off_t(maximumFileBytes) else { throw YapTripLedgerStoreError.fileTooLarge }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while data.count <= maximumFileBytes {
            let count = Darwin.read(file, &buffer, min(buffer.count, maximumFileBytes + 1 - data.count))
            if count == 0 { return data }
            if count > 0 {
                data.append(contentsOf: buffer[..<count])
            } else if errno != EINTR {
                throw failure()
            }
        }
        throw YapTripLedgerStoreError.fileTooLarge
    }

    private func write(_ data: Data, for id: UUID, in folder: Int32) throws {
        let name = Self.fileName(id)
        _ = try isPlainFile(name, in: folder)
        // Always the same name, so one left over from a crash is cleared here. Nobody else
        // can be writing it.
        let draft = ".\(id.uuidString).tmp"
        guard unlinkat(folder, draft, 0) == 0 || errno == ENOENT else { throw Self.failure() }
        let file = openat(folder, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.failure() }
        do {
            defer { close(file) }
            // Before there is anything in it.
            try Self.protect(file)
            try Self.write(data, to: file)
            guard fsync(file) == 0 else { throw Self.failure() }
            guard renameat(folder, draft, folder, name) == 0 else { throw Self.failure() }
        } catch {
            unlinkat(folder, draft, 0)
            throw error
        }
        // So that the new name outlives a power cut too. The trip is saved either way.
        fsync(folder)
    }

    private static func write(_ data: Data, to file: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(file, bytes.baseAddress! + written, bytes.count - written)
                if count >= 0 {
                    written += count
                } else if errno != EINTR {
                    throw failure()
                }
            }
        }
    }

    /// Puts an open file under `protection`, and throws when that is refused on an iPhone.
    /// Elsewhere the disk may not know protection classes, and there is nothing to lose.
    private static func protect(_ file: Int32) throws {
        guard fcntl(file, F_GETPROTECTIONCLASS) != protectionClass else { return }
        let isProtected = fcntl(file, F_SETPROTECTIONCLASS, protectionClass) == 0
        #if os(iOS) && !targetEnvironment(simulator)
        guard isProtected else { throw failure() }
        #else
        _ = isProtected
        #endif
    }

    // MARK: Checks

    /// Whether there is a file called `name`. Throws when that is a link, wherever it leads,
    /// or anything else that is not a plain file.
    private func isPlainFile(_ name: String, in folder: Int32) throws -> Bool {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw Self.failure()
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw YapTripLedgerStoreError.unsafeLocation }
        return true
    }

    @discardableResult
    private static func requirePlainFile(_ file: Int32) throws -> stat {
        var info = stat()
        guard fstat(file, &info) == 0 else { throw failure() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw YapTripLedgerStoreError.unsafeLocation }
        return info
    }

    private func isSameFile(_ file: Int32, as name: String, in folder: Int32) throws -> Bool {
        let opened = try Self.requirePlainFile(file)
        var named = stat()
        guard fstatat(folder, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw Self.failure()
        }
        return opened.st_ino == named.st_ino && opened.st_dev == named.st_dev
    }

    /// The error for the `errno` of the call that just failed.
    private static func failure() -> YapTripLedgerStoreError {
        // What the system answers for a link, or for a file in place of a folder.
        errno == ELOOP || errno == ENOTDIR ? .unsafeLocation : .system(errno)
    }
}
