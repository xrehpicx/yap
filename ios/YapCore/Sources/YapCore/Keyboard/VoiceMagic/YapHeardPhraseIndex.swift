import Foundation

/// Something somebody said, as the index takes it.
public struct YapHeardTurn: Codable, Equatable, Sendable {
    public var speaker: String
    /// When it was said, as it is shown: "10:42".
    public var timestampLabel: String
    public var text: String
    public var recordedAt: Date

    public init(speaker: String, timestampLabel: String, text: String, recordedAt: Date) {
        self.speaker = speaker
        self.timestampLabel = timestampLabel
        self.text = text
        self.recordedAt = recordedAt
    }

    public init(_ turn: YapTranscriptTurn, timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let time = calendar.dateComponents([.hour, .minute], from: turn.timestamp)
        self.init(
            speaker: turn.speaker,
            timestampLabel: String(format: "%02d:%02d", time.hour ?? 0, time.minute ?? 0),
            text: turn.text,
            recordedAt: turn.timestamp
        )
    }
}

/// How a sentence being typed goes on, from what was heard.
public struct YapHeardCompletion: Equatable, Sendable {
    /// What was said: "14 March".
    public var text: String
    /// What to insert at the cursor: with a space in front when there is none yet, and
    /// without the letters already typed.
    public var insertText: String
    /// Who said it, and when: "Priya · 10:42".
    public var source: String
    public var recordedAt: Date
    /// It has a date, a time, a number or a name in it.
    public var isHighSignal: Bool
}

/// Heard: finishes a sentence with what somebody said a moment ago.
///
/// It holds the last things that were said and looks up the words just typed among them. A
/// wrong suggestion is worse than none, so it wants at least two words that say something to
/// agree, or three words in a row, and otherwise returns nothing.
///
/// It is a ring: the oldest goes when it is full. Give it no turns of a locked meeting; it
/// cannot tell. Keep it with `YapVoiceMagicStore<YapHeardPhraseIndex>`. Reading it cuts every
/// turn into words, so do that off the main thread; `completion` itself is quick.
public struct YapHeardPhraseIndex: YapVoiceMagicSnapshot, Equatable {
    public static let fileName = "yap.shared.heardPhrases.v1.json"
    public static let maximumFileBytes = 480_000
    public static let maximumEntries = 400
    /// A longer turn is kept in parts.
    static let maximumEntryCharacters = 240
    static let maximumPartsPerTurn = 12
    public static let defaultTTLSeconds: TimeInterval = 24 * 60 * 60

    /// The oldest first.
    public private(set) var entries: [YapHeardTurn]
    public var ttlSeconds: TimeInterval

    /// Where each pair of words is found: a hash of the two to the second one's place.
    private var places: [UInt64: [Place]] = [:]
    private var hashes: [[UInt64]] = []

    private struct Place {
        var entry: Int32
        var word: Int32
    }

    public init(turns: [YapHeardTurn] = [], ttlSeconds: TimeInterval = YapHeardPhraseIndex.defaultTTLSeconds) {
        self.ttlSeconds = ttlSeconds
        entries = []
        append(turns)
    }

    public init(transcript: [YapTranscriptTurn], ttlSeconds: TimeInterval = YapHeardPhraseIndex.defaultTTLSeconds, timeZone: TimeZone = .current) {
        self.init(turns: transcript.map { YapHeardTurn($0, timeZone: timeZone) }, ttlSeconds: ttlSeconds)
    }

    /// Adds what was said. Works the whole index out again, so add several at a time.
    public mutating func append(_ turns: [YapHeardTurn]) {
        let parts = turns.suffix(Self.maximumEntries).flatMap(Self.parts)
        entries = (entries + parts)
            .enumerated()
            .sorted { ($0.element.recordedAt, $0.offset) < ($1.element.recordedAt, $1.offset) }
            .map(\.element)
            .suffix(Self.maximumEntries)
        rebuild()
    }

    public static func == (first: YapHeardPhraseIndex, second: YapHeardPhraseIndex) -> Bool {
        first.entries == second.entries && first.ttlSeconds == second.ttlSeconds
    }

    // MARK: Keeping It

