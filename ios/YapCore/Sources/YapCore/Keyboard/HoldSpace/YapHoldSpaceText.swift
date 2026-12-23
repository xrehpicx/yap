import CoreGraphics
import Foundation

// The text a finger on Space moves through, cut into the units each gear moves by.

/// How far one step of the finger goes. The higher over Space the finger is, the further.
public enum YapHoldSpaceGear: Int, CaseIterable, Comparable, Sendable {
    /// On Space's own row.
    case character
    case word
    case clause
    case sentence

    public static func < (first: Self, second: Self) -> Bool { first.rawValue < second.rawValue }

    public var title: String {
        switch self {
        case .character: return "Char"
        case .word: return "Word"
        case .clause: return "Clause"
        case .sentence: return "Sentence"
        }
    }

    /// Points along Space for one step.
    public var pointsPerStep: CGFloat {
        switch self {
        case .character: return CGFloat(YapTrackpadEngine.slidePointsPerCharacter)
        case .word: return 24
        case .clause: return 40
        case .sentence: return 56
        }
    }
}

/// Where the gears change over Space, in the keyboard's points. `y` grows downward.
public struct YapHoldSpaceBands: Equatable, Sendable {
    /// Over this a finger that carries a word drops it out of the text.
    public var deckTop: CGFloat
    /// Under this the finger is on Space's row.
    public var spaceTop: CGFloat
    /// How far past an edge a finger goes before the gear changes.
    static let hysteresis: CGFloat = 6

    public init(deckTop: CGFloat, spaceTop: CGFloat) {
        self.deckTop = deckTop
        self.spaceTop = max(spaceTop, deckTop + 3)
    }

    public init(snapshot: YapKeyLayoutSnapshot) {
        self.init(deckTop: snapshot.deckTop, spaceTop: snapshot.key(.space)?.hitFrame.minY ?? snapshot.deckBottom)
    }

    /// The rows between the top and Space are three bands, whatever number of them there is.
    public func gear(atY y: CGFloat) -> YapHoldSpaceGear {
        guard y < spaceTop else { return .character }
        let band = (spaceTop - deckTop) / 3
        if y >= spaceTop - band { return .word }
        return y >= spaceTop - 2 * band ? .clause : .sentence
    }

    /// The same for a finger already in `current`, which it keeps until it is well out of it.
    public func gear(atY y: CGFloat, from current: YapHoldSpaceGear) -> YapHoldSpaceGear {
        let next = gear(atY: y)
        guard next != current else { return current }
        let settled = gear(atY: next > current ? y + Self.hysteresis : y - Self.hysteresis)
        return next > current ? max(settled, current) : min(settled, current)
    }
}

/// A stretch of text cut into words, clauses and sentences. Offsets are in grapheme clusters.
struct YapHoldSpaceUnits: Equatable, Sendable {
    let characters: [Character]
    private(set) var words: [Range<Int>] = []
    private(set) var clauses: [Range<Int>] = []
    private(set) var sentences: [Range<Int>] = []

    /// Where a clause begins without a mark before it.
    static let conjunctions: Set<String> = [
        "and", "but", "or", "nor", "yet", "so", "because", "although", "though", "while", "whereas",
        "unless", "until", "since", "if", "when"
    ]
    private static let clauseMarks: Set<Character> = [",", ";", ":"]
    /// Goes with the mark before it.
    private static let trailingMarks: Set<Character> = [",", ";", ":", ".", "!", "?", "…", ")"]

    /// The text on either side of the cursor.
    init(before: some StringProtocol, after: some StringProtocol) {
        self.init(Array(before) + Array(after))
    }

    init(_ characters: [Character] = []) {
        self.characters = characters
        words = findWords()
        sentences = findSentences()
        clauses = sentences.flatMap(findClauses)
    }

    func text(in range: Range<Int>) -> String { String(characters[range]) }

    func units(for gear: YapHoldSpaceGear) -> [Range<Int>] {
        switch gear {
        case .character: return characters.indices.map { $0..<$0 + 1 }
        case .word: return words
        case .clause: return clauses
        case .sentence: return sentences
        }
    }

    // MARK: Moving

    /// Where the cursor stops next, going one step: at the end of a unit, or of the text.
    func stop(from caret: Int, toward direction: Int, gear: YapHoldSpaceGear) -> Int? {
        if direction > 0 {
            guard caret < characters.count else { return nil }
            guard gear != .character else { return caret + 1 }
            return units(for: gear).first { $0.upperBound > caret }?.upperBound ?? characters.count
        }
        guard caret > 0 else { return nil }
        guard gear != .character else { return caret - 1 }
        return units(for: gear).last { $0.upperBound < caret }?.upperBound ?? 0
    }

    /// The unit the cursor is in or just after, or the nearest one.
    func unit(at caret: Int, gear: YapHoldSpaceGear) -> Range<Int>? {
        if gear == .character {
            guard !characters.isEmpty else { return nil }
            let index = min(max(caret - 1, 0), characters.count - 1)
            return index..<index + 1
        }
        let units = units(for: gear)
        return units.first { $0.lowerBound < caret && caret <= $0.upperBound }
            ?? units.first { $0.lowerBound == caret }
            ?? units.last { $0.upperBound <= caret }
            ?? units.first
    }

