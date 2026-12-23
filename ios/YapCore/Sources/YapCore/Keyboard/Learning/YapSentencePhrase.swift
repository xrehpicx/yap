import Foundation

/// One sentence, or part of one, that may be offered: its text, and each word as a number,
/// so that six hundred of them can be gone through at a key press without reading a letter.
struct YapSentencePhrase: Equatable, Sendable {
    /// Single spaces, and no mark at the end.
    let text: String
    /// One for each word of `text`.
    let hashes: [UInt64]

    /// `nil` for no words, or a word nobody types.
    init?(_ raw: String) {
        let text = YapSentenceText.withoutFinalMarks(raw.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        let words = text.split(separator: " ")
        guard !words.isEmpty, words.allSatisfy({ $0.utf8.count <= YapSentenceText.maximumWordBytes }) else { return nil }
        self.text = text
        hashes = words.map { YapSentenceText.hash($0) }
    }

    /// The same for the same words, whatever their capitals and marks.
    var id: UInt64 { YapSentenceText.joined(hashes[...]) }
    var wordCount: Int { hashes.count }

    /// Where in the phrase the end of `tail` is found.
    struct Match: Equatable {
        /// The first word after what was matched.
        var next: Int
        /// How many words were matched, three at the most.
        var length: Int
        /// The phrase begins with what was matched.
        var isFromStart: Bool { next == length }
    }

    /// The longest run at the end of `tail` that the phrase has with something after it. The
    /// earliest of equals.
    func match(_ tail: [UInt64]) -> Match? {
        guard let last = tail.last, hashes.count > 1 else { return nil }
        var best: Match?
        for place in 0..<(hashes.count - 1) where hashes[place] == last {
            var length = 1
            while length < 3, length < tail.count, length <= place,
                  hashes[place - length] == tail[tail.count - 1 - length] {
                length += 1
            }
            if length > best?.length ?? 0 { best = Match(next: place + 1, length: length) }
        }
        return best
    }

    /// The words from `next` on.
    func continuation(from next: Int) -> String {
        guard next > 0 else { return text }
        return text.split(separator: " ").dropFirst(next).joined(separator: " ")
    }
}

/// Small text rules the sentence engine shares.
enum YapSentenceText {
    static let maximumWordBytes = 32
    /// How much text before the cursor is looked at.
    static let contextLimit = 200

    struct Word: Equatable {
        var text: String
        var hash: UInt64
        /// Lowercased, without the marks around it.
        var key: String
    }

    private static let marks = CharacterSet.punctuationCharacters.union(.symbols)

    static func key(_ word: some StringProtocol) -> String {
        YapKeyboardEditDistance.normalized(word.trimmingCharacters(in: marks))
    }

    /// Of a word with its capitals and the marks around it left out. A piece that is only
    /// marks is one of its own.
    static func hash(_ word: some StringProtocol) -> UInt64 {
        let key = key(word)
        return hash(bytes: (key.isEmpty ? String(word) : key).utf8)
    }

    private static func hash(bytes: String.UTF8View) -> UInt64 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes { value = (value ^ UInt64(byte)) &* 0x100_0000_01B3 }
        return value
    }

