import Foundation

// The Deck is the Meter: the needle, the lamps and the clip light of a recorder, worked out
// one frame at a time.
//
// Every movement is worked out from the time since the last frame, so the needle is in the
// same place at 60 frames a second as at 120. The meter is a handful of numbers: a frame
// allocates nothing.

/// How loud it is in one word, for a meter that is not to move.
public enum YapMeterReadout: Int, Equatable, Sendable, CaseIterable {
    case quiet
    case low
    case good
    case loud

    /// Where the needle stands for it.
    public var position: Double {
        switch self {
        case .quiet: return 0
        case .low: return 0.3
        case .good: return 0.6
        case .loud: return 0.9
        }
    }

    init(position: Double) {
        if position < 0.08 {
            self = .quiet
        } else if position < 0.45 {
            self = .low
        } else if position < 0.8 {
            self = .good
        } else {
            self = .loud
        }
    }
}

public enum YapMeterLamp: Equatable, Sendable {
    case off
    case green
    case amber
    case red
}

/// What to draw.
public struct YapMeterFrame: Equatable, Sendable {
    /// Where the needle is, 0 to 1.
    public let position: Double
    /// The loudest of the last moments, 0 to 1. `nil` when nothing is to move.
    public let peakPosition: Double?
    public let segmentCount: Int
    /// How many lamps are lit, from the first.
    public let litSegments: Int
    /// The one lamp above them that marks the peak.
    public let peakSegment: Int?
    /// The clip light is on.
    public let isClipping: Bool
    /// What the bottom of the scale stands for, in decibels below full scale.
    public let bottomDecibels: Double
    public let readout: YapMeterReadout

    /// The needle of a round meter, in degrees clockwise from twelve o'clock.
    public var needleDegrees: Double { -50 + 100 * position }

    /// How lamp `index` is lit. One that is not on the meter is off.
    public func lamp(at index: Int) -> YapMeterLamp {
        guard index >= 0, index < segmentCount, index < litSegments || index == peakSegment else { return .off }
        let decibels = bottomDecibels * (1 - Double(index) / Double(segmentCount))
        if decibels >= YapAnalogMeter.redDecibels { return .red }
        return decibels >= YapAnalogMeter.amberDecibels ? .amber : .green
    }
}

public struct YapAnalogMeter: Equatable, Sendable {
    /// How the needle moves. A time that is not a number, or is below zero, is the standard one.
    public struct Ballistics: Equatable, Sendable {
        /// How long the needle takes for about two thirds of the way up.
        public let attackSeconds: Double
        /// And down.
        public let releaseSeconds: Double
        /// How long the peak stays before it falls.
        public let peakHoldSeconds: Double
        /// How much of the scale the peak falls in a second.
        public let peakFallPerSecond: Double
        /// How long the clip light stays on after the last clip.
        public let clipHoldSeconds: Double

        public static let standard = Ballistics()

        public init(
            attackSeconds: Double = 0.045,
            releaseSeconds: Double = 0.24,
            peakHoldSeconds: Double = 1.2,
            peakFallPerSecond: Double = 0.6,
            clipHoldSeconds: Double = 3
        ) {
            func usable(_ value: Double, or standard: Double) -> Double {
                value.isFinite && value >= 0 ? min(value, 60) : standard
            }
            self.attackSeconds = usable(attackSeconds, or: 0.045)
            self.releaseSeconds = usable(releaseSeconds, or: 0.24)
            self.peakHoldSeconds = usable(peakHoldSeconds, or: 1.2)
            self.peakFallPerSecond = usable(peakFallPerSecond, or: 0.6)
            self.clipHoldSeconds = usable(clipHoldSeconds, or: 3)
        }
    }

    public static let segmentCounts = 1...128
    /// As good as full scale: about -0.1 dB.
    public static let clipLevel = 0.989

    static let redDecibels = -6.0
    static let amberDecibels = -14.0
    private static let silenceDecibels = -90.0
    /// The bottom of the scale is this far above the room, and between these two.
    private static let roomMargin = 6.0
    private static let lowestBottom = -60.0
    private static let highestBottom = -34.0
    /// Louder than this is no quiet room, and nothing is learned from it.
    private static let loudestRoom = -40.0
    private static let roomSeconds = 1.5
    /// A readout that does not move changes no more often than this.
    private static let readoutSeconds = 1.0
    /// After this long every part of the meter has come to rest.
    private static let longestStep = 600.0
    /// How far past the middle between two lamps the needle goes before the next is lit, so
    /// that a needle standing still does not make one flicker.
    private static let lampStickiness = 0.15

    public let ballistics: Ballistics
    public let segmentCount: Int

