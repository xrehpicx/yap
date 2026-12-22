import Foundation

// In Your Own Hand: a dictation into a chat reads the way the rest of that chat is typed.
// "Sounds good." after "yeah im omw" becomes "sounds good". Only capitals at the start of a
// sentence and one closing period are ever touched; no word is changed.

public enum YapOwnHandMode: String, Codable, CaseIterable, Sendable {
    /// Follow what is already in the field.
    case matchMyTyping
    /// Leave the dictation exactly as it was formatted.
    case asSpoken

    public static let `default`: YapOwnHandMode = .matchMyTyping
}

/// What is known about the field before anything in it is read.
public struct YapOwnHandFieldStyle: Codable, Equatable, Sendable {
    public enum Register: String, Codable, Sendable {
        case chat
        /// Mail, Notes, documents: always properly written, whatever is in the field.
        case formal
        case unspecified
    }

    public var register: Register
    /// Fields of this kind usually start sentences in lowercase.
    public var prefersRelaxedCaps: Bool
    /// Fields of this kind usually leave the last period out.
    public var prefersNoTrailingPeriod: Bool
    /// A password, code or address field. Its text is not looked at.
    public var isSensitive: Bool

    public init(
        register: Register = .unspecified,
        prefersRelaxedCaps: Bool = false,
        prefersNoTrailingPeriod: Bool = false,
        isSensitive: Bool = false
    ) {
        self.register = register
        self.prefersRelaxedCaps = prefersRelaxedCaps
        self.prefersNoTrailingPeriod = prefersNoTrailingPeriod
        self.isSensitive = isSensitive
    }
}

/// How this person writes in chats, for a field with nothing in it yet. Four numbers, and
/// none of the messages they came from.
public struct YapChatStyleProfile: Codable, Equatable, Sendable {
    /// Messages of each kind before the profile says anything.
    public static let minimumEvidence = 5
    static let requiredShare = 0.7
    /// Counts are halved here, so a habit that changes shows within a few dozen messages.
    static let cap = 60

    public private(set) var relaxedStarts: Int
    public private(set) var capitalStarts: Int
    public private(set) var openEndings: Int
    public private(set) var periodEndings: Int

    public init() {
        self.init(relaxedStarts: 0, capitalStarts: 0, openEndings: 0, periodEndings: 0)
    }

    /// Counts are brought into the range `observe` keeps them in, so that no saved profile,
    /// however damaged, can overflow the sums made of them.
    init(relaxedStarts: Int, capitalStarts: Int, openEndings: Int, periodEndings: Int) {
        func bounded(_ count: Int) -> Int { min(max(0, count), Self.cap) }
        self.relaxedStarts = bounded(relaxedStarts)
        self.capitalStarts = bounded(capitalStarts)
        self.openEndings = bounded(openEndings)
        self.periodEndings = bounded(periodEndings)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            relaxedStarts: try c.decode(Int.self, forKey: .relaxedStarts),
            capitalStarts: try c.decode(Int.self, forKey: .capitalStarts),
            openEndings: try c.decode(Int.self, forKey: .openEndings),
            periodEndings: try c.decode(Int.self, forKey: .periodEndings)
        )
    }

    private enum CodingKeys: String, CodingKey { case relaxedStarts, capitalStarts, openEndings, periodEndings }

    /// Counts one message the person typed and sent. Not a dictated one: Yap's own
    /// formatting is not their hand.
    public mutating func observe(typedMessage: String, style: YapOwnHandFieldStyle, isPrivacyLocked: Bool) {
        guard !isPrivacyLocked, !style.isSensitive, style.register == .chat else { return }
        let evidence = YapInYourOwnHandFormatter.evidence(in: typedMessage + "\n")
        if evidence.relaxed != evidence.capital {
            if evidence.relaxed > evidence.capital { relaxedStarts += 1 } else { capitalStarts += 1 }
        }
        if evidence.open != evidence.period {
            if evidence.open > evidence.period { openEndings += 1 } else { periodEndings += 1 }
        }
        if relaxedStarts + capitalStarts > Self.cap {
            relaxedStarts /= 2
            capitalStarts /= 2
        }
        if openEndings + periodEndings > Self.cap {
            openEndings /= 2
            periodEndings /= 2
        }
    }

    /// `nil` until there is enough to go by.
    public var prefersRelaxedCaps: Bool? { Self.verdict(relaxedStarts, against: capitalStarts) }
    public var prefersNoTrailingPeriod: Bool? { Self.verdict(openEndings, against: periodEndings) }

    private static func verdict(_ yes: Int, against no: Int) -> Bool? {
        let total = yes + no
        guard total >= minimumEvidence else { return nil }
        return Double(yes) / Double(total) >= requiredShare
    }
}

