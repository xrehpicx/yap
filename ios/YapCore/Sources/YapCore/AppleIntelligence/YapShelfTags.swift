import Foundation

// Shelf Tags: what an Ambient moment, a meeting or a note is about, in a few words, so that a search
// finds it by them and Vibes can say what the week kept coming back to.
//
// Apple's on-device model suggests them in the app (`YapShelfTaggerService`). What is kept of a
// suggestion is decided here, and so is what there is without the model. They are made from what was
// said, so they are as private as it is: under Privacy Lock there are none, in memory or on disk.

// MARK: - Tags

public struct YapShelfTags: Codable, Equatable, Sendable, YapPrivateContent {
    public enum Source: String, Codable, Sendable {
        case model
        /// Read off the words by rule, on an iPhone without Apple Intelligence.
        case words
    }

    public static let topicLimit = 4
    public static let actionLimit = 3
    static let topicLength = 28
    static let topicWords = 3
    static let actionLength = 60
    /// The moods there are. The model picks one of these.
    public static let moods = YapMoodTag.allCases.map(\.rawValue)

    /// Lowercase, one to three words each.
    public let topics: [String]
    public let mood: YapMoodTag?
    public let actions: [String]
    public let source: Source

    /// - Parameter text: what they were made from. An action that is not in it is dropped: the model
    ///   made it up. `nil` checks nothing.
    public init(topics: [String], mood: String?, actions: [String], source: Source, saidIn text: String? = nil) {
        self.topics = Self.unique(topics.compactMap(Self.topic), limit: Self.topicLimit)
        self.mood = mood.flatMap { YapMoodTag(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
        let said = text.map(YapOnDeviceText.content)
        self.actions = Self.unique(actions.compactMap(Self.action), limit: Self.actionLimit) { action in
            said.map { YapOnDeviceText.support(for: action, in: $0) >= 0.6 } ?? true
        }
        self.source = source
    }

    public var isEmpty: Bool { topics.isEmpty && mood == nil && actions.isEmpty }

    /// What a search looks through.
    public var words: [String] { topics + actions + (mood.map { [$0.rawValue] } ?? []) }

    // What comes from a file is no more to be trusted than what comes from the model.
    private enum CodingKeys: String, CodingKey { case topics, mood, actions, source }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            topics: try c.decodeIfPresent([String].self, forKey: .topics) ?? [],
            mood: try c.decodeIfPresent(String.self, forKey: .mood),
            actions: try c.decodeIfPresent([String].self, forKey: .actions) ?? [],
            source: (try? c.decode(Source.self, forKey: .source)) ?? .words
        )
    }

    /// Words that are true of every conversation, and so say nothing about one.
    private static let empty: Set<String> = [
        "conversation", "discussion", "meeting", "talk", "talking", "speech", "chat", "note", "notes", "topic", "topics",
        "general", "other", "misc", "miscellaneous", "none", "n/a", "unknown", "untitled", "null", "people", "transcript",
    ]

    private static func topic(_ raw: String) -> String? {
        let line = cleaned(raw).lowercased()
        guard line.count >= 2, line.count <= topicLength, !empty.contains(line),
              line.split(separator: " ").count <= topicWords, line.contains(where: \.isLetter) else { return nil }
        // A phone number, a code or an address is not a topic.
        guard line.filter(\.isNumber).count <= 4, YapOnDeviceText.links(line).isEmpty else { return nil }
        return line
    }

    private static func action(_ raw: String) -> String? {
        let line = cleaned(raw)
        guard line.count >= 4, line.contains(where: \.isLetter), !empty.contains(line.lowercased()) else { return nil }
        let cut = YapTurnIntentReader.line(line, limit: actionLength)
        return cut.isEmpty ? nil : cut
    }

    private static func cleaned(_ raw: String) -> String {
        YapOnDeviceText.oneLine(raw).trimmingCharacters(in: CharacterSet(charactersIn: " #\"“”'‘’`*•-–—.,;:!?[](){}<>"))
    }

    private static func unique(_ lines: [String], limit: Int, where isKept: (String) -> Bool = { _ in true }) -> [String] {
        var seen = Set<String>()
        return Array(lines.filter { isKept($0) && seen.insert($0.lowercased()).inserted }.prefix(limit))
    }
}

// MARK: - What Is Tagged

