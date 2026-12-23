import Foundation

// Pocket Drafts: a message dictated while nobody listens, to be dropped in later by typing two
// letters of who or what it is about.

/// A message for later.
public struct YapPocketDraft: Codable, Equatable, Identifiable, Sendable, YapRedactedDebugOutput {
    public static let maximumCharacters = 4_000

    public let id: UUID
    /// Who or what it is about. This is what a keyboard shows of it, and all that it shows.
    public private(set) var label: String
    public private(set) var text: String
    public let createdAt: Date

    /// `nil` for a text with nothing in it.
    ///
    /// - Parameter label: the user's own. Without one it is worked out: `YapPocketLabel`.
    public init?(id: UUID = UUID(), text: String, label: String? = nil, createdAt: Date = Date()) {
        let text = String(YapOnDeviceText.trimmed(text).prefix(Self.maximumCharacters))
        guard !text.isEmpty else { return nil }
        self.id = id
        self.text = text
        self.label = label.flatMap(YapPocketLabel.cleaned) ?? YapPocketLabel.suggested(for: text)
        self.createdAt = createdAt
    }

    /// Whether its time is up. One from the future was kept before the clock was set back.
    public func isExpired(keep: YapPocketKeep, now: Date) -> Bool {
        keep.lifetime.map { abs(now.timeIntervalSince(createdAt)) >= $0 } ?? false
    }

    public var entry: YapPocketEntry {
        YapPocketEntry(id: id, label: label, keys: YapPocketLabel.keys(label: label, text: text), createdAt: createdAt)
    }

    public var redactedSummary: String { "YapPocketDraft(\(text.count) graphemes)" }
}

/// What a keyboard holds of a draft: enough to find it, and not what it says.
public struct YapPocketEntry: Equatable, Identifiable, Sendable, YapRedactedDebugOutput {
    public let id: UUID
    public let label: String
    /// What it is found by, folded: the words of the label, and then what it is about.
    let keys: [String]
    public let createdAt: Date

    public var redactedSummary: String { "YapPocketEntry(\(keys.count) keys)" }
}

/// Names a draft by one word of it: whom it is to, or what it is about.
public enum YapPocketLabel {
    public static let maximumCharacters = 24
    /// For a draft that has no such word. Nothing of it is shown then.
    public static let fallback = "Draft"
    static let maximumTopics = 4

    private static let greetings: Set<String> = ["hi", "hey", "hello", "dear", "morning", "thanks", "thank", "sorry", "ok", "okay"]
    /// Words that begin sentences, or are in every message, and name nothing.
    private static let plain: Set<String> = [
        "tell", "ask", "please", "today", "tomorrow", "tonight", "yesterday", "monday", "tuesday", "wednesday", "thursday",
        "friday", "saturday", "sunday", "what", "when", "where", "which", "who", "why", "how", "yes", "no", "not", "don't",
        "can't", "won't", "didn't", "isn't", "let", "let's", "going", "know", "need", "want", "think", "about", "because",
        "running", "sorry", "good", "great", "back", "some", "more", "much", "here", "make", "come", "take", "send", "like",
        "get", "got", "see", "say", "said", "you're", "we're", "they're", "i've", "we've", "that's", "there's", "after", "before",
        "still", "maybe", "until", "again", "into", "over", "only", "than", "them", "could", "would", "should", "talk", "later",
        "soon", "everyone", "everybody", "something", "anything", "nothing"
    ]

    /// What the user typed as a label, on one line and cut to what a chip shows. `nil` when nothing
    /// is left of it.
    public static func cleaned(_ label: String) -> String? {
        let line = YapOnDeviceText.oneLine(String(label.prefix(200)))
        guard !line.isEmpty else { return nil }
        return line.count > maximumCharacters ? String(line.prefix(maximumCharacters - 1)) + "…" : line
    }

    /// The name in a greeting, a name further on, or the longest word that says something. Never a
    /// number, and never the whole of the draft.
    public static func suggested(for text: String) -> String {
        let words = words(of: text)
        // One word is all that it says.
        guard words.count > 1 else { return fallback }
        return (name(in: words) ?? topics(in: words).first).flatMap(cleaned) ?? fallback
    }

