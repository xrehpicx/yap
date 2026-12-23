import Foundation

// Backbeat: a tap on the back of the iPhone is Space. What a tap is, which of them are only a finger
// landing on a key, and how this user's hand holds the thing. Nothing here reads a sensor: Yap does,
// and the keyboard is told when there was a tap.

/// A tap, as the accelerometer had it.
public struct YapBackbeatTap: Equatable, Sendable {
    /// By the clock of the readings.
    public var at: TimeInterval
    /// How hard along the axis through the screen, in g.
    public var strength: Double
    /// Which way it went first: 1 or -1.
    public var polarity: Double
    /// How hard sideways, for each g through the screen.
    public var sideways: Double

    public init(at: TimeInterval, strength: Double, polarity: Double, sideways: Double) {
        self.at = at
        self.strength = strength
        self.polarity = polarity
        self.sideways = sideways
    }
}

/// How this iPhone is held: learned from ten taps.
public struct YapBackbeatGrip: Codable, Equatable, Sendable {
    /// The usual tap, in g.
    public let strength: Double
    /// Which way a tap goes first in this grip. `nil` where it went both ways.
    public let polarity: Double?
    /// How far sideways a tap may go, for each g through the screen.
    public let sideways: Double

    public init(strength: Double, polarity: Double?, sideways: Double) {
        self.strength = YapBounds.clamp(strength, to: 0.08...4, or: 0.4)
        self.polarity = polarity.flatMap { $0.isFinite && $0 != 0 ? ($0 > 0 ? 1 : -1) : nil }
        self.sideways = YapBounds.clamp(sideways, to: 0.6...1.6, or: YapBackbeatDetector.Tuning.usualSideways)
    }

    private enum CodingKeys: String, CodingKey {
        case strength, polarity, sideways
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            strength: try c.decode(Double.self, forKey: .strength),
            polarity: try c.decodeIfPresent(Double.self, forKey: .polarity),
            sideways: try c.decode(Double.self, forKey: .sideways)
        )
    }
}

/// Finds taps in the acceleration of the iPhone, with gravity taken out.
///
/// A tap is one short jolt through the screen, out of quiet and back into it. A shake and a step are
/// slower, and a knock on the edge goes sideways. What is remembered is a few numbers.
public struct YapBackbeatDetector: Equatable, Sendable {
    public struct Tuning: Equatable, Sendable {
        public static let usualSideways = 0.9

        /// A tap reaches this, in g.
        public var strength: Double
        public var polarity: Double?
        public var sideways: Double

        public init(strength: Double, polarity: Double? = nil, sideways: Double = Tuning.usualSideways) {
            self.strength = strength
            self.polarity = polarity
            self.sideways = sideways
        }

        /// - Parameter sensitivity: `YapSilentTypingConfig.backbeatSensitivity`: at 1 a touch does,
        ///   at 0 it takes a knock.
        public init(sensitivity: Double, grip: YapBackbeatGrip?) {
            let light = YapBounds.clamp(sensitivity, to: 0...1, or: 0.5)
            if let grip {
                self.init(
                    strength: YapBounds.clamp(grip.strength * (0.8 - 0.5 * light), to: 0.06...2, or: 0.22),
                    polarity: grip.polarity, sideways: grip.sideways
                )
            } else {
                self.init(strength: 0.5 * pow(0.2, light))
            }
        }

        /// Takes nearly anything for a tap, while it is learned what one is.
        public static let learning = Tuning(strength: 0.08, sideways: 1.6)
    }

    /// Two taps are at least this far apart. A tap rings for a while.
    public static let refractory: TimeInterval = 0.12
    /// From quiet to a full tap in at most this.
    static let rise: TimeInterval = 0.03
    /// By this long after it began it may be over, and by the second it has to be.
    static let shortestRing: TimeInterval = 0.04
    static let longestRing: TimeInterval = 0.09
    static let settle: TimeInterval = 0.02
    static let longestGap: TimeInterval = 0.05
    /// This much of a tap is quiet.
    static let quietShare = 0.4

    private struct Jolt: Equatable, Sendable {
        var began: TimeInterval
        var peakAt: TimeInterval
        var peak: Double
        var polarity: Double
        var sideways: Double
    }

    public var tuning: Tuning
    private var last: TimeInterval?
    private var quietAt: TimeInterval?
    private var jolt: Jolt?
    /// Something that was no tap. It has to be quiet again first.
    private var isUnsettled = true
    private var settlingSince: TimeInterval?
    private var tappedAt: TimeInterval?

    public init(tuning: Tuning) { self.tuning = tuning }

    public mutating func reset() { self = YapBackbeatDetector(tuning: tuning) }