/// A moment, a meeting or a note, as the tagger is given it.
public struct YapShelfDocument: Equatable, Identifiable, Sendable, YapPrivateContent {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case moment
        case meeting
        case note
    }

    /// Too short to be about anything.
    static let fewestWords = 12
    /// Instructions, schema and answer have to fit beside it (`YapModelBudget.contextSize`).
    static let tokenLimit = 2_200

    public let id: String
    public let kind: Kind
    public let date: Date
    /// At most `tokenLimit` tokens.
    public let text: String
    /// Another number whenever any of it is different. The same after Yap was started again.
    public let version: UInt64
    let moods: [YapMoodTag]
    let lines: [String]

    init?(id: String, kind: Kind, date: Date, lines: [String], moods: [YapMoodTag] = []) {
        let whole = lines.joined(separator: "\n")
        guard YapLocalVibesBuilder.wordCount(whole) >= Self.fewestWords else { return nil }
        self.id = id
        self.kind = kind
        self.date = date
        self.lines = lines
        self.moods = moods
        text = YapModelBudget.clipped(whole, toTokens: Self.tokenLimit)
        version = YapSpeakerPalette.hash(whole)
    }

    public init?(episode: YapAmbientEpisode) {
        self.init(
            id: episode.id, kind: .moment, date: episode.start,
            lines: episode.turns.map(\.text), moods: episode.turns.compactMap(\.moodTag)
        )
    }

    /// `nil` for a meeting that is locked or still being recorded.
    public init?(meeting entry: YapMeetingLibraryEntry) {
        guard !entry.isLocked, !entry.isRecording, !entry.isAmbient else { return nil }
        self.init(
            id: entry.id, kind: .meeting, date: entry.startedAt,
            // As in `YapTapeDocument`: what is said about the words only stands in for them.
            lines: entry.turns.map(\.text) + (entry.notes.isEmpty ? [] : [entry.notes])
                + (entry.turns.isEmpty ? [entry.brief.summary].compactMap { $0 } + (entry.vibes?.highlights ?? []) : []),
            moods: entry.turns.compactMap(\.moodTag)
        )
    }

    public init?(note: YapNote) {
        self.init(
            id: Self.noteID(note.id), kind: .note, date: Date(timeIntervalSince1970: Double(note.updatedAtMillis) / 1000),
            lines: note.text.split(separator: "\n").map(String.init)
        )
    }

    public static func noteID(_ id: UUID) -> String { "note-\(id.uuidString.lowercased())" }

    /// What there is without the model: words that keep coming up, the mood most of it was tagged
    /// with, and the lines that say what somebody is going to do.
    ///
    /// - Parameter language: what it is in. The words that keep coming up in one Yap has no list of
    ///   small words for are those small words, so there are no topics then.
    public func fallbackTags(language: String?) -> YapShelfTags {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for line in lines where ["en", "de"].contains(language) {
            for word in YapSemanticText.contentWords(in: line, language: language ?? "en") where word.count >= 4 && !word.contains("'") {
                if counts[word] == nil { order.append(word) }
                counts[word, default: 0] += 1
            }
        }
        let topics = order.enumerated().filter { counts[$0.element, default: 0] >= 3 }
            .sorted { (-counts[$0.element, default: 0], $0.offset) < (-counts[$1.element, default: 0], $1.offset) }
            .map(\.element)
        let mood = Dictionary(grouping: moods) { $0 }.max { ($0.value.count, $1.key.rawValue) < ($1.value.count, $0.key.rawValue) }?.key
        return YapShelfTags(
            topics: topics, mood: mood?.rawValue,
            actions: lines.filter { YapTurnIntentReader.intents(text: $0).contains(.action) }, source: .words
        )
    }
}

// MARK: - The Shelf

public struct YapShelfRecord: Codable, Equatable, Sendable {
    public let id: String
    public let kind: YapShelfDocument.Kind
    public let date: Date
    public let version: UInt64
    public let tags: YapShelfTags

    public init(document: YapShelfDocument, tags: YapShelfTags) {
        id = document.id
        kind = document.kind
        date = document.date
        version = document.version
        self.tags = tags
    }
}

/// Everything that is tagged. A value: whoever has it asks the lock before showing any of it.
public struct YapTagShelf: Equatable, Sendable {
    public struct Circling: Equatable, Identifiable, Sendable {
        public let topic: String
        /// In how many moments, meetings and notes.
        public let count: Int
        public var id: String { topic }
    }

    static let recordLimit = 400
    public private(set) var records: [String: YapShelfRecord] = [:]

