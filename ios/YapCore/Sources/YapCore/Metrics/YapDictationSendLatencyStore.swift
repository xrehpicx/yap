import Foundation

/// The dictations that were sent, in one file of the App Group. Yap Keyboard adds to it and
/// the app reads it.
///
/// It holds what `YapDictationSendSample` does: times, a word count and how it was sent.
/// Writers take turns through a lock file, and the file is replaced whole, so a reader needs
/// no lock. Nothing here follows a link. Every call reads or writes the disk: not for the
/// main thread.
///
///     let average = YapDictationSendLatencyStore().summary().averageStartToSendSeconds
public struct YapDictationSendLatencyStore: Sendable {
    public static let maximumSamples = 2_000
    public static let retentionDays = 90
    /// A larger file is not Yap's: `maximumSamples` come to about two thirds of it.
    static let maximumFileBytes = 1_048_576

    public enum StoreError: Error, Equatable {
        /// A link, or something else that is not a plain file or folder of Yap's.
        case unsafeLocation
        /// Another process held the lock for longer than `lockTimeout`.
        case busy
        case system(Int32)
    }

    public let directoryURL: URL
    let lockTimeout: TimeInterval

    static let fileName = "dictation-send-latency.json"
    static let lockName = "dictation-send-latency.lock"

    public init(containerURL: URL, lockTimeout: TimeInterval = 2) {
        directoryURL = containerURL.appendingPathComponent("Metrics", isDirectory: true)
        self.lockTimeout = lockTimeout
    }

    public init(store: YapSharedStore = .shared) {
        self.init(containerURL: store.containerURL)
    }

    var fileURL: URL { directoryURL.appendingPathComponent(Self.fileName, isDirectory: false) }

    // MARK: Reading

    /// Oldest first. Empty when there is nothing, or nothing that can be read.
    public func load(now: Date = Date()) -> [YapDictationSendSample] {
        guard let directory = try? openDirectory(create: false) else { return [] }
        defer { close(directory) }
        return Self.kept((try? read(in: directory))?.samples ?? [], now: now)
    }

    public func summary(now: Date = Date(), calendar: Calendar = .current) -> YapDictationSendLatencySummary {
        YapDictationSendLatencySummary(samples: load(now: now), now: now, calendar: calendar)
    }

    // MARK: Writing

    /// Adds a sample and returns the figures with it in. A sample from before the last
    /// `reset()` is left out: it was still on its way here when everything was cleared.
    @discardableResult
    public func append(_ sample: YapDictationSendSample, now: Date = Date()) throws -> YapDictationSendLatencySummary {
        try withLock { directory in
            var contents = try read(in: directory)
            // A reset from the future is a clock that was wrong, and would block every sample.
            let isFromBeforeReset = contents.resetAt.map { sample.recordedAt < $0 && $0 <= now } ?? false
            if sample.isValid, !isFromBeforeReset, !contents.samples.contains(where: { $0.id == sample.id }) {
                contents.samples.append(sample)
            }
            contents.samples = Self.kept(contents.samples, now: now)
            try write(contents, in: directory)
            return YapDictationSendLatencySummary(samples: contents.samples, now: now)
        }
    }

    /// Clears everything that was measured.
    public func reset(now: Date = Date()) throws {
        try withLock { directory in
            try write(Contents(resetAt: now, samples: []), in: directory)
        }
    }

    private static func kept(_ samples: [YapDictationSendSample], now: Date) -> [YapDictationSendSample] {
        let oldest = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        let newest = now.addingTimeInterval(86_400)
        return Array(
            samples
                .filter { $0.isValid && $0.recordedAt >= oldest && $0.recordedAt <= newest }
                .sorted { $0.recordedAt < $1.recordedAt }
                .suffix(maximumSamples)
        )
    }

    // MARK: The File

    private struct Contents: Codable {
        var version = 1
        var resetAt: Date?
        var samples: [YapDictationSendSample] = []

