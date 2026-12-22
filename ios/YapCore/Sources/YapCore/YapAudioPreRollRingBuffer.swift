import Foundation

// Whole words: the first and the last one of a dictation.
//
// Holding the microphone counts as a dictation only after a moment, and starting one takes
// a little longer still, so whatever was said from the touch until then used to be lost. And
// a finger that lifts on the last syllable cut it off. Both ends are decided here, with no
// audio engine in it, so every rule can be unit tested.

// MARK: - The First Word

/// When the warm microphone may keep its last moment in memory at all.
public enum YapPreRollPolicy {
    /// All four have to hold. The moment one of them does not, the buffer is disarmed, and
    /// disarming wipes it.
    public static func isArmed(
        keepsEngineWarm: Bool,
        isEngineRunning: Bool,
        isPrivacyLocked: Bool,
        isInForeground: Bool
    ) -> Bool {
        keepsEngineWarm && isEngineRunning && !isPrivacyLocked && isInForeground
    }

    /// `touchDown` if it can be one: a real time that is not in the future. Anything else
    /// is `nil`, which recovers nothing.
    public static func touchDown(_ touchDown: TimeInterval?, now: TimeInterval) -> TimeInterval? {
        guard let touchDown, touchDown.isFinite, touchDown > 0, touchDown <= now else { return nil }
        return touchDown
    }
}

/// The last moment of a warm microphone: at most 0.85 s of 16 kHz audio (13,600 samples,
/// about 54 KB), in memory and nowhere else.
///
/// It exists to answer one question: what was said since the finger touched the key?
/// `extractSamples(sinceUptime:)` never returns a sample taken before that time.
///
/// - Nothing is taken in unless it is armed (`YapPreRollPolicy`).
/// - Whatever leaves it, by being too old or by `clear()` or `disarm()`, is overwritten
///   with zeros there and then.
/// - All its memory is allocated in `init`. Adding to it allocates nothing, and none of it
///   is written anywhere.
///
/// Safe to use from any thread. Adding to it never waits: a buffer that arrives while
/// somebody else has it is dropped.
///
/// Times are `ProcessInfo.systemUptime`, the clock of touches and of audio host time.
public final class YapAudioPreRollRingBuffer: @unchecked Sendable {
    public static let sampleRate: Double = 16_000
    public static let maximumDuration: TimeInterval = 0.85
    public static let maximumSampleCount = 13_600
    /// Audio that does not follow on from what is there (the route changed, the engine was
    /// restarted) replaces it instead of being joined to it.
    static let maximumGap: TimeInterval = 0.25
    /// A tap delivers about 40 buffers in 0.85 s. This only bounds what is kept about them.
    static let maximumChunkCount = 512

    /// One buffer as it was delivered, less what has been dropped from its front.
    private struct Chunk {
        var startUptime: TimeInterval
        var count: Int

        var endUptime: TimeInterval {
            startUptime + Double(count) / YapAudioPreRollRingBuffer.sampleRate
        }
    }

    public let capacity: Int
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let storage: UnsafeMutablePointer<Float>
    /// Where the oldest sample is.
    private var head = 0
    private var count = 0
    /// What is known about the samples, in a ring as well: `chunkCount` from `chunkHead` on.
    private let chunks: UnsafeMutablePointer<Chunk>
    private var chunkHead = 0
    private var chunkCount = 0
    private var armed = false

    /// - Parameter capacity: in samples; never more than `maximumSampleCount`.
    public init(capacity: Int = YapAudioPreRollRingBuffer.maximumSampleCount) {
        self.capacity = min(Self.maximumSampleCount, max(1, capacity))
        storage = .allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
        chunks = .allocate(capacity: Self.maximumChunkCount)
        chunks.initialize(repeating: Chunk(startUptime: 0, count: 0), count: Self.maximumChunkCount)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        wipe()
        storage.deinitialize(count: capacity)
        storage.deallocate()
        chunks.deinitialize(count: Self.maximumChunkCount)
        chunks.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: Arming

    public var isArmed: Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return armed
    }

    /// Starts taking audio in. What is there stays if it was armed already.
    public func arm() {
        os_unfair_lock_lock(lock)
        armed = true
        os_unfair_lock_unlock(lock)
    }

    /// Takes nothing in from here on, and wipes what is there before it returns.
    public func disarm() {
        os_unfair_lock_lock(lock)
        armed = false
        wipe()
        os_unfair_lock_unlock(lock)
    }

    /// Wipes what is there before it returns. It stays armed if it was.
    public func clear() {
        os_unfair_lock_lock(lock)
        wipe()
        os_unfair_lock_unlock(lock)
    }

    // MARK: Samples

