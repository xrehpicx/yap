import CoreGraphics
import Foundation

/// What a drag from Delete or along Space looks like at one moment, whichever style draws it.
///
/// It is told what happened to the text and never decides it. In a private field, and for a
/// style that draws none, it is given no text and holds none.
public struct YapDragAnimationState: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Mode: String, Sendable {
        case deleteSweep
        case spaceSlide
    }

    /// A word a Delete drag took out.
    public struct DeletedWord: Equatable, Sendable {
        /// `nil` where text is not to be drawn.
        public var text: String?
        public var count: Int
        /// It took the end of a sentence with it.
        public var endsSentence: Bool
    }

    /// A word near the cursor, for a drag along Space.
    public struct NearWord: Equatable, Sendable {
        /// From the cursor to its first letter, in grapheme clusters. Negative before it.
        public var offset: Int
        public var count: Int
        public var text: String?
        public var endsSentence: Bool
    }

    /// How far a detent is felt.
    public enum Detent: Int, Comparable, Sendable {
        case character, word, sentence

        public static func < (first: Self, second: Self) -> Bool { first.rawValue < second.rawValue }

        public init(_ gear: YapHoldSpaceGear) {
            switch gear {
            case .character: self = .character
            case .word, .clause: self = .word
            case .sentence: self = .sentence
            }
        }
    }

    /// Words this far from the cursor are kept, in grapheme clusters.
    static let reach = 60

    /// `nil` when nothing is being dragged.
    public private(set) var mode: Mode?
    public private(set) var style = YapDragAnimationStyle.spool
    /// The words that are out, the first taken first.
    public private(set) var deleted: [DeletedWord] = []
    public private(set) var nearby: [NearWord] = []
    /// Grapheme clusters gone past since the drag began: taken out, or moved to the right.
    public private(set) var travel = 0
    /// Ends of words gone past, either way.
    public private(set) var wordDetents = 0
    /// The last step went over the end of a sentence. The drawing rests there for a moment.
    public private(set) var isAtSentenceSeam = false
    /// Where the thumb is across the keyboard, 0 to 1.
    public private(set) var thumb: CGFloat = 0.5

    public init() {}

    public var isActive: Bool { mode != nil }

    public mutating func begin(_ mode: Mode, style: YapDragAnimationStyle, thumb: CGFloat) {
        self = YapDragAnimationState()
        self.mode = mode
        self.style = style
        moveThumb(to: thumb)
    }

    public mutating func moveThumb(to position: CGFloat) {
        guard position.isFinite else { return }
        thumb = min(max(position, 0), 1)
    }

    public mutating func end() { self = YapDragAnimationState() }

    // MARK: Delete

    /// More went out, or came back.
    ///
    /// - Parameters:
    ///   - words: all that is out now, the one that went first in front.
    ///   - unit: what the step was. A character is only felt as a word where one word stops and
    ///     the next begins.
    @discardableResult
    public mutating func swept(to words: [String], by unit: YapDeleteScrubEngine.Unit) -> Detent {
        guard mode == .deleteSweep else { return .character }
        let before = (words: deleted, travel: travel)
        deleted = words.map { text in
            let end = text.last { !$0.isWhitespace || $0.isNewline }
            return DeletedWord(
                text: style.drawsText ? text : nil, count: text.count,
                endsSentence: end.map { $0.isNewline || YapTextClass.sentenceTerminators.contains($0) } ?? false
            )
        }
        travel = deleted.reduce(0) { $0 + $1.count }
        isAtSentenceSeam = false
        guard travel != before.travel, unit == .word || deleted.count != before.words.count else { return .character }
        wordDetents += 1
        let isGoingOut = travel > before.travel
        let endsSentence = (isGoingOut ? deleted : before.words).last?.endsSentence ?? false
        isAtSentenceSeam = isGoingOut && endsSentence
        return endsSentence ? .sentence : .word
    }

    // MARK: Space

    /// The text round the cursor. A private field's comes as `.hidden`, and shows as ticks alone.
    public mutating func setNearby(_ snapshot: YapHoldSpaceSnapshot) {
        guard mode == .spaceSlide else { return }
        let before = (snapshot.before ?? "").suffix(Self.reach)
        let units = YapHoldSpaceUnits(before: before, after: String((snapshot.after ?? "").prefix(Self.reach)))
        let caret = before.count
        nearby = units.words.map { word in
            NearWord(
                offset: word.lowerBound - caret, count: word.count,
                text: style.drawsText ? units.text(in: word) : nil,
                endsSentence: word.upperBound < units.characters.count
                    && YapTextClass.sentenceTerminators.contains(units.characters[word.upperBound])
            )
        }
    }

    /// The cursor moved, to the right for a positive count. Call it before `setNearby`.
    @discardableResult
    public mutating func slid(by count: Int, crossing gear: YapHoldSpaceGear? = nil) -> Detent {
        guard mode == .spaceSlide, count != 0 else { return .character }
        let detent = gear.map(Detent.init) ?? crossed(by: count)
        travel += count
        if detent > .character { wordDetents += 1 }
        isAtSentenceSeam = detent == .sentence
        return detent
    }

    private func crossed(by count: Int) -> Detent {
        let low = min(0, count), high = max(0, count)
        let ends = nearby.filter { $0.offset + $0.count > low && $0.offset + $0.count <= high }
        return ends.contains(where: \.endsSentence) ? .sentence : ends.isEmpty ? .character : .word
    }

    public var redactedSummary: String {
        "YapDragAnimationState(\(mode?.rawValue ?? "idle"), \(style.rawValue), \(deleted.count) words out)"
    }
}
