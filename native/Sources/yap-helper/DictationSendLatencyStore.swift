import Foundation

/// The dictations that were sent, in one file only this user can read. The app adds to it;
/// `yap send-time` and the Vibes report read it.
///
/// It holds what `DictationSendSample` does: times, a word count and how it was sent.
/// Writers take turns through a lock file, and the file is replaced whole, so a reader needs
/// no lock. Nothing here follows a link. Every call reads or writes the disk: not for the
/// main thread.
///
///     let average = DictationSendLatencyStore().summary().averageStartToSendSeconds
struct DictationSendLatencyStore: Sendable {
    static let maximumSamples = 2_000
    static let retentionDays = 90
    /// A larger file is not Yap's: `maximumSamples` come to about two thirds of it.
    static let maximumFileBytes = 1_048_576

    enum StoreError: Error, Equatable {
        /// A link, or something else that is not a plain file or folder of this user's.
        case unsafeLocation
        /// Another process held the lock for longer than `lockTimeout`.
        case busy
        case system(Int32)
    }

    let directoryURL: URL
    let lockTimeout: TimeInterval

    static let fileName = "dictation-send-latency.json"
    static let lockName = "dictation-send-latency.lock"

    init(directoryURL: URL = Paths.sendTimes, lockTimeout: TimeInterval = 2) {
        self.directoryURL = directoryURL
        self.lockTimeout = lockTimeout
    }

    private static let queue = DispatchQueue(label: "yap.send-times", qos: .utility)

    static func saveInBackground(_ sample: DictationSendSample) {
        queue.async {
            do {
                try DictationSendLatencyStore().append(sample)
            } catch {
                Log.info("send time: could not be saved (\(error))")
            }
        }
    }

    var fileURL: URL { directoryURL.appendingPathComponent(Self.fileName, isDirectory: false) }

    // MARK: Reading

    /// Oldest first. Empty when there is nothing, or nothing that can be read.
    func load(now: Date = Date()) -> [DictationSendSample] {
        guard let directory = try? openDirectory(create: false) else { return [] }
        defer { close(directory) }
        return Self.kept((try? read(in: directory))?.samples ?? [], now: now)
    }

    func summary(now: Date = Date(), calendar: Calendar = .current) -> DictationSendLatencySummary {
        DictationSendLatencySummary(samples: load(now: now), now: now, calendar: calendar)
    }

    // MARK: Writing

    /// Adds a sample and returns the figures with it in. A sample from before the last
    /// `reset()` is left out: it was still on its way here when everything was cleared.
    @discardableResult
    func append(_ sample: DictationSendSample, now: Date = Date()) throws -> DictationSendLatencySummary {
        try withLock { directory in
            var contents = try read(in: directory)
            // A reset from the future is a clock that was wrong, and would block every sample.
            let isFromBeforeReset = contents.resetAt.map { sample.recordedAt < $0 && $0 <= now } ?? false
            if sample.isValid, !isFromBeforeReset, !contents.samples.contains(where: { $0.id == sample.id }) {
                contents.samples.append(sample)
            }
            contents.samples = Self.kept(contents.samples, now: now)
            try write(contents, in: directory)
            return DictationSendLatencySummary(samples: contents.samples, now: now)
        }
    }

    /// Clears everything that was measured.
    func reset(now: Date = Date()) throws {
        try withLock { directory in
            try write(Contents(resetAt: now, samples: []), in: directory)
        }
    }

    private static func kept(_ samples: [DictationSendSample], now: Date) -> [DictationSendSample] {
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
        var samples: [DictationSendSample] = []

        init(resetAt: Date? = nil, samples: [DictationSendSample] = []) {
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
        let sample: DictationSendSample?
        init(from decoder: Decoder) throws { sample = try? DictationSendSample(from: decoder) }
    }

    /// Empty when there is no file, and when what is there is too large or damaged. Throws
    /// when it could not be read at all, so that it is not written over.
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

    // MARK: The Folder And The Lock

    private func openDirectory(create: Bool) throws -> Int32 {
        guard let directory = PrivateDirectory.openDescriptor(directoryURL, create: create) else {
            throw StoreError.unsafeLocation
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
        // Never waited for without an end: `yap send-time` should not hang.
        let deadline = DictationSendClock.now() + lockTimeout
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw StoreError.system(errno) }
            guard DictationSendClock.now() < deadline else { throw StoreError.busy }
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
