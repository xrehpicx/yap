import Foundation

/// How alike two words sound, worked out from their spelling.
///
/// Each word becomes a short key, much as in Metaphone: one symbol for each consonant sound
/// and one for each run of vowels. The keys are compared by an edit distance in which a
/// vowel costs little, two consonants made in the same place (T and D, F and V) cost some,
/// and any other two cost a whole edit. A small part of the result is how alike the
/// spellings are, so that of two names that sound the same the closer one comes first.
///
/// It is made for English and for names. Letters outside a to z stand for themselves, so
/// for another script this is an edit distance over its letters.
public enum YapPhoneticDistance {
    /// 0 for two words that sound the same and are spelled the same, 1 for nothing in common.
    public static func distance(_ first: String, _ second: String) -> Double {
        1 - similarity(first, second)
    }

    /// 1 for the same word, 0 for nothing in common.
    public static func similarity(_ first: String, _ second: String) -> Double {
        similarity(Encoded(first), Encoded(second))
    }

    /// The sounds of a word as letters: "Shivon" and "Siobhan" are both "XiVoN".
    public static func key(for word: String) -> String {
        String(String.UnicodeScalarView(Encoded(word).symbols.compactMap(Unicode.Scalar.init)))
    }

    /// Whether two words are said the same way, as far as their spelling tells.
    static func soundsTheSame(_ first: String, _ second: String) -> Bool {
        let a = YapVoiceMagicText.fold(first), b = YapVoiceMagicText.fold(second)
        if homophones.contains(where: { $0.contains(a) && $0.contains(b) }) { return true }
        let key = Encoded(first).symbols
        return !key.isEmpty && key == Encoded(second).symbols
    }

    // MARK: Encoding

    /// A word ready to be compared, so a list of names is only worked out once.
    struct Encoded: Sendable {
        var letters: [UInt32]
        var symbols: [UInt32]
        var weight: Double

