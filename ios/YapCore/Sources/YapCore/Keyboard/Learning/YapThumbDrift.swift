import CoreGraphics
import Foundation

/// How far from the middle of a key a thumb lands, in key widths. Right and down are positive.
public struct YapThumbDrift: Equatable, Sendable {
    public var dx: Double
    public var dy: Double

    public static let zero = YapThumbDrift(dx: 0, dy: 0)

    public init(dx: Double, dy: Double) {
        self.dx = dx
        self.dy = dy
    }

    /// Where `point` landed on `key`, measured from the middle of the keycap as it is
    /// drawn. Never measure from an adapted centre: the drift would then feed on itself.
    /// `nil` on a deck with no letters.
    public init?(touch point: CGPoint, on key: YapKeySpec, in snapshot: YapKeyLayoutSnapshot) {
        guard let pitch = snapshot.letterPitch.map(Double.init) else { return nil }
        dx = Double(point.x - key.visualFrame.midX) / pitch
        dy = Double(point.y - key.visualFrame.midY) / pitch
    }

    var isFinite: Bool { dx.isFinite && dy.isFinite }
}

/// Where this user's thumbs land on each letter: a running average for `a` to `z`.
///
/// Every part of it is bounded. One touch moves the average by a twentieth of its distance,
/// a touch too far off to have been aimed at the key is ignored, and no letter moves
/// further than a quarter of a key, so nothing typed can put a key out of reach.
public struct YapThumbDriftProfile: Equatable, Sendable {
    /// The furthest a letter's centre is ever moved, in key widths.
    public static let limit = 0.25
    /// How much of the way to a new touch the average moves.
    public static let smoothing = 0.05
    /// A touch further out than this, in key widths, was not aimed at the key.
    public static let outlierDistance = 0.75

    /// `dx` for `a` to `z`, then `dy`.
    private(set) var values: [Float]

    public static let neutral = YapThumbDriftProfile()

    public init() {
        values = [Float](repeating: 0, count: 52)
    }

    /// Rebuilds a profile read from disk, held to the limits whatever the file says.
    init?(values: [Float]) {
        guard values.count == 52, values.allSatisfy(\.isFinite) else { return nil }
        let limit = Float(Self.limit)
        self.values = values.map { min(max($0, -limit), limit) }
    }

    public var isNeutral: Bool { values.allSatisfy { $0 == 0 } }

    /// The drift of a letter, either case. Zero for anything that is not `a` to `z`.
    public func drift(for letter: Character) -> YapThumbDrift {
        guard let index = YapEnglishLetterModel.index(of: letter) else { return .zero }
        return drift(at: index)
    }

    func drift(at index: Int) -> YapThumbDrift {
        YapThumbDrift(dx: Double(values[index]), dy: Double(values[index + 26]))
    }

    /// Takes in one touch. Returns whether it counted.
    @discardableResult
    public mutating func record(_ touch: YapThumbDrift, for letter: Character) -> Bool {
        guard let index = YapEnglishLetterModel.index(of: letter), touch.isFinite,
              abs(touch.dx) <= Self.outlierDistance, abs(touch.dy) <= Self.outlierDistance
        else { return false }
        values[index] = Self.moved(values[index], toward: touch.dx)
        values[index + 26] = Self.moved(values[index + 26], toward: touch.dy)
        return true
    }

    private static func moved(_ value: Float, toward touch: Double) -> Float {
        let next = Double(value) + smoothing * (touch - Double(value))
        return Float(min(max(next, -limit), limit))
    }
}

extension YapKeyLayoutSnapshot {
    /// From the middle of `q` to the middle of `w`: one key width, as the glide decoder
    /// measures it. `nil` where the two are not on the deck.
    var letterPitch: CGFloat? {
        var q: CGFloat?
        var w: CGFloat?
        for index in letterKeyIndices {
            if keys[index].output == "q" { q = keys[index].visualFrame.midX }
            if keys[index].output == "w" { w = keys[index].visualFrame.midX }
            if let q, let w { return w - q > 1 ? w - q : nil }
        }
        return nil
    }
}

extension YapGlideKeyboardGeometry {
    /// The same keys, each centre moved to where this user's thumb takes it.
    public func adapted(by profile: YapThumbDriftProfile) -> YapGlideKeyboardGeometry {
        guard !profile.isNeutral else { return self }
        let moved = centers.enumerated().map { index, center in
            let drift = profile.drift(at: index)
            return CGPoint(
                x: center.x + CGFloat(drift.dx) * keyPitch, y: center.y + CGFloat(drift.dy) * keyPitch
            )
        }
        return YapGlideKeyboardGeometry(centers: moved, keyPitch: keyPitch)
    }
}