    private var lastTime: Double?
    private var position = 0.0
    private var peak = 0.0
    private var peakAge = 0.0
    private var clipRemaining = 0.0
    private var roomDecibels = lowestBottom - roomMargin
    private var litSegments = 0
    private var readout = YapMeterReadout.quiet
    private var readoutAge = readoutSeconds

    public init(segmentCount: Int = 14, ballistics: Ballistics = .standard) {
        self.segmentCount = min(max(segmentCount, Self.segmentCounts.lowerBound), Self.segmentCounts.upperBound)
        self.ballistics = ballistics
    }

    /// Puts out the clip light, as pressing it does.
    public mutating func clearClip() {
        clipRemaining = 0
    }

    /// The next frame.
    ///
    /// - Parameters:
    ///   - level: how loud it is, 0 to 1 of full scale. One that is not a number is silence.
    ///   - peak: the loudest single sample since the last frame, when that is known.
    ///   - now: seconds on a clock that only goes forward. When it goes back all the same,
    ///     nothing moves for that frame.
    ///   - reducedMotion: show the readout, which stands still, and not the needle.
    public mutating func advance(
        level: Double,
        peak samplePeak: Double? = nil,
        at now: TimeInterval,
        reducedMotion: Bool = false
    ) -> YapMeterFrame {
        let elapsed = step(to: now)
        let amplitude = Self.amplitude(level)
        let loudest = max(amplitude, samplePeak.map(Self.amplitude) ?? 0)

        if level.isFinite, amplitude > 0 { learnRoom(Self.decibels(amplitude), elapsed: elapsed) }
        let bottom = min(max(roomDecibels + Self.roomMargin, Self.lowestBottom), Self.highestBottom)

        let target = Self.scale(amplitude, bottom: bottom)
        let time = target > position ? ballistics.attackSeconds : ballistics.releaseSeconds
        position = time > 0 ? target + (position - target) * exp(-elapsed / time) : target
        position = min(max(position, 0), 1)

        movePeak(to: Self.scale(loudest, bottom: bottom), elapsed: elapsed)

        clipRemaining = max(0, clipRemaining - elapsed)
        if loudest >= Self.clipLevel { clipRemaining = ballistics.clipHoldSeconds }

        readoutAge += elapsed
        if readoutAge >= Self.readoutSeconds {
            let next = YapMeterReadout(position: position)
            if next != readout {
                readout = next
                readoutAge = 0
            } else {
                readoutAge = Self.readoutSeconds
            }
        }
        return frame(bottom: bottom, reducedMotion: reducedMotion)
    }

    private mutating func frame(bottom: Double, reducedMotion: Bool) -> YapMeterFrame {
        let count = Double(segmentCount)
        let shown = reducedMotion ? readout.position : position
        if reducedMotion {
            litSegments = Int((shown * count).rounded())
        } else if abs(shown * count - Double(litSegments)) > 0.5 + Self.lampStickiness {
            litSegments = Int((shown * count).rounded())
        }
        // The last lamp that was lit when it was that loud. With the needle up there it is one
        // of those that are lit anyway.
        let lamp = Int((peak * count).rounded()) - 1
        return YapMeterFrame(
            position: shown,
            peakPosition: reducedMotion ? nil : peak,
            segmentCount: segmentCount,
            litSegments: litSegments,
            peakSegment: !reducedMotion && lamp >= litSegments ? lamp : nil,
            isClipping: clipRemaining > 0,
            bottomDecibels: bottom,
            readout: readout
        )
    }

    private mutating func step(to now: Double) -> Double {
        guard now.isFinite else { return 0 }
        defer { lastTime = now }
        guard let lastTime else { return 0 }
        return min(max(now - lastTime, 0), Self.longestStep)
    }

    private mutating func learnRoom(_ decibels: Double, elapsed: Double) {
        guard decibels <= Self.loudestRoom else { return }
        roomDecibels += (decibels - roomDecibels) * (1 - exp(-elapsed / Self.roomSeconds))
    }

    private mutating func movePeak(to target: Double, elapsed: Double) {
        peakAge = min(peakAge + elapsed, ballistics.peakHoldSeconds + Self.longestStep)
        // Only the part of the frame after the hold ran out is spent falling.
        let falling = min(elapsed, max(0, peakAge - ballistics.peakHoldSeconds))
        peak = max(0, peak - falling * ballistics.peakFallPerSecond)
        let highest = max(target, position)
        if highest >= peak {
            peak = highest
            peakAge = 0
        }
    }

    private static func amplitude(_ level: Double) -> Double {
        level.isFinite ? min(abs(level), 1) : 0
    }

    private static func decibels(_ amplitude: Double) -> Double {
        amplitude > 0 ? max(silenceDecibels, 20 * log10(amplitude)) : silenceDecibels
    }

    private static func scale(_ amplitude: Double, bottom: Double) -> Double {
        min(max(1 - decibels(amplitude) / bottom, 0), 1)
    }
}