    static func keys(label: String, text: String) -> [String] {
        var keys: [String] = []
        let words = words(of: text)
        let named = label == fallback ? [] : label.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for word in named + [name(in: words)].compactMap({ $0 }) + topics(in: words) {
            let key = folded(word)
            if key.count >= YapPocketMatcher.minimumPrefix, !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    static func folded(_ word: String) -> String {
        word.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
    }

    private struct Word {
        var text: String
        var beginsSentence: Bool
    }

    /// The words that are all letters, so no code, amount or address is ever among them.
    private static func words(of text: String) -> [Word] {
        var words: [Word] = []
        var begins = true
        for piece in text.prefix(1_000).split(whereSeparator: \.isWhitespace) {
            let bare = piece.trimmingCharacters(in: .punctuationCharacters)
            if !bare.isEmpty, bare.allSatisfy({ $0.isLetter || YapTextClass.isApostrophe($0) || $0 == "-" }) {
                words.append(Word(text: bare, beginsSentence: begins))
            }
            begins = piece.last.map { YapTextClass.sentenceTerminators.contains($0) } ?? false
        }
        return words
    }

    private static func name(in words: [Word]) -> String? {
        if words.count > 1, greetings.contains(folded(words[0].text)), isName(words[1].text) { return owner(words[1].text) }
        return words.first { !$0.beginsSentence && isName($0.text) }.map { owner($0.text) }
    }

    private static func isName(_ word: String) -> Bool {
        guard word.count > 1, word.first?.isUppercase == true, word.dropFirst().contains(where: \.isLowercase) else { return false }
        let key = folded(word).replacingOccurrences(of: "’", with: "'")
        return !plain.contains(key) && !greetings.contains(key) && !key.hasPrefix("i'")
    }

    /// "Sarah's" is about Sarah.
    private static func owner(_ word: String) -> String {
        for ending in ["'s", "’s"] where word.hasSuffix(ending) { return String(word.dropLast(2)) }
        return word
    }

    private static func topics(in words: [Word]) -> [String] {
        var topics: [String] = []
        for word in words {
            let key = folded(word.text).replacingOccurrences(of: "’", with: "'")
            guard key.count >= 4, !plain.contains(key), !greetings.contains(key), !YapOnDeviceText.content(key).isEmpty,
                  !topics.contains(where: { folded($0) == key }) else { continue }
            topics.append(word.text)
        }
        // The first of the longest: long words say more, and what comes first is what it is about.
        return Array(topics.enumerated().sorted {
            ($1.element.count, $0.offset) < ($0.element.count, $1.offset)
        }.map(\.element).prefix(maximumTopics))
    }
}

/// Finds the drafts that a word being typed is the beginning of.
public struct YapPocketMatcher: Equatable, Sendable, YapRedactedDebugOutput {
    public static let minimumPrefix = 2
    /// As many as there is room for at the start of the bar.
    public static let maximumMatches = 2
    /// Nobody types more of a name than this to find it, and nothing longer is looked at.
    static let maximumPrefix = 24

    public let entries: [YapPocketEntry]

    /// - Parameter entries: newest first, as the store has them.
    public init(entries: [YapPocketEntry] = []) {
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// The word the cursor is right behind, exactly as it stands. `nil` when it is too short, or is
    /// part of something longer that is no word: an address, a code.
    public static func typedPrefix(before text: String) -> String? {
        var word: [Character] = []
        for character in text.reversed() {
            guard character.isLetter || character.isNumber else {
                guard character.isWhitespace || YapTextClass.openingDelimiters.contains(character) else { return nil }
                break
            }
            guard word.count < maximumPrefix else { return nil }
            word.append(character)
        }
        return word.count >= minimumPrefix ? String(word.reversed()) : nil
    }

    /// The label first, then what a draft is about, and the newest first in each.
    public func matches(for prefix: String) -> [YapPocketEntry] {
        let prefix = YapPocketLabel.folded(prefix)
        guard prefix.count >= Self.minimumPrefix else { return [] }
        let found = entries.enumerated().compactMap { place, entry in
            entry.keys.firstIndex { $0.hasPrefix(prefix) }.map { (rank: $0 == 0 ? 0 : 1, place: place, entry: entry) }
        }
        return found.sorted { ($0.rank, $0.place) < ($1.rank, $1.place) }.prefix(Self.maximumMatches).map(\.entry)
    }

    public var redactedSummary: String { "YapPocketMatcher(\(entries.count) entries)" }
}
