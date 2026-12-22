import Foundation

// Seams: the two places where text that was not typed letter by letter meets the text that
// was already there. This decides the space, the capital and the full stop at each one, and
// remembers which of them were its own doing, so the next punctuation mark can take them back.
//
// Nothing here touches the text. The caller applies what comes out, and does not ask at all in
// a field where every character counts: a password, a web address, an email address.

// MARK: - Repair

/// Where inserted text came from.
public enum YapSeamInsertKind: String, CaseIterable, Sendable {
    case dictation
    case paste
    case suggestion
    case glide

    /// A space is left ready for the next word. A paste ends where the clipboard ended.
    var leavesTrailingSpace: Bool { self != .paste }
}

/// What the end of an insert owes to Yap and not to the user.
public struct YapProvisionalTail: Equatable, Sendable {
    /// The last character is a space Yap added.
    public var hasSpace: Bool
    /// The last character before that space is a full stop the recognizer added.
    public var hasPeriod: Bool

    public init(hasSpace: Bool, hasPeriod: Bool) {
        self.hasSpace = hasSpace
        self.hasPeriod = hasPeriod
    }
}

/// Text ready to insert, and what was done to it.
public struct YapSeamRepair: Equatable, Sendable, YapRedactedDebugOutput {
    public var text: String
    public var addedLeadingSpace: Bool
    public var addedTrailingSpace: Bool
    public var lowercasedFirstWord: Bool
    public var strippedTrailingPeriod: Bool
    /// `nil` when the user owns every character at the end.
    public var provisionalTail: YapProvisionalTail?

    public init(
        text: String,
        addedLeadingSpace: Bool = false,
        addedTrailingSpace: Bool = false,
        lowercasedFirstWord: Bool = false,
        strippedTrailingPeriod: Bool = false,
        provisionalTail: YapProvisionalTail? = nil
    ) {
        self.text = text
        self.addedLeadingSpace = addedLeadingSpace
        self.addedTrailingSpace = addedTrailingSpace
        self.lowercasedFirstWord = lowercasedFirstWord
        self.strippedTrailingPeriod = strippedTrailingPeriod
        self.provisionalTail = provisionalTail
    }

    public var redactedSummary: String {
        "YapSeamRepair(\(text.count) characters, leading: \(addedLeadingSpace), trailing: \(addedTrailingSpace), "
            + "lowercased: \(lowercasedFirstWord), stripped: \(strippedTrailingPeriod))"
    }
}

public enum YapSeamRepairEngine {
    /// Fits `inserted` between `before` and `after`.
    ///
    /// - Parameters:
    ///   - before: The text before the cursor, without the letters a suggestion is about to
    ///     replace. Empty is the start of the field. `nil` is not known, and then nothing at the
    ///     leading seam is changed.
    ///   - after: The text after the cursor. `nil` is taken as nothing there.
    ///   - properNouns: Names that keep their capital, written as they should be: contacts,
    ///     vocabulary, learned terms. Up to three words each.
    public static func repair(
        before: String?,
        after: String?,
        inserted: String,
        kind: YapSeamInsertKind,
        properNouns: Set<String> = []
    ) -> YapSeamRepair {
        guard inserted.contains(where: { !$0.isWhitespace }) else { return YapSeamRepair(text: inserted) }

        // Spaces at the ends of dictation are the recognizer's. In a paste they are the user's.
        var body = Substring(inserted)
        var trailing = Substring()
        if kind != .paste {
            while let first = body.first, YapTextClass.isInlineSpace(first) { body.removeFirst() }
        }
        while let last = body.last, YapTextClass.isInlineSpace(last) { body.removeLast() }
        if kind == .paste { trailing = inserted[body.endIndex...] }

        // One pasted word may be a password or a code, where every character counts. It is set
        // apart by a space and not otherwise touched.
        let isProse = kind != .paste || body.contains(where: \.isWhitespace)
        var result = YapSeamRepair(text: "")
        let next = after?.first

        if isProse, let after, sentenceGoesOn(in: after), body.count > 1, endsWithSentencePeriod(body) {
            body.removeLast()
            result.strippedTrailingPeriod = true
        }

        if let before, let first = body.first, !first.isWhitespace {
            result.addedLeadingSpace = needsLeadingSpace(before: before, body: body)
            let context = result.addedLeadingSpace ? before + " " : before
            if isProse, isMidSentence(context), let lowered = lowercasingFirstWord(of: body, properNouns: properNouns) {
                body = Substring(lowered)
                result.lowercasedFirstWord = true
            }
        }

        result.addedTrailingSpace = trailing.isEmpty && needsTrailingSpace(body: body, next: next, kind: kind)
        result.text = (result.addedLeadingSpace ? " " : "") + body + trailing + (result.addedTrailingSpace ? " " : "")

        if kind != .paste {
            let tail = YapProvisionalTail(
                hasSpace: result.addedTrailingSpace,
                hasPeriod: kind == .dictation && endsWithSentencePeriod(body)
            )
            if tail.hasSpace || tail.hasPeriod { result.provisionalTail = tail }
        }
        return result
    }