public enum YapInYourOwnHandFormatter {
    /// - Parameters:
    ///   - dictated: the dictation, already formatted.
    ///   - contextBefore: `documentContextBeforeInput`.
    ///   - profile: what was learned from this person's chats, for a field that is empty.
    ///   - properNames: names to keep capitalized (contacts, vocabulary). A name that is not
    ///     an everyday word is kept without being listed.
    public static func format(
        _ dictated: String,
        contextBefore: String?,
        style: YapOwnHandFieldStyle,
        mode: YapOwnHandMode = .default,
        profile: YapChatStyleProfile? = nil,
        properNames: Set<String> = []
    ) -> String {
        guard mode == .matchMyTyping, style.register != .formal, !style.isSensitive, !dictated.isEmpty else {
            return dictated
        }
        let hand = hand(contextBefore: contextBefore ?? "", style: style, profile: profile)
        var output = dictated
        if hand.relaxedCaps {
            output = relaxingSentenceStarts(output, properNames: Set(properNames.map { $0.lowercased() }))
        }
        if hand.noTrailingPeriod { output = droppingTrailingPeriod(output) }
        return output
    }

    // MARK: - Reading The Field

    struct Evidence: Equatable {
        var relaxed = 0
        var capital = 0
        var open = 0
        var period = 0
    }

    /// The field's own text first, then what was learned, then what its kind suggests.
    private static func hand(
        contextBefore: String, style: YapOwnHandFieldStyle, profile: YapChatStyleProfile?
    ) -> (relaxedCaps: Bool, noTrailingPeriod: Bool) {
        let seen = evidence(in: contextBefore)
        // The profile is about chats, and says nothing about a field that is not one.
        let learned = style.register == .chat ? profile : nil

        let relaxedCaps: Bool
        if seen.relaxed != seen.capital {
            relaxedCaps = seen.relaxed > seen.capital
        } else {
            relaxedCaps = learned?.prefersRelaxedCaps ?? style.prefersRelaxedCaps
        }

        let noTrailingPeriod: Bool
        if seen.open != seen.period {
            noTrailingPeriod = seen.open > seen.period
        } else if seen.relaxed != seen.capital {
            // Nothing in the field has ended yet: whoever skips the capitals skips the
            // period, and whoever writes capitals is asked no more than the field says.
            noTrailingPeriod = relaxedCaps || (learned?.prefersNoTrailingPeriod ?? style.prefersNoTrailingPeriod)
        } else {
            noTrailingPeriod = learned?.prefersNoTrailingPeriod ?? style.prefersNoTrailingPeriod
        }
        return (relaxedCaps, noTrailingPeriod)
    }

    static func evidence(in text: String) -> Evidence {
        var evidence = Evidence()
        for start in sentenceStarts(in: text) {
            let word = word(at: start, in: text)
            guard let first = word.first, first.isLetter, !isLink(word, at: start, in: text) else { continue }
            if first.isLowercase {
                // "iPhone" starts that way in anybody's hand.
                if !word.contains(where: \.isUppercase) { evidence.relaxed += 1 }
            } else if first.isUppercase, word == "I" || !isInitialism(word) {
                evidence.capital += 1
            }
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard let last = line.last else { continue }
            if last == ".", !line.hasSuffix("..") {
                evidence.period += 1
            } else if index < lines.count - 1, last.isLetter || last.isNumber {
                // The last line may simply not be finished; one that was left is.
                evidence.open += 1
            }
        }
        return evidence
    }

    // MARK: - Writing

    private static func relaxingSentenceStarts(_ text: String, properNames: Set<String>) -> String {
        // Each step here goes over the text once, however many sentences it has.
        let starts = sentenceStarts(in: text)
        let midSentence = wordsCapitalizedMidSentence(in: text, starts: Set(starts))
        var output = ""
        var copied = text.startIndex
        for start in starts {
            let word = word(at: start, in: text)
            guard shouldRelax(
                word, at: start, in: text, properNames: properNames, capitalizedMidSentence: midSentence
            ) else { continue }
            output += text[copied..<start]
            output += text[start].lowercased()
            copied = text.index(after: start)
        }
        return output + text[copied...]
    }

