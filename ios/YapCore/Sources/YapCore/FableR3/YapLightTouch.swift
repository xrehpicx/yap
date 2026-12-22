import Foundation

// Light Touch: for a quick message or a note. The words stay as they were said, lowercase,
// fragments and all. Only what is clearly the recognizer's or the tongue's mistake goes: an
// "um", a word begun twice, a small word said twice, and a name it is known to mishear.
// Whatever could be meant is left alone.

/// A name the recognizer gets wrong, and how it is written.
public struct YapLightTouchName: Equatable, Sendable, YapFablePrivate {
    /// What the recognizer writes: "cloud code".
    public let heard: String
    /// What was said: "Claude Code".
    public let written: String

    public init(heard: String, written: String) {
        self.heard = heard
        self.written = written
    }
}

public struct YapLightTouchResult: Equatable, Sendable, YapFablePrivate {
    public let text: String
    public let removedStumbles: Int
    public let correctedNames: Int
}

/// The names, made ready to look up. Build it once and keep it while the names stay the same.
public struct YapLightTouch: Sendable, YapFablePrivate {
    static let maxNames = 5_000
    static let maxNameLength = 80
    static let maxNameWords = 5

    private var names: [String: String] = [:]
    private var longestName = 0

    /// - Parameter languageCode: the language that was spoken, such as "en" or "en-US". The
    ///   stumbles are English ones: "um" is a word in German and Portuguese. In any other
    ///   language, or when it is not known, only names are corrected.
    public init(names: [YapLightTouchName] = [], languageCode: String?) {
        let language = languageCode?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        fixesStumbles = language == "en"
        var ambiguous = Set<String>()
        for name in names.prefix(Self.maxNames) {
            guard name.heard.utf8.count <= Self.maxNameLength, name.written.utf8.count <= Self.maxNameLength,
                  !name.written.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
            else { continue }
            let heard = Self.words(name.heard), written = Self.words(name.written)
            let key = heard.joined(separator: " ")
            // A name that is only missing its capital was not misheard. Lowercase stays.
            guard !heard.isEmpty, heard.count <= Self.maxNameWords, !written.isEmpty, heard != written,
                  // No correction may add, drop or change a "not" or a number.
                  !(heard + written).contains(where: { Self.isNegation($0) || Self.isNumber($0) })
            else { continue }
            let value = name.written.trimmingCharacters(in: .whitespaces)
            if let known = self.names[key], known != value { ambiguous.insert(key) }
            self.names[key] = value
            longestName = max(longestName, heard.count)
        }
        // Heard one way, written two: there is no telling which one was meant.
        for key in ambiguous { self.names[key] = nil }
    }

    private let fixesStumbles: Bool

    /// Reads the text once. Untouched text comes back exactly as it was, spacing included.
    public func polish(_ text: String) -> YapLightTouchResult {
        let unchanged = YapLightTouchResult(text: text, removedStumbles: 0, correctedNames: 0)
        let (pieces, tail) = Self.pieces(of: text)
        guard !pieces.isEmpty else { return unchanged }

        let (kept, removed) = fixesStumbles ? Self.withoutStumbles(pieces) : (pieces, 0)
        let (output, corrected) = correctingNames(in: kept)
        guard removed + corrected > 0, !output.isEmpty else { return unchanged }

        let polished = output.map { $0.space + $0.lead + $0.core + $0.trail }.joined() + tail
        // Every rule above already leaves these alone. If one ever does not, nothing is changed.
        guard Self.keepsMeaning(original: text, edited: polished) else { return unchanged }
        return YapLightTouchResult(text: polished, removedStumbles: removed, correctedNames: corrected)
    }

    /// Whether both say the same "no", "not" and "never", and the same numbers with the same
    /// signs, in the same order. Also the least to ask of a rewrite that comes from a model.
    public static func keepsMeaning(original: String, edited: String) -> Bool {
        func facts(_ text: String) -> [String] {
            pieces(of: text).0.compactMap { piece in
                if isNumber(piece.key) {
                    return piece.lead.filter("-−+<>~$€£".contains) + piece.key + piece.trail.filter("%°$€£".contains)
                }
                return isNegation(piece.key) ? piece.key : nil
            }
        }
        return facts(original) == facts(edited)
    }

    // MARK: - Stumbles

