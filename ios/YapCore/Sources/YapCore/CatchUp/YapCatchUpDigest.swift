import Foundation

/// A Catch-Up with everything there is to say about it: the card, who spoke, who wrote it and what
/// it does not cover. What both apps draw, and what a Mac sends a paired iPhone as `catchUp`.
///
/// Read tolerantly: a field a newer Yap adds, or a value this one does not know, costs that field
/// and never the Catch-Up.
public struct YapCatchUpDigest: Equatable, Sendable {
    public struct SpeakerShare: Codable, Equatable, Sendable {
        public var speaker: YapCatchUpSpeaker
        public var words: Int
    }

    public struct SourceTurn: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var speaker: YapCatchUpSpeaker
        public var text: String
        /// In seconds since 1970.
        public var at: Double

        public var date: Date { Date(timeIntervalSince1970: at) }

        public init(id: String, speaker: YapCatchUpSpeaker, text: String, at: Double) {
            self.id = id
            self.speaker = speaker
            self.text = text
            self.at = at
        }
    }

    public static let version = 1
    /// More of the words than this without a voice to them is worth saying.
    static let unidentifiedShareWorthSaying = 0.25

    public var windowMinutes: Int
    public var card: YapCatchUpCard
    public var engine: YapCatchUpEngineID
    public var engineName: String?
    /// Why the first engine did not write it.
    public var notice: YapCatchUpFailure?
    /// In the order they first spoke. Every unidentified voice is in one entry.
    public var speakers: [SpeakerShare]
    public var speakerCount: Int
    public var turnCount: Int
    public var wordCount: Int
    /// Audio in the window that was not transcribed in time.
    public var missingSeconds: Double
    /// Some of it was left out for want of room.
    public var isTrimmed: Bool
    /// What it was made of, oldest first.
    public var turns: [SourceTurn]
    /// In seconds since 1970.
    public var generatedAt: Double

    public init(_ request: YapCatchUpRequest, card: YapCatchUpCard, engine: YapCatchUpEngineID, engineName: String? = nil) {
        windowMinutes = request.windowMinutes
        self.card = card
        self.engine = engine
        self.engineName = engineName
        missingSeconds = max(0, request.missingSeconds)
        isTrimmed = false
        turns = request.turns.map { SourceTurn(id: $0.id, speaker: $0.speaker, text: $0.text, at: $0.at.timeIntervalSince1970) }
        turnCount = turns.count
        generatedAt = request.now.timeIntervalSince1970
        var shares: [SpeakerShare] = []
        for turn in request.turns {
            let speaker = turn.speaker.kind == .unidentified ? .unidentified() : turn.speaker
            let words = YapCatchUpText.words(turn.text).count
            if let known = shares.firstIndex(where: { $0.speaker.id == speaker.id }) {
                shares[known].words += words
            } else {
                shares.append(SpeakerShare(speaker: speaker, words: words))
            }
        }
        speakers = shares
        wordCount = shares.reduce(0) { $0 + $1.words }
        speakerCount = Self.count(shares)
    }

    /// Voices nobody was matched to may be anybody's, one of the others' too: they count only when
    /// there is nobody else.
    private static func count(_ shares: [SpeakerShare]) -> Int {
        let known = shares.filter { $0.speaker.kind != .unidentified }.count
        return known > 0 ? known : min(1, shares.count)
    }

    /// 0 to 1: how much of what was said has no voice to it.
    public var unidentifiedShare: Double {
        guard wordCount > 0 else { return 0 }
        return Double(speakers.filter { $0.speaker.kind == .unidentified }.reduce(0) { $0 + $1.words }) / Double(wordCount)
    }

    public var isPartial: Bool { missingSeconds >= 1 || isTrimmed }

    // MARK: What to say about it

    /// Who wrote it. `device` is "this Mac" or "this iPhone".
    public func engineLabel(on device: String) -> String {
        switch engine {
        case .appleIntelligence: return "Apple Intelligence · on \(device)"
        case .yapLocal: return "Yap Local" + (engineName.map { " · \($0)" } ?? "")
        case .extractive: return card.isThin ? "What was said" : "Key highlights"
        }
    }

    public var engineSymbolName: String {
        switch engine {
        case .appleIntelligence: return "apple.intelligence"
        case .yapLocal: return "sparkles"
        case .extractive: return "text.quote"
        }
    }

    /// Why it was not Apple Intelligence.
    public var engineExplanation: String? { engine == .appleIntelligence ? nil : notice?.explanation }

    /// What the reader should know is not in it, or not certain.
    public var coverageLines: [String] {
        var lines: [String] = []
        let share = unidentifiedShare
        if share > Self.unidentifiedShareWorthSaying {
            lines.append("\(Int((share * 100).rounded()))% of this window isn’t matched to a voice yet.")
        }
        if missingSeconds >= 1 {
            let seconds = Int(missingSeconds.rounded())
            let length = seconds < 90 ? "\(seconds) seconds" : "\(Int((missingSeconds / 60).rounded())) minutes"
            lines.append("About \(length) of audio isn’t transcribed yet.")
        }
        if isTrimmed { lines.append("So much was said that some of it was left out.") }
        return lines
    }

    // MARK: Over the wire

    /// The same with bounded texts and only the newest turns, to send. What a card points to stays.
    public func bounded(maxTurns: Int = 80, maxTextLength: Int = 400) -> YapCatchUpDigest {
        var copy = self
        let cited = Set(card.items.map(\.turnID))
        let newest = Set(turns.suffix(maxTurns).map(\.id))
        copy.turns = turns.filter { newest.contains($0.id) || cited.contains($0.id) }.map { turn in
            var turn = turn
            turn.text = YapCatchUpText.clipped(turn.text, to: maxTextLength)
            return turn
        }
        copy.speakers = Array(speakers.prefix(24))
        return copy
    }
}

