import Foundation

/// Learns how loudly this person talks, so quiet speech starts a take and moves the meters.
///
/// Keeps two running levels of their speech: `quietDB`, which about one in seven of their spoken
/// moments falls below, and `typicalDB`, the middle. Both come from moments already heard as
/// speech, so silence never drags them down.
///
/// A plain value of a few numbers: `observe` never allocates, locks or loops.
struct PersonalVoiceFloorTracker: Codable, Equatable, Sendable {
    static let floorRange: ClosedRange<Float> = -46 ... -16
    /// Before anything is learned: ordinary desk speech, a little on the quiet side.
    static let seedQuietDB: Float = -38
    static let seedTypicalDB: Float = -30

    private(set) var quietDB: Float = seedQuietDB
    private(set) var typicalDB: Float = seedTypicalDB
    /// Seconds of speech learned from, capped: it only decides how fast to move.
    private(set) var learnedSeconds: Float = 0

    static let maxLearnedSeconds: Float = 600
    /// What a saved level may be. Anything else was not written by `observe`.
    static let storedRange: ClosedRange<Float> = -90 ... 0
    /// What `observe` can arrive at.
    private static let quietRange: ClosedRange<Float> = -52 ... -10
    private static let typicalRange: ClosedRange<Float> = -52 ... -6

    init() {}

    private enum CodingKeys: String, CodingKey { case quietDB, typicalDB, learnedSeconds }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quietDB = try c.decode(Float.self, forKey: .quietDB)
        typicalDB = try c.decode(Float.self, forKey: .typicalDB)
        learnedSeconds = try c.decode(Float.self, forKey: .learnedSeconds)
        // Comparisons with NaN are false, so it fails here too.
        guard Self.storedRange.contains(quietDB), Self.storedRange.contains(typicalDB), quietDB <= typicalDB,
              (0...Self.maxLearnedSeconds).contains(learnedSeconds)
        else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "voice level out of range"))
        }
        self = bounded
    }

    /// The same levels, within what can be learned. A level that is not a number starts over.
    var bounded: PersonalVoiceFloorTracker {
        guard quietDB.isFinite, typicalDB.isFinite, learnedSeconds.isFinite else { return PersonalVoiceFloorTracker() }
        var levels = self
        levels.quietDB = min(Self.quietRange.upperBound, max(Self.quietRange.lowerBound, quietDB))
        levels.typicalDB = min(Self.typicalRange.upperBound, max(levels.quietDB, typicalDB))
        levels.learnedSeconds = min(Self.maxLearnedSeconds, max(0, learnedSeconds))
        return levels
    }

    /// The quiet end of this person's speech, always within `floorRange`.
    var floorDB: Float { min(Self.floorRange.upperBound, max(Self.floorRange.lowerBound, quietDB)) }

    /// Takes in one moment (about 20 ms) that was judged to be speech.
    mutating func observe(speechRMS rms: Float, seconds: Float) {
        guard rms.isFinite, rms > 0, seconds.isFinite, seconds > 0 else { return }
        let db = min(-3, max(-60, 20 * log10f(rms)))
        // Up to 60 dB per second of speech at first, settling to 3.
        let step = min(seconds, 0.1) * max(3, 60 / (1 + learnedSeconds * 1.5))
        quietDB += db > quietDB ? step * 0.15 : -step * 0.85
        typicalDB += db > typicalDB ? step * 0.5 : -step * 0.5
        learnedSeconds += min(seconds, 0.1)
        self = bounded
    }

    /// The level above which sound counts as this person talking. Never above `standard` (the
    /// threshold without personalisation), and never less than 6 dB above the room.
    func onsetThreshold(standard: Float, noiseRMS: Float) -> Float {
        guard standard.isFinite else { return standard }
        let personal = powf(10, (floorDB - 6) / 20)
        let room = noiseRMS.isFinite && noiseRMS > 0 ? noiseRMS * 2 : 0
        return min(standard, max(personal, room))
    }

    /// How much to turn a meter up so ordinary speech reads near the middle, `1...5`. Fades back to
    /// 1 as the level drops towards the room or below this person's quietest speech, so an empty
    /// room stays still.
    func meterGain(rms: Float, noiseRMS: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 1 }
        let db = 20 * log10f(rms)
        let noiseDB: Float = noiseRMS.isFinite && noiseRMS > 0 ? 20 * log10f(noiseRMS) : -70
        let gate = max(noiseDB + 4, floorDB - 10)
        let open = min(1, max(0, (db - gate) / 6))
        let full = min(5, max(1, 0.4 / (Self.meterScale * powf(10, typicalDB / 20))))
        return 1 + (full - 1) * open
    }

    /// `0...1` for a level meter.
    func meterLevel(rms: Float, noiseRMS: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        return min(1, rms * Self.meterScale * meterGain(rms: rms, noiseRMS: noiseRMS))
    }

    /// What Yap's meters have always multiplied RMS by.
    static let meterScale: Float = 8
}

/// A room level that drops at once and creeps up, for callers with no noise estimate of their own.
struct RoomLevelTracker: Equatable, Sendable {
    private(set) var rms: Float = .infinity

    mutating func observe(rms level: Float, seconds: Float) {
        guard level.isFinite, level > 0, seconds > 0 else { return }
        // Up 1 dB a second.
        rms = min(level, rms.isFinite ? rms * powf(10, min(seconds, 1) / 20) : level)
    }
}

