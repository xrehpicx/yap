import Foundation

// Stride: how the phone is being held, from how it moves and how large the touches are, so
// the keys can forgive more on a walk and a fingertip on a desk is not judged as a thumb.
// Arithmetic on numbers it is handed: it starts no sensor and keeps a few seconds of them.

// MARK: - Samples

/// One reading of the motion sensors, in g. `accel` is the user's own acceleration, without
/// gravity, as `CMDeviceMotion` separates them. About 25 a second are enough.
public struct YapMotionSample: Equatable, Sendable {
    public var accelX: Double
    public var accelY: Double
    public var accelZ: Double
    public var gravityX: Double
    public var gravityY: Double
    public var gravityZ: Double
    /// Seconds, on the same clock as `YapTouchRadiusSample.timestamp`.
    public var timestamp: TimeInterval

    public init(
        accelX: Double, accelY: Double, accelZ: Double,
        gravityX: Double, gravityY: Double, gravityZ: Double,
        timestamp: TimeInterval
    ) {
        self.accelX = accelX
        self.accelY = accelY
        self.accelZ = accelZ
        self.gravityX = gravityX
        self.gravityY = gravityY
        self.gravityZ = gravityZ
        self.timestamp = timestamp
    }
}

/// The size of one touch: `UITouch.majorRadius`, in points.
public struct YapTouchRadiusSample: Equatable, Sendable {
    public var majorRadius: Double
    public var timestamp: TimeInterval

    public init(majorRadius: Double, timestamp: TimeInterval) {
        self.majorRadius = majorRadius
        self.timestamp = timestamp
    }
}

// MARK: - Adjustment

public enum YapStridePosture: String, CaseIterable, Sendable {
    /// Held still and typed on with the thumbs. Also what is assumed until more is known.
    case standingThumb
    case walking
    /// Flat on a desk, poked with a fingertip.
    case deskFingertip
}

/// Which table of per-key drift a touch belongs to. A thumb and a fingertip miss a key in
/// different directions, so neither should teach the other.
public enum YapStrideOffsetProfile: String, CaseIterable, Codable, Sendable {
    case thumb
    case fingertip
}

/// What the keyboard does differently in a posture.
public struct YapStrideAdjustment: Equatable, Sendable {
    public var posture: YapStridePosture
    /// How much wider the sliver between two keys is in which the likelier letter wins.
    public var hitboxSliverMultiplier: Double
    /// How much sooner autocorrect steps in: 0 is as ever, 0.25 the most.
    public var autocorrectLooseness: Double
    public var offsetProfile: YapStrideOffsetProfile

    public init(posture: YapStridePosture) {
        self.posture = posture
        hitboxSliverMultiplier = posture == .walking ? 1.35 : 1
        autocorrectLooseness = posture == .walking ? 0.25 : 0
        offsetProfile = posture == .deskFingertip ? .fingertip : .thumb
    }

    public static let normal = YapStrideAdjustment(posture: .standingThumb)
}

// MARK: - Engine

/// Tells the posture, and does not change its mind easily: each has one threshold to enter
/// and a lower one to leave, and a new posture has to last before it counts.
public struct YapStridePostureEngine: Sendable {
    /// Where the lines are drawn. The defaults come from reasoning and synthetic signals, and
    /// have yet to be tuned on recordings from a phone.
    public struct Tuning: Equatable, Sendable {
        /// Variance of the up-and-down acceleration between 1.5 and 3 Hz, in g².
        public var walkingEntersAtVariance = 0.0025
        public var walkingLeavesAtVariance = 0.001
        /// The least part of all the up-and-down motion that is in the gait band. Knocks and
        /// rattling are spread over every frequency.
        public var walkingEntersAtShare = 0.2
        public var flatEntersAt = 0.90
        public var flatLeavesAt = 0.82
        /// Points, against the median of the recent touches.
        public var fingertipEntersAtRadius = 22.0
        public var fingertipLeavesAtRadius = 27.0
        /// Seconds a new posture lasts before it counts.
        public var enterDwell: TimeInterval = 0.8
        public var leaveDwell: TimeInterval = 1.5