    /// Only a word known to be an everyday one loses its capital. Anything else could be a
    /// name, and a name in lowercase is a mistake where a stray capital is not.
    private static func shouldRelax(
        _ word: String, at start: String.Index, in text: String, properNames: Set<String>,
        capitalizedMidSentence: Set<String>
    ) -> Bool {
        guard let first = word.first, first.isUppercase, first.isASCII,
              !isInitialism(word), !word.dropFirst().contains(where: \.isUppercase),
              !isLink(word, at: start, in: text) else { return false }
        let plain = word.replacingOccurrences(of: "’", with: "'").lowercased()
        // I, I'm, I'll, I'd, I've.
        guard plain != "i", !plain.hasPrefix("i'") else { return false }
        let stem = plain.hasSuffix("'s") ? String(plain.dropLast(2)) : plain
        guard !properNames.contains(plain), !properNames.contains(stem), isEveryday(plain) || isEveryday(stem) else {
            return false
        }

        let rest = text[text.index(start, offsetBy: word.count)...]
        let next = rest.first == " " ? Self.word(at: rest.index(after: rest.startIndex), in: text) : ""
        let nextPlain = next.replacingOccurrences(of: "’", with: "'").lowercased()
        // "Will is here", "Mark's coming".
        if namesThatAreWords.contains(stem), stem != plain || verbsAfterNames.contains(nextPlain) { return false }
        // "New York", "United Airlines".
        if wordsThatOpenNames.contains(plain), next.first?.isUppercase == true,
           nextPlain != "i", !nextPlain.hasPrefix("i'") { return false }
        // A name somewhere else in the same dictation: "Bill is due. I asked Bill."
        return !namesThatAreWords.contains(stem) || !capitalizedMidSentence.contains(word)
    }

    /// One closing period goes. An ellipsis stays, and so does the period of "p.m." or "etc.".
    private static func droppingTrailingPeriod(_ text: String) -> String {
        let end = text.lastIndex { !$0.isWhitespace }
        guard let end, text[end] == ".", end > text.startIndex else { return text }
        let body = text[..<end]
        guard let last = body.last, last != "." else { return text }
        let lastWord = body.split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
        guard !lastWord.contains(".") || isLinkOrNumber(lastWord), !abbreviations.contains(lastWord) else { return text }
        var output = text
        output.remove(at: end)
        return output
    }

    // MARK: - Words

    /// Where each sentence and each line begins, past any quote, bracket or bullet.
    private static func sentenceStarts(in text: String) -> [String.Index] {
        var starts: [String.Index] = []
        var isWaiting = true
        /// The last ".", "!", "?" or "…", while nothing after it carries the sentence on.
        var end: String.Index?
        for index in text.indices {
            let character = text[index]
            if character.isNewline {
                isWaiting = true
                end = nil
            } else if character.isWhitespace {
                // Looked at here and not at every stop, so "a.b.c.d" is read back only once.
                if let stop = end, !isAbbreviation(endingAt: stop, in: text) { isWaiting = true }
                end = nil
            } else if character.isLetter || character.isNumber {
                if isWaiting { starts.append(index) }
                isWaiting = false
                end = nil
            } else if ".!?…".contains(character) {
                end = index
            } else if !"\"'”’)]".contains(character) {
                // A closing quote or bracket keeps a sentence ended; a comma does not.
                end = nil
            }
        }
        return starts
    }

    private static func isAbbreviation(endingAt index: String.Index, in text: String) -> Bool {
        guard text[index] == "." else { return false }
        // Back by scalars and only so far. A step back by characters can cost the whole text:
        // in a row of flags, which two letters make a pair depends on where the row begins.
        let scalars = text.unicodeScalars
        var start = index
        var length = 0
        while start > scalars.startIndex {
            let before = scalars.index(before: start)
            if scalars[before].properties.isWhitespace { break }
            length += 1
            guard length <= maxAbbreviationScalars else { return false }
            start = before
        }
        let plain = String(scalars[start..<index]).lowercased()
        return abbreviations.contains(plain) || (plain.contains(".") && !isLinkOrNumber(plain))
    }

