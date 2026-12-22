import CoreGraphics
import Foundation

/// What a letter types when it is flicked down, as on the iPad.
public enum YapKeyFlickMap {
    /// `q` to `p`: the numbers. `a` to `l` and `z` to `m`: symbols.
    private static let symbols: [String: String] = {
        let rows = [("qwertyuiop", "1234567890"), ("asdfghjkl", "@#$&*()'\""), ("zxcvbnm", "!?/:;-+")]
        var map: [String: String] = [:]
        for (letters, outputs) in rows {
            for (letter, output) in zip(letters, outputs) { map[String(letter)] = String(output) }
        }
        return map
    }()

    /// `nil` for a key that has none. A capital has the same as its letter.
    public static func symbol(for output: String) -> String? {
        symbols[output] ?? symbols[output.lowercased()]
    }

    public static func symbol(for key: YapKeySpec) -> String? {
        key.isLetter ? key.output.flatMap(symbol(for:)) : nil
    }
}

/// Whether a finger is flicking a key down.
///
/// With glide typing on, a finger that leaves a key sideways is spelling a word, and one
/// that goes straight down may be spelling "ax" or "ol". So the finger has to go down
/// within 35 degrees of straight, and once it has strayed from that it is never a flick
/// again; and it has to stop short of the next row of keys.
public struct YapKeyFlickRecognizer: Equatable, Sendable {
    /// Points down before a flick counts.
    public static let minimumTravel: CGFloat = 18
    public static let maximumAngleDegrees: CGFloat = 35
    /// A finger settling on a key moves this much any way it likes.
    public static let slop: CGFloat = 6
    private static let maximumSlope = tan(maximumAngleDegrees * .pi / 180)

    public enum Phase: Equatable, Sendable {
        /// Not far enough to tell. `progress` runs from 0 to 1, for the key's second
        /// character to come forward with.
        case tracking(progress: CGFloat)
        /// A flick, if the finger lifts now.
        case recognized
        /// Something else: a glide, a slide, or a drag to another row.
        case failed
    }

    public let origin: CGPoint
    /// How far down the finger may go and still be on this key.
    public let maximumTravel: CGFloat
    public private(set) var phase: Phase = .tracking(progress: 0)

    /// - Parameter maximumTravel: `YapKeyboardMetrics.keyHeight + rowGap`, from one row to
    ///   the next, is a good one with glide typing on. No limit unless given.
    public init(origin: CGPoint, maximumTravel: CGFloat = .infinity) {
        self.origin = origin
        self.maximumTravel = maximumTravel.isNaN ? .infinity : max(maximumTravel, Self.minimumTravel)
    }

    /// The finger is at `point`. Give it every point there is, not only the last: a path
    /// that went sideways first is what tells a glide from a flick.
    @discardableResult
    public mutating func move(to point: CGPoint) -> Phase {
        guard phase != .failed else { return phase }
        let dx = point.x - origin.x
        let dy = point.y - origin.y
        guard dx.isFinite, dy.isFinite else { return phase }
        if (dx * dx + dy * dy).squareRoot() <= Self.slop {
            phase = .tracking(progress: 0)
        } else if !Self.isStraightDown(dx: dx, dy: dy) || dy > maximumTravel {
            phase = .failed
        } else if dy >= Self.minimumTravel {
            phase = .recognized
        } else {
            phase = .tracking(progress: dy / Self.minimumTravel)
        }
        return phase
    }

    /// Whether going from a key by `dx`, `dy` is a flick down: 18 points or more, within 35
    /// degrees of straight down. `dy` grows downward, as in a view.
    public static func isFlickDown(dx: CGFloat, dy: CGFloat) -> Bool {
        dx.isFinite && dy.isFinite && dy >= minimumTravel && isStraightDown(dx: dx, dy: dy)
    }

    private static func isStraightDown(dx: CGFloat, dy: CGFloat) -> Bool {
        dy > 0 && abs(dx) <= dy * maximumSlope
    }
}