/// Whether what Yap learns about a voice may be written down right now.
///
/// How loudly somebody talks is a fact about them, so it is kept to the same rules as what they
/// say. Until both answers are known the answer is no.
final class VoiceLearningPolicy: @unchecked Sendable {
    static let shared = VoiceLearningPolicy()

    private let lock = NSLock()
    private var isMuted: Bool?
    private var isVaultOn: Bool?
    private var openSince: TimeInterval?
    private struct Listener {
        weak var owner: AnyObject?
        var locked: () -> Void
    }
    private var listeners: [Listener] = []

    /// Calls `locked` whenever a lock comes on, for as long as `owner` lives. Not for an audio thread.
    func whenLocked(_ owner: AnyObject, _ locked: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        listeners.removeAll { $0.owner == nil }
        listeners.append(Listener(owner: owner, locked: locked))
    }

    /// Ambient's Privacy Mute, which is this Mac's Privacy Lock.
    func setPrivacyMuted(_ muted: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        update(now) { isMuted = muted }
    }

    func setVaultOn(_ on: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        update(now) { isVaultOn = on }
    }

    private func update(_ now: TimeInterval, _ change: () -> Void) {
        lock.lock()
        change()
        let wasOpen = openSince != nil
        openSince = isMuted == false && isVaultOn == false ? openSince ?? now : nil
        let told = wasOpen && openSince == nil ? listeners : []
        lock.unlock()
        for listener in told where listener.owner != nil { listener.locked() }
    }

    /// Whether what was heard from `start` (system uptime) until now may be kept: no lock is on, and
    /// none was at any point in between.
    func mayPersist(heardSince start: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return openSince.map { $0 <= start } ?? false
    }
}

/// Remembers the learned levels between launches: a handful of decibel figures, no audio.
/// Kept apart per use, because a desk mic and a room do not hear the same person equally loudly.
///
/// One small JSON file for each use, in a folder of its own (see `PrivateFolder`). Files are written on
/// a queue, so ending a dictation never waits for the disk.
final class PersonalVoiceFloorStore: @unchecked Sendable {
    enum Use: String, CaseIterable, Sendable { case dictation, meeting, ambient }

    static let shared = PersonalVoiceFloorStore()
    static let defaultDirectory = Paths.support.appendingPathComponent("voice-levels", isDirectory: true)

    /// Three numbers and their names. Anything longer is not ours and is not parsed.
    static let maxStoredBytes = 256

    let directory: URL
    private let lockWait: TimeInterval
    private let queue = DispatchQueue(label: "yap.voice-levels", qos: .utility)
    private let lock = NSLock()
    /// What is in the files, or about to be. Only levels that were allowed to be kept get here.
    private var known: [Use: PersonalVoiceFloorTracker] = [:]

    init(directory: URL = PersonalVoiceFloorStore.defaultDirectory, lockWait: TimeInterval = 0.5) {
        self.directory = directory
        self.lockWait = lockWait
    }

    func load(_ use: Use) -> PersonalVoiceFloorTracker {
        lock.lock(); defer { lock.unlock() }
        if let known = known[use] { return known }
        let found = (try? read(use)) ?? PersonalVoiceFloorTracker()
        known[use] = found
        return found
    }

    /// Ends a stretch of listening and returns the levels to go on with: `learned` when it may be
    /// kept, or else what was remembered before, so nothing heard under a lock is written later.
    func settle(
        _ learned: PersonalVoiceFloorTracker, _ use: Use, heardSince start: TimeInterval,
        policy: VoiceLearningPolicy = .shared
    ) -> PersonalVoiceFloorTracker {
        let before = load(use)
        guard policy.mayPersist(heardSince: start) else { return before }
        let learned = learned.bounded
        guard learned.learnedSeconds > 2, learned != before else { return learned }
        lock.lock()
        known[use] = learned
        lock.unlock()
        queue.async { [self] in
            // Asked again when the file is about to take its place: a lock may have come on since.
            let isKept = (try? write(learned, use) { policy.mayPersist(heardSince: start) }) ?? false
            guard !isKept, !policy.mayPersist(heardSince: start) else { return }
            lock.lock()
            if known[use] == learned { known[use] = before }
            lock.unlock()
        }
        return learned
    }

    /// Waits until everything settled so far is in its file.
    func flush() { queue.sync {} }

    // MARK: Files

    static func fileName(_ use: Use) -> String { "\(use.rawValue).json" }

    /// A test must never read or change the levels of whoever runs it.
    private var isOffLimits: Bool { TestDataGuard.refusesToTouch(directory) }

    /// Nil when nothing was saved. Throws when what is there cannot be trusted.
    func read(_ use: Use) throws -> PersonalVoiceFloorTracker? {
        guard !isOffLimits, let folder = try PrivateFolder.open(directory, creating: false),
              let data = try folder.read(Self.fileName(use), maxBytes: Self.maxStoredBytes) else { return nil }
        return try JSONDecoder().decode(PersonalVoiceFloorTracker.self, from: data)
    }

    /// Whether the file was written.
    @discardableResult
    func write(_ levels: PersonalVoiceFloorTracker, _ use: Use, isWanted: () -> Bool = { true }) throws -> Bool {
        guard !isOffLimits, isWanted() else { return false }
        let data = try JSONEncoder().encode(levels.bounded)
        guard data.count <= Self.maxStoredBytes, let folder = try PrivateFolder.open(directory, creating: true)
        else { return false }
        return try folder.withLock(waiting: lockWait) {
            try folder.write(data, to: Self.fileName(use), isWanted: isWanted)
        }
    }
}