    // MARK: Spaces

    /// What a word is set apart from by a space, besides letters and numbers.
    static let closingPunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "…", ")", "]", "}", "”", "’", "»", "%", "।"
    ]
    /// What sits flush against the word before it.
    private static let flushPunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "…", ")", "]", "}", "”", "»", "%", "।", "/", "°"
    ]
    /// What the word after it sits flush against.
    private static let flushOpeners: Set<Character> = ["(", "[", "{", "“", "‘", "«", "\"", "'", "@", "/", "#"]
    private static let contractionEndings: Set<String> = ["s", "t", "re", "ve", "ll", "d", "m"]

    private static func isWordStarter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    private static func needsLeadingSpace(before: String, body: Substring) -> Bool {
        guard let last = before.last, let first = body.first else { return false }
        guard isWordStarter(last) || closingPunctuation.contains(last) || YapTextClass.isEmoji(last) else {
            return false
        }
        if flushPunctuation.contains(first) { return false }
        if isUnspacedScript(last) || isUnspacedScript(first) { return false }
        if YapTextClass.isApostrophe(first) {
            // "Sam" and "'s" are one word. "said" and "'hello'" are two.
            let ending = body.dropFirst().prefix(while: \.isLetter).lowercased()
            if contractionEndings.contains(ending) { return false }
        }
        if first.isNumber, last == "." || last == "," || last == ":", before.dropLast().last?.isNumber == true {
            // "10:" and "30", "3." and "5".
            return false
        }
        return true
    }

    private static func needsTrailingSpace(body: Substring, next: Character?, kind: YapSeamInsertKind) -> Bool {
        guard let last = body.last, !last.isWhitespace, !isUnspacedScript(last) else { return false }
        // A closing straight quote looks like an opening one. Only a paste could end with an
        // opening one, and a paste gets a space only when a word follows.
        if flushOpeners.contains(last), last != "\"", last != "'" { return false }
        guard let next, !next.isNewline else { return kind.leavesTrailingSpace }
        if isUnspacedScript(next) { return false }
        return isWordStarter(next) || YapTextClass.isEmoji(next)
            || YapTextClass.openingDelimiters.contains(next) || next == "@" || next == "#"
    }

    /// Scripts written without spaces between words: Chinese, Japanese, Thai, Lao, Khmer, Burmese.
    static func isUnspacedScript(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        switch value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3000...0x30FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    // MARK: The full stop

    /// The text after the cursor belongs to the sentence the insert is in: a word right there,
    /// or a word in small letters after a space.
    private static func sentenceGoesOn(in after: String) -> Bool {
        guard let next = after.first else { return false }
        if isWordStarter(next) { return true }
        guard YapTextClass.isInlineSpace(next) else { return false }
        return after.first { !YapTextClass.isInlineSpace($0) }?.isLowercase == true
    }

    /// `text` ends with one full stop that ends a sentence: not an ellipsis, not "etc.", not
    /// "p.m.".
    static func endsWithSentencePeriod(_ text: Substring) -> Bool {
        guard text.last == "." else { return false }
        let rest = text.dropLast()
        guard let previous = rest.last, previous != ".", !previous.isWhitespace else { return false }
        let token = lastToken(of: text)
        if YapAutoCapEvaluator.abbreviations.contains(token.lowercased()) { return false }
        let letters = token.split(separator: ".", omittingEmptySubsequences: false).dropLast()
        return !(letters.count > 1 && letters.allSatisfy { $0.count == 1 && $0.first?.isLetter == true })
    }

    private static func lastToken(of text: Substring) -> Substring {
        text.lastIndex(where: \.isWhitespace).map { text[text.index(after: $0)...] } ?? text
    }

    // MARK: The capital

    /// Before a name, not before a sentence.
    private static let titles: Set<String> = [
        "mr", "mr.", "mrs", "mrs.", "ms", "ms.", "dr", "dr.", "prof", "prof.", "shri", "smt", "smt."
    ]

    /// Whether a sentence is under way at the end of `before`, so that the next word has no
    /// capital of its own.
    static func isMidSentence(_ before: String) -> Bool {
        // A handle, a tag and a path keep the case they came with.
        if let last = before.last, last == "@" || last == "#" || last == "/" { return false }

        let line = before[(before.lastIndex(where: \.isNewline).map(before.index(after:)) ?? before.startIndex)...]
        // Nothing but a bullet, a check box or a quotation mark: the line starts here.
        guard line.contains(where: { $0.isLetter || $0.isNumber }) else { return false }

        var text = line
        while let last = text.last, YapTextClass.isInlineSpace(last) || YapTextClass.isEmoji(last) {
            text.removeLast()
        }
        // "1." and "2)" at the start of a line number it.
        if let mark = text.last, mark == "." || mark == ")",
           text.dropLast().drop(while: \.isWhitespace).allSatisfy(\.isNumber) {
            return false
        }
        let token = lastToken(of: text)
        if titles.contains(token.lowercased()) { return false }
        if token.count == 2, token.last == ".", let initial = token.first, initial.isUppercase { return false }

        let sawEmoji = line.reversed().first { !YapTextClass.isInlineSpace($0) }.map(YapTextClass.isEmoji) ?? false
        return !YapAutoCapEvaluator.isSentenceStart(
            contextBefore: sawEmoji ? text + " " : String(line), startsAtFieldStart: true
        )
    }

    /// `text` with a small first letter, or `nil` when the capital belongs to the word.
    static func lowercasingFirstWord(of text: Substring, properNouns: Set<String>) -> String? {
        let words = text.split(maxSplits: 3, whereSeparator: \.isWhitespace).prefix(3).map(trimmingPunctuation)
        guard let word = words.first, let first = word.first, first.isUppercase else { return nil }
        if let lead = text.first, lead == "@" || lead == "#" || lead == "/" { return nil }

        // An address, a file name, a version: not a word to be respelled.
        let isPlain = word.allSatisfy { $0.isLetter || YapTextClass.isApostrophe($0) || $0 == "-" }
        guard isPlain, !word.dropFirst().contains(where: \.isUppercase) else { return nil }

        let head = word.prefix { $0.isLetter }
        // "I", "I'm", "X-ray", "plan B". Of the single letters only "A" is a word to lower.
        if head.count == 1, head != "A" || head.count != word.count { return nil }

        let plain = word.replacingOccurrences(of: "’", with: "'")
        let base = plain.hasSuffix("'s") ? String(plain.dropLast(2)) : plain
        var phrases = [plain, base]
        for count in 2...3 where words.count >= count {
            phrases.append(words.prefix(count).joined(separator: " "))
        }
        guard !phrases.contains(where: { commonProperNouns.contains($0) || properNouns.contains($0) }) else {
            return nil
        }
        return text[..<word.startIndex] + first.lowercased() + text[text.index(after: word.startIndex)...]
    }

    private static func trimmingPunctuation(_ word: Substring) -> Substring {
        var word = word
        while let first = word.first, !first.isLetter, !first.isNumber { word.removeFirst() }
        while let last = word.last, !last.isLetter, !last.isNumber { word.removeLast() }
        return word
    }

    /// Names that are never an ordinary word. "May", "March", "Turkey" and "Apple" are, so the
    /// caller's own list has to speak for them.
    static let commonProperNouns: Set<String> = [
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
        "January", "February", "April", "June", "July", "August", "September", "October", "November", "December",
        "Christmas", "Easter", "Diwali", "Holi", "Eid", "Ramadan", "Navratri", "Thanksgiving", "Hanukkah",
        "English", "Hindi", "Hinglish", "Punjabi", "Tamil", "Telugu", "Marathi", "Bengali", "Gujarati", "Kannada",
        "Malayalam", "Urdu", "Sanskrit", "Spanish", "French", "German", "Italian", "Portuguese", "Japanese",
        "Chinese", "Korean", "Arabic", "Russian", "Dutch", "Indian", "American", "British", "European",
        "India", "America", "England", "Britain", "Scotland", "Ireland", "France", "Germany", "Spain", "Italy",
        "Japan", "Canada", "Australia", "Singapore", "Dubai", "Europe", "Asia", "Africa", "Pakistan", "Nepal",
        "Bangladesh", "Mexico", "Brazil", "Russia", "Korea", "Vietnam", "Thailand", "Indonesia", "Switzerland",
        "Delhi", "Mumbai", "Bangalore", "Bengaluru", "Hyderabad", "Chennai", "Kolkata", "Pune", "Gurgaon",
        "Gurugram", "Noida", "Jaipur", "Goa", "London", "Paris", "Berlin", "Tokyo", "Sydney", "Toronto",
        "New York", "New Delhi", "New Zealand", "New Jersey", "San Francisco", "San Diego", "Los Angeles",
        "Las Vegas", "Hong Kong", "Sri Lanka", "South Africa", "South Korea", "United States", "United Kingdom",
        "Google", "Microsoft", "Netflix", "Spotify", "Instagram", "Facebook", "Twitter", "Uber", "Tesla",
        "Samsung", "Android", "Gmail", "Wikipedia", "Swiggy", "Zomato", "Flipkart", "Paytm", "Claude", "Siri",
        "Mr", "Mrs", "Ms", "Dr", "God", "Internet"
    ]
}

