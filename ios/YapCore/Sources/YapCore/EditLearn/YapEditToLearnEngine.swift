import Foundation

// Edit-to-learn: what was dictated is compared with what was sent, and a word that was put
// right in between ("yap core" → "YapCore") is a correction worth remembering.
//
// This file is the same in `ios/YapCore/Sources/YapCore/EditLearn` and in
// `native/Sources/yap-helper/EditLearn`. Change both: a test compares them.

/// One word or name the user put right.
public struct YapEditCorrection: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Confidence: Int, Comparable, Sendable {
        /// Plausible. It has to be seen again.
        case medium
        /// The same letters or the same sound. Once is enough.
        case high
        public static func < (a: Confidence, b: Confidence) -> Bool { a.rawValue < b.rawValue }
    }

    /// What was typed for the user, lowercased, with one space between words.
    public let heard: String
    /// What the user made of it, as written.
    public let meant: String
    public let confidence: Confidence
    /// All of `heard` is ordinary English ("cloud" for "Claude"). It must not be replaced
    /// wherever it stands; `meant` is only a word to listen for.
    public let isHeardCommon: Bool

    init(heard: String, meant: String, confidence: Confidence, isHeardCommon: Bool) {
        self.heard = heard
        self.meant = meant
        self.confidence = confidence
        self.isHeardCommon = isHeardCommon
    }

    /// Never the words, so that none of them ends up in a log.
    public var description: String { "YapEditCorrection(\(confidence))" }
    public var debugDescription: String { description }
}

public enum YapEditToLearnOutcome: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        /// Privacy Lock, Privacy Mute, the vault or a secure field. Neither text was read.
        case locked
        case tooLong
        /// One of the two has a password, a code or a card number in it, or hides something.
        case secret
        /// Too much changed for it to be a correction.
        case rewritten
        /// Nothing that says how a word is spelled.
        case nothingToLearn
    }

    case corrections([YapEditCorrection])
    case none(Reason)

    public var corrections: [YapEditCorrection] {
        if case .corrections(let corrections) = self { return corrections }
        return []
    }
}

public enum YapEditToLearnEngine {
    /// Longer dictations are not compared.
    public static let maximumWords = 2_000
    /// More words taken out and put in than this is a rewrite.
    static let maximumEdits = 24
    /// The most comparisons of two words in one diff, whatever the texts.
    static let maximumSteps = 100_000
    /// More places than this were not put right, they were reworded.
    static let maximumCorrections = 3
    static let maximumPhraseLength = 48
    private static let maximumHeardWords = 4
    /// How many words before and after "password" are not learned from.
    private static let labelReach = 8

    /// - Parameters:
    ///   - dictated: what Yap wrote.
    ///   - committed: what was there when the message was sent or the field was left.
    ///   - gate: asked before either text is looked at.
    ///   - isCommonWord: whether a lowercased word is ordinary English.
    public static func compare(
        dictated: String, committed: String, gate: YapEditLearnGate, isCommonWord: (String) -> Bool
    ) -> YapEditToLearnOutcome {
        guard gate.isOpen else { return .none(.locked) }
        guard !YapEditLearnSensitivity.isTooLong(dictated), !YapEditLearnSensitivity.isTooLong(committed) else { return .none(.tooLong) }
        guard dictated != committed else { return .none(.nothingToLearn) }
        guard let old = words(in: dictated), let new = words(in: committed) else { return .none(.tooLong) }
        guard !old.isEmpty, !new.isEmpty else { return .none(.nothingToLearn) }

        guard let changes = changes(from: old.map(\.text), to: new.map(\.text)) else { return .none(.rewritten) }
        guard !changes.isEmpty else { return .none(.nothingToLearn) }
        // A name that was heard as several words is one mistake, not several.
        let size = changes.reduce(0) { size, change in
            size + (change.new.count == 1 && (1...maximumHeardWords).contains(change.old.count)
                ? 1 : max(change.old.count, change.new.count))
        }
        let replaced = changes.filter { !$0.old.isEmpty && !$0.new.isEmpty }
        if old.count >= 4, size * 2 > old.count { return .none(.rewritten) }
        guard replaced.count <= maximumCorrections else { return .none(.rewritten) }
        guard !replaced.isEmpty else { return .none(.nothingToLearn) }
        // After the cheap checks: most messages are sent as they were dictated.
        guard YapEditLearnSensitivity.scan(dictated).isDisjoint(with: .blocking),
              YapEditLearnSensitivity.scan(committed).isDisjoint(with: .blocking) else { return .none(.secret) }

        var found: [YapEditCorrection] = []
        for change in replaced {
            guard !isNearSecretLabel(old, change.old), !isNearSecretLabel(new, change.new) else { continue }
            // Two words put right next to each other are two corrections.
            let pairs = change.old.count == change.new.count
                ? zip(change.old, change.new).map { ($0..<($0 + 1), $1..<($1 + 1)) } : [(change.old, change.new)]
            guard pairs.count <= 2 else { continue }
            for (from, to) in pairs {
                guard let correction = correction(Array(old[from]), Array(new[to]), isCommonWord),
                      !found.contains(where: { $0.heard == correction.heard }) else { continue }
                found.append(correction)
            }
        }
        return found.isEmpty ? .none(.nothingToLearn) : .corrections(Array(found.prefix(maximumCorrections)))
    }