    public var sampleCount: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return count
    }

    /// Adds one buffer. Never waits and never allocates. Returns whether it was kept.
    ///
    /// - Parameter startUptime: when its first sample was taken.
    @discardableResult
    public func append(_ samples: UnsafeBufferPointer<Float>, startUptime: TimeInterval) -> Bool {
        guard let base = samples.baseAddress, !samples.isEmpty,
              startUptime.isFinite, startUptime >= 0,
              os_unfair_lock_trylock(lock) else { return false }
        defer { os_unfair_lock_unlock(lock) }
        guard armed else { return false }

        if chunkCount > 0, abs(startUptime - chunk(chunkCount - 1).endUptime) > Self.maximumGap {
            dropOldest(count)
        }
        // More than fits: only the newest of it.
        let skipped = max(0, samples.count - capacity)
        let incoming = samples.count - skipped
        dropOldest(max(0, count + incoming - capacity))
        if chunkCount == Self.maximumChunkCount {
            dropOldest(chunk(0).count)
        }

        let tail = (head + count) % capacity
        let first = min(incoming, capacity - tail)
        (storage + tail).update(from: base + skipped, count: first)
        storage.update(from: base + skipped + first, count: incoming - first)
        count += incoming
        chunks[(chunkHead + chunkCount) % Self.maximumChunkCount] = Chunk(
            startUptime: startUptime + Double(skipped) / Self.sampleRate,
            count: incoming
        )
        chunkCount += 1
        return true
    }

    @discardableResult
    public func append(_ samples: [Float], startUptime: TimeInterval) -> Bool {
        samples.withUnsafeBufferPointer { append($0, startUptime: startUptime) }
    }

    /// What was taken in at `uptime` or later, oldest first, and never a sample from before
    /// it. Empty for a time that cannot be one.
    public func extractSamples(sinceUptime uptime: TimeInterval) -> [Float] {
        guard uptime.isFinite, uptime > 0 else { return [] }
        var result: [Float] = []
        result.reserveCapacity(capacity)
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        var offset = 0
        for position in 0..<chunkCount {
            let chunk = chunk(position)
            let skipped = Self.samplesBefore(uptime, startUptime: chunk.startUptime, count: chunk.count)
            for index in (offset + skipped)..<(offset + chunk.count) {
                result.append(storage[(head + index) % capacity])
            }
            offset += chunk.count
        }
        return result
    }

    /// The part of one buffer that was taken in at `uptime` or later.
    public static func clip(
        _ samples: [Float],
        startUptime: TimeInterval,
        sinceUptime uptime: TimeInterval
    ) -> [Float] {
        let skipped = samplesBefore(uptime, startUptime: startUptime, count: samples.count)
        return skipped == 0 ? samples : Array(samples[skipped...])
    }

    /// How many of `count` samples were taken before `uptime`. A sample that `uptime` falls
    /// inside of counts as before it. When the times make no sense, all of them do.
    static func samplesBefore(_ uptime: TimeInterval, startUptime: TimeInterval, count: Int) -> Int {
        let offset = (uptime - startUptime) * sampleRate
        guard offset.isFinite else { return count }
        if offset <= 0 { return 0 }
        if offset >= Double(count) { return count }
        return Int(offset.rounded(.up))
    }

    // MARK: Wiping

    /// Whether every sample of the storage is zero, in use or not. For the tests.
    var isStorageZeroed: Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return (0..<capacity).allSatisfy { storage[$0] == 0 }
    }

    private func wipe() {
        // Not a plain store, which may be optimized away ahead of the deallocation.
        let bytes = capacity * MemoryLayout<Float>.stride
        memset_s(storage, bytes, 0, bytes)
        head = 0
        count = 0
        chunkHead = 0
        chunkCount = 0
    }

    /// The buffer at `position`, counted from the oldest.
    private func chunk(_ position: Int) -> Chunk {
        chunks[(chunkHead + position) % Self.maximumChunkCount]
    }

    /// Lets go of the `dropped` oldest samples and zeroes where they were.
    private func dropOldest(_ dropped: Int) {
        var left = min(dropped, count)
        guard left > 0 else { return }
        let first = min(left, capacity - head)
        (storage + head).update(repeating: 0, count: first)
        storage.update(repeating: 0, count: left - first)
        head = (head + left) % capacity
        count -= left

        while left > 0, chunkCount > 0 {
            let taken = min(left, chunks[chunkHead].count)
            chunks[chunkHead].count -= taken
            chunks[chunkHead].startUptime += Double(taken) / Self.sampleRate
            left -= taken
            if chunks[chunkHead].count == 0 {
                chunkHead = (chunkHead + 1) % Self.maximumChunkCount
                chunkCount -= 1
            }
        }
    }
}

// MARK: - The Last Word

/// How long a dictation stays open after the user has ended it, so that a finger lifting on
/// the last syllable does not cut it off.
public enum YapReleaseTailPolicy {
    /// This much quiet means the last word is over.
    public static let quiet: TimeInterval = 0.12
    /// However much is still being said, never longer than this.
    public static let maximumHold: TimeInterval = 0.3

    /// How much longer to stay open. Zero is now.
    ///
    /// - Parameters:
    ///   - silenceSeconds: since speech was last heard, in audio that has arrived. `nil`
    ///     when none was: there is no last word to wait for.
    ///   - heldSeconds: since the user ended the dictation.
    public static func remainingHold(silenceSeconds: TimeInterval?, heldSeconds: TimeInterval) -> TimeInterval {
        guard let silenceSeconds, silenceSeconds.isFinite, heldSeconds.isFinite else { return 0 }
        let quietLeft = quiet - max(0, silenceSeconds)
        let holdLeft = maximumHold - max(0, heldSeconds)
        return max(0, min(quietLeft, holdLeft))
    }
}

