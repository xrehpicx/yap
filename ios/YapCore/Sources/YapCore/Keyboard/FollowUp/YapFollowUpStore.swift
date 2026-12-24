import Foundation

/// Which message the user sends after which: learned here on the iPhone, from what they type and
/// dictate with this keyboard, and kept beside the sentences it knows.
///
/// **Privacy.** Turning Privacy Lock on wipes everything from memory at once. What was saved is
/// left alone and not read while it is on. Besides being told, this asks `isUnlocked` itself right
/// before it learns, offers, reads or writes: Yap may have turned the lock on without the keyboard
/// having heard. With learning off nothing is learned, and nothing learned is offered. A message
/// that may hold a password, a code, an address or a link is never kept. Nothing goes over the
/// network.
///
/// **Size.** 400 pairs at the most, under 200 KB on disk. The ones that count least go.
///
/// **Threads.** One lock guards everything. `refresh`, `flush` and `resetAllLearnedData` touch the
/// disk: call them off the main thread.
public final class YapFollowUpStore: @unchecked Sendable {
    static let maximumPairs = 400
    static let halfLife: TimeInterval = 30 * 86_400
    /// No file this type writes comes near this. A larger one is not read.
    static let maximumFileBytes = 1_000_000

    /// `nil` keeps everything in memory only.
    public let storageURL: URL?
    private let isUnlocked: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let lock = NSLock()
    /// Held for the whole of a read or write of the file. Taken before `lock`.
    private let diskLock = NSLock()

    // Guarded by `lock`.
    private var pairs: [YapFollowUpPair.Key: YapFollowUpPair] = [:]
    private var learningEnabled = true
    private var privacyLocked = false
    private var hasUnsavedChanges = false
    /// Privacy Lock emptied `pairs`, and the file has not been taken in again since.
    private var wasWipedByLock = false
    /// The file was taken in, and nothing was wiped since.
    private var isLoaded = false
    /// A reset that is not written yet. Until it is, the file is neither read nor added to.
    private var resetIsPending = false

    // Guarded by `diskLock`.
    private var resetID: UUID?

    /// How long to wait for another process that is using the file. Set before this is shared.
    var fileLockTimeout: TimeInterval = 2