    private static let fillers: Set<String> = ["um", "uhm", "umm", "uh", "erm"]
    /// Next to one of these "uh" is part of an answer: "uh huh", "uh oh", and "uh uh" is a no.
    private static let answers: Set<String> = ["uh", "um", "huh", "oh", "hm", "hmm", "mm", "mhm", "ah", "nuh"]
    /// Said twice these are a stumble. "had had", "that that", "very very", "no no", "he he",
    /// "vitamin a a day" and "what I thought of of course" are not, so those words are not here.
    private static let neverDoubled: Set<String> = [
        "the", "an", "and", "your", "our", "their", "because", "if", "i", "we", "they",
    ]
    /// After one of these a pronoun can end a sentence: "so do I I think", "taller than we we".
    private static let beforePronoun: Set<String> = [
        "do", "did", "does", "am", "are", "was", "were", "have", "had", "can", "could", "will",
        "would", "shall", "should", "may", "might", "must", "than", "as", "and", "but", "or",
    ]

    private static func withoutStumbles(_ pieces: [Piece]) -> ([Piece], Int) {
        // Fillers first, so that "the um the" is seen for what it is.
        let words = removing(pieces) { isFiller($0, previous: $1, next: $2) }
        let result = removing(words) { piece, previous, next in
            guard let next else { return false }
            return isFalseStart(piece, next: next) || isDoubled(piece, previous: previous, next: next)
        }
        return (result, pieces.count - result.count)
    }

    /// Drops the words `isStumble` picks, given each with the one before and the one after.
    private static func removing(_ pieces: [Piece], where isStumble: (Piece, Piece?, Piece?) -> Bool) -> [Piece] {
        var kept: [Piece] = []
        kept.reserveCapacity(pieces.count)
        var pending: Piece?   // The last piece that was dropped, whose space and capital move on.
        for index in pieces.indices {
            var piece = pieces[index]
            let next = index + 1 < pieces.count ? pieces[index + 1] : nil
            let previous = index > 0 ? pieces[index - 1] : nil
            if isStumble(piece, previous, next) {
                if let dropped = pending { piece.inherit(from: dropped, isFirst: kept.isEmpty) }
                pending = piece
                continue
            }
            if let dropped = pending {
                piece.inherit(from: dropped, isFirst: kept.isEmpty)
                pending = nil
            }
            kept.append(piece)
        }
        return kept
    }

    private static func isFiller(_ piece: Piece, previous: Piece?, next: Piece?) -> Bool {
        // "UM" is an abbreviation. "um." and "um?" are answers.
        guard fillers.contains(piece.key), piece.lead.isEmpty, piece.trail.isEmpty || piece.trail == ",",
              !piece.core.dropFirst().contains(where: \.isUppercase) else { return false }
        return ![previous, next].contains { $0.map { answers.contains($0.key) } ?? false }
    }

    /// "wh- what", "I- I": a word broken off and begun again.
    private static func isFalseStart(_ piece: Piece, next: Piece) -> Bool {
        piece.trail == "-" && piece.lead.isEmpty && next.lead.isEmpty && next.space.allSatisfy { $0 == " " }
            && piece.core.count <= 3 && piece.core.allSatisfy(\.isLetter)
            // "an A- and a B" is a grade.
            && (piece.core.count > 1 || piece.key == "i" || piece.core == piece.key)
            && next.key.hasPrefix(piece.key) && !isNegation(piece.key) && !isNumber(piece.key)
    }

    private static func isDoubled(_ piece: Piece, previous: Piece?, next: Piece) -> Bool {
        guard neverDoubled.contains(piece.key), piece.key == next.key, piece.lead.isEmpty, piece.trail.isEmpty,
              next.lead.isEmpty, next.space.allSatisfy({ $0 == " " }) else { return false }
        if ["i", "we", "they"].contains(piece.key), let previous, beforePronoun.contains(previous.key) { return false }
        // "The The" is a band and "OF OF" is not a sentence. "The the" is a stumble.
        return piece.key == "i" || !next.core.contains(where: \.isUppercase)
    }

    // MARK: - Names

