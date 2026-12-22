import Darwin
import Foundation

/// Why a store would not read or write. None of these carries a path or any contents.
public enum YapProtectedStoreError: Error, Equatable, Sendable {
    /// Not a plain file name, or a size limit that is not one.
    case invalidConfiguration
    /// A symbolic link stands where the folder or one of the files belongs, live or dangling.
    case symbolicLink
    /// Something else that is not a file, or not a folder, stands there.
    case unexpectedFileType
    case tooLarge
    /// The file is there and is not what this store writes. It is left alone until `reset()`.
    case corrupt
    /// The store was reset since the caller last read it.
    case superseded
    case couldNotEncode
    /// The file could not be protected, so nothing was written.
    case couldNotProtect
    /// The system said no, for example because the device is locked. Holds `errno`.
    case system(Int32)
}

/// One value in one JSON file, shared safely by the app and its extensions.
///
/// - Every read and write holds a `flock` on a file next to it, so two processes, or two
///   threads, never work on it at the same time.
/// - The folder is opened once and everything else is opened relative to it without following
///   links, so nothing can be swapped underneath between a check and its use.
/// - The size is checked before anything is read into memory.
/// - A file is replaced whole, by a rename.
/// - Each reset leaves a new random stamp. A value read before the reset cannot be written
///   back after it, and a data file left behind by a reset that was cut short is ignored.
///
/// Only "there is no file" reads as empty. Everything else that is wrong throws, so that
/// trouble reading is never answered by writing over what is there.
///
/// Calls wait for the lock. Keep `transform` short, and do not use the same store inside it.
public final class YapAtomicProtectedStore<Value: Codable>: @unchecked Sendable {
    public struct Snapshot {
        public let value: Value?
        /// Hand this back to `save`. Nil if nothing was ever stored.
        public let stamp: UUID?
    }

    /// The most a store takes, whatever limit it is given.
    public static var largestAllowedSize: Int { 64 * 1_024 * 1_024 }

    public let maximumBytes: Int
    private let directoryPath: String
    private let dataName: String
    private let stampName: String
    private let lockName: String
    private let temporaryName: String

    /// Throws `invalidConfiguration` unless `fileName` is a plain name and `maximumBytes` is
    /// above zero.
    public init(directory: URL, fileName: String, maximumBytes: Int) throws {
        guard directory.isFileURL, !fileName.isEmpty, !fileName.hasPrefix("."), fileName.utf8.count <= 200,
              !fileName.contains("/"), !fileName.unicodeScalars.contains("\0"), maximumBytes > 0
        else { throw YapProtectedStoreError.invalidConfiguration }
        // Without the trailing slash or dot that would make the system follow a link here.
        directoryPath = directory.standardizedFileURL.path
        self.maximumBytes = min(maximumBytes, Self.largestAllowedSize)
        dataName = fileName
        stampName = ".\(fileName).stamp"
        lockName = ".\(fileName).lock"
        temporaryName = ".\(fileName).new"
    }

    // MARK: Using it

    public func load() throws -> Snapshot {
        guard let folder = try openFolder(create: false) else { return Snapshot(value: nil, stamp: nil) }
        defer { close(folder) }
        return try withLock(in: folder, LOCK_SH) { try read(in: folder) }
    }

    /// Reads, changes and writes under one lock. Nothing is written if `transform` throws.
    @discardableResult
    public func update(_ transform: (Value?) throws -> Value) throws -> Snapshot {
        try withLockedFolder { folder in
            let current = try read(in: folder)
            let value = try transform(current.value)
            return try write(value, stamp: current.stamp, in: folder)
        }
    }

    /// Writes a value worked out from an earlier `load`. Throws `superseded`, and writes
    /// nothing, if the store has been reset since.
    @discardableResult
    public func save(_ value: Value, readWith stamp: UUID?) throws -> Snapshot {
        try withLockedFolder { folder in
            let current = try read(in: folder)
            guard current.stamp == stamp else { throw YapProtectedStoreError.superseded }
            return try write(value, stamp: current.stamp, in: folder)
        }
    }