    /// One reading, in the order they were taken. The tap comes with the reading that shows it to be
    /// over, a few hundredths of a second late.
    public mutating func ingest(x: Double, y: Double, z: Double, at now: TimeInterval) -> YapBackbeatTap? {
        guard x.isFinite, y.isFinite, z.isFinite, now.isFinite, tuning.strength > 0 else {
            reset()
            return nil
        }
        if let last, now <= last {
            // Late by a little it is left out. By more the clock started over.
            if last - now > 1 { reset() }
            return nil
        }
        let gap = last.map { now - $0 } ?? 0
        last = now
        if gap > Self.longestGap { abandon() }

        let through = abs(z), sideways = (x * x + y * y).squareRoot()
        let isQuiet = max(through, sideways) < tuning.strength * Self.quietShare

        if var jolt {
            let age = now - jolt.began
            if age <= Self.rise, through > jolt.peak {
                jolt.peak = through
                jolt.peakAt = now
            }
            jolt.sideways = max(jolt.sideways, sideways)
            self.jolt = jolt
            guard isQuiet, age >= Self.shortestRing else {
                if age > Self.longestRing { abandon() }
                return nil
            }
            self.jolt = nil
            quietAt = now
            tappedAt = jolt.peakAt
            let tap = YapBackbeatTap(
                at: jolt.peakAt, strength: jolt.peak, polarity: jolt.polarity, sideways: jolt.sideways / jolt.peak
            )
            guard tap.sideways <= tuning.sideways, tuning.polarity == nil || tuning.polarity == tap.polarity else { return nil }
            return tap
        }

        if isQuiet {
            quietAt = now
            let since = settlingSince ?? now
            settlingSince = since
            if now - since >= Self.settle { isUnsettled = false }
            return nil
        }
        settlingSince = nil
        guard through >= tuning.strength else {
            // On its way up, or a slow push. An edge that is knocked goes sideways alone.
            if sideways >= tuning.strength { isUnsettled = true }
            return nil
        }
        let isRinging = tappedAt.map { now - $0 < Self.refractory } ?? false
        guard !isUnsettled, !isRinging, let quietAt, now - quietAt <= Self.rise else {
            isUnsettled = true
            return nil
        }
        jolt = Jolt(began: now, peakAt: now, peak: through, polarity: z > 0 ? 1 : -1, sideways: sideways)
        return nil
    }

    private mutating func abandon() {
        jolt = nil
        isUnsettled = true
        settlingSince = nil
    }
}

/// Ten taps, and what they have in common.
public struct YapBackbeatCalibrator: Equatable, Sendable {
    public static let tapsNeeded = 10
    /// So many have to be alike, or it was no tapping.
    static let alikeNeeded = 7
    /// A tap is like the usual one when it is no harder than this many times it, and no softer.
    static let alikeFactor = 2.5

    public private(set) var taps: [YapBackbeatTap] = []
    public private(set) var grip: YapBackbeatGrip?
    /// The last ten were too different to learn from.
    public private(set) var hasFailed = false

    public init() {}

    public var progress: Double { grip == nil ? Double(taps.count) / Double(Self.tapsNeeded) : 1 }

    public mutating func take(_ tap: YapBackbeatTap) {
        guard grip == nil, tap.strength.isFinite, tap.strength > 0, tap.sideways.isFinite else { return }
        hasFailed = false
        taps.append(tap)
        guard taps.count >= Self.tapsNeeded else { return }
        let strengths = taps.map(\.strength).sorted()
        let usual = (strengths[strengths.count / 2 - 1] + strengths[strengths.count / 2]) / 2
        let alike = taps.filter { (usual / Self.alikeFactor...usual * Self.alikeFactor).contains($0.strength) }
        taps = []
        guard alike.count >= Self.alikeNeeded else {
            hasFailed = true
            return
        }
        let forward = alike.filter { $0.polarity > 0 }.count
        let agreed = alike.count * 4 / 5
        let polarity: Double? = forward >= agreed ? 1 : (alike.count - forward >= agreed ? -1 : nil)
        // A little more than the most sideways of the taps, but for one that slipped.
        let leaning = alike.map(\.sideways).sorted()
        grip = YapBackbeatGrip(strength: usual, polarity: polarity, sideways: leaning[leaning.count - 2] * 1.25)
    }

    public mutating func restart() { self = YapBackbeatCalibrator() }
}

/// Keeps what a key press does to the iPhone from being taken for a tap on its back. On the keyboard,
/// which knows when a finger landed.
///
/// A tap waits until it is known that no finger landed right after it either.
public struct YapBackbeatVeto: Equatable, Sendable {
    /// A finger that lands this close to a tap, before it or after, made it.
    public static let window: TimeInterval = 0.05
    /// One that took longer to get here is not a Space any more, but a surprise.
    public static let oldest: TimeInterval = 0.5

    private var touches: [TimeInterval] = []
    private var waiting: [TimeInterval] = []
    private var tappedAt: TimeInterval?

    public init() {}

    /// To the microsecond: the clock has been going for days, and is not exact beyond that.
    private static func isOne(_ a: TimeInterval, _ b: TimeInterval) -> Bool { abs(a - b) <= window + 1e-6 }

    public mutating func touched(at now: TimeInterval) {
        touches.removeAll { now - $0 > 1 || $0 > now }
        touches.append(now)
        waiting.removeAll { Self.isOne($0, now) }
    }

    /// - Returns: when to ask `due`, `nil` for a tap that is none.
    public mutating func tapped(at tap: TimeInterval, now: TimeInterval) -> TimeInterval? {
        guard tap.isFinite, (-0.02...Self.oldest).contains(now - tap),
              tappedAt.map({ abs(tap - $0) >= YapBackbeatDetector.refractory }) ?? true,
              !touches.contains(where: { Self.isOne($0, tap) }) else { return nil }
        tappedAt = tap
        waiting.append(tap)
        return tap + Self.window
    }

    /// How many Spaces there are to type now.
    public mutating func due(at now: TimeInterval) -> Int {
        let count = waiting.count
        waiting.removeAll { now > $0 && !Self.isOne(now, $0) }
        return count - waiting.count
    }

    public mutating func reset() { self = YapBackbeatVeto() }
}

/// Knock to Keep listens for two taps on the back as well.
public enum YapBackTapOwner: Equatable, Sendable {
    case backbeat, knockToKeep, nobody

    /// The keyboard is under the user's eyes, so the taps are its own.
    public static func owner(isBackbeatListening: Bool, isKnockWanted: Bool) -> YapBackTapOwner {
        isBackbeatListening ? .backbeat : (isKnockWanted ? .knockToKeep : .nobody)
    }
}