    /// The heaviest edge between two places of the cursor.
    func seam(from first: Int, to second: Int) -> YapHoldSpaceGear {
        let low = min(first, second), high = max(first, second)
        func crosses(_ units: [Range<Int>]) -> Bool {
            units.contains { unit in
                let end = unit.upperBound
                guard end > low, end <= high else { return false }
                // The end of what is written so far is not the end of a sentence.
                return end < characters.count || !YapTextClass.isWordCharacter(characters[end - 1])
            }
        }
        if crosses(sentences) { return .sentence }
        if crosses(clauses) { return .clause }
        return words.contains { $0.upperBound > low && $0.upperBound <= high } ? .word : .character
    }

    // MARK: Cutting

    private func findWords() -> [Range<Int>] {
        var found: [Range<Int>] = []
        var index = 0
        while index < characters.count {
            if YapTextClass.isEmoji(characters[index]) {
                found.append(index..<index + 1)
                index += 1
                continue
            }
            guard YapTextClass.isWordCharacter(characters[index]) else {
                index += 1
                continue
            }
            let start = index
            while index < characters.count {
                if YapTextClass.isWordCharacter(characters[index]) {
                    index += 1
                } else if joins(at: index) {
                    index += 2
                } else {
                    break
                }
            }
            // Quotation marks round a word are not in it.
            var low = start, high = index
            while low < high, YapTextClass.isApostrophe(characters[low]) { low += 1 }
            while high > low, YapTextClass.isApostrophe(characters[high - 1]) { high -= 1 }
            if low < high { found.append(low..<high) }
        }
        return found
    }

    /// The hyphen of "well-known", and the point of "3.14".
    private func joins(at index: Int) -> Bool {
        guard index > 0, index + 1 < characters.count else { return false }
        let before = characters[index - 1], after = characters[index + 1]
        switch characters[index] {
        case "-": return YapTextClass.isWordCharacter(before) && YapTextClass.isWordCharacter(after)
        case ".", ",", ":": return before.isNumber && after.isNumber
        default: return false
        }
    }

    private func findSentences() -> [Range<Int>] {
        var found: [Range<Int>] = []
        var start = 0
        func close(at end: Int) {
            if let range = trimmed(start..<end) { found.append(range) }
        }
        for index in characters.indices {
            if characters[index].isNewline {
                close(at: index)
                start = index + 1
            } else if characters[index].isWhitespace, index > start, !characters[index - 1].isWhitespace {
                // The rule that arms Shift: "Dr. Li" and "3.14" are not two sentences.
                let before = String(characters[max(start, index - 40)...index])
                if YapAutoCapEvaluator.isSentenceStart(contextBefore: before, startsAtFieldStart: false) {
                    close(at: index)
                    start = index + 1
                }
            }
        }
        close(at: characters.count)
        return found
    }

    private func findClauses(in sentence: Range<Int>) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var start = sentence.lowerBound
        func close(at end: Int) {
            guard end > start else { return }
            if let range = trimmed(start..<end) { found.append(range) }
            start = end
        }
        func isSpace(_ index: Int) -> Bool { !sentence.contains(index) || characters[index].isWhitespace }

        var index = sentence.lowerBound
        while index < sentence.upperBound {
            let character = characters[index]
            var endsHere = false
            switch character {
            case "(": close(at: index)
            case ")", "—", "–": endsHere = true
            case "-": endsHere = isSpace(index - 1) && isSpace(index + 1)
            case _ where Self.clauseMarks.contains(character): endsHere = isSpace(index + 1)
            default:
                if isSpace(index - 1), index > start, startsClause(at: index, from: start, in: sentence) { close(at: index) }
            }
            index += 1
            guard endsHere else { continue }
            while index < sentence.upperBound, Self.trailingMarks.contains(characters[index]) { index += 1 }
            close(at: index)
        }
        close(at: sentence.upperBound)
        return found
    }

    /// Whether a conjunction here joins two clauses. In "salt and pepper" it does not.
    private func startsClause(at index: Int, from start: Int, in sentence: Range<Int>) -> Bool {
        guard let place = words.firstIndex(where: { $0.lowerBound == index }),
              Self.conjunctions.contains(text(in: words[place]).lowercased()) else { return false }
        let before = words[..<place].reversed().prefix { $0.lowerBound >= start }.count
        let after = words[(place + 1)...].prefix { $0.upperBound <= sentence.upperBound }.count
        return before >= 3 && after >= 2
    }

    private func trimmed(_ range: Range<Int>) -> Range<Int>? {
        var low = range.lowerBound, high = range.upperBound
        while low < high, characters[low].isWhitespace { low += 1 }
        while high > low, characters[high - 1].isWhitespace { high -= 1 }
        return low < high ? low..<high : nil
    }
}