        init(_ word: String) {
            let folded = YapVoiceMagicText.fold(word)
            letters = folded.unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }
                .prefix(YapPhoneticDistance.maximumLetters)
                .map(\.value)
            let respelled = YapPhoneticDistance.respellings[String(String.UnicodeScalarView(letters.compactMap(Unicode.Scalar.init)))]
            symbols = YapPhoneticDistance.encode(respelled.map { $0.unicodeScalars.map(\.value) } ?? letters)
            weight = symbols.reduce(0) { $0 + YapPhoneticDistance.gapCost($1) }
        }
    }

    /// No word is longer; a pasted blob is not compared letter by letter.
    static let maximumLetters = 32

    /// Names whose spelling does not follow English, as English would spell them.
    private static let respellings: [String: String] = [
        "siobhan": "shivon", "sinead": "shinaid", "sean": "shawn", "saoirse": "seersha", "niamh": "neev",
        "aoife": "eefa", "caoimhe": "keeva", "ciara": "keera", "eoin": "owen", "joaquin": "wakeen", "jose": "hosay",
        "jorge": "horhay", "xavier": "zavier", "nguyen": "win", "yvonne": "ivon", "hugh": "hyoo"
    ]

    private static let homophones: [Set<String>] = [
        ["to", "too", "two"], ["for", "four"], ["ate", "eight"], ["won", "one"], ["by", "buy", "bye"],
        ["there", "their", "they're"], ["your", "you're"], ["its", "it's"], ["here", "hear"], ["no", "know"],
        ["our", "hour"], ["new", "knew"], ["would", "wood"], ["whole", "hole"], ["been", "bin"]
    ]

    private static func ascii(_ scalar: Unicode.Scalar) -> UInt32 { scalar.value }

    private static func isVowelLetter(_ letter: UInt32) -> Bool {
        switch Unicode.Scalar(letter) {
        case "a", "e", "i", "o", "u", "y": return true
        default: return false
        }
    }

    private static func encode(_ letters: [UInt32]) -> [UInt32] {
        let word = letters.map { $0 < 128 ? Character(Unicode.Scalar(UInt8($0))) : "\u{0}" }
        let count = word.count
        func at(_ index: Int) -> Character { index >= 0 && index < count ? word[index] : " " }
        func isVowel(_ index: Int) -> Bool { index >= 0 && index < count && isVowelLetter(letters[index]) }

        var symbols: [UInt32] = []
        func add(_ scalar: Unicode.Scalar) {
            // A doubled letter is one sound.
            if symbols.last != scalar.value { symbols.append(scalar.value) }
        }

        var index = 0
        if count > 1 {
            switch (at(0), at(1)) {
            case ("k", "n"), ("g", "n"), ("p", "n"), ("w", "r"), ("p", "s"): index = 1
            case ("x", _): add("S"); index = 1
            default: break
            }
        }
        while index < count {
            let letter = word[index]
            let next = at(index + 1)
            let isSoftened = next == "e" || next == "i" || next == "y"
            var step = 1
            switch letter {
            case "a", "e", "i", "o", "u", "y":
                if letter == "y", index == 0, isVowel(1) { add("Y"); break }
                var end = index
                while isVowel(end) { end += 1 }
                step = end - index
                // A last e is not said, except in a word with no other vowel.
                let isSilent = letter == "e" && step == 1 && end == count && symbols.contains(where: isVowelSymbol)
                if !isSilent { add(vowel(String(word[index..<end]))) }
            case "b":
                if !(index == count - 1 && at(index - 1) == "m") { add("B") }
            case "c":
                if next == "h" { add("C"); step = 2 }
                else if next == "i", at(index + 2) == "a" { add("X") }
                else { add(isSoftened ? "S" : "K") }
            case "d":
                if next == "g", "eiy".contains(at(index + 2)) { add("J"); step = 2 } else { add("D") }
            case "g":
                if next == "h" {
                    // "ghost" and "Raghav", but not "night" or "though".
                    if isVowel(index + 2) { add("G") }
                    step = 2
                } else if next == "n", index + 2 == count {
                    break
                } else {
                    add(isSoftened ? "J" : "G")
                }
            case "h":
                if isVowel(index + 1), index == 0 || isVowel(index - 1) { add("H") }
            case "p":
                if next == "h" { add("F"); step = 2 } else { add("P") }
            case "q": add("K")
            case "s":
                if next == "h" { add("X"); step = 2 }
                else if next == "c", at(index + 2) == "h" { add("X"); step = 3 }
                else if next == "i", at(index + 2) == "o" || at(index + 2) == "a" { add("X") }
                else { add("S") }
            case "t":
                if next == "h" { add("0"); step = 2 }
                else if next == "c", at(index + 2) == "h" { add("C"); step = 3 }
                else if next == "i", at(index + 2) == "o" || at(index + 2) == "a" { add("X") }
                else { add("T") }
            case "w":
                if isVowel(index + 1) || next == "h" { add("W") }
            case "x": add("K"); add("S")
            case "f", "j", "k", "l", "m", "n", "r", "v", "z":
                if let scalar = letter.uppercased().unicodeScalars.first { add(scalar) }
            default:
                symbols.append(letters[index])
            }
            index += step
        }
        return symbols
    }

    /// One symbol for a run of vowels.
    private static func vowel(_ run: String) -> Unicode.Scalar {
        switch run {
        case "ee", "ea", "ie", "ei", "ey": return "y"
        case "oo", "ou", "ue", "ui": return "w"
        case "y": return "i"
        default: return run.unicodeScalars.first ?? "a"
        }
    }

    // MARK: Comparing

    private static func isVowelSymbol(_ symbol: UInt32) -> Bool {
        isVowelLetter(symbol) || symbol == ascii("w")
    }

    private static func gapCost(_ symbol: UInt32) -> Double {
        if isVowelSymbol(symbol) { return 0.3 }
        return symbol == ascii("H") || symbol == ascii("W") || symbol == ascii("Y") ? 0.5 : 1
    }

    private static let nearConsonants: Set<UInt64> = {
        let pairs = ["TD", "PB", "KG", "FV", "SZ", "XC", "XJ", "CJ", "XS", "0T", "0F", "0D", "MN", "BV", "WV", "ZJ", "ZX"]
        var near = Set<UInt64>()
        for pair in pairs {
            let scalars = pair.unicodeScalars.map { UInt64($0.value) }
            near.insert(scalars[0] << 32 | scalars[1])
            near.insert(scalars[1] << 32 | scalars[0])
        }
        return near
    }()

    private static func substitutionCost(_ first: UInt32, _ second: UInt32) -> Double {
        if first == second { return 0 }
        switch (isVowelSymbol(first), isVowelSymbol(second)) {
        case (true, true): return 0.15
        case (false, false): return nearConsonants.contains(UInt64(first) << 32 | UInt64(second)) ? 0.35 : 1
        default: return gapCost(first) + gapCost(second)
        }
    }

    private static let spellingShare = 0.15

    static func similarity(_ first: Encoded, _ second: Encoded) -> Double {
        if first.letters == second.letters { return first.letters.isEmpty ? 0 : 1 }
        let heaviest = max(first.weight, second.weight)
        guard heaviest > 0, !first.letters.isEmpty, !second.letters.isEmpty else { return 0 }
        let sound = editDistance(first.symbols, second.symbols, gap: gapCost, substitution: substitutionCost)
        let spelling = editDistance(first.letters, second.letters, gap: { _ in 1 }, substitution: { $0 == $1 ? 0 : 1 })
        return max(0, 1 - sound / heaviest) * (1 - spellingShare)
            + (1 - spelling / Double(max(first.letters.count, second.letters.count))) * spellingShare
    }

    /// The most `similarity` could be. Sounds one word has more of have to be put in, so the
    /// difference in weight is a floor for the distance.
    static func similarityBound(_ first: Encoded, _ second: Encoded) -> Double {
        let heaviest = max(first.weight, second.weight)
        guard heaviest > 0 else { return 0 }
        return (1 - abs(first.weight - second.weight) / heaviest) * (1 - spellingShare) + spellingShare
    }

    private static func editDistance(
        _ first: [UInt32], _ second: [UInt32],
        gap: (UInt32) -> Double, substitution: (UInt32, UInt32) -> Double
    ) -> Double {
        var row = [Double](repeating: 0, count: second.count + 1)
        for column in second.indices { row[column + 1] = row[column] + gap(second[column]) }
        for symbol in first {
            var diagonal = row[0]
            row[0] += gap(symbol)
            for column in second.indices {
                let above = row[column + 1]
                row[column + 1] = min(
                    diagonal + substitution(symbol, second[column]),
                    above + gap(symbol),
                    row[column] + gap(second[column])
                )
                diagonal = above
            }
        }
        return row[second.count]
    }
}