/// A dictation the user has ended that is held open for its last word.
///
/// The cap does not depend on anything running on time: whatever arrives, and however late
/// anybody looks at it, no more than 300 ms of audio is added after the release.
public struct YapReleaseTail: Equatable, Sendable {
    public static let maximumSampleCount = Int(
        YapReleaseTailPolicy.maximumHold * YapAudioPreRollRingBuffer.sampleRate
    )

    /// By the clock of `YapAudioTapQueue.now()`.
    public let releasedAt: TimeInterval
    /// Samples added to the recording since.
    public private(set) var keptSampleCount = 0

    public init(releasedAt: TimeInterval) {
        self.releasedAt = releasedAt
    }

    /// When the microphone is shut whatever is still being said.
    public var closesAt: TimeInterval {
        releasedAt + YapReleaseTailPolicy.maximumHold
    }

    /// How many of the next `count` samples may still be added. They count as added.
    ///
    /// - Parameter arrivedAt: when the microphone handed them over. Up to the release they
    ///   are the dictation's own, all of them, however late they are looked at.
    public mutating func admit(_ count: Int, arrivedAt: TimeInterval) -> Int {
        if arrivedAt < releasedAt { return max(0, count) }
        guard arrivedAt < closesAt else { return 0 }
        let admitted = max(0, min(count, Self.maximumSampleCount - keptSampleCount))
        keptSampleCount += admitted
        return admitted
    }

    /// Whether the last word is in, going by what was recorded. `closesAt` comes on top.
    public func isOver(silenceSeconds: TimeInterval?) -> Bool {
        YapReleaseTailPolicy.remainingHold(
            silenceSeconds: silenceSeconds,
            heldSeconds: Double(keptSampleCount) / YapAudioPreRollRingBuffer.sampleRate
        ) <= 0
    }
}

/// The end of a dictation, as everybody who takes audio in for it sees it.
///
/// The time of the release is read from the clock and made known in one step: whoever looks
/// here waits for that step to be over. Audio that arrived after the release therefore
/// cannot be looked at by anybody who does not know of the release yet, wherever the thread
/// that ended the dictation is held up afterwards.
///
/// Safe to use from any thread but the audio thread, which never needs it.
public final class YapReleaseCutoff: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var current: YapReleaseTail?

    public init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// The user has ended the dictation: now. Returns when that was. Ended twice, the first
    /// time counts.
    @discardableResult
    public func release() -> TimeInterval {
        release(clock: YapAudioTapQueue.now)
    }

    func release(clock: () -> TimeInterval) -> TimeInterval {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if let current { return current.releasedAt }
        let releasedAt = clock()
        current = YapReleaseTail(releasedAt: releasedAt)
        return releasedAt
    }

    /// Another dictation: nothing has been ended.
    public func reset() {
        os_unfair_lock_lock(lock)
        current = nil
        os_unfair_lock_unlock(lock)
    }

    /// `nil` until the dictation is ended.
    public var tail: YapReleaseTail? {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return current
    }

    /// How many of `count` samples that arrived at `arrivedAt` belong in the recording.
    public func admit(_ count: Int, arrivedAt: TimeInterval) -> Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return current?.admit(count, arrivedAt: arrivedAt) ?? count
    }

    /// Whether the release, or the end of its 300 ms, came between two buffers.
    public func divides(_ earlier: TimeInterval, _ later: TimeInterval) -> Bool {
        guard let tail else { return false }
        return (earlier < tail.releasedAt) != (later < tail.releasedAt)
            || (earlier < tail.closesAt) != (later < tail.closesAt)
    }
}

/// How long it has been quiet, to within 20 ms.
///
/// The voice activity model answers for a quarter of a second at a time, and the microphone
/// may deliver a tenth at once: too coarse to find 120 ms of quiet in. This goes by level
/// alone, in steps of 20 ms, whatever size the audio arrives in.
public struct YapReleaseSilenceMeter: Equatable, Sendable {
    static let frameLength = 320

    private var gate = YapAdaptiveNoiseGate()
    private var energy: Double = 0
    private var framed = 0
    private var position = 0
    private var lastVoiceEnd: Int?

    public init() {}

    public mutating func ingest(_ samples: [Float]) {
        for sample in samples {
            energy += Double(sample) * Double(sample)
            framed += 1
            position += 1
            guard framed == Self.frameLength else { continue }
            let rms = (energy / Double(framed)).squareRoot()
            let duration = Double(framed) / YapAudioPreRollRingBuffer.sampleRate
            if gate.ingest(rms: rms, duration: duration) {
                lastVoiceEnd = position
            }
            energy = 0
            framed = 0
        }
    }

    /// Seconds of audio since speech was last heard; `nil` while none was.
    public var silenceSeconds: TimeInterval? {
        lastVoiceEnd.map { Double(position - $0) / YapAudioPreRollRingBuffer.sampleRate }
    }
}
