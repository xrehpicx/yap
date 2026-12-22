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

        init(_ code: Int32) {
            self = code == ELOOP || code == ENOTDIR ? .unsafeLocation : .system(code)
        }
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

    /// Saves a dictation that was just sent, and returns the figures with it in. `nil`, with
    /// nothing written, unless it is certain that Privacy Lock is off.
    public static func record(
        _ sample: YapDictationSendSample, in store: YapSharedStore
    ) throws -> YapDictationSendLatencySummary? {
        guard store.isPrivacyLockConfirmedOff() else { return nil }
        return try Self(store: store).append(sample)
    }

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
            throw StoreError(errno)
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
        removeLeftovers(in: directory)
        let temporaryName = "\(Self.fileName).\(UUID().uuidString).tmp"
        let file = openat(directory, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw StoreError.system(errno) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        do {
            // While it is still empty, so nothing is ever on disk without it.
            try Self.protect(file)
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

    /// `.completeUnlessOpen`, set on what was opened and not by its path.
    private static func protect(_ file: Int32) throws {
        let completeUnlessOpen: Int32 = 2
        let result = fcntl(file, F_SETPROTECTIONCLASS, completeUnlessOpen)
        #if os(iOS) && !targetEnvironment(simulator)
        guard result == 0 else { throw StoreError(errno) }
        #else
        // YapCore also runs on the Mac, for its tests. Not every disk there can do it.
        _ = result
        #endif
    }

    /// What a write that was cut short left behind: samples that `reset()` has to reach too.
    /// Only the holder of the lock is ever here, so nobody is still writing one of these.
    private func removeLeftovers(in directory: Int32) {
        let copy = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { return }
        guard let listing = fdopendir(copy) else {
            close(copy)
            return
        }
        defer { closedir(listing) }
        var leftovers: [String] = []
        while let entry = readdir(listing) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name.hasPrefix(Self.fileName + "."), name.hasSuffix(".tmp") { leftovers.append(name) }
        }
        for name in leftovers { unlinkat(directory, name, 0) }
    }

    // MARK: The Folder And The Lock

    /// No link is followed anywhere on the way to the folder, not only at its end. Everything
    /// after this goes through the descriptor, so the folder cannot be swapped for another.
    ///
    /// A path with `..` in it is refused before anything is opened or made. It leaves the
    /// folder it names, and past `/var` or `/tmp` where it ends up depends on their links.
    private func openDirectory(create: Bool) throws -> Int32 {
        var existing = try Self.components(ofFolder: directoryURL)
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        var missing: [String] = []
        var directory = open("/" + existing.joined(separator: "/"), flags | O_NOFOLLOW_ANY)
        while directory < 0 {
            guard create, errno == ENOENT, let name = existing.popLast() else { throw StoreError(errno) }
            missing.append(name)
            directory = open("/" + existing.joined(separator: "/"), flags | O_NOFOLLOW_ANY)
        }
        do {
            while let name = missing.popLast() {
                guard mkdirat(directory, name, 0o700) == 0 || errno == EEXIST else { throw StoreError(errno) }
                let next = openat(directory, name, flags | O_NOFOLLOW)
                guard next >= 0 else { throw StoreError(errno) }
                close(directory)
                directory = next
            }
            var info = stat()
            guard fstat(directory, &info) == 0 else { throw StoreError(errno) }
            guard info.st_uid == getuid() else { throw StoreError.unsafeLocation }
            guard info.st_mode & 0o7777 == 0o700 || fchmod(directory, 0o700) == 0 else { throw StoreError(errno) }
        } catch {
            close(directory)
            throw error
        }
        return directory
    }

    /// The names on the way to a folder. A URL can say more than its `path` lets on: that shows
    /// a NUL and an encoded slash as harmless text, nothing at all for bytes that are not
    /// UTF-8, and no longer has a `..` that a base URL took up. So each part is checked as it
    /// was written, and the names come from there too.
    private static func components(ofFolder url: URL) throws -> [String] {
        guard url.isFileURL else { throw StoreError.unsafeLocation }
        var part: URL? = url
        while let written = part {
            guard let path = URLComponents(url: written, resolvingAgainstBaseURL: false)?.percentEncodedPath else {
                throw StoreError.unsafeLocation
            }
            _ = try names(in: path)
            part = written.baseURL
        }
        return try components(of: url.absoluteURL.path(percentEncoded: true))
    }

    /// The names in a full, percent-encoded path, from the top of the disk.
    static func components(of path: String) throws -> [String] {
        guard path.utf8.first == UInt8(ascii: "/") else { throw StoreError.unsafeLocation }
        let names = try names(in: path)
        // `/var` and `/tmp` are links that the system itself put there.
        return names.first == "var" || names.first == "tmp" ? ["private"] + names : names
    }

    /// Split where the system splits: at the byte for `/`. Swift takes a `/` and a combining
    /// mark after it for one character, which is not a `/`. Each name is decoded once, after
    /// the split, so `%2500` is the name `%00` and an encoded slash cannot pass for part of one.
    private static func names(in path: String) throws -> [String] {
        let slash = UInt8(ascii: "/")
        return try path.utf8.split(separator: slash).map { encoded in
            var name: [UInt8] = []
            var rest = encoded
            while let byte = rest.popFirst() {
                guard byte == UInt8(ascii: "%") else {
                    name.append(byte)
                    continue
                }
                guard let high = rest.popFirst().flatMap(hexValue), let low = rest.popFirst().flatMap(hexValue) else {
                    throw StoreError.unsafeLocation
                }
                name.append(high << 4 | low)
            }
            let text = String(decoding: name, as: UTF8.self)
            // The system stops reading at a NUL, and would open something other than was
            // checked. Bytes that are not UTF-8 come out of `String` as other bytes.
            guard !name.contains(0), !name.contains(slash), text != "..", text.utf8.elementsEqual(name) else {
                throw StoreError.unsafeLocation
            }
            return text
        }
    }

    private static func hexValue(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    /// Made with `O_EXCL` or opened, never both in one call: when several writers do that at
    /// once for a file that is not there yet, APFS tells some of them that it does not exist.
    static func openLock(in directory: Int32) throws -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var failure = ENOENT
        for _ in 0..<100 {
            var lock = openat(directory, lockName, flags)
            if lock < 0, errno == ENOENT {
                lock = openat(directory, lockName, flags | O_CREAT | O_EXCL, 0o600)
            }
            if lock >= 0 { return lock }
            failure = errno
            guard failure == EEXIST || failure == ENOENT || failure == EINTR else { break }
            usleep(1_000)
        }
        throw StoreError(failure)
    }

    /// Writers in this process take turns here first, and then with other processes.
    private static let writers = NSLock()

    /// The lock is on a file of its own, which is never replaced or deleted: a lock on the
    /// file that is renamed over would be a lock on the old one.
    private func withLock<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let deadline = YapDictationSendClock.now() + lockTimeout
        guard Self.writers.lock(before: Date(timeIntervalSinceNow: lockTimeout)) else { throw StoreError.busy }
        defer { Self.writers.unlock() }
        let directory = try openDirectory(create: true)
        defer { close(directory) }
        let lock = try Self.openLock(in: directory)
        defer { close(lock) }
        _ = try Self.regularFile(lock)
        // Never waited for without an end: iOS ends a process it finds waiting on a lock in
        // the App Group when it wants to suspend it.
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
