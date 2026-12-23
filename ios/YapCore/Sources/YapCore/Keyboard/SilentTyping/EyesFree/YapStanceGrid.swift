import CoreGraphics
import Foundation

/// The Reply Pad's nine places: from No to Yes across, and from Brief to Warm upward.
public struct YapStanceCell: Hashable, Sendable, CaseIterable, Identifiable {
    public enum Answer: Int, CaseIterable, Sendable {
        case no, open, yes
    }

    public enum Tone: Int, CaseIterable, Sendable {
        case brief, plain, warm
    }

    public var answer: Answer
    public var tone: Tone

    public static let center = YapStanceCell(.open, .plain)

    /// As they are read: the warm row is at the top.
    public static let allCases = Tone.allCases.reversed().flatMap { tone in Answer.allCases.map { YapStanceCell($0, tone) } }

    public init(_ answer: Answer, _ tone: Tone) {
        self.answer = answer
        self.tone = tone
    }

    /// The middle of the place, which `YapDraftTasks` words the prompt by.
    public var stance: YapReplyStance {
        YapReplyStance(agreement: Double(answer.rawValue - 1), warmth: Double(tone.rawValue - 1))
    }

    public init(_ stance: YapReplyStance) {
        // The same thirds as the prompt has.
        func third(_ value: Double) -> Int { value < -1.0 / 3 ? 0 : (value <= 1.0 / 3 ? 1 : 2) }
        self.init(Answer(rawValue: third(stance.agreement)) ?? .open, Tone(rawValue: third(stance.warmth)) ?? .plain)
    }

    public var id: Int { tone.rawValue * 3 + answer.rawValue }

    /// "Yes, Warm".
    public var title: String { title(isShort: false) }

    /// - Parameter isShort: "Yes" for "Yes, Plain", and "Warm" for "Maybe, Warm": as the pad names its ends.
    public func title(isShort: Bool) -> String {
        let answers = ["No", "Maybe", "Yes"], tones = ["Brief", "Plain", "Warm"]
        if isShort, tone == .plain { return answers[answer.rawValue] }
        if isShort, answer == .open { return tones[tone.rawValue] }
        return "\(answers[answer.rawValue]), \(tones[tone.rawValue])"
    }

    /// One step on, and no further than the edge.
    public func moved(answer: Int = 0, tone: Int = 0) -> YapStanceCell {
        YapStanceCell(
            Answer(rawValue: min(max(self.answer.rawValue + answer, 0), 2)) ?? self.answer,
            Tone(rawValue: min(max(self.tone.rawValue + tone, 0), 2)) ?? self.tone
        )
    }
}

/// Where a finger is on the pad, and which place that is. A finger that rests on a line does not
/// flicker between two: it has to go a little way into the next.
public struct YapStanceGrid: Equatable, Sendable {
    /// How far past a line, as a part of one place.
    static let hysteresis: CGFloat = 0.12

    public private(set) var cell = YapStanceCell.center

    public init(cell: YapStanceCell = .center) {
        self.cell = cell
    }

    /// Returns whether it is another place now.
    @discardableResult
    public mutating func steer(to point: CGPoint, in size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0, point.x.isFinite, point.y.isFinite else { return false }
        let next = YapStanceCell(
            .init(rawValue: Self.place(point.x / size.width * 3, from: cell.answer.rawValue)) ?? cell.answer,
            // `y` grows downward, and warmth upward.
            .init(rawValue: Self.place(3 - point.y / size.height * 3, from: cell.tone.rawValue)) ?? cell.tone
        )
        guard next != cell else { return false }
        cell = next
        return true
    }

    private static func place(_ position: CGFloat, from current: Int) -> Int {
        let low = CGFloat(current) - hysteresis, high = CGFloat(current + 1) + hysteresis
        if position >= low, position <= high { return current }
        return Int(min(max(position, 0), 2.999))
    }
}
