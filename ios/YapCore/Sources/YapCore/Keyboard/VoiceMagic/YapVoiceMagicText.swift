import Foundation

/// How the voice engines of Yap Keyboard cut text into words and compare them.
///
/// Offsets are grapheme clusters (`Character`), which is what one `deleteBackward()` takes.
enum YapVoiceMagicText {
    /// Words that stand in for each other: one day for another, one number for another.
    enum Kind {
        case day, month, number
    }

    struct Word {
        /// The word without the punctuation around it.
        var core: String
        /// What it is compared by: no case, accents or apostrophes, and "five" is "5".
        var normalized: String
        /// Where `core` is in the text, in grapheme clusters.
        var start: Int
        var end: Int
        /// The punctuation written against the end of it.
        var trailing: String
        var startsSentence: Bool
        /// Not one of the small words any sentence has.
        var isContent: Bool
    }

    // MARK: Words

    static func words(in text: String) -> [Word] {
        words(in: Array(text))
    }

    static func words(in characters: [Character]) -> [Word] {
        var words: [Word] = []
        var startsSentence = true
        var index = 0
        while index < characters.count {
            if isSeparator(characters[index]) {
                if characters[index].isNewline { startsSentence = true }
                index += 1
                continue
            }
            var end = index
            while end < characters.count, !isSeparator(characters[end]) { end += 1 }
            var coreStart = index
            var coreEnd = end
            while coreStart < coreEnd, edgePunctuation.contains(characters[coreStart]) { coreStart += 1 }
            while coreEnd > coreStart, edgePunctuation.contains(characters[coreEnd - 1]) { coreEnd -= 1 }
            let trailing = String(characters[coreEnd..<end])
            if coreStart < coreEnd {
                let core = String(characters[coreStart..<coreEnd])
                let normalized = normalize(core)
                words.append(Word(
                    core: core, normalized: normalized, start: coreStart, end: coreEnd, trailing: trailing,
                    startsSentence: startsSentence, isContent: !smallWords.contains(normalized)
                ))
                startsSentence = false
            }
            if trailing.contains(where: YapTextClass.sentenceTerminators.contains) { startsSentence = true }
            index = end
        }
        return words
    }

    /// Whether anything but spaces and punctuation is in `text`.
    static func hasWords(_ text: String) -> Bool {
        text.contains { !isSeparator($0) && !edgePunctuation.contains($0) }
    }

    private static func isSeparator(_ character: Character) -> Bool {
        character.isWhitespace || character == "—"
    }

    /// What is written against a word without being part of it. `$`, `#`, `@` and `%` are
    /// part of it.
    static let edgePunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "…", "\"", "“", "”", "'", "‘", "’",
        "(", ")", "[", "]", "{", "}", "«", "»", "-", "–", "*", "_"
    ]

    // MARK: Comparing

    private static let posix = Locale(identifier: "en_US_POSIX")

    /// Lowercase, without accents.
    static func fold(_ text: String) -> String {
        // Most words have no accents to look for, and looking is slow.
        if text.utf8.allSatisfy({ $0 < 128 }) { return text.lowercased() }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posix)
    }

    static func normalize(_ core: String) -> String {
        let folded = fold(core).filter { !YapTextClass.isApostrophe($0) }
        return digits[folded] ?? folded
    }

    static func kind(of normalized: String) -> Kind? {
        if days.contains(normalized) { return .day }
        if months.contains(normalized) { return .month }
        if normalized == "noon" || normalized == "midnight" { return .number }
        guard let first = normalized.first(where: { $0 != "$" && $0 != "€" && $0 != "£" && $0 != "₹" }) else { return nil }
        return first.isNumber ? .number : nil
    }

    /// A day or month that is a name and nothing else, so always has a capital. "May" and
    /// "march" are words as well.
    static func isAlwaysCapitalized(_ normalized: String) -> Bool {
        if normalized == "may" || normalized == "march" { return false }
        return months.contains(normalized) || (days.contains(normalized) && normalized.hasSuffix("day") && normalized != "today")
    }

    static func capitalizingFirst(_ text: String) -> String {
        guard let first = text.first, first.isLowercase else { return text }
        return first.uppercased() + text.dropFirst()
    }

    static func lowercasingFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.lowercased() + text.dropFirst()
    }

    /// "I", "I'm", "I'll": a capital that says nothing about where the word is.
    static func isFirstPerson(_ core: String) -> Bool {
        guard let first = core.first, first == "I" || first == "i" else { return false }
        return core.count == 1 || YapTextClass.isApostrophe(core[core.index(after: core.startIndex)])
    }

    /// Capitals or digits past the first letter: "GX-4417", "iPhone", "NASA". Such a word is
    /// written one way.
    static func hasOwnSpelling(_ core: String) -> Bool {
        core.contains(where: \.isNumber) || core.dropFirst().contains(where: \.isUppercase)
    }

    /// "Siobhan's" is "Siobhan" and "'s".
    static func splittingPossessive(_ core: String) -> (stem: String, possessive: String) {
        guard core.count > 2, let last = core.last, last == "s" || last == "S",
              YapTextClass.isApostrophe(core[core.index(core.endIndex, offsetBy: -2)]) else { return (core, "") }
        return (String(core.dropLast(2)), String(core.suffix(2)))
    }

    static let days: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "today", "tomorrow", "tonight"
    ]

    static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december"
    ]

    /// Number words, written as the digits they are compared as.
    static let digits: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7",
        "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14",
        "fifteen": "15", "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20",
        "thirty": "30", "forty": "40", "fifty": "50", "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90"
    ]

    /// Normalized: "im" is "I'm".
    static let smallWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "if", "of", "to", "in", "on", "at", "by", "for", "from", "with",
        "as", "into", "about", "up", "out", "off", "over", "than", "then", "that", "this", "these", "those", "there",
        "here", "it", "its", "is", "are", "was", "were", "be", "been", "being", "am", "do", "does", "did", "have",
        "has", "had", "will", "would", "can", "could", "should", "shall", "may", "might", "must", "not", "no", "yes",
        "i", "im", "ill", "ive", "id", "me", "my", "we", "us", "our", "you", "your", "youre", "he", "him", "his",
        "she", "her", "they", "them", "their", "what", "which", "who", "when", "where", "how", "why", "just", "very",
        "too", "also", "all", "any", "some", "lets", "thats", "dont", "well", "ok", "okay", "um", "uh"
    ]
}

/// Words in a text field, and where they are.
public struct YapVoiceTextSpan: Codable, Equatable, Sendable {
    public var text: String
    /// Grapheme clusters from the start of the context the span was worked out in.
    public var offset: Int

    public init(text: String, offset: Int) {
        self.text = text
        self.offset = offset
    }

    public var length: Int { text.count }
}
