import Foundation

/// The last 30 seconds of sound, in memory and nowhere else, for "what did they just say?".
///
/// It has no way to write to disk. The only way out is `snapshotLast(seconds:)`, which is
/// for when the user asks to hear or keep it. From then on the copy is the caller's.
///
/// Pausing, Privacy Lock and tearing down write zeros over the memory and also stop
/// it from taking more. The microphone delivers on its own thread, and a last buffer that
/// arrives just after the wipe must not be kept.
public final class YapEphemeralRewindBuffer: @unchecked Sendable {
    public static let defaultSeconds = 30.0
    public static let defaultSampleRate = 16_000.0
    /// 30 seconds at 16 kHz, 1.92 MB. No buffer is larger, whatever is asked for: at a
    /// higher sample rate it holds fewer seconds instead.
    public static let maxCapacity = 480_000

    /// How many samples it holds.
    public let capacity: Int
    public let sampleRate: Double

    private let lock = NSLock()
    /// Not an array: an array can be copied behind one's back, and the copy is not wiped.
    private let storage: UnsafeMutablePointer<Float>
    /// Where the next sample goes.
    private var head = 0
    private var filled = 0
    private var isPaused = false
    private var isPrivacyLocked: Bool
    private var isTornDown = false

    public init(
        seconds: Double = defaultSeconds,
        sampleRate: Double = defaultSampleRate,
        privacyLockEnabled: Bool = false
    ) {
        let rate = sampleRate.isFinite && sampleRate >= 1 ? sampleRate : Self.defaultSampleRate
        let wanted = seconds.isNaN ? 0 : seconds * rate
        capacity = Int(min(max(wanted.rounded(), 1), Double(Self.maxCapacity)))
        self.sampleRate = rate
        isPrivacyLocked = privacyLockEnabled
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        zero()
        storage.deallocate()
    }

    /// How many samples there are to go back to.
    public var count: Int {
        lock.withLock { filled }
    }

    public var availableSeconds: Double {
        Double(count) / sampleRate
    }

    /// Whether sound handed over now is kept.
    public var isAccepting: Bool {
        lock.withLock { accepts }
    }

    // MARK: Sound in and out

    public func append(samples: [Float]) {
        samples.withUnsafeBufferPointer { append(samples: $0) }
    }

    /// The same without an array, for the audio thread.
    public func append(samples: UnsafeBufferPointer<Float>) {
        lock.withLock {
            guard accepts, let base = samples.baseAddress, !samples.isEmpty else { return }
            // More than fits: only the end of it can matter.
            let kept = min(samples.count, capacity)
            let source = base + (samples.count - kept)
            let untilEnd = min(kept, capacity - head)
            (storage + head).update(from: source, count: untilEnd)
            storage.update(from: source + untilEnd, count: kept - untilEnd)
            head = (head + kept) % capacity
            filled = min(capacity, filled + kept)
        }
    }

    /// The last `seconds`, oldest sample first, or as much of them as there is. Call it only
    /// when the user asks for it.
    public func snapshotLast(seconds: Double) -> [Float] {
        guard seconds > 0 else { return [] }
        return lock.withLock {
            let wanted = Int(min((seconds * sampleRate).rounded(), Double(filled)))
            guard wanted > 0 else { return [] }
            let start = (head - wanted + capacity) % capacity
            let untilEnd = min(wanted, capacity - start)
            return Array(unsafeUninitializedCapacity: wanted) { buffer, count in
                guard let base = buffer.baseAddress else { return }
                base.initialize(from: storage + start, count: untilEnd)
                (base + untilEnd).initialize(from: storage, count: wanted - untilEnd)
                count = wanted
            }
        }
    }

    // MARK: Forgetting

    /// Writes zeros over everything. Sound that comes in afterwards is kept again.
    public func wipe() {
        lock.withLock { zero() }
    }

    /// Wipes, and keeps nothing until `resume()`.
    public func pause() {
        lock.withLock {
            isPaused = true
            zero()
        }
    }

    public func resume() {
        lock.withLock { isPaused = false }
    }

    /// Wipes when the lock comes on, and keeps nothing until it is off again.
    public func setPrivacyLock(_ isEnabled: Bool) {
        lock.withLock {
            isPrivacyLocked = isEnabled
            if isEnabled { zero() }
        }
    }

    /// Wipes for good: nothing is kept after this.
    public func tearDown() {
        lock.withLock {
            isTornDown = true
            zero()
        }
    }

    private var accepts: Bool {
        !isPaused && !isPrivacyLocked && !isTornDown
    }

    /// `memset_s`, because the compiler may leave out an ordinary write to memory that is
    /// not read again.
    private func zero() {
        let bytes = capacity * MemoryLayout<Float>.stride
        memset_s(storage, bytes, 0, bytes)
        head = 0
        filled = 0
    }

    /// For tests: every sample in memory is zero, the ones out of reach too.
    var isZeroed: Bool {
        lock.withLock {
            UnsafeBufferPointer(start: storage, count: capacity).allSatisfy { $0.bitPattern == 0 }
        }
    }
}
