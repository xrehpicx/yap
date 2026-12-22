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
/// - Its storage is allocated once and never grows, is copied or is written anywhere.
///
/// Safe to use from any thread. The lock is only ever held for a copy of this size.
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
    private let lock = NSLock()
    private let storage: UnsafeMutablePointer<Float>
    /// Where the oldest sample is.
    private var head = 0
    private var count = 0
    private var chunks: [Chunk] = []
    private var armed = false
    /// Goes up each time the buffer is wiped. See `ticket`.
    private var epoch = 0

    /// - Parameter capacity: in samples; never more than `maximumSampleCount`.
    public init(capacity: Int = YapAudioPreRollRingBuffer.maximumSampleCount) {
        self.capacity = min(Self.maximumSampleCount, max(1, capacity))
        storage = .allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
        chunks.reserveCapacity(64)
    }

    deinit {
        wipe()
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    // MARK: Arming

    public var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return armed
    }

    /// Starts taking audio in. What is there stays if it was armed already.
    public func arm() {
        lock.lock()
        armed = true
        lock.unlock()
    }

    /// Takes nothing in from here on, and wipes what is there before it returns.
    public func disarm() {
        lock.lock()
        armed = false
        wipe()
        lock.unlock()
    }

    /// Wipes what is there before it returns. It stays armed if it was.
    public func clear() {
        lock.lock()
        wipe()
        lock.unlock()
    }

    /// Names the stretch between two wipes; `nil` while disarmed. The audio thread takes it
    /// as a buffer arrives and hands it back with the converted samples, so audio that came
    /// in before a wipe can never be added after it.
    public var ticket: Int? {
        lock.lock()
        defer { lock.unlock() }
        return armed ? epoch : nil
    }

    // MARK: Samples

    public var sampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    /// Adds one buffer. Returns whether it was kept.
    ///
    /// - Parameters:
    ///   - startUptime: when its first sample was taken.
    ///   - ticket: the buffer's `ticket` when this audio arrived.
    @discardableResult
    public func append(_ samples: [Float], startUptime: TimeInterval, ticket: Int?) -> Bool {
        guard !samples.isEmpty, startUptime.isFinite, startUptime >= 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard armed, ticket == epoch else { return false }

        if let last = chunks.last, abs(startUptime - last.endUptime) > Self.maximumGap {
            dropOldest(count)
        }
        // More than fits: only the newest of it.
        let skipped = max(0, samples.count - capacity)
        let incoming = samples.count - skipped
        dropOldest(max(0, count + incoming - capacity))
        if chunks.count == Self.maximumChunkCount {
            dropOldest(chunks[0].count)
        }

        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            let tail = (head + count) % capacity
            let first = min(incoming, capacity - tail)
            (storage + tail).update(from: base + skipped, count: first)
            storage.update(from: base + skipped + first, count: incoming - first)
        }
        count += incoming
        chunks.append(Chunk(startUptime: startUptime + Double(skipped) / Self.sampleRate, count: incoming))
        return true
    }

    /// What was taken in at `uptime` or later, oldest first, and never a sample from before
    /// it. Empty for a time that cannot be one.
    public func extractSamples(sinceUptime uptime: TimeInterval) -> [Float] {
        guard uptime.isFinite, uptime > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var result: [Float] = []
        result.reserveCapacity(count)
        var offset = 0
        for chunk in chunks {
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
        lock.lock()
        defer { lock.unlock() }
        return (0..<capacity).allSatisfy { storage[$0] == 0 }
    }

    private func wipe() {
        // Not a plain store, which may be optimized away ahead of the deallocation.
        let bytes = capacity * MemoryLayout<Float>.stride
        memset_s(storage, bytes, 0, bytes)
        head = 0
        count = 0
        chunks.removeAll(keepingCapacity: true)
        epoch += 1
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

        var emptied = 0
        while left > 0, emptied < chunks.count {
            let taken = min(left, chunks[emptied].count)
            chunks[emptied].count -= taken
            chunks[emptied].startUptime += Double(taken) / Self.sampleRate
            left -= taken
            if chunks[emptied].count == 0 {
                emptied += 1
            }
        }
        chunks.removeFirst(emptied)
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