        public init() {}
    }

    private static let window: TimeInterval = 2.56
    private static let minimumSpan: TimeInterval = 2
    /// Fewer readings than this in a window cannot show 3 Hz reliably.
    private static let minimumSamples = 32
    private static let maximumSamples = 512
    /// After a pause this long the readings before it are about something else.
    private static let longestGap: TimeInterval = 0.5
    private static let evaluationInterval: TimeInterval = 0.2
    private static let flatnessWindow: TimeInterval = 1
    private static let touchCount = 8
    private static let minimumTouches = 4
    private static let touchLifetime: TimeInterval = 12
    /// 1.5 to 3 Hz, and a little to either side for the width of a bin.
    private static let gaitBand = 1.35...3.15

    public let tuning: Tuning
    public private(set) var adjustment = YapStrideAdjustment.normal
    /// The up-and-down variance in the gait band at the last look, in g².
    public private(set) var gaitBandVariance = 0.0

    private struct Reading: Sendable {
        var vertical: Double
        var flatness: Double
        var time: TimeInterval
    }

    private var readings: [Reading] = []
    private var touches: [YapTouchRadiusSample] = []
    private var gaitShare = 0.0
    private var lastEvaluation = -TimeInterval.infinity
    private var candidate: (posture: YapStridePosture, since: TimeInterval)?

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    public var posture: YapStridePosture { adjustment.posture }

    public mutating func reset() {
        self = YapStridePostureEngine(tuning: tuning)
    }

    // MARK: Samples

    /// A reading with anything in it that is not a number is left out, and so is one out of
    /// order.
    @discardableResult
    public mutating func ingest(_ sample: YapMotionSample) -> YapStrideAdjustment {
        let values = [
            sample.accelX, sample.accelY, sample.accelZ,
            sample.gravityX, sample.gravityY, sample.gravityZ, sample.timestamp
        ]
        guard values.allSatisfy(\.isFinite) else { return adjustment }
        let accel = values[0..<3].map { min(max($0, -8), 8) }
        let gravity = values[3..<6].map { min(max($0, -2), 2) }
        let length = (gravity[0] * gravity[0] + gravity[1] * gravity[1] + gravity[2] * gravity[2]).squareRoot()
        // With no gravity to speak of there is no up and down.
        guard length > 0.5 else { return adjustment }

        let time = sample.timestamp
        if let last = readings.last {
            let elapsed = time - last.time
            if elapsed > Self.longestGap || elapsed < -Self.longestGap {
                forgetMotion()
            } else if elapsed <= 0 {
                return adjustment
            }
        }
        readings.append(Reading(
            vertical: (accel[0] * gravity[0] + accel[1] * gravity[1] + accel[2] * gravity[2]) / length,
            flatness: abs(gravity[2]) / length,
            time: time
        ))
        let expired = readings.prefix { time - $0.time > Self.window }.count
        readings.removeFirst(max(expired, readings.count - Self.maximumSamples))

        if time - lastEvaluation >= Self.evaluationInterval {
            lastEvaluation = time
            measureGait()
            settle(on: classify(at: time), at: time)
        }
        return adjustment
    }

    /// The posture is looked at again with the next motion reading.
    public mutating func ingest(_ sample: YapTouchRadiusSample) {
        guard sample.timestamp.isFinite, sample.majorRadius.isFinite,
              sample.majorRadius > 0, sample.majorRadius <= 200 else { return }
        touches.append(sample)
        if touches.count > Self.touchCount {
            touches.removeFirst(touches.count - Self.touchCount)
        }
    }

    /// The posture stays as it is until there is enough new motion to say otherwise.
    private mutating func forgetMotion() {
        readings.removeAll(keepingCapacity: true)
        candidate = nil
        lastEvaluation = -.infinity
        gaitBandVariance = 0
        gaitShare = 0
    }