    // MARK: Words

    struct Word {
        /// Without the punctuation around it, and with plain apostrophes.
        var text: String
        var isSentenceStart = false
        /// Punctuation stands right before or after it.
        var isMarkedBefore = false
        var isMarkedAfter = false
        /// Part of an address, a path, a sum or anything else that is not a word.
        var isUnsafe = false
    }

    /// `nil` when there are too many.
    static func words(in text: String) -> [Word]? {
        var words: [Word] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard append(line, to: &words) else { return nil }
        }
        return words
    }

    private static func append(_ line: Substring, to words: inout [Word]) -> Bool {
        var startsSentence = true
        for piece in line.split(whereSeparator: \.isWhitespace) {
            let scalars = Array(piece.unicodeScalars)
            guard let first = scalars.firstIndex(where: isWordy), var last = scalars.lastIndex(where: isWordy) else {
                if scalars.contains(where: endsSentence) { startsSentence = true }
                continue
            }
            guard words.count < maximumWords else { return false }
            // "C++", "C#"
            while last + 1 < scalars.count, scalars[last + 1] == "+" || scalars[last + 1] == "#" { last += 1 }
            var word = Word(text: "", isSentenceStart: startsSentence)
            var core = String.UnicodeScalarView()
            for scalar in scalars[first...last] {
                let isInside = isWordy(scalar) || scalar.properties.generalCategory == .nonspacingMark
                    || ".-_+#'’&".unicodeScalars.contains(scalar)
                if !isInside { word.isUnsafe = true }
                core.append(scalar == "’" ? "'" : scalar)
            }
            word.text = String(core)
            let before = scalars[..<first], after = scalars[(last + 1)...]
            word.isMarkedBefore = !before.isEmpty
            word.isMarkedAfter = !after.isEmpty
            if (before + after).contains(where: { "@/\\$%=<>{}|~^#".unicodeScalars.contains($0) || YapEditLearnPlainText.isHidden($0) }) {
                word.isUnsafe = true
            }
            startsSentence = after.contains(where: endsSentence)
            words.append(word)
        }
        return true
    }

    private static func isWordy(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            return (0x30...0x39).contains(scalar.value) || (0x41...0x5A).contains(scalar.value & ~0x20)
        }
        return scalar.properties.isAlphabetic || scalar.properties.numericType == .decimal
    }

    private static func endsSentence(_ scalar: Unicode.Scalar) -> Bool { ".!?…:".unicodeScalars.contains(scalar) }

    private static func isNearSecretLabel(_ words: [Word], _ range: Range<Int>) -> Bool {
        words[max(0, range.lowerBound - labelReach)..<min(words.count, range.upperBound + labelReach)].contains {
            YapEditLearnSensitivity.isSecretLabel(YapEditLearnPlainText.folded($0.text))
        } || range.lowerBound > 0 && YapEditLearnSensitivity.isKeyLead(YapEditLearnPlainText.folded(words[range.lowerBound - 1].text))
    }

    // MARK: The diff

    struct Change: Equatable {
        var old: Range<Int>
        var new: Range<Int>
    }

    /// What differs, in order. `nil` when it is too much.
    ///
    /// Myers' greedy diff. It takes the length of the texts times the number of edits, and stops
    /// at `maximumEdits`, so it never fills the table of every word against every other.
    static func changes(from old: [String], to new: [String]) -> [Change]? {
        // Numbers in place of words, so comparing two takes the same time for any length.
        var numbers: [String: Int32] = [:]
        func number(_ word: String) -> Int32 {
            if let known = numbers[word] { return known }
            numbers[word] = Int32(numbers.count)
            return Int32(numbers.count - 1)
        }
        let a = old.map(number), b = new.map(number)

        var start = 0, tail = 0
        let shorter = min(a.count, b.count)
        while start < shorter, a[start] == b[start] { start += 1 }
        while tail < shorter - start, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let n = a.count - start - tail, m = b.count - start - tail
        if n == 0, m == 0 { return [] }
        guard abs(n - m) <= maximumEdits else { return nil }

        // `reach[k]` is how far into `old` a path on diagonal `k` has come.
        let middle = maximumEdits + 1
        var reach = [Int](repeating: 0, count: 2 * middle + 1), history: [[Int]] = [], steps = 0, isDone = false
        for edits in 0...maximumEdits {
            history.append(reach)
            for k in stride(from: -edits, through: edits, by: 2) {
                let isDown = k == -edits || k != edits && reach[middle + k - 1] < reach[middle + k + 1]
                var x = isDown ? reach[middle + k + 1] : reach[middle + k - 1] + 1
                while x < n, x - k < m, x - k >= 0, a[start + x] == b[start + x - k] {
                    x += 1
                    steps += 1
                }
                steps += 1
                guard steps <= maximumSteps else { return nil }
                reach[middle + k] = x
                if x >= n, x - k >= m { isDone = true; break }
            }
            if isDone { break }
        }
        guard isDone else { return nil }

        // Back along the path, noting the words both have.
        var same: [(Int, Int)] = [], x = n, y = m
        for edits in stride(from: history.count - 1, through: 0, by: -1) where x > 0 || y > 0 {
            let reach = history[edits], k = x - y
            let isDown = k == -edits || k != edits && reach[middle + k - 1] < reach[middle + k + 1]
            let fromX = edits == 0 ? 0 : isDown ? reach[middle + k + 1] : reach[middle + k - 1]
            let fromY = edits == 0 ? 0 : fromX - (isDown ? k + 1 : k - 1)
            while x > fromX, y > fromY {
                x -= 1
                y -= 1
                same.append((x, y))
            }
            x = fromX
            y = fromY
        }

        var changes: [Change] = [], oldEnd = 0, newEnd = 0
        for (x, y) in same.reversed() + [(n, m)] {
            if x > oldEnd || y > newEnd {
                changes.append(Change(old: (start + oldEnd)..<(start + x), new: (start + newEnd)..<(start + y)))
            }
            oldEnd = x + 1
            newEnd = y + 1
        }
        return changes
    }

    // MARK: Whether it is a correction

    private static func correction(
        _ old: [Word], _ new: [Word], _ isCommonWord: (String) -> Bool
    ) -> YapEditCorrection? {
        // One word for up to four ("yap shared store" → "YapSharedStore"), or two for one.
        guard (1...maximumHeardWords).contains(old.count), (1...2).contains(new.count),
              new.count == 1 || old.count == 1, !(old + new).contains(where: \.isUnsafe) else { return nil }
        // Words with a comma or a period between them are not one name.
        for words in [old, new] {
            guard !words.dropLast().contains(where: \.isMarkedAfter),
                  !words.dropFirst().contains(where: \.isMarkedBefore) else { return nil }
        }
        let heardWords = old.map { YapEditLearnSpelling.withoutPossessive($0.text) }
        let meantWords = new.map { YapEditLearnSpelling.withoutPossessive($0.text) }
        let heard = heardWords.joined(separator: " ").lowercased(), meant = meantWords.joined(separator: " ")
        guard isAcceptable(heard: heard, meant: meant) else { return nil }

        func isCommon(_ word: String) -> Bool {
            let word = word.lowercased()
            return stopWords.contains(word) || isCommonWord(word)
        }
        let isHeardCommon = heardWords.allSatisfy(isCommon)
        let hasCapital = meant.contains(where: \.isUppercase), isMeantCommon = meantWords.allSatisfy(isCommon)
        let hasOwnShape = meantWords.contains(where: YapEditLearnSpelling.hasOwnShape)
        // The capital at the start of a sentence says nothing about the word.
        let isPlainStart = old[0].isSentenceStart && old[0].text.first?.isUppercase == true || new[0].isSentenceStart
        let a = YapEditLearnSpelling.letters(heard), b = YapEditLearnSpelling.letters(meant)
        guard a.count >= 2, b.count >= 2 else { return nil }

        let confidence: YapEditCorrection.Confidence
        if a == b {
            // The same letters. What changed is the capitals, the spaces or the marks.
            func bare(_ words: [String]) -> [String] { words.map { $0.filter { $0.isLetter || $0.isNumber } } }
            if bare(heardWords) == bare(meantWords) {
                // Only the marks inside a word: "nodejs" → "node.js", but not "am" → "a.m".
                guard hasOwnShape, !isHeardCommon, a.count >= 4 else { return nil }
                confidence = .medium
            } else if hasOwnShape, !(YapEditLearnSpelling.isShouted(meant) && (isMeantCommon || a.count > 6)) {
                confidence = .high
            } else if old.count > new.count {
                if hasCapital {
                    let isKnownName = !isMeantCommon || !isHeardCommon
                    guard isKnownName || !isPlainStart else { return nil }
                    confidence = isKnownName ? .high : .medium
                } else {
                    // "can not" → "cannot"
                    guard !isMeantCommon, meant.allSatisfy({ $0.isLetter || $0.isNumber }),
                          !heardWords.allSatisfy({ stopWords.contains($0.lowercased()) }) else { return nil }
                    confidence = .medium
                }
            } else {
                guard hasCapital, !isMeantCommon, !isPlainStart, meant != meant.uppercased() else { return nil }
                confidence = .medium
            }
        } else {
            guard hasOwnShape && !YapEditLearnSpelling.isShouted(meant) || !isMeantCommon,
                  !meantWords.allSatisfy({ stopWords.contains($0.lowercased()) }),
                  !heardWords.allSatisfy({ stopWords.contains($0.lowercased()) }),
                  !isInflection(a, b) else { return nil }
            let likeness = YapEditLearnSpelling.similarity(a, b)
            let soundA = YapEditLearnSpelling.sound(heardWords), soundB = YapEditLearnSpelling.sound(meantWords)
            let soundsTheSame = soundA.count >= 2 && soundA == soundB
            if old.count > new.count {
                guard likeness >= 0.6 || soundsTheSame && likeness >= 0.5 else { return nil }
                confidence = likeness >= 0.72 && hasCapital ? .high : .medium
            } else {
                let isClose = likeness >= 0.8 || soundsTheSame && likeness >= 0.5
                let isPlausible = likeness >= 0.6
                    || likeness >= 0.34 && min(soundA.count, soundB.count) >= 3 && YapEditLearnSpelling.similarity(soundA, soundB) >= 0.75
                guard isClose || isPlausible else { return nil }
                // One name for another ("Ania" → "Anya") may be somebody else.
                let wasCapital = old[0].text.first?.isUppercase == true
                let wasName = wasCapital && !old[0].isSentenceStart
                // "Hello" → "Hallo": any word has a capital there.
                let capitalSaysNothing = wasCapital && new[0].isSentenceStart && !hasOwnShape
                confidence = isClose && hasCapital && !wasName && !capitalSaysNothing && new.count == 1 ? .high : .medium
            }
        }
        return YapEditCorrection(heard: heard, meant: meant, confidence: confidence, isHeardCommon: isHeardCommon)
    }

    /// Whether a pair may be kept at all. Asked again of everything that is read back from disk.
    static func isAcceptable(heard: String, meant: String) -> Bool {
        guard heard != meant else { return false }
        for side in [heard, meant] {
            guard side.utf8.count <= 4 * maximumPhraseLength, side.count <= maximumPhraseLength, !side.isEmpty,
                  side.unicodeScalars.filter({ $0.properties.isAlphabetic }).count >= 2,
                  side.unicodeScalars.allSatisfy({
                      $0 == " " || isWordy($0) || $0.properties.generalCategory == .nonspacingMark
                          || ".-_+#'&".unicodeScalars.contains($0)
                  }),
                  !side.split(separator: " ").contains(where: { YapEditLearnSensitivity.isSecretLabel(YapEditLearnPlainText.folded(String($0))) }),
                  YapEditLearnSensitivity.scan(side).isEmpty else { return false }
        }
        // "GPT 4" → "GPT 5" is another thing, not another spelling.
        let digits = [heard, meant].map { $0.filter(\.isNumber) }
        return digits[0] == digits[1] && digits[0].count < 4
    }

    /// "deploy" → "deployed", "file" → "files"
    private static func isInflection(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        let (short, long) = a.count < b.count ? (a, b) : (b, a)
        guard long.starts(with: short) else { return false }
        let ending = String(String.UnicodeScalarView(long[short.count...].compactMap(Unicode.Scalar.init)))
        return ["s", "es", "d", "ed", "ing", "er", "ers", "ly"].contains(ending)
    }

    static let stopWords: Set<String> = Set("""
        a an the to of in is it on or and for be do go so no my we he me at by as if up us you are was not but can had
        has have her him his how its our out she too use who all any one two this that with from they been will just
        like what when your were then than into also more some them here there where which would could should about
        their these those i am i'm it's let's please don't can't won't yes ok okay
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}

/// How words are written and how they sound. Everything here is given a word or a few, never a
/// whole text.
enum YapEditLearnSpelling {
    /// "Claude's" is "Claude".
    static func withoutPossessive(_ word: String) -> String {
        word.count > 3 && (word.hasSuffix("'s") || word.hasSuffix("'S")) ? String(word.dropLast(2)) : word
    }

    /// The letters and digits alone, without case and accents.
    static func letters(_ text: String) -> [UInt32] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).unicodeScalars
            .filter { $0.properties.isAlphabetic || $0.properties.numericType == .decimal }.map(\.value)
    }

    /// Written as no ordinary word is: "YapCore", "API", "node.js", "use_effect".
    static func hasOwnShape(_ word: String) -> Bool {
        let inner = word.dropFirst()
        if inner.contains(where: \.isUppercase) { return true }
        return inner.dropLast().contains { $0 == "." || $0 == "_" }
    }

    /// All capitals, as for emphasis.
    static func isShouted(_ text: String) -> Bool {
        text == text.uppercased() && !text.contains { $0 == "." || $0 == "_" }
    }

    /// The consonants of some words as they sound, voiced and unvoiced alike, with a vowel only
    /// where a word begins: "clod" and "Claude" are both KLT.
    static func sound(_ words: [String]) -> [UInt8] {
        var key: [UInt8] = []
        func push(_ letters: String) { for letter in letters.utf8 where key.last != letter { key.append(letter) } }
        for word in words {
            let letters = Array(word.lowercased().utf8.filter { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) })
            var index = 0
            while index < letters.count {
                let letter = Character(Unicode.Scalar(letters[index]))
                let next = index + 1 < letters.count ? Character(Unicode.Scalar(letters[index + 1])) : " "
                let isSoft = "eiy".contains(next)
                var taken = 1
                switch letter {
                case "a", "e", "i", "o", "u": if index == 0 { push("A") }
                case "y", "w", "h": if index == 0 { push(letter.uppercased()) }
                case "c":
                    if next == "h" { push("X"); taken = 2 } else if next == "k" { push("K"); taken = 2 } else { push(isSoft ? "S" : "K") }
                case "s": if next == "h" { push("X"); taken = 2 } else { push("S") }
                case "t": push("T"); if next == "h" { taken = 2 }
                case "p": if next == "h" { push("F"); taken = 2 } else { push("P") }
                case "g": if next == "h" { taken = 2 } else { push(isSoft ? "J" : "K") }
                case "b": push("P")
                case "d": push("T")
                case "k", "q": push("K")
                case "v": push("F")
                case "z": push("S")
                case "x": push("KS")
                default: push(letter.uppercased())
                }
                index += taken
            }
        }
        return key
    }

    /// One minus the share of letters that have to change. Nothing longer than this is compared.
    static let maximumLetters = 64

    static func similarity<Letter: Equatable>(_ a: [Letter], _ b: [Letter]) -> Double {
        let longest = max(a.count, b.count)
        guard longest > 0, longest <= maximumLetters, !a.isEmpty, !b.isEmpty else { return 0 }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let change = diagonal + (a[i - 1] == b[j - 1] ? 0 : 1)
                diagonal = row[j]
                row[j] = min(change, row[j] + 1, row[j - 1] + 1)
            }
        }
        return 1 - Double(row[b.count]) / Double(longest)
    }
}
