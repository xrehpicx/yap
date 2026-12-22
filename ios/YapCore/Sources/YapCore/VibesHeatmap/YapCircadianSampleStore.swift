import Foundation

/// Keeps cadence samples in one small JSON file: this device's own, and the ones a paired
/// device sent, together.
///
/// The file is replaced whole, so it is either the old one or the new one and never half of
/// either. It is read again before every change, and every change writes all of it: add a
/// sample when a dictation or a stretch of typing ends, not for each key.
///
/// One store object is safe to use from any thread. Two processes changing the same file in
/// the same instant are not kept apart, and one of the two changes would be lost. Give the
/// keyboard a `fileName` of its own and `merge` its samples in the app.
public final class YapCircadianSampleStore: @unchecked Sendable {
    public static let defaultFileName = "circadian-samples.json"
    public static let defaultRetentionDays = 90
    public static let defaultMaxSamples = 10_000
    /// How far ahead of this device's clock another one's may run. A sample from later than
    /// that is refused: it would outlive every real one.
    static let clockTolerance: TimeInterval = 86_400

    public let fileURL: URL
    public let retentionDays: Int
    public let maxSamples: Int

    private let lock = NSLock()

    public init(
        directory: URL,
        fileName: String = YapCircadianSampleStore.defaultFileName,
        retentionDays: Int = YapCircadianSampleStore.defaultRetentionDays,
        maxSamples: Int = YapCircadianSampleStore.defaultMaxSamples
    ) {
        self.fileURL = directory.appendingPathComponent(fileName)
        self.retentionDays = max(1, retentionDays)
        self.maxSamples = max(1, maxSamples)
    }

    // MARK: Reading

    /// The samples still within the limits, oldest first. Empty when there are none or the
    /// file cannot be read right now.
    public func loadSamples(now: Date = Date()) -> [YapCadenceSample] {
        lock.lock()
        defer { lock.unlock() }
        return retained((try? readFile()) ?? [], now: now)
    }

    // MARK: Changing

    /// Adds one of this device's samples. Returns whether its `id` was new and is now kept.
    @discardableResult
    public func append(_ sample: YapCadenceSample, now: Date = Date()) -> Bool {
        add([sample], now: now) == 1
    }

    /// Adds the samples another device sent. The same batch can arrive any number of times.
    /// Where two samples share an `id` but differ, the later one is kept, whichever came
    /// first and whether or not one was already here, so devices that swap samples end up
    /// with the same ones. Returns how many had a new `id` and are now kept.
    @discardableResult
    public func merge(remoteSamples: [YapCadenceSample], now: Date = Date()) -> Int {
        add(remoteSamples, now: now)
    }

    /// Drops what is past the limits from the file. Returns how many samples went.
    @discardableResult
    public func prune(now: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = try? readFile() else { return 0 }
        let kept = retained(existing, now: now)
        guard kept.count < existing.count, write(kept) else { return 0 }
        return existing.count - kept.count
    }

    /// Deletes every sample. Returns whether none are left.
    @discardableResult
    public func removeAll() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
        return !FileManager.default.fileExists(atPath: fileURL.path)
    }

    private func add(_ samples: [YapCadenceSample], now: Date) -> Int {
        lock.lock()
        defer { lock.unlock() }
        // A file that is there but cannot be opened, as before the first unlock after a
        // restart, is left alone: writing now would replace months with these few.
        guard !samples.isEmpty, let existing = try? readFile() else { return 0 }
        let known = Set(existing.map(\.id))
        let kept = retained(existing + samples, now: now)
        let added = kept.reduce(into: 0) { count, sample in
            if !known.contains(sample.id) { count += 1 }
        }
        // One that takes the place of another is a change too, though it adds none.
        guard kept != existing, write(kept) else { return 0 }
        return added
    }

    /// One of each `id`, within the age and count limits, oldest first. When there are too
    /// many it is the oldest that go.
    private func retained(_ samples: [YapCadenceSample], now: Date) -> [YapCadenceSample] {
        let oldest = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        let newest = now.addingTimeInterval(Self.clockTolerance)
        // A time that is not a number is neither, and goes here too.
        let current = samples.filter { $0.timestamp >= oldest && $0.timestamp <= newest }
        return Array(YapCadenceSample.onePerID(current).suffix(maxSamples))
    }

    // MARK: The File

    private struct Archive: Codable {
        var version = 1
        var samples: [YapCadenceSample]

        init(samples: [YapCadenceSample]) {
            self.samples = samples
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            samples = try container.decode([Entry].self, forKey: .samples).compactMap(\.sample)
        }
    }

    /// A sample, or nothing where there is one this version cannot read: a source added
    /// later must not take the others with it.
    private struct Entry: Decodable {
        let sample: YapCadenceSample?

        init(from decoder: Decoder) throws {
            sample = try? YapCadenceSample(from: decoder)
        }
    }

    /// Throws only when there is a file and it cannot be opened. One that is not samples at
    /// all counts as empty, and the next change replaces it.
    private func readFile() throws -> [YapCadenceSample] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return (try? JSONDecoder().decode(Archive.self, from: data))?.samples ?? []
    }

    private func write(_ samples: [YapCadenceSample]) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(Archive(samples: samples))
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }
}