    /// Forgets the value, and whatever was still going to be written from before now. This
    /// also clears a file that is corrupt or too large. It does not touch a link.
    @discardableResult
    public func reset() throws -> UUID {
        try withLockedFolder { folder in
            try requireFileOrNothing(dataName, in: folder)
            // The stamp first: from here on the old data no longer counts, even if the
            // process ends before it is removed.
            let stamp = UUID()
            try replace(stampName, with: Data(stamp.uuidString.utf8), in: folder)
            if unlinkat(folder, dataName, 0) != 0, errno != ENOENT { throw YapProtectedStoreError.system(errno) }
            fsync(folder)
            return stamp
        }
    }

    // MARK: The value

    private struct Envelope<Content: Codable>: Codable {
        var stamp: UUID
        var value: Content
    }

    private func read(in folder: Int32) throws -> Snapshot {
        let stampData = try contents(of: stampName, in: folder, limit: 64)
        let data = try contents(of: dataName, in: folder, limit: maximumBytes)
        guard let stampData else {
            // The stamp is written first, so data without one was not left by this store.
            guard data == nil else { throw YapProtectedStoreError.corrupt }
            return Snapshot(value: nil, stamp: nil)
        }
        guard let text = String(data: stampData, encoding: .utf8), let stamp = UUID(uuidString: text) else {
            throw YapProtectedStoreError.corrupt
        }
        guard let data else { return Snapshot(value: nil, stamp: stamp) }
        guard let envelope = try? JSONDecoder().decode(Envelope<Value>.self, from: data) else {
            throw YapProtectedStoreError.corrupt
        }
        return Snapshot(value: envelope.stamp == stamp ? envelope.value : nil, stamp: stamp)
    }