    /// Reads nothing: `refresh` does.
    ///
    /// - Parameter isUnlocked: whether Privacy Lock is known to be off, as it is saved right now.
    public init(
        storageURL: URL?, calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() },
        isUnlocked: @escaping @Sendable () -> Bool
    ) {
        self.storageURL = storageURL
        self.calendar = calendar
        self.now = now
        self.isUnlocked = isUnlocked
    }

    public static func storageURL(inContainer container: URL) -> URL {
        container
            .appendingPathComponent("KeyboardLearning", isDirectory: true)
            .appendingPathComponent("followup-model.json", isDirectory: false)
    }

    // MARK: - Privacy

    /// The user's own switch. What is known already stays until `resetAllLearnedData()`.
    public var isLearningEnabled: Bool {
        get { lock.withLock { learningEnabled } }
        set { lock.withLock { learningEnabled = newValue } }
    }

    public var isPrivacyLocked: Bool {
        get { lock.withLock { privacyLocked } }
        set {
            lock.withLock {
                guard privacyLocked != newValue else { return }
                privacyLocked = newValue
                if newValue { wipe() }
            }
        }
    }

    /// Call with `lock` held.
    private func wipe() {
        pairs = [:]
        hasUnsavedChanges = false
        wasWipedByLock = true
        isLoaded = false
    }

    /// Asks what is saved. On, or with no telling, whatever is in memory goes too.
    func confirmsUnlocked() -> Bool {
        guard !isPrivacyLocked else { return false }
        if isUnlocked() { return true }
        lock.withLock { wipe() }
        return false
    }

    /// How many pairs are known.
    public var learnedCount: Int { lock.withLock { pairs.count } }

    // MARK: - Learning

    /// The user sent `next` right after `first`.
    @discardableResult
    func record(_ next: YapFollowUpMessage, after first: YapFollowUpMessage) -> Bool {
        // The same again is one that did not go through.
        guard next.canBeOffered, next.id != first.id else { return false }
        return learn(next, after: first) { pair, part in pair.use(in: part) }
    }

    /// The user picked `next` after `first`, and took it straight back out.
    func reject(_ next: YapFollowUpMessage, after first: YapFollowUpMessage) {
        learn(next, after: first) { pair, _ in pair.reject() }
    }

    @discardableResult
    private func learn(
        _ next: YapFollowUpMessage, after first: YapFollowUpMessage, _ change: (inout YapFollowUpPair, Int) -> Void
    ) -> Bool {
        guard isLearningEnabled, confirmsUnlocked() else { return false }
        let date = now(), time = date.timeIntervalSinceReferenceDate
        let part = YapFollowUpPair.dayPart(of: calendar.component(.hour, from: date))
        let key = YapFollowUpPair.Key(first: first.id, next: next.id)
        return lock.withLock {
            guard learningEnabled, !privacyLocked else { return false }
            var pair = pairs[key] ?? YapFollowUpPair(key: key, kind: first.kind, text: next.text, lastUsed: time)
            // As it was written last.
            pair.text = next.text
            pair.kind = first.kind
            pair.lastUsed = max(pair.lastUsed, time)
            change(&pair, part)
            pairs[key] = pair
            Self.makeRoom(in: &pairs, at: time)
            hasUnsavedChanges = true
            return true
        }
    }

    private static func makeRoom(in pairs: inout [YapFollowUpPair.Key: YapFollowUpPair], at time: Double) {
        guard pairs.count > maximumPairs else { return }
        let order = pairs.values.map { (pair: $0, weight: Double($0.total + $0.rejects) * $0.fading(at: time)) }
            .sorted { ($0.weight, $0.pair.lastUsed, $0.pair.key.next) < ($1.weight, $1.pair.lastUsed, $1.pair.key.next) }
        for entry in order.prefix(pairs.count - maximumPairs + maximumPairs / 20) { pairs[entry.pair.key] = nil }
    }

    // MARK: - Offering

    /// What may follow `message`, likeliest first. Empty under Privacy Lock: Yap's own are not
    /// offered there either, for they say what the last message was about.
    func followUps(to message: YapFollowUpMessage, recent: Set<UInt64> = [], limit: Int = YapFollowUpEngine.limit) -> [YapFollowUp] {
        guard confirmsUnlocked() else { return [] }
        let known: [YapFollowUpPair]? = lock.withLock {
            privacyLocked ? nil : learningEnabled ? Array(pairs.values) : []
        }
        guard let known else { return [] }
        let date = now()
        return YapFollowUpEngine.followUps(
            to: message, pairs: known, recent: recent, hour: calendar.component(.hour, from: date),
            now: date.timeIntervalSinceReferenceDate, limit: limit
        )
    }

    // MARK: - Disk

    /// What the file holds. A build that does not know the version leaves it alone.
    private struct File: Codable {
        struct Entry: Codable {
            var after: UInt64
            var kind: String?
            var text: String
            var uses: [Int]
            var rejects: Int
            var lastUsed: Double
        }

        static let currentVersion = 1
        var version = File.currentVersion
        var resetID: UUID?
        var pairs: [Entry] = []
    }

    /// Catches up with the disk: forgets everything if another process reset it, and takes in what
    /// was added. Call it when the keyboard appears.
    public func refresh() {
        diskLock.lock()
        defer { diskLock.unlock() }
        try? withFile { url in try catchUp(url) }
    }

    /// Before anything is counted: counts are put together by taking the higher, so one that starts
    /// from nothing beside those in the file would be lost.
    func refreshIfNeeded() {
        if storageURL != nil, !lock.withLock({ isLoaded }) { refresh() }
    }

    /// Writes what has changed, together with what another process wrote in the meantime. A reset that
    /// could not be written before is written first, under Privacy Lock too.
    ///
    /// It holds a lock on the file meanwhile: in an extension, call it in an activity that iOS lets
    /// finish.
    ///
    /// - Returns: whether anything was written.
    @discardableResult
    public func flush() throws -> Bool {
        diskLock.lock()
        defer { diskLock.unlock() }
        let hasReset = lock.withLock { resetIsPending }
        if hasReset { try withFile { url in try reset(url) } }
        guard lock.withLock({ hasUnsavedChanges }), confirmsUnlocked() else { return hasReset }
        return try withFile { url in
            try catchUp(url)
            guard confirmsUnlocked() else { return hasReset }
            let snapshot: [YapFollowUpPair]? = lock.withLock {
                guard hasUnsavedChanges, !privacyLocked, !wasWipedByLock else { return nil }
                hasUnsavedChanges = false
                return Array(pairs.values)
            }
            guard let snapshot else { return hasReset }
            do {
                try save(File(resetID: resetID, pairs: snapshot.map(Self.entry).sorted {
                    ($0.lastUsed, $0.text, $0.after) > ($1.lastUsed, $1.text, $1.after)
                }), to: url)
            } catch {
                lock.withLock { hasUnsavedChanges = !privacyLocked && !wasWipedByLock }
                throw error
            }
            return true
        } ?? hasReset
    }

    /// Forgets everything, in memory and on disk, whatever the privacy settings are. The file that
    /// is left says only that there was a reset, so that another process forgets it too and does not
    /// write it back.
    ///
    /// - Returns: `false` where the file could not be written. It is tried again on each `refresh`
    ///   and `flush`.
    @discardableResult
    public func resetAllLearnedData() -> Bool {
        diskLock.lock()
        defer { diskLock.unlock() }
        forgetForReset()
        guard storageURL != nil else { return true }
        return (try? withFile { url in try reset(url) }) != nil
    }

    /// Forgets everything in memory at once, and has the next that uses the file reset it first. Safe
    /// on the main thread. `resetAllLearnedData` may get no time to run, and is made up for then.
    func forgetForReset() {
        lock.withLock {
            pairs = [:]
            hasUnsavedChanges = false
            resetIsPending = storageURL != nil
        }
    }

    /// Runs `work` while nothing else uses the file. Call with `diskLock` held.
    private func withFile<T>(_ work: (URL) throws -> T) throws -> T? {
        guard let storageURL else { return nil }
        return try YapLearningFileLock.withLock(
            for: storageURL, and: [], timeout: fileLockTimeout, setUpFolder: YapPersonalKeyboardModel.setUpFolder
        ) { try work(storageURL) }
    }

    private func reset(_ url: URL) throws {
        let id = UUID()
        try save(File(resetID: id), to: url)
        resetID = id
        lock.withLock { resetIsPending = false }
    }

    /// Call inside `withFile`.
    private func catchUp(_ url: URL) throws {
        if lock.withLock({ resetIsPending }) { try reset(url) }
        // Under Privacy Lock what was saved stays on the disk.
        guard confirmsUnlocked() else { return }
        let file = try read(url)
        let time = now().timeIntervalSinceReferenceDate
        let isAfterAnotherReset = file.resetID != resetID
        resetID = file.resetID
        // The lock may have gone on while the file was being read.
        guard confirmsUnlocked() else { return }
        lock.withLock {
            // As may a reset have been asked for: what was read is from before it.
            guard !privacyLocked, !resetIsPending else { return }
            if isAfterAnotherReset {
                pairs = [:]
                hasUnsavedChanges = false
            }
            wasWipedByLock = false
            isLoaded = true
            for entry in file.pairs {
                guard let theirs = Self.pair(from: entry) else { continue }
                guard var ours = pairs[theirs.key] else {
                    pairs[theirs.key] = theirs
                    continue
                }
                if theirs.lastUsed > ours.lastUsed {
                    ours.text = theirs.text
                    ours.kind = theirs.kind
                    ours.lastUsed = theirs.lastUsed
                }
                ours.uses = zip(ours.uses, theirs.uses).map { max($0, $1) }
                ours.rejects = max(ours.rejects, theirs.rejects)
                pairs[theirs.key] = ours
            }
            Self.makeRoom(in: &pairs, at: time)
        }
    }

    private static func entry(from pair: YapFollowUpPair) -> File.Entry {
        File.Entry(
            after: pair.key.first, kind: pair.kind?.rawValue, text: pair.text, uses: pair.uses, rejects: pair.rejects,
            lastUsed: pair.lastUsed.rounded()
        )
    }

    /// `nil` for an entry this type would not have written.
    private static func pair(from entry: File.Entry) -> YapFollowUpPair? {
        guard let next = YapFollowUpMessage(entry.text), next.canBeOffered, entry.lastUsed.isFinite,
              entry.uses.count == YapFollowUpPair.dayParts
        else { return nil }
        return YapFollowUpPair(
            key: .init(first: entry.after, next: next.id), kind: entry.kind.flatMap(YapMessageKind.init(rawValue:)),
            text: next.text, uses: entry.uses.map { min(max($0, 0), 1_000) }, rejects: min(max(entry.rejects, 0), 1_000),
            lastUsed: entry.lastUsed
        )
    }

    /// An empty one when there is no file, and in the place of one that makes no sense. Throws when
    /// there is one that cannot be read, or that a later build wrote.
    private func read(_ url: URL) throws -> File {
        let data: Data
        do {
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
            guard (size?.intValue ?? 0) <= Self.maximumFileBytes else { return File(resetID: resetID) }
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return File(resetID: resetID)
        } catch {
            throw YapPersonalKeyboardModel.StorageError.unreadable
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return File(resetID: resetID) }
        guard file.version <= File.currentVersion else { throw YapPersonalKeyboardModel.StorageError.unreadable }
        return file
    }

    /// Atomic, and unreadable while the iPhone is locked.
    private func save(_ file: File, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}
