import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Whether Yap may learn from what is being said and read right now.
enum DictationLearningLock {
    /// The Mac has no switch called Privacy Lock. These are the states that mean it: Ambient's
    /// vault or Privacy Mute is on, the screen is locked, or a password is being typed.
    static func isLocked(vaultOn: Bool, privacyMuted: Bool, sessionUnlocked: Bool, secureInput: Bool) -> Bool {
        vaultOn || privacyMuted || !sessionUnlocked || secureInput
    }
}

/// Asks afresh every time, from any thread. A remembered answer would be out of date exactly when
/// it matters: when Privacy Mute comes on in the middle of a take.
struct DictationLearningGate: Sendable {
    let vaultOn: @Sendable () -> Bool
    let privacyMuted: @Sendable () -> Bool
    var sessionUnlocked: @Sendable () -> Bool = {
        PhoneSyncPasteTarget.sessionUnlocked(CGSessionCopyCurrentDictionary() as? [String: Any])
    }
    var secureInput: @Sendable () -> Bool = { IsSecureEventInputEnabled() }
    /// How many times something has locked so far. It never goes down, so a lock that came on and
    /// went off again between two questions still shows.
    var lockCount: @Sendable () -> Int = { 0 }

    var isLocked: Bool {
        DictationLearningLock.isLocked(
            vaultOn: vaultOn(), privacyMuted: privacyMuted(), sessionUnlocked: sessionUnlocked(), secureInput: secureInput())
    }

    /// Leave to learn from something that takes a while, such as an edit being watched. Nil while
    /// anything is locked.
    func permit() -> DictationLearningPermit? {
        // Counted first: a lock that comes on between the two makes the permit void, not valid.
        let count = lockCount()
        return isLocked ? nil : DictationLearningPermit(gate: self, count: count)
    }
}

/// Good until the first lock after it was given, and never again after that.
struct DictationLearningPermit: Sendable {
    fileprivate let gate: DictationLearningGate
    fileprivate let count: Int

    var isValid: Bool { !gate.isLocked && gate.lockCount() == count }
}

/// Counts the locks this Mac tells Yap about as they come on. Any thread.
final class DictationLockCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func noteLocked() { lock.withLock { value += 1 } }
}

/// Measures the pauses inside a take: silence with speech on both sides. The silence before the
/// first word and after the last is not a pause in a thought, and is never reported.
struct MidThoughtPauseTracker {
    private var noiseFloor = Float.infinity
    private var peak: Float = 0
    private var quiet: TimeInterval = 0
    private var loud: TimeInterval = 0
    private var heard = false

    /// How long speech must last to end a pause, so a key click does not.
    static let speechNeeded: TimeInterval = 0.04

    /// Takes the next chunk's level; returns a pause when speech has just resumed after one.
    mutating func feed(rms: Float, seconds: TimeInterval) -> TimeInterval? {
        noiseFloor = rms < noiseFloor * 2 ? min(noiseFloor, rms) * 0.9 + rms * 0.1 : noiseFloor
        if !noiseFloor.isFinite { noiseFloor = rms }
        peak = max(peak, rms)
        guard rms >= Recorder.speechThreshold(noiseFloor: noiseFloor, peakRMS: peak) else {
            // A click too short to be speech is part of the pause. Speech is not.
            quiet += (loud < Self.speechNeeded - 1e-9 ? loud : 0) + seconds
            loud = 0
            return nil
        }
        loud += seconds
        guard loud >= Self.speechNeeded - 1e-9 else { return nil }
        let pause = quiet
        quiet = 0
        defer { heard = true }
        return heard && pause > 0 ? pause : nil
    }
}

/// How long this person stops in the middle of a thought, learned from their own takes, so a
/// hands-free sentence is not settled while they are still looking for the next word.
///
/// Only durations are kept. Nothing is learned or written while learning is locked.
final class PauseCadence: @unchecked Sendable {
    static let bounds: ClosedRange<TimeInterval> = 0.7...2.8
    /// Used until enough has been heard. Above the 0.85 s that people often need to start again.
    static let initial: TimeInterval = 1.1
    static let minimumSamples = 8
    static let capacity = 64
    /// Shorter is a breath between words. Longer is someone who stopped to do something else.
    static let countedPauses: ClosedRange<TimeInterval> = 0.25...6.0
    static let shortUtterance: TimeInterval = 3.0
    static let shortUtteranceLimit: TimeInterval = 1.0

    static let fileURL = Paths.support.appendingPathComponent("pause-cadence.json")

    private let lock = NSLock()
    private let url: URL?
    private let isLocked: @Sendable () -> Bool
    private let queue = DispatchQueue(label: "yap.pause-cadence", qos: .utility)
    private var pauses: [TimeInterval] = []
    private var changed = false

    /// `url: nil` keeps what is learned in memory.
    init(url: URL? = PauseCadence.fileURL, isLocked: @escaping @Sendable () -> Bool = { false }) {
        self.url = url.flatMap { TestDataGuard.refusesToTouch($0) ? nil : $0 }
        self.isLocked = isLocked
        if let url = self.url, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([TimeInterval].self, from: data)
        {
            pauses = saved.filter { Self.countedPauses.contains($0) }.suffix(Self.capacity)
        }
    }

    var sampleCount: Int { lock.withLock { pauses.count } }

    func record(_ pause: TimeInterval) {
        guard pause.isFinite, Self.countedPauses.contains(pause), !isLocked() else { return }
        lock.withLock {
            pauses.append((pause * 100).rounded() / 100)
            if pauses.count > Self.capacity { pauses.removeFirst(pauses.count - Self.capacity) }
            changed = true
        }
    }

    /// Silence that means the thought is over. Nine in ten of this speaker's own pauses fit
    /// inside it. After only a few words a long wait feels broken, so it is capped lower.
    func threshold(spokenSeconds: TimeInterval) -> TimeInterval {
        let sorted = lock.withLock { pauses }.sorted()
        var value = Self.initial
        if sorted.count >= Self.minimumSamples {
            let index = Int((Double(sorted.count - 1) * 0.9).rounded(.up))
            value = min(Self.bounds.upperBound, max(Self.bounds.lowerBound, sorted[index] * 1.15))
        }
        return spokenSeconds < Self.shortUtterance ? min(value, Self.shortUtteranceLimit) : value
    }

    /// Writes what was learned, off the calling thread. Call it when a take has ended.
    func save() {
        guard let url, !isLocked() else { return }
        let snapshot: [TimeInterval]? = lock.withLock {
            guard changed else { return nil }
            changed = false
            return pauses
        }
        guard let snapshot else { return }
        queue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            LearnedStore.write(data, to: url)
        }
    }

    func reset() {
        lock.withLock {
            pauses.removeAll()
            changed = false
        }
        guard let url else { return }
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Blocks until queued writes are done (tests).
    func waitUntilIdle() { queue.sync {} }
}