    private func write(_ value: Value, stamp current: UUID?, in folder: Int32) throws -> Snapshot {
        let stamp = current ?? UUID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Envelope(stamp: stamp, value: value)) else {
            throw YapProtectedStoreError.couldNotEncode
        }
        guard data.count <= maximumBytes else { throw YapProtectedStoreError.tooLarge }
        if current == nil { try replace(stampName, with: Data(stamp.uuidString.utf8), in: folder) }
        try replace(dataName, with: data, in: folder)
        return Snapshot(value: value, stamp: stamp)
    }

    // MARK: Folder and lock

    private func openFolder(create: Bool) throws -> Int32? {
        var info = stat()
        if lstat(directoryPath, &info) != 0 {
            guard errno == ENOENT else { throw YapProtectedStoreError.system(errno) }
            guard create else { return nil }
            // Failing here is fine: opening it below says what is wrong.
            try? FileManager.default.createDirectory(
                atPath: directoryPath, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } else if info.st_mode & S_IFMT == S_IFLNK {
            throw YapProtectedStoreError.symbolicLink
        }
        let folder = Self.retrying { open(directoryPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard folder >= 0 else { throw Self.openError(errno) }
        return folder
    }

    private func withLockedFolder<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        guard let folder = try openFolder(create: true) else { throw YapProtectedStoreError.system(ENOENT) }
        defer { close(folder) }
        return try withLock(in: folder, LOCK_EX) { try body(folder) }
    }

    private func withLock<Result>(in folder: Int32, _ kind: Int32, _ body: () throws -> Result) throws -> Result {
        for _ in 0..<16 {
            try requireFileOrNothing(lockName, in: folder)
            let file = Self.retrying {
                openat(folder, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            }
            guard file >= 0 else { throw Self.openError(errno) }
            defer { close(file) }
            try Self.protect(file)
            guard Self.retrying({ flock(file, kind) }) == 0 else { throw YapProtectedStoreError.system(errno) }
            defer { _ = flock(file, LOCK_UN) }
            // If the lock file was deleted while this waited, others are locking a new one.
            var held = stat(), named = stat()
            guard fstat(file, &held) == 0 else { throw YapProtectedStoreError.system(errno) }
            guard fstatat(folder, lockName, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_ino == named.st_ino, held.st_dev == named.st_dev else { continue }
            return try body()
        }
        throw YapProtectedStoreError.system(EAGAIN)
    }

    // MARK: Files

    /// Nil only when there is no file at all.
    private func contents(of name: String, in folder: Int32, limit: Int) throws -> Data? {
        try requireFileOrNothing(name, in: folder)
        // Not blocking, or a pipe put in place of the file would hold this up for good.
        let file = Self.retrying { openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw Self.openError(errno) }
        defer { close(file) }

        var info = stat()
        guard fstat(file, &info) == 0 else { throw YapProtectedStoreError.system(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw YapProtectedStoreError.unexpectedFileType }
        guard info.st_size <= Int64(limit) else { throw YapProtectedStoreError.tooLarge }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Self.retrying { Darwin.read(file, &buffer, buffer.count) }
            guard count >= 0 else { throw YapProtectedStoreError.system(errno) }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
            // It may have grown since it was measured.
            guard data.count <= limit else { throw YapProtectedStoreError.tooLarge }
        }
    }

    /// Puts `data` in place of the file `name`, or leaves everything as it was. Only called
    /// while holding the lock, so the one temporary name is enough.
    private func replace(_ name: String, with data: Data, in folder: Int32) throws {
        try requireFileOrNothing(name, in: folder)
        // One left by a process that ended halfway. This removes a link, never what it leads to.
        if unlinkat(folder, temporaryName, 0) != 0, errno != ENOENT { throw YapProtectedStoreError.system(errno) }
        let file = Self.retrying {
            openat(folder, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard file >= 0 else { throw Self.openError(errno) }
        var isInPlace = false
        defer {
            close(file)
            if !isInPlace { unlinkat(folder, temporaryName, 0) }
        }
        // While it is still empty, so that nothing is ever on disk without protection.
        try Self.protect(file)
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Self.retrying {
                    Darwin.write(file, bytes.baseAddress! + written, bytes.count - written)
                }
                guard count > 0 else { throw YapProtectedStoreError.system(count < 0 ? errno : EIO) }
                written += count
            }
        }
        guard Self.retrying({ fsync(file) }) == 0 else { throw YapProtectedStoreError.system(errno) }
        try requireFileOrNothing(name, in: folder)
        guard renameat(folder, temporaryName, folder, name) == 0 else { throw YapProtectedStoreError.system(errno) }
        isInPlace = true
        fsync(folder)
    }

    private func requireFileOrNothing(_ name: String, in folder: Int32) throws {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw YapProtectedStoreError.system(errno)
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return
        case S_IFLNK: throw YapProtectedStoreError.symbolicLink
        default: throw YapProtectedStoreError.unexpectedFileType
        }
    }

    /// Gives an open file the protection Foundation calls `.completeUnlessOpen`. Set on the
    /// descriptor, not the path, so that it cannot land on another file.
    private static func protect(_ file: Int32) throws {
        let completeUnlessOpen: Int32 = 2 // PROTECTION_CLASS_B
        if fcntl(file, F_GETPROTECTIONCLASS) == completeUnlessOpen { return }
        guard fcntl(file, F_SETPROTECTIONCLASS, completeUnlessOpen) != 0 else { return }
        #if os(iOS) && !targetEnvironment(simulator)
        throw YapProtectedStoreError.couldNotProtect
        #endif
        // A Mac's disk, and so the Simulator's, need not support protection classes.
    }

    private static func openError(_ code: Int32) -> YapProtectedStoreError {
        switch code {
        case ELOOP: return .symbolicLink
        case ENOTDIR, EISDIR, ENXIO, EOPNOTSUPP: return .unexpectedFileType
        default: return .system(code)
        }
    }

    private static func retrying<Number: SignedInteger>(_ call: () -> Number) -> Number {
        while true {
            let result = call()
            if result != -1 || errno != EINTR { return result }
        }
    }
}

extension YapAtomicProtectedStore.Snapshot: YapRedactedDebugOutput {
    public var redactedSummary: String { "Snapshot(\(value == nil ? "empty" : "holds a value"))" }
}