    public init(records: [YapShelfRecord] = []) {
        self.records = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        trim()
    }

    public func tags(for id: String) -> YapShelfTags? { records[id]?.tags }

    /// Words found for `id`, for a search. Empty when there are none.
    public func words(for id: String) -> [String] { records[id]?.tags.words ?? [] }

    /// Puts tags on a document, also when there are none to put: it has been read.
    public mutating func file(_ tags: YapShelfTags, on document: YapShelfDocument) {
        records[document.id] = YapShelfRecord(document: document, tags: tags)
        trim()
    }

    /// Forgets whatever of one kind is not there any more.
    public mutating func retain(_ ids: Set<String>, of kind: YapShelfDocument.Kind) {
        records = records.filter { $0.value.kind != kind || ids.contains($0.key) }
    }

    /// Forgets these, whatever they are.
    public mutating func forget(_ ids: Set<String>) {
        records = records.filter { !ids.contains($0.key) }
    }

    /// Forgets every meeting that is not among these. One with a lock of its own has no tags either, whatever it
    /// was tagged with before it was locked.
    public mutating func retainMeetings(among entries: [YapMeetingLibraryEntry]) {
        retain(Set(entries.filter { !$0.isLocked }.map(\.id)), of: .meeting)
    }

    /// The documents to read, newest first: new ones, changed ones, and once there is a model the
    /// ones that were tagged without it.
    public func unread(among documents: [YapShelfDocument], hasModel: Bool, limit: Int) -> [YapShelfDocument] {
        let waiting = documents.filter { document in
            guard let record = records[document.id], record.version == document.version else { return true }
            return hasModel && record.tags.source == .words
        }
        return Array(waiting.sorted { ($1.date, $0.id) < ($0.date, $1.id) }.prefix(limit))
    }

    /// "What you kept circling": the topics of more than one thing in the last seven days, the most
    /// frequent first.
    public func circling(now: Date, days: Int = 7, limit: Int = 6) -> [Circling] {
        let from = now.addingTimeInterval(-Double(days) * 86_400)
        var counts: [String: Int] = [:]
        for record in records.values where record.date >= from && record.date <= now {
            for topic in record.tags.topics { counts[topic, default: 0] += 1 }
        }
        return Array(counts.filter { $0.value > 1 }.map { Circling(topic: $0.key, count: $0.value) }
            .sorted { (-$0.count, $0.topic) < (-$1.count, $1.topic) }.prefix(limit))
    }

    private mutating func trim() {
        guard records.count > Self.recordLimit else { return }
        let kept = records.values.sorted { ($1.date, $0.id) < ($0.date, $1.id) }.prefix(Self.recordLimit)
        records = Dictionary(kept.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    }
}

// MARK: - On Disk

/// The shelf's file. In the app's own container and not in the App Group: no extension has any use
/// for it. Out of backups, as it can be made again.
public struct YapShelfTagStore: Sendable {
    static let filename = "shelf-tags.json"

    private let directory: URL
    private let isPrivacyLocked: @Sendable () -> Bool

    /// - Parameter isPrivacyLocked: asked every time. Settings that cannot be read are to count as on.
    public init(directory: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.directory = directory
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// Empty under Privacy Lock, and when there is no file or it cannot be read.
    public func load() -> YapTagShelf {
        guard !isPrivacyLocked(), let folder = try? YapPrivateFolder.open(directory),
              let data = try? folder.read(Self.filename),
              let records = try? JSONDecoder().decode([YapShelfRecord].self, from: data), !isPrivacyLocked() else { return YapTagShelf() }
        return YapTagShelf(records: records)
    }

    /// Returns whether it was written. Under Privacy Lock nothing is, and what was there goes: also
    /// when the lock came on during the write.
    @discardableResult
    public func save(_ shelf: YapTagShelf) -> Bool {
        guard !isPrivacyLocked() else {
            erase()
            return false
        }
        do {
            guard let folder = try YapPrivateFolder.open(directory, creating: true) else { return false }
            try? folder.excludeFromBackup()
            let records = shelf.records.values.sorted { $0.id < $1.id }
            try folder.write(JSONEncoder().encode(records), to: Self.filename, protection: .unlessOpen)
        } catch {
            return false
        }
        guard !isPrivacyLocked() else {
            erase()
            return false
        }
        return true
    }

    public func erase() {
        guard let folder = try? YapPrivateFolder.open(directory) else { return }
        try? folder.remove(Self.filename)
    }
}
