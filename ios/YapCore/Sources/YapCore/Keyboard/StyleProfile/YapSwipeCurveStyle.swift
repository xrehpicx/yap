import Foundation

/// How this user's finger draws words, for the swipe decoder: how much they round corners
/// off, and whether they lift before the last key.
///
/// It is learned from corrections only: the word the swipe was read as, against the one the
/// user wanted. Both numbers stay in a narrow range whatever is fed in, so a run of odd
/// corrections can never make swiping worse than a little off.
public struct YapSwipeCurveStyle: Codable, Equatable, Hashable, Sendable {
    public static let cornerCutRange: ClosedRange<Double> = 0.85...1.35
    public static let earlyLiftEndRange: ClosedRange<Double> = 0.65...1.15
    public static let neutral = YapSwipeCurveStyle()

    /// How far a path may cut inside a word's corners, against the ordinary 1. Higher
    /// forgives more. Multiply the decoder's tolerance for corners by it, or divide the
    /// cost of them.
    public private(set) var cornerCutTolerance: Double
    /// How much the end of a path has to be on the word's last key, against the ordinary 1.
    /// Lower forgives a finger that lifted early. Multiply the cost of the end by it.
    public private(set) var earlyLiftEndTolerance: Double

    public init(cornerCutTolerance: Double = 1, earlyLiftEndTolerance: Double = 1) {
        self.cornerCutTolerance = Self.clamped(cornerCutTolerance, to: Self.cornerCutRange)
        self.earlyLiftEndTolerance = Self.clamped(earlyLiftEndTolerance, to: Self.earlyLiftEndRange)
    }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        self.init(
            cornerCutTolerance: container?.yapDouble(.cornerCutTolerance) ?? 1,
            earlyLiftEndTolerance: container?.yapDouble(.earlyLiftEndTolerance) ?? 1
        )
    }

    private enum CodingKeys: String, CodingKey {
        case cornerCutTolerance = "corner"
        case earlyLiftEndTolerance = "lift"
    }

    /// Not a number, and infinity, are the ordinary 1. Kept to ten-thousandths.
    private static func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return 1 }
        return (min(max(value, range.lowerBound), range.upperBound) * 10_000).rounded() / 10_000
    }

    // MARK: Learning

    /// How much of the way to its limit one correction moves a number.
    static let step = 0.12
    /// How much more, in radians, a word has to turn than another to count as curvier.
    static let curvatureMargin = 0.35
    static let earlyLiftSuffixes = ["ing", "ed", "ly", "er"]

    /// Learns from one correction. Returns whether anything changed: a pair that says
    /// nothing about corners or endings changes nothing.
    ///
    /// The curvatures are the total turning of each word's path in radians, when the caller
    /// has measured them on the deck. Left out, or not finite, they are worked out on a
    /// plain QWERTY.
    @discardableResult
    public mutating func learn(
        intended: String, misdecoded: String,
        intendedCurvature: Double? = nil, misdecodedCurvature: Double? = nil
    ) -> Bool {
        guard let intended = YapStyleText.word(intended), let misdecoded = YapStyleText.word(misdecoded),
              intended != misdecoded
        else { return false }
        let before = self

        let wanted = Self.usable(intendedCurvature) ?? Self.curvature(of: intended)
        let read = Self.usable(misdecodedCurvature) ?? Self.curvature(of: misdecoded)
        if wanted > read + Self.curvatureMargin {
            // The corners were there in the word and not in the path: they had been cut.
            move(\.cornerCutTolerance, to: Self.cornerCutRange.upperBound, in: Self.cornerCutRange)
        } else if read > wanted + Self.curvatureMargin {
            move(\.cornerCutTolerance, to: Self.cornerCutRange.lowerBound, in: Self.cornerCutRange)
        }

        let wantedEnding = Self.suffix(of: intended)
        let readEnding = Self.suffix(of: misdecoded)
        if wantedEnding != nil, wantedEnding != readEnding {
            move(\.earlyLiftEndTolerance, to: Self.earlyLiftEndRange.lowerBound, in: Self.earlyLiftEndRange)
        } else if wantedEnding == nil, readEnding != nil {
            // An ending was read into a word that has none: the end was forgiven too much.
            move(\.earlyLiftEndTolerance, to: Self.earlyLiftEndRange.upperBound, in: Self.earlyLiftEndRange)
        }
        return self != before
    }

    private mutating func move(
        _ path: WritableKeyPath<YapSwipeCurveStyle, Double>, to limit: Double, in range: ClosedRange<Double>
    ) {
        self[keyPath: path] = Self.clamped(self[keyPath: path] + (limit - self[keyPath: path]) * Self.step, to: range)
    }

    private static func usable(_ curvature: Double?) -> Double? {
        guard let curvature, curvature.isFinite, curvature >= 0 else { return nil }
        return curvature
    }

    /// The ending a finger tends to lift early on. "king" and "red" have none: the letters
    /// are the word.
    static func suffix(of word: String) -> String? {
        earlyLiftSuffixes.first { word.hasSuffix($0) && word.count >= $0.count + 2 }
    }

    /// How much the straight path through a word's keys turns in all, in radians.
    static func curvature(of word: String) -> Double {
        var points: [(x: Double, y: Double)] = []
        for character in word {
            guard let ascii = character.asciiValue, let key = keys[ascii] else { continue }
            if let last = points.last, last == key { continue }
            points.append(key)
        }
        guard points.count > 2 else { return 0 }
        var total = 0.0
        for index in 1..<(points.count - 1) {
            let (a, b, c) = (points[index - 1], points[index], points[index + 1])
            let into = atan2(b.y - a.y, b.x - a.x)
            let out = atan2(c.y - b.y, c.x - b.x)
            let turn = abs(out - into)
            total += min(turn, 2 * Double.pi - turn)
        }
        return total
    }

    private static let keys: [UInt8: (x: Double, y: Double)] = {
        var keys: [UInt8: (x: Double, y: Double)] = [:]
        for (row, line) in [("qwertyuiop", 0.0), ("asdfghjkl", 0.5), ("zxcvbnm", 1.5)].enumerated() {
            for (column, ascii) in line.0.utf8.enumerated() {
                keys[ascii] = (Double(column) + line.1, Double(row))
            }
        }
        return keys
    }()
}