        init(resetAt: Date? = nil, samples: [YapDictationSendSample] = []) {
            self.resetAt = resetAt
            self.samples = samples
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            resetAt = try container.decodeIfPresent(Date.self, forKey: .resetAt)
            // One entry that cannot be read does not take the others with it.
            samples = try container.decode([Lossy].self, forKey: .samples).compactMap(\.sample)
        }
    }

    private struct Lossy: Decodable {
        let sample: YapDictationSendSample?
        init(from decoder: Decoder) throws { sample = try? YapDictationSendSample(from: decoder) }
    }

    /// Empty when there is no file, and when what is there is too large or damaged. Throws
    /// when it could not be read at all, so that it is not written over: before the iPhone is
    /// unlocked, for one.
    private func read(in directory: Int32) throws -> Contents {
        let file = openat(directory, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return Contents() }
            throw errno == ELOOP ? StoreError.unsafeLocation : StoreError.system(errno)
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        let info = try Self.regularFile(file)
        guard info.st_size <= Self.maximumFileBytes else { return Contents() }
        let data = try handle.read(upToCount: Self.maximumFileBytes + 1) ?? Data()
        guard data.count <= Self.maximumFileBytes else { return Contents() }
        return (try? JSONDecoder().decode(Contents.self, from: data)) ?? Contents()
    }

    private func write(_ contents: Contents, in directory: Int32) throws {
        let data = try JSONEncoder().encode(contents)
        // Renaming would replace a link, not follow it, but one there is not Yap's doing.
        var existing = stat()
        if fstatat(directory, Self.fileName, &existing, AT_SYMLINK_NOFOLLOW) == 0,
           existing.st_mode & S_IFMT != S_IFREG {
            throw StoreError.unsafeLocation
        }
        // Always the same name: a write that was cut short leaves one file at most, and only
        // the holder of the lock is ever here.
        let temporaryName = Self.fileName + ".tmp"
        unlinkat(directory, temporaryName, 0)
        let file = openat(directory, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw StoreError.system(errno) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        do {
            // While it is still empty, so nothing is ever on disk without it.
            try protect(directoryURL.appendingPathComponent(temporaryName, isDirectory: false))
            try handle.write(contentsOf: data)
            try handle.synchronize()
            guard renameat(directory, temporaryName, directory, Self.fileName) == 0 else {
                throw StoreError.system(errno)
            }
        } catch {
            unlinkat(directory, temporaryName, 0)
            throw error
        }
    }

    private func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path)
        #else
        // YapCore also runs on the Mac, for its tests. Not every disk there can do it.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path)
        #endif
    }

    // MARK: The Folder And The Lock

    private func openDirectory(create: Bool) throws -> Int32 {
        if create {
            try FileManager.default.createDirectory(
                at: directoryURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            guard mkdir(directoryURL.path, 0o700) == 0 || errno == EEXIST else { throw StoreError.system(errno) }
        }
        let directory = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            throw errno == ELOOP || errno == ENOTDIR ? StoreError.unsafeLocation : StoreError.system(errno)
        }
        return directory
    }

    /// The lock is on a file of its own, which is never replaced or deleted: a lock on the
    /// file that is renamed over would be a lock on the old one.
    private func withLock<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let directory = try openDirectory(create: true)
        defer { close(directory) }
        let lock = openat(directory, Self.lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw errno == ELOOP ? StoreError.unsafeLocation : StoreError.system(errno) }
        defer { close(lock) }
        _ = try Self.regularFile(lock)
        // Never waited for without an end: iOS ends a process it finds waiting on a lock in
        // the App Group when it wants to suspend it.
        let deadline = YapDictationSendClock.now() + lockTimeout
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw StoreError.system(errno) }
            guard YapDictationSendClock.now() < deadline else { throw StoreError.busy }
            usleep(5_000)
        }
        defer { flock(lock, LOCK_UN) }
        return try body(directory)
    }

    /// Checked on what was opened, not on the path, so what was checked is what is used.
    private static func regularFile(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw StoreError.system(errno) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink <= 1, info.st_uid == getuid() else {
            throw StoreError.unsafeLocation
        }
        return info
    }
}