    private static func word(at start: String.Index, in text: String) -> String {
        let word = text[start...].prefix(while: isWordCharacter)
        return word.trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
    }

    /// "NASA", "OK", "B2B". A lone "A" is a word.
    private static func isInitialism(_ word: String) -> Bool {
        word.filter(\.isLetter).count > 1 && !word.contains(where: \.isLowercase)
    }

    private static func isLink(_ word: String, at start: String.Index, in text: String) -> Bool {
        let token = text[start...].prefix { !$0.isWhitespace }
        return token.contains("@") || token.contains("://") || token.contains("_") || token.contains("/")
            || token.dropFirst(word.count).first == "." && token.dropFirst(word.count + 1).first?.isLetter == true
    }

    /// "example.com" or "3.5", and not "p.m".
    private static func isLinkOrNumber(_ word: String) -> Bool {
        word.split(separator: ".").contains { $0.count > 1 } || word.contains(where: \.isNumber)
    }

    /// Every word with a capital that does not begin a sentence.
    private static func wordsCapitalizedMidSentence(in text: String, starts: Set<String.Index>) -> Set<String> {
        var words: Set<String> = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isLetter || text[index].isNumber else {
                index = text.index(after: index)
                continue
            }
            let end = text[index...].firstIndex { !isWordCharacter($0) } ?? text.endIndex
            if text[index].isUppercase, !starts.contains(index) { words.insert(word(at: index, in: text)) }
            index = end
        }
        return words
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "'" || character == "’"
    }

    private static func isEveryday(_ word: String) -> Bool {
        if everydayWords.contains(word) { return true }
        // Endings the list does not spell out: "refactoring", "shipped", "honestly".
        for ending in ["ing", "ed", "es", "s", "ly", "er"] where word.hasSuffix(ending) {
            let stem = String(word.dropLast(ending.count))
            guard stem.count >= 3 else { continue }
            if everydayWords.contains(stem) || everydayWords.contains(stem + "e") { return true }
            if stem.last == stem.dropLast().last, everydayWords.contains(String(stem.dropLast())) { return true }
        }
        return false
    }

    /// Yap's own word list, without the names, days and months it writes with a capital.
    private static let everydayWords: Set<String> = {
        var words: Set<String> = [
            "gonna", "wanna", "gotta", "omw", "btw", "yup", "nah", "hmm", "ugh", "wow", "okay", "ok", "congrats",
        ]
        for word in YapGlideWordList.source.split(whereSeparator: \.isWhitespace)
        where word.first?.isLowercase == true && !word.contains(where: \.isUppercase) {
            words.insert(String(word))
        }
        return words
    }()

    private static let namesThatAreWords: Set<String> = [
        "will", "mark", "may", "bill", "grace", "hope", "rose", "jack", "frank", "art", "june", "april", "august",
        "joy", "faith", "summer", "dawn", "drew", "rob", "sue", "pat", "nick", "chase", "hunter", "ray", "dean",
        "grant", "max", "miles", "rich", "lily", "ivy", "ruby", "amber", "jade", "angel", "christian", "gene",
        "chuck", "cliff", "don", "guy", "penny", "ginger", "holly", "daisy", "robin", "skip", "wade", "ward",
    ]
    private static let verbsAfterNames: Set<String> = [
        "is", "isn't", "was", "wasn't", "has", "hasn't", "had", "said", "says", "will", "won't", "would", "can",
        "can't", "could", "and", "just", "told", "asked", "wants", "wanted", "needs", "thinks", "knows", "went",
        "got", "did", "didn't", "does", "doesn't", "sent", "called", "came", "made", "loves", "likes",
    ]
    private static let wordsThatOpenNames: Set<String> = [
        "new", "united", "north", "south", "east", "west", "great", "saint", "mount", "lake", "big", "apple",
        "uncle", "aunt", "doctor", "president", "queen", "king", "prince", "princess", "red", "white", "black",
        "blue", "green", "golden", "central", "royal", "air", "bank", "general", "windows", "face",
    ]
    /// Longer than any in the list, with room for a few initials ("J.R.R.").
    private static let maxAbbreviationScalars = 16
    private static let abbreviations: Set<String> = [
        "etc", "mr", "mrs", "ms", "dr", "prof", "st", "jr", "sr", "vs", "inc", "ltd", "co", "approx",
        "a.m", "p.m", "e.g", "i.e", "u.s", "u.k",
    ]
}