    private enum CodingKeys: String, CodingKey {
        case entries, ttlSeconds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            turns: try values.decode([YapHeardTurn].self, forKey: .entries),
            ttlSeconds: try values.decode(TimeInterval.self, forKey: .ttlSeconds)
        )
    }

    /// Once nothing in it is recent enough to be suggested.
    public func isExpired(now: Date) -> Bool {
        !entries.contains { isFresh($0, now: now) }
    }

    public func reduced() -> YapHeardPhraseIndex? {
        guard entries.count > 1 else { return nil }
        return YapHeardPhraseIndex(turns: Array(entries.suffix(entries.count / 2)), ttlSeconds: ttlSeconds)
    }

    private func isFresh(_ entry: YapHeardTurn, now: Date) -> Bool {
        let age = now.timeIntervalSince(entry.recordedAt)
        // A Mac's clock may be a little ahead.
        return age < ttlSeconds && age > -60
    }

    // MARK: Building

    private static func parts(of turn: YapHeardTurn) -> [YapHeardTurn] {
        func entry(_ text: String) -> YapHeardTurn {
            YapHeardTurn(
                speaker: String(turn.speaker.prefix(40)), timestampLabel: String(turn.timestampLabel.prefix(16)),
                text: text, recordedAt: turn.recordedAt
            )
        }
        let characters = Array(turn.text.prefix(maximumEntryCharacters * maximumPartsPerTurn))
        guard YapVoiceMagicText.hasWords(turn.text) else { return [] }
        guard characters.count > maximumEntryCharacters else { return [entry(String(characters))] }
        var parts: [YapHeardTurn] = []
        var start = 0
        while start < characters.count {
            var end = min(start + maximumEntryCharacters, characters.count)
            if end < characters.count {
                // After a sentence if there is one to end on, or between two words.
                let range = start..<end
                if let stop = range.last(where: { index in
                    index > start && characters[index].isWhitespace
                        && YapTextClass.sentenceTerminators.contains(characters[index - 1])
                }) {
                    end = stop
                } else if let space = range.last(where: { $0 > start && characters[$0].isWhitespace }) {
                    end = space
                }
            }
            let text = String(characters[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { parts.append(entry(text)) }
            start = end
        }
        return parts
    }

    private mutating func rebuild() {
        places.removeAll(keepingCapacity: true)
        hashes = entries.map { entry in YapVoiceMagicText.words(in: entry.text).map { Self.hash($0.normalized) } }
        for (entry, words) in hashes.enumerated() where words.count > 1 {
            for word in 1..<words.count {
                places[Self.pair(words[word - 1], words[word]), default: []]
                    .append(Place(entry: Int32(entry), word: Int32(word)))
            }
        }
    }

    private static func hash(_ word: String) -> UInt64 {
        word.utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }

    private static func pair(_ first: UInt64, _ second: UInt64) -> UInt64 {
        (first &* 0x9e37_79b9_7f4a_7c15) ^ second
    }

    // MARK: Looking Up

    static let longestTrigger = 5
    /// Places looked at closely, of all that agree.
    private static let maximumCandidates = 8

    /// How what is being typed goes on, or `nil` when nothing that was heard fits well.
    public func completion(
        documentContextBeforeInput: String?,
        isPrivacyLocked: Bool,
        isSensitiveField: Bool,
        now: Date = Date()
    ) -> YapHeardCompletion? {
        guard !isPrivacyLocked, !isSensitiveField, !entries.isEmpty,
              let context = documentContextBeforeInput, !context.isEmpty else { return nil }
        let typed = Self.sentence(in: context)
        guard typed.count > 1, let last = typed.last, last.trailing.isEmpty else { return nil }
        let endsInSpace = context.last?.isWhitespace == true
        if let found = completion(after: typed[...], now: now) {
            return Self.completion(found, inserting: endsInSpace ? found.text : " " + found.text)
        }
        // The last word may be the start of the answer.
        guard !endsInSpace, let found = completion(after: typed.dropLast(), now: now),
              found.text.count > last.core.count,
              YapVoiceMagicText.fold(String(found.text.prefix(last.core.count))) == YapVoiceMagicText.fold(last.core) else { return nil }
        return Self.completion(found, inserting: String(found.text.dropFirst(last.core.count)))
    }

    private struct Found {
        var text: String
        var entry: YapHeardTurn
        var isHighSignal: Bool
    }

    private static func completion(_ found: Found, inserting text: String) -> YapHeardCompletion {
        let source = [found.entry.speaker, found.entry.timestampLabel].filter { !$0.isEmpty }.joined(separator: " · ")
        return YapHeardCompletion(
            text: found.text, insertText: text, source: source,
            recordedAt: found.entry.recordedAt, isHighSignal: found.isHighSignal
        )
    }

    /// The last words typed, as far back as the sentence goes.
    private static func sentence(in context: String) -> [YapVoiceMagicText.Word] {
        let limit = 160
        let isCut = context.utf8.count > limit && context.count > limit
        var words = YapVoiceMagicText.words(in: Array(context.suffix(limit)))
        if isCut, !words.isEmpty { words.removeFirst() }
        if let start = words.lastIndex(where: \.startsSentence) { words.removeFirst(start) }
        // A line break ends it as well, with nothing typed on the new line.
        if let end = words.last?.end, context.suffix(limit).dropFirst(end).contains(where: \.isNewline) { return [] }
        return Array(words.suffix(longestTrigger + 1))
    }

    private func completion(after typed: ArraySlice<YapVoiceMagicText.Word>, now: Date) -> Found? {
        let typed = Array(typed.suffix(Self.longestTrigger))
        guard typed.count > 1, typed.dropLast().allSatisfy({ !$0.trailing.contains(where: YapTextClass.sentenceTerminators.contains) })
        else { return nil }
        let wanted = typed.map { Self.hash($0.normalized) }
        guard let agreeing = places[Self.pair(wanted[wanted.count - 2], wanted[wanted.count - 1])] else { return nil }

        // How much agrees, for a run of the last n words.
        var strength = [Int](repeating: 0, count: typed.count + 1)
        var content = strength
        for length in 1...typed.count {
            content[length] = content[length - 1] + (typed[typed.count - length].isContent ? 1 : 0)
            strength[length] = 2 * content[length] + length
        }

        var candidates: [(place: Place, length: Int)] = []
        for place in agreeing.reversed() {
            guard isFresh(entries[Int(place.entry)], now: now) else { continue }
            let words = hashes[Int(place.entry)]
            var length = 2
            while length < wanted.count, Int(place.word) - length >= 0,
                  words[Int(place.word) - length] == wanted[wanted.count - 1 - length] { length += 1 }
            guard content[length] >= 2 || (length >= 3 && content[length] >= 1) else { continue }
            candidates.append((place, length))
        }
        // Sorted from the latest, and what agrees as well stays in that order.
        candidates = candidates.enumerated()
            .sorted { ($1.element.length, $0.offset) < ($0.element.length, $1.offset) }
            .prefix(Self.maximumCandidates)
            .map(\.element)

        var best: (found: Found, score: Int)?
        for candidate in candidates {
            let entry = entries[Int(candidate.place.entry)]
            guard let (text, isHighSignal) = Self.span(in: entry.text, after: Int(candidate.place.word)) else { continue }
            // Three words in a row of which only one says much: only for something definite.
            guard isHighSignal || content[candidate.length] >= 2 else { continue }
            let score = strength[candidate.length] + (isHighSignal ? 2 : 0)
            if score > best?.score ?? 0 { best = (Found(text: text, entry: entry, isHighSignal: isHighSignal), score) }
        }
        return best?.found
    }

    // MARK: What Comes Next

    private static let leadingWords: Set<String> = ["next", "this", "last", "around", "about", "half", "quarter"]
    private static let units: Set<String> = [
        "am", "pm", "a.m", "p.m", "oclock", "percent", "minutes", "hours", "days", "weeks", "months", "years",
        "dollars", "euros", "pounds", "rupees", "hundred", "thousand", "million", "billion", "k", "km", "miles", "people"
    ]
    private static let conjunctions: Set<String> = [
        "because", "and", "but", "so", "or", "when", "if", "while", "since", "that", "which", "who", "then", "although", "unless"
    ]
    private static let connectors: Set<String> = ["of", "at", "and", "to", "past", "the", "de", "van", "von"]

    /// What was said after a word: up to the end of the date, number or name it leads to, or
    /// else a few words.
    private static func span(in text: String, after index: Int) -> (text: String, isHighSignal: Bool)? {
        let all = YapVoiceMagicText.words(in: text)
        guard index < all.count, all[index].trailing.isEmpty else { return nil }
        // To the end of the clause.
        var clause: [YapVoiceMagicText.Word] = []
        for word in all[(index + 1)...].prefix(8) {
            clause.append(word)
            if !word.trailing.isEmpty { break }
        }
        guard !clause.isEmpty else { return nil }

        func isSignal(_ at: Int) -> Bool {
            guard clause.indices.contains(at) else { return false }
            let word = clause[at]
            let isCapitalized = word.core.first?.isUppercase == true && !word.startsSentence
                && !YapVoiceMagicText.isFirstPerson(word.core)
            switch YapVoiceMagicText.kind(of: word.normalized) {
            case .day: return true
            case .month:
                return YapVoiceMagicText.isAlwaysCapitalized(word.normalized) || isCapitalized
                    || (at > 0 && YapVoiceMagicText.kind(of: clause[at - 1].normalized) == .number)
            case .number:
                // "One of them" is not a number.
                return word.core.lowercased() != "one" || isUnit(at + 1)
            case nil: return isCapitalized
            }
        }
        func isUnit(_ at: Int) -> Bool { clause.indices.contains(at) && units.contains(clause[at].normalized) }

        var start = 0
        while start < 3, start < clause.count, !isSignal(start),
              !clause[start].isContent || leadingWords.contains(clause[start].normalized) { start += 1 }
        var end: Int
        let isHighSignal = isSignal(start)
        if isHighSignal {
            end = start + 1
            while end < clause.count {
                if isSignal(end) || isUnit(end) && YapVoiceMagicText.kind(of: clause[end - 1].normalized) == .number
                    || units.contains(clause[end].normalized) && isUnit(end - 1) {
                    end += 1
                } else if connectors.contains(clause[end].normalized), isSignal(end + 1) {
                    end += 2
                } else {
                    break
                }
            }
        } else {
            // "Because of the audit" is another thought, not the rest of this one.
            guard !conjunctions.contains(clause[0].normalized) else { return nil }
            end = min(clause.count, 4)
            while end > 0, !clause[end - 1].isContent { end -= 1 }
            guard end > 0 else { return nil }
        }
        let characters = Array(text)
        return (String(characters[clause[0].start..<clause[end - 1].end]), isHighSignal)
    }
}