    private func correctingNames(in pieces: [Piece]) -> ([Piece], Int) {
        guard longestName > 0 else { return (pieces, 0) }
        var output: [Piece] = []
        output.reserveCapacity(pieces.count)
        var corrected = 0
        var index = 0
        scan: while index < pieces.count {
            // The longest name first: "cloud code" before "cloud".
            var candidates: [(count: Int, key: String)] = []
            var key = ""
            let isInProse = pieces[index].lead.allSatisfy { "\"'“”‘’([".contains($0) }
            for offset in 0..<(isInProse ? min(longestName, pieces.count - index) : 0) {
                let piece = pieces[index + offset]
                if offset > 0 {
                    guard pieces[index + offset - 1].trail.isEmpty, piece.lead.isEmpty,
                          piece.space.allSatisfy({ $0 == " " }) else { break }
                    key += " "
                }
                guard key.utf8.count + piece.key.utf8.count <= Self.maxNameLength else { break }
                key += piece.key
                // "#cloud", "--cloud" and "cloud/" are not a name in a sentence.
                if piece.trail.allSatisfy({ ".,;:!?…\"'”’)]-–—".contains($0) }) { candidates.append((offset + 1, key)) }
            }
            for candidate in candidates.reversed() {
                guard let match = lookUp(candidate.key) else { continue }
                var piece = pieces[index]
                piece.setCore(match)
                piece.trail = pieces[index + candidate.count - 1].trail
                output.append(piece)
                corrected += 1
                index += candidate.count
                continue scan
            }
            output.append(pieces[index])
            index += 1
        }
        return (output, corrected)
    }

    private func lookUp(_ key: String) -> String? {
        if let written = names[key] { return written }
        for possessive in ["'s", "’s"] where key.hasSuffix(possessive) {
            return names[String(key.dropLast(2))].map { $0 + key.suffix(2) }
        }
        return nil
    }

    // MARK: - Words

    /// One word: the space in front of it, and the punctuation around it.
    private struct Piece {
        var space: String
        var lead: String
        private(set) var core: String
        var trail: String
        private(set) var key: String

        init(space: String, token: Substring) {
            self.space = space
            let start = token.firstIndex(where: Self.isWordCharacter) ?? token.endIndex
            let end = token.lastIndex(where: Self.isWordCharacter).map(token.index(after:)) ?? start
            lead = String(token[..<start])
            core = String(token[start..<end])
            trail = String(token[end...])
            key = core.lowercased()
        }

        mutating func setCore(_ new: String) {
            core = new
            key = new.lowercased()
        }

        /// Takes over from a word that was dropped in front of this one: its line break, and
        /// its capital if this word would have had none ("Um, hello" is "Hello").
        mutating func inherit(from dropped: Piece, isFirst: Bool) {
            func breaks(_ space: String) -> Int { space.reduce(0) { $0 + ($1.isNewline ? 1 : 0) } }
            if isFirst || breaks(dropped.space) > breaks(space) { space = dropped.space }
            if dropped.core.first?.isUppercase == true, dropped.key != "i", core == key, let first = core.first {
                core = first.uppercased() + core.dropFirst()
            }
        }

        private static func isWordCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber
        }
    }

    /// The words of `text`, and the space after the last one. Together they are all of it.
    private static func pieces(of text: String) -> ([Piece], String) {
        var pieces: [Piece] = []
        var index = text.startIndex
        while true {
            let spaceStart = index
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
            let space = String(text[spaceStart..<index])
            guard index < text.endIndex else { return (pieces, space) }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
            pieces.append(Piece(space: space, token: text[start..<index]))
        }
    }

    private static func words(_ text: String) -> [String] {
        pieces(of: text).0.map(\.key).filter { !$0.isEmpty }
    }

    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nobody", "nothing", "nowhere", "neither", "nor", "nope", "nah",
        "without", "cannot", "cant", "dont", "wont", "didnt", "doesnt", "isnt", "arent", "wasnt",
        "werent", "wouldnt", "couldnt", "shouldnt", "hasnt", "havent", "hadnt", "aint", "mustnt",
        "hardly", "barely", "scarcely", "nuh",
    ]
    private static let numbers: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred",
        "thousand", "million", "billion", "trillion", "half", "quarter", "dozen", "double", "triple",
        "once", "twice", "first", "second", "third", "minus", "point",
    ]

    private static func isNegation(_ word: String) -> Bool {
        word.hasSuffix("n't") || word.hasSuffix("n’t") || parts(word).contains(where: negations.contains)
    }

    private static func isNumber(_ word: String) -> Bool {
        word.contains(where: \.isNumber) || parts(word).contains(where: numbers.contains)
    }

    /// "twenty-five" and "no-one" are looked at in halves.
    private static func parts(_ word: String) -> [String] {
        word.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }).map(String.init)
    }
}