    // MARK: Gait

    private var hasFullWindow: Bool {
        guard let first = readings.first, let last = readings.last else { return false }
        return readings.count >= Self.minimumSamples && last.time - first.time >= Self.minimumSpan
    }

    /// The part of the up-and-down variance that lies in the gait band, from the few bins of
    /// a Hann-windowed Fourier transform that fall in it. It uses each reading's own time, so
    /// one that came late or not at all does little harm.
    private mutating func measureGait() {
        guard hasFullWindow, let first = readings.first, let last = readings.last else { return }
        let count = Double(readings.count)
        let span = (last.time - first.time) * count / (count - 1)

        let weights = readings.map { 0.5 - 0.5 * cos(2 * .pi * ($0.time - first.time) / span) }
        let weightSum = weights.reduce(0, +)
        let power = weights.reduce(0) { $0 + $1 * $1 }
        let mean = zip(weights, readings).reduce(0) { $0 + $1.0 * $1.1.vertical } / weightSum
        let signal = zip(weights, readings).map { $0 * ($1.vertical - mean) }
        let total = signal.reduce(0) { $0 + $1 * $1 } / power

        var band = 0.0
        var bin = (Self.gaitBand.lowerBound * span).rounded(.up)
        while bin / span <= Self.gaitBand.upperBound {
            var real = 0.0
            var imaginary = 0.0
            for (value, reading) in zip(signal, readings) {
                let angle = 2 * .pi * bin * (reading.time - first.time) / span
                real += value * cos(angle)
                imaginary += value * sin(angle)
            }
            band += 2 * (real * real + imaginary * imaginary) / (count * power)
            bin += 1
        }
        gaitBandVariance = band
        gaitShare = total > 0 ? band / total : 0
    }

    // MARK: Posture

    private func classify(at time: TimeInterval) -> YapStridePosture {
        // Too little to go on after a pause: nothing is different yet.
        guard hasFullWindow else { return posture }
        let walks = posture == .walking
            ? gaitBandVariance > tuning.walkingLeavesAtVariance
            : gaitBandVariance > tuning.walkingEntersAtVariance && gaitShare > tuning.walkingEntersAtShare
        if walks { return .walking }
        return isOnDesk(at: time) ? .deskFingertip : .standingThumb
    }

    private func isOnDesk(at time: TimeInterval) -> Bool {
        let isThere = posture == .deskFingertip
        let recent = readings.suffix(while: { time - $0.time <= Self.flatnessWindow })
        let flatness = recent.reduce(0) { $0 + $1.flatness } / Double(max(recent.count, 1))
        guard flatness > (isThere ? tuning.flatLeavesAt : tuning.flatEntersAt) else { return false }

        let radii = touches.filter { abs(time - $0.timestamp) <= Self.touchLifetime }.map(\.majorRadius).sorted()
        // Someone reading what they wrote touches nothing, and the phone is still on the desk.
        guard radii.count >= Self.minimumTouches else { return isThere }
        let median = radii[radii.count / 2]
        return isThere ? median < tuning.fingertipLeavesAtRadius : median <= tuning.fingertipEntersAtRadius
    }

    private mutating func settle(on next: YapStridePosture, at time: TimeInterval) {
        guard next != posture else {
            candidate = nil
            return
        }
        guard let candidate, candidate.posture == next else {
            self.candidate = (next, time)
            return
        }
        let dwell = next == .standingThumb ? tuning.leaveDwell : tuning.enterDwell
        guard time - candidate.since >= dwell else { return }
        adjustment = YapStrideAdjustment(posture: next)
        self.candidate = nil
    }
}

private extension Array {
    /// The longest end of the array whose elements all satisfy `predicate`.
    func suffix(while predicate: (Element) -> Bool) -> ArraySlice<Element> {
        self[(lastIndex { !predicate($0) }.map { $0 + 1 } ?? startIndex)...]
    }
}
