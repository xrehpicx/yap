import Foundation

// Stretch: dragging the active word's chip makes the word longer, "so" to "soooo", and
// dragging back makes it what it was.

/// Which character of a word is the one people hold.
public enum YapStretchAnchor {
    /// Words held on their last letter although they have a vowel to hold.
    private static let heldOnLastLetter: Set<String> = ["yes", "yess", "yas", "yass", "ugh"]
    private static let vowels: Set<Character> = ["a", "e", "i", "o", "u"]

    /// The offset of the character to repeat, in characters. `nil` for a word that is not
    /// stretched: one that is empty, has a space in it, ends in a digit ("100" would become
    /// another number), or is nothing but quotation marks.
    ///
    /// - Punctuation and emoji: the last one.
    /// - No vowel ("hmm", "shh"), or a word that trails off ("yes", "oh", "yeah"): the last letter.
    /// - Otherwise the last group of vowels, passing over a silent final e ("nice"): its first
    ///   letter inside a word ("wait"), its last at the end of one ("you", "hey").
    public static func offset(in word: String) -> Int? {
        var characters = Array(word)
        guard !characters.contains(where: \.isWhitespace) else { return nil }
        while let last = characters.last, YapTextClass.isStraightOrCurlyQuote(last) {
            characters.removeLast()
        }
        guard let last = characters.last, !last.isNumber || YapTextClass.isEmoji(last) else { return nil }
        let end = characters.count - 1
        guard last.isLetter else { return end }

        let letters = characters.map(folded)
        if heldOnLastLetter.contains(String(letters)) { return end }
        let isVowel = letters.indices.map { index -> Bool in
            switch letters[index] {
            case "y": return index > 0
            case "u": return index == 0 || letters[index - 1] != "q"
            default: return vowels.contains(letters[index])
            }
        }
        if letters[end] == "h", end > 0, isVowel[end - 1] { return end }

        guard var clusterEnd = isVowel.lastIndex(of: true) else { return end }
        if clusterEnd == end, characters[end].lowercased() == "e", end > 0, !isVowel[end - 1],
           let earlier = isVowel[..<end].lastIndex(of: true) {
            clusterEnd = earlier
        }
        guard clusterEnd < end else { return end }
        var start = clusterEnd
        while start > 0, isVowel[start - 1] { start -= 1 }
        return start
    }

    private static func folded(_ character: Character) -> Character {
        String(character).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).first ?? character
    }
}

/// What one movement of the finger did to the word.
public struct YapStretchUpdate: Equatable, Sendable {
    /// The word as it is to be shown.
    public var text: String
    /// Characters added to the word the drag began with.
    public var extraCount: Int
    /// Selection ticks to play: the characters added or taken away since the last update.
    public var tickCount: Int
    /// What makes the last preview this one, with the cursor at the end of the word.
    public var deleteBackwardCount: Int
    public var insertText: String

    /// The word did not change, so there is nothing to do.
    public var isUnchanged: Bool { deleteBackwardCount == 0 && insertText.isEmpty }
}

/// The word a drag ended on.
public struct YapStretchCommit: Equatable, Sendable {
    public var originalWord: String
    public var text: String
    public var extraCount: Int
    /// Autocorrect must leave the word alone: it was made this way on purpose. `false` when
    /// the drag came back to the word it began with.
    public var autocorrectExempt: Bool
}

/// One drag on the active word's chip, from the finger going down to it coming up.
public struct YapStretchWordEngine: Equatable, Sendable {
    public static let stepPoints = 12.0
    public static let maximumExtraCount = 12
    private static let slack = 0.15

    public let originalWord: String
    public private(set) var extraCount = 0
    public private(set) var text: String

    private let anchor: Int
    private let repeated: Character

    /// `nil` when the word is not one to stretch: see `YapStretchAnchor`.
    public init?(word: String) {
        guard let anchor = YapStretchAnchor.offset(in: word) else { return nil }
        let characters = Array(word)
        let held = characters[anchor]
        self.originalWord = word
        self.text = word
        self.anchor = anchor
        // "Ok" is "Ooook". "OK" is "OOOOK".
        let isSentenceCapital = anchor == 0 && held.isUppercase && characters.contains(where: \.isLowercase)
        self.repeated = isSentenceCapital ? (held.lowercased().first ?? held) : held
    }

    /// - Parameter dx: points from where the drag began, to the right. Left of the start the
    ///   word is what it was.
    public mutating func update(dx: Double) -> YapStretchUpdate {
        let detent = YapDragDetents.detent(
            translation: dx, step: Self.stepPoints, slack: Self.slack, current: extraCount
        )
        let next = min(max(detent, 0), Self.maximumExtraCount)
        let ticks = abs(next - extraCount)
        let stretched = Self.stretch(originalWord, anchor: anchor, repeated: repeated, by: next)
        let edit = YapTailDiff.edit(from: text, to: stretched)
        extraCount = next
        text = stretched
        return YapStretchUpdate(
            text: stretched,
            extraCount: next,
            tickCount: ticks,
            deleteBackwardCount: edit.removed.count,
            insertText: edit.inserted
        )
    }

    /// The finger came up.
    public func commit() -> YapStretchCommit {
        YapStretchCommit(
            originalWord: originalWord,
            text: text,
            extraCount: extraCount,
            autocorrectExempt: extraCount > 0
        )
    }

    private static func stretch(_ word: String, anchor: Int, repeated: Character, by count: Int) -> String {
        guard count > 0 else { return word }
        let split = word.index(word.startIndex, offsetBy: anchor + 1)
        return word[..<split] + String(repeating: repeated, count: count) + word[split...]
    }
}