// MARK: - The provisional tail

/// An edit at the cursor: take away, then put in.
public struct YapProvisionalEdit: Equatable, Sendable {
    /// Characters to delete before the cursor first.
    public var deleteCount: Int
    public var insert: String

    public init(deleteCount: Int, insert: String) {
        self.deleteCount = deleteCount
        self.insert = insert
    }
}

/// Remembers which characters just before the cursor were Yap's idea, so that a punctuation
/// mark typed next replaces them: "home. " and "?" make "home? ", never "home. ?" or "home.?".
public struct YapProvisionalTailTracker: Equatable, Sendable {
    /// The marks that take the place of a provisional tail.
    public static let marks: Set<Character> = [",", ".", "?", "!", ";", ":"]

    public private(set) var tail: YapProvisionalTail?

    public init() {}

    /// `repair` has been inserted and the cursor is right after it.
    public mutating func landed(_ repair: YapSeamRepair) {
        tail = repair.provisionalTail
    }

    /// Anything else happened at the cursor: a letter, a delete, a move, another field.
    public mutating func invalidate() {
        tail = nil
    }

    /// A punctuation mark is about to be typed.
    ///
    /// - Parameter before: The text before the cursor, to check that the tail is still there.
    ///   `nil` when the app does not say, and then what was inserted is trusted.
    /// - Returns: What to do in place of inserting the mark, or `nil` to insert it as usual.
    ///   An edit that deletes and inserts nothing means the mark is there already: the user
    ///   typed the full stop the recognizer had put in.
    public mutating func punctuationTyped(_ mark: Character, before: String?) -> YapProvisionalEdit? {
        guard let current = tail else { return nil }
        let expected = (current.hasPeriod ? "." : "") + (current.hasSpace ? " " : "")
        guard Self.marks.contains(mark), before.map({ $0.hasSuffix(expected) }) ?? true else {
            tail = nil
            return nil
        }
        // From here on the mark is the user's. The space after it is still Yap's.
        tail = current.hasSpace ? YapProvisionalTail(hasSpace: true, hasPeriod: false) : nil
        if current.hasPeriod, mark == "." {
            return YapProvisionalEdit(deleteCount: 0, insert: "")
        }
        return YapProvisionalEdit(deleteCount: expected.count, insert: String(mark) + (current.hasSpace ? " " : ""))
    }
}