    static func joined(_ hashes: ArraySlice<UInt64>) -> UInt64 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        for hash in hashes {
            value = (value ^ hash) &* 0x100_0000_01B3
            value ^= value >> 29
        }
        return value
    }

    static func withoutFinalMarks(_ text: String) -> String {
        var text = Substring(text)
        while let last = text.last, last.isWhitespace || ".!?…,;:-–—".contains(last) { text.removeLast() }
        return String(text)
    }

    /// The words of the sentence the cursor is in. Empty where a new one begins.
    static func openWords(in contextBefore: String) -> [Word] {
        openSentence(in: contextBefore).text.split(whereSeparator: \.isWhitespace).map { piece in
            let key = key(piece)
            return Word(text: String(piece), hash: hash(piece), key: key)
        }
    }

    /// The sentence at the end of `text`, which no full stop has ended yet.
    ///
    /// - Returns: The sentence, how many characters it and whatever follows it reach back
    ///   from the end, and whether where it begins was seen: `false` when `text` starts in
    ///   the middle of it, as far as anyone can tell.
    static func openSentence(in text: String) -> (text: String, reach: Int, hasBeginning: Bool) {
        let window = text.suffix(contextLimit)
        var start = window.startIndex
        var hasBeginning = false
        var place = window.startIndex
        while place < window.endIndex {
            let next = window.index(after: place)
            let character = window[place]
            if character.isNewline {
                start = next
                hasBeginning = true
            } else if YapTextClass.sentenceTerminators.contains(character), endsSentence(at: place, in: window) {
                start = next
                hasBeginning = true
            }
            place = next
        }
        while start < window.endIndex, window[start].isWhitespace { start = window.index(after: start) }
        let sentence = window[start...]
        var trimmed = sentence
        while let last = trimmed.last, last.isWhitespace { trimmed.removeLast() }
        return (String(trimmed), sentence.count, hasBeginning)
    }

    /// Whether the mark at `place` ends its sentence: it is not inside a number or an address,
    /// nor part of an abbreviation.
    private static func endsSentence(at place: Substring.Index, in text: Substring) -> Bool {
        let next = text.index(after: place)
        if next < text.endIndex {
            let following = text[next]
            guard following.isWhitespace || YapTextClass.sentenceTerminators.contains(following)
                || YapTextClass.closingDelimiters.contains(following)
            else { return false }
        }
        return text[place] != "." || !YapAutoCapEvaluator.isNonTerminalPeriod(text[...place])
    }

    private static let secretWords: Set<String> = [
        "password", "passwords", "passcode", "passphrase", "pin", "otp", "cvv", "cvc", "ssn", "2fa"
    ]

    /// Whether a text may be kept, or offered where it was not written: it holds no password,
    /// code, card number, key, address or link. It would rather leave out something harmless.
    static func isHarmless(_ text: String) -> Bool {
        guard text.utf8.count <= 2_000 else { return false }
        var digits = 0
        for byte in text.utf8 {
            digits = byte >= 48 && byte <= 57 ? digits + 1 : 0
            // Four in a row may be a PIN.
            if digits >= 4 || byte == UInt8(ascii: "@") || byte == UInt8(ascii: "\\") { return false }
        }
        if text.contains("://") || text.contains("www.") { return false }
        // Whatever is said about a password may have it in it.
        for word in text.split(whereSeparator: \.isWhitespace) where secretWords.contains(key(word)) { return false }
        return YapClipboardSafety.skipReason(text: text) == nil && !YapClipSecretScanner.findsSecret(in: text)
    }

    /// `text` with its first letter as the place it goes in asks for.
    ///
    /// - Parameter isCapital: It begins a sentence. Otherwise an everyday first word loses its
    ///   capital, and a name, "I'm" and "iPhone" keep theirs.
    static func opening(_ text: String, isCapital: Bool) -> String {
        guard let first = text.first else { return text }
        let word = text.prefix { !$0.isWhitespace }.trimmingCharacters(in: .punctuationCharacters)
        if isCapital {
            guard first.isLowercase, YapKeyboardCorrectorEngine.casePattern(of: word) == .lower else { return text }
            return first.uppercased() + text.dropFirst()
        }
        guard first.isUppercase, !YapGlideLexicon.shouldKeepUserTerm(word) else { return text }
        return first.lowercased() + text.dropFirst()
    }
}

/// How much of the text right before the cursor was typed on this keyboard, where and since
/// it may be learned. A number and nothing of the text.
///
/// A sentence is learned only if all of it lies in here. What was in the field already, what
/// came from another app, and what was typed under Privacy Lock does not, though it can be
/// read right there.
struct YapTypedRun: Equatable {
    /// In characters.
    private(set) var count = 0
    /// The sentence engine's epoch all of it belongs to.
    private(set) var epoch = 0
    /// Of the last sentence finished, until another letter is typed: "Done." with its full
    /// stop taken back and typed again is one sentence.
    private var finished: UInt64?

    /// - Parameter epoch: `nil` where nothing may be learned.
    mutating func inserted(_ text: String, epoch: Int?) {
        guard let epoch else { return forget() }
        if epoch != self.epoch {
            forget()
            self.epoch = epoch
        }
        count += text.count
        if text.contains(where: \.isLetter) { finished = nil }
    }

    /// Whatever goes beyond the run was not in it.
    mutating func deleted(_ number: Int) {
        count = max(count - max(number, 0), 0)
    }

    mutating func forget() {
        count = 0
        finished = nil
    }

    /// Whether `sentence` is finished for the first time.
    mutating func finishes(_ sentence: String) -> Bool {
        let id = YapSentenceText.joined(sentence.split(whereSeparator: \.isWhitespace).map { YapSentenceText.hash($0) }[...])
        guard finished != id else { return false }
        finished = id
        return true
    }
}