extension YapCatchUpDigest: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, windowMinutes, card, engine, engineName, fallbackReason, speakers, speakerCount, turnCount, wordCount
        case partialCoverage, missingSeconds, isTrimmed, unidentifiedShare, turns, generatedAt
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.version, forKey: .version)
        try c.encode(windowMinutes, forKey: .windowMinutes)
        try c.encode(card, forKey: .card)
        try c.encode(engine, forKey: .engine)
        try c.encodeIfPresent(engineName, forKey: .engineName)
        try c.encodeIfPresent(notice, forKey: .fallbackReason)
        try c.encode(speakers, forKey: .speakers)
        try c.encode(speakerCount, forKey: .speakerCount)
        try c.encode(turnCount, forKey: .turnCount)
        try c.encode(wordCount, forKey: .wordCount)
        try c.encode(isPartial, forKey: .partialCoverage)
        try c.encode(missingSeconds, forKey: .missingSeconds)
        try c.encode(isTrimmed, forKey: .isTrimmed)
        try c.encode((unidentifiedShare * 1000).rounded() / 1000, forKey: .unidentifiedShare)
        try c.encode(turns, forKey: .turns)
        try c.encode(generatedAt, forKey: .generatedAt)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Without a card there is no Catch-Up.
        card = try c.decode(YapCatchUpCard.self, forKey: .card)
        windowMinutes = (try? c.decode(Int.self, forKey: .windowMinutes)) ?? 5
        engine = (try? c.decode(YapCatchUpEngineID.self, forKey: .engine)) ?? .extractive
        engineName = try? c.decode(String.self, forKey: .engineName)
        notice = try? c.decode(YapCatchUpFailure.self, forKey: .fallbackReason)
        speakers = ((try? c.decode([YapCatchUpLossy<SpeakerShare>].self, forKey: .speakers)) ?? []).compactMap(\.value)
        speakerCount = (try? c.decode(Int.self, forKey: .speakerCount)) ?? 0
        turnCount = (try? c.decode(Int.self, forKey: .turnCount)) ?? 0
        wordCount = (try? c.decode(Int.self, forKey: .wordCount)) ?? 0
        missingSeconds = (try? c.decode(Double.self, forKey: .missingSeconds)) ?? 0
        isTrimmed = (try? c.decode(Bool.self, forKey: .isTrimmed)) ?? false
        turns = ((try? c.decode([YapCatchUpLossy<SourceTurn>].self, forKey: .turns)) ?? []).compactMap(\.value)
        generatedAt = (try? c.decode(Double.self, forKey: .generatedAt)) ?? 0
        if speakerCount <= 0 { speakerCount = Self.count(speakers) }
    }
}
