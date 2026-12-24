import Foundation

// Focusing by hand: who has the lens, the camera or the user, and what the wheel under a finger does to
// it. iOS counts a lens from 0, as near as it goes, to 1, as far as it goes, and gives the way between no
// unit. So neither does Yap: it says Near and Far.

public enum YapFocusMode: String, CaseIterable, Sendable {
    /// The camera focuses by itself.
    case auto = "AF"
    /// The lens stays where the user put it.
    case manual = "MF"
}

/// Who has the lens. Each change says what the camera is to be told, and nothing when that is nothing.
public struct YapFocusControl: Equatable, Sendable {
    public enum Command: Equatable, Sendable {
        case auto
        case lock(Float)
    }

    public private(set) var mode = YapFocusMode.auto
    /// Where the user has the lens. Only means something in `manual`.
    public private(set) var position = YapFocusScale.middle

    public init() {}

    public var isManual: Bool { mode == .manual }

    /// The key: from the camera to the user, beginning where the camera had the lens, and back.
    ///
    /// - Parameter isAvailable: this camera can be told where to put its lens.
    /// - Parameter lens: where the lens is now. `nil` when nobody knows.
    public mutating func toggle(isAvailable: Bool, lens: Double?) -> Command? {
        guard !isManual else { return release() }
        guard isAvailable else { return nil }
        mode = .manual
        position = YapFocusScale.clamped(lens ?? YapFocusScale.middle)
        return .lock(Float(position))
    }

    /// The wheel. Not while the camera has the lens, and not for less than the lens can do.
    public mutating func turn(to wanted: Double) -> Command? {
        guard isManual, wanted.isFinite else { return nil }
        let next = YapFocusScale.clamped(wanted)
        let isAtEnd = (next == 0 || next == 1) && next != position
        guard abs(next - position) >= YapFocusScale.smallestStep || isAtEnd else { return nil }
        position = next
        return .lock(Float(next))
    }

    /// The camera has the lens again.
    public mutating func release() -> Command? {
        guard isManual else { return nil }
        self = YapFocusControl()
        return .auto
    }

    /// The camera was away and is back, and may have forgotten. `nil` when it was to focus by itself.
    public var reminder: Command? { isManual ? .lock(Float(position)) : nil }
}

public enum YapFocusScale {
    public static let middle = 0.5
    /// Less than this is not seen in the picture.
    public static let smallestStep = 0.001
    /// The finger's way from Near to Far, in points: longer than the wheel, so that it is precise.
    public static let throwLength = 640.0
    /// The marks on the wheel, each with a click.
    public static let marks = 50
    /// What VoiceOver moves it by.
    public static let spokenStep = 0.05

    /// iOS ends Yap for a lens position that is not from 0 to 1.
    public static func clamped(_ position: Double) -> Double {
        guard position.isFinite else { return middle }
        return min(1, max(0, position))
    }

    /// Where the lens goes for a finger that has moved this far to the right. The wheel goes with the finger
    /// under a needle that stands still, so to the left is further away.
    public static func position(from start: Double, draggedBy points: Double) -> Double {
        guard points.isFinite else { return clamped(start) }
        return clamped(clamped(start) - points / throwLength)
    }

    /// The mark under the needle.
    public static func mark(at position: Double) -> Int { Int((clamped(position) * Double(marks)).rounded()) }

    /// How far mark `index` is to the right of the needle, in points.
    public static func offset(ofMark index: Int, at position: Double) -> Double {
        (Double(index) / Double(marks) - clamped(position)) * throwLength
    }

    public static func spoken(_ position: Double) -> String {
        switch Int((clamped(position) * 100).rounded()) {
        case 0: return "Nearest"
        case 100: return "Farthest"
        case let percent: return "\(percent) percent to far"
        }
    }
}
