import Foundation

/// What one speaker of a meeting sounded like, kept so that the same voice can be known in
/// another conversation. Nothing said can be read back from it, but it does identify a person:
/// it is only kept for somebody who opted in, and is deleted with its meeting.
public struct YapHeardVoice: Codable, Equatable, Sendable, YapPrivateContent {
    /// `nil` for the ten seconds the user recorded of themselves.
    public var conversationID: UUID?
    public var turnIDs: [UUID]
    public var engine: YapSpeakerEngine
    public var vector: [Float]
    public var speechSeconds: Double
    public var heardAt: Date
    /// The person whose voiceprint this one is a part of.
    public var taughtTo: String?
    /// The person Yap named it after by itself.
    public var recognizedAs: String?

    public init(
        conversationID: UUID?, turnIDs: [UUID], engine: YapSpeakerEngine, vector: [Float], speechSeconds: Double,
        heardAt: Date, taughtTo: String? = nil, recognizedAs: String? = nil
    ) {
        self.conversationID = conversationID
        self.turnIDs = turnIDs
        self.engine = engine
        self.vector = vector
        self.speechSeconds = speechSeconds
        self.heardAt = heardAt
        self.taughtTo = taughtTo
        self.recognizedAs = recognizedAs
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID, turnIDs, engine, vector, speechSeconds, heardAt, taughtTo, recognizedAs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationID = try c.decodeIfPresent(UUID.self, forKey: .conversationID)
        turnIDs = try c.decode([UUID].self, forKey: .turnIDs)
        engine = try c.decode(YapSpeakerEngine.self, forKey: .engine)
        let bytes = try c.decode(Data.self, forKey: .vector)
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 4), bytes.count <= 4_096 else {
            throw DecodingError.dataCorruptedError(forKey: .vector, in: c, debugDescription: "Not a voice")
        }
        vector = stride(from: 0, to: bytes.count, by: 4).map { at in
            Float(bitPattern: (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[bytes.startIndex + at + $1]) << (8 * UInt32($1)) })
        }
        speechSeconds = try c.decode(Double.self, forKey: .speechSeconds)
        heardAt = try c.decode(Date.self, forKey: .heardAt)
        taughtTo = try c.decodeIfPresent(String.self, forKey: .taughtTo)
        recognizedAs = try c.decodeIfPresent(String.self, forKey: .recognizedAs)
    }

    /// Four bytes a number: a few hundred voices are read and written at every meeting.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(conversationID, forKey: .conversationID)
        try c.encode(turnIDs, forKey: .turnIDs)
        try c.encode(engine, forKey: .engine)
        var bytes = Data(capacity: vector.count * 4)
        for value in vector { withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
        try c.encode(bytes, forKey: .vector)
        try c.encode(speechSeconds, forKey: .speechSeconds)
        try c.encode(heardAt, forKey: .heardAt)
        try c.encodeIfPresent(taughtTo, forKey: .taughtTo)
        try c.encodeIfPresent(recognizedAs, forKey: .recognizedAs)
    }
}

/// What the user said about a voice that has no name.
public struct YapVoiceVerdict: Codable, Equatable, Sendable {
    public var skips = 0
    public var isNotAPerson = false
    public var at: Date
}

/// Whether one guess was right, as the user answered it. By id: never who it was.
public struct YapRecognitionAnswer: Codable, Equatable, Sendable {
    public var personID: String
    public var wasRight: Bool
    public var at: Date
}

/// What People & Voices keeps on this iPhone beside the voiceprints: one private file, replaced
/// whole, that is not in a backup.
public final class YapPeopleStore: @unchecked Sendable {
    public static let fileName = "people-voices.json"
    public static let voiceLimit = 400
    static let verdictLimit = 2_000
    static let answerLimit = 2_000

    public struct Content: Codable, Equatable, Sendable {
        public var voices: [YapHeardVoice] = []
        /// By the voice's id: `YapPeopleLibrary.voiceID`.
        public var verdicts: [String: YapVoiceVerdict] = [:]
        /// By the voice's id: a voice has one answer, the latest.
        public var answers: [String: YapRecognitionAnswer] = [:]
        public var reminder = YapSortReminderState()

        public init() {}

        /// The oldest go when there are too many. Those that make up a voiceprint go last.
        mutating func trim() {
            if voices.count > YapPeopleStore.voiceLimit {
                voices = Array(voices.sorted {
                    if ($0.taughtTo != nil) != ($1.taughtTo != nil) { return $0.taughtTo != nil }
                    return $0.heardAt > $1.heardAt
                }.prefix(YapPeopleStore.voiceLimit))
            }
            if verdicts.count > YapPeopleStore.verdictLimit {
                for (key, _) in verdicts.sorted(by: { $0.value.at < $1.value.at }).prefix(verdicts.count - YapPeopleStore.verdictLimit) {
                    verdicts[key] = nil
                }
            }
            if answers.count > YapPeopleStore.answerLimit {
                for (key, _) in answers.sorted(by: { $0.value.at < $1.value.at }).prefix(answers.count - YapPeopleStore.answerLimit) {
                    answers[key] = nil
                }
            }
        }
    }

    public let directory: URL
    private let lock = NSLock()
    private var loaded: Content?

    /// - Parameter directory: a folder of its own in Yap's container.
    public init(directory: URL) { self.directory = directory }

    /// Throws when the file is there and cannot be read or understood. It is then not written over
    /// either.
    public func load() throws -> Content { try lock.withLock { try read() } }

    private func read() throws -> Content {
        if let loaded { return loaded }
        var content = Content()
        if let data = try YapPrivateFolder.open(directory)?.read(Self.fileName, protection: .unlessOpen) {
            content = try JSONDecoder().decode(Content.self, from: data)
        }
        loaded = content
        return content
    }

    /// Gives a file from an earlier Yap the protection it has now, without reading it.
    func protectFile() throws {
        try lock.withLock { try YapPrivateFolder.open(directory)?.protect(Self.fileName, .unlessOpen) }
    }

    /// Changes the file and what is known of it together, or neither.
    @discardableResult
    public func change<T>(_ body: (inout Content) throws -> T) throws -> T {
        try lock.withLock {
            let before = try read()
            var after = before
            let value = try body(&after)
            after.trim()
            guard after != before else { return value }
            guard let folder = try YapPrivateFolder.open(directory, creating: true) else { throw YapPrivateFolder.Problem.unusable }
            try folder.removeDrafts(of: Self.fileName)
            try? folder.excludeFromBackup()
            try folder.write(JSONEncoder().encode(after), to: Self.fileName, protection: .unlessOpen)
            loaded = after
            return value
        }
    }

    /// Deletes every voice, and whether guesses about them were right. Once this returns there is
    /// none left on disk, half written ones included. A damaged file, which may have voices in it
    /// all the same, goes whole.
    public func forgetVoices() throws {
        do {
            try change { content in
                content.voices = []
                content.answers = [:]
            }
        } catch is DecodingError {
            try lock.withLock {
                try YapPrivateFolder.open(directory)?.remove(Self.fileName)
                loaded = nil
            }
        }
        try lock.withLock { try YapPrivateFolder.open(directory)?.removeDrafts(of: Self.fileName) }
    }

    /// Lets go of what was read.
    public func releaseMemory() { lock.withLock { loaded = nil } }
}