/// Names to compare what was heard with: `UILexicon` entries, contacts, Yap's vocabulary.
///
/// Making one works out the sound of every name, so make it once and keep it.
public struct YapPhoneticLexicon: Sendable {
    public struct Match: Equatable, Sendable {
        public var name: String
        /// 0 to 1.
        public var score: Double
    }

    private struct Entry: Sendable {
        var name: String
        var initial: Character
        var encoded: YapPhoneticDistance.Encoded
    }

    public static let maximumNames = 5_000

    private let entries: [Entry]

    /// Each word of a name is on its own: "Siobhan Murphy" is found by either.
    public init(_ names: [String]) {
        var seen = Set<String>()
        var entries: [Entry] = []
        for name in names {
            for word in YapVoiceMagicText.words(in: name) where word.core.count > 1 && word.core.count <= YapPhoneticDistance.maximumLetters {
                guard entries.count < Self.maximumNames else { break }
                guard let initial = YapVoiceMagicText.fold(word.core).first, seen.insert(word.core).inserted else { continue }
                entries.append(Entry(name: word.core, initial: initial, encoded: .init(word.core)))
            }
        }
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// The names that sound most like `word`, the best first. A name spelled as `word` is,
    /// but for its case and accents, comes back with a score of 1.
    public func matches(for word: String, startingWith initial: Character? = nil, minimumScore: Double, limit: Int = 3) -> [Match] {
        let encoded = YapPhoneticDistance.Encoded(word)
        guard !encoded.letters.isEmpty else { return [] }
        let wanted = initial.flatMap { YapVoiceMagicText.fold(String($0)).first }
        var matches: [Match] = []
        for entry in entries {
            if let wanted, entry.initial != wanted { continue }
            guard YapPhoneticDistance.similarityBound(encoded, entry.encoded) >= minimumScore else { continue }
            let score = YapPhoneticDistance.similarity(encoded, entry.encoded)
            if score >= minimumScore { matches.append(Match(name: entry.name, score: score)) }
        }
        matches.sort { $0.score != $1.score ? $0.score > $1.score : $0.name < $1.name }
        return Array(matches.prefix(max(limit, 0)))
    }
}
