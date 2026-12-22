import Foundation

/// A stretch of the last dictation's audio, for "Hear It". The audio itself never leaves the
/// Yap app: the keyboard sends this and the app plays that much of it.
///
/// There is no slice with times that cannot be played, made here or decoded: both are finite,
/// neither is before the recording starts, and the end is not before the start.
public struct YapHearItSlice: Codable, Equatable, Sendable {
    /// The dictation it is of. The app plays nothing when it holds another one.
    public let dictationID: UUID
    /// Seconds from the start of the recording.
    public let startSec: TimeInterval
    public let endSec: TimeInterval

    /// `nil` when the times cannot be played.
    public init?(dictationID: UUID, startSec: TimeInterval, endSec: TimeInterval) {
        guard startSec.isFinite, endSec.isFinite, startSec >= 0, endSec >= startSec else { return nil }
        self.dictationID = dictationID
        self.startSec = startSec
        self.endSec = endSec
    }

    private enum CodingKeys: String, CodingKey {
        case dictationID, startSec, endSec
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let slice = YapHearItSlice(
            dictationID: try values.decode(UUID.self, forKey: .dictationID),
            startSec: try values.decode(TimeInterval.self, forKey: .startSec),
            endSec: try values.decode(TimeInterval.self, forKey: .endSec)
        ) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath, debugDescription: "Not a stretch of a recording"
            ))
        }
        self = slice
    }

    /// With a little of what is on either side, so that a word is not clipped. It only ever
    /// grows: padding that is negative or not finite adds nothing.
    public func padded(by seconds: TimeInterval = 0.12) -> YapHearItSlice {
        let padding = seconds.isFinite ? max(seconds, 0) : 0
        return YapHearItSlice(dictationID: dictationID, startSec: max(startSec - padding, 0), endSec: endSec + padding) ?? self
    }
}

/// Another word it may have been.
public struct YapAcousticRunnerUp: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
        /// The recognizer's own second guess.
        case recognizer
        /// A name from Contacts, `UILexicon` or Yap's vocabulary that sounds like it.
        case lexicon
    }

    public var text: String
    /// 0 to 1.
    public var score: Double
    public var source: Source

    public init(text: String, score: Double, source: Source) {
        self.text = text
        self.score = score
        self.source = source
    }
}

/// One word of the last dictation.
public struct YapDictatedWord: Codable, Equatable, Sendable {
    public var token: YapTimedSpeechToken
    /// Where it is in the recording, in seconds from its start.
    public var startSec: TimeInterval
    public var endSec: TimeInterval
    /// The likeliest first.
    public var runnerUps: [YapAcousticRunnerUp]
    public var isUncertain: Bool
}

/// What is kept of the last dictation so that its words can be put right: five minutes at
/// most, one dictation at a time, in the App Group.
///
/// Keep it with `YapVoiceMagicStore<YapLastDictationEvidence>`, which deletes it when Privacy
/// Lock is on. Call `YapVoiceMagicStorage.clearAll` the moment the lock comes on, and when
/// the keyboard is reset.
public struct YapLastDictationEvidence: YapVoiceMagicSnapshot, Equatable {
    public static let fileName = "yap.shared.lastDictationEvidence.v1.json"
    public static let maximumFileBytes = 256_000
    public static let timeToLive: TimeInterval = 300
    /// The last of a longer dictation are kept.
    public static let maximumWords = 600

    public private(set) var dictationID: UUID
    public private(set) var createdAt: Date
    public private(set) var words: [YapDictatedWord]

    public init(dictationID: UUID = UUID(), createdAt: Date = Date(), words: [YapDictatedWord]) {
        self.dictationID = dictationID
        self.createdAt = createdAt
        self.words = Array(words.suffix(Self.maximumWords))
    }

    /// One dated in the future has expired too: the clock was changed, and its age is not
    /// known.
    public func isExpired(now: Date) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age >= Self.timeToLive || age < -5
    }

    public func reduced() -> YapLastDictationEvidence? {
        guard words.count > 1 else { return nil }
        return YapLastDictationEvidence(
            dictationID: dictationID, createdAt: createdAt, words: Array(words.suffix(words.count / 2))
        )
    }
}

/// What to do to put another word in the place of a dictated one, in this order.
public struct YapSecondHearingReplacement: Equatable, Sendable {
    /// For `adjustTextPosition(byCharacterOffset:)`, in UTF-16 units: to the end of the word.
    public var moveCursorUTF16: Int
    /// Then this many `deleteBackward()`.
    public var deleteBackwardCount: Int
    public var insertText: String
    /// Then back to where the cursor was. 0 when it was on the word: it stays at its end.
    public var restoreCursorUTF16: Int
    /// What was there.
    public var undoRestoreText: String
}

/// The dictated word the caret is on.
public struct YapSecondHearingMatch: Equatable, Sendable {
    /// Its place in `YapLastDictationEvidence.words`.
    public var wordIndex: Int
    /// The word as it stands in the text, from the start of `documentContextBeforeInput`.
    public var word: YapVoiceTextSpan
    public var confidence: Double
    /// For the highlight in the top bar.
    public var isUncertain: Bool
    /// Written as they would go in, the likeliest first.
    public var runnerUps: [YapAcousticRunnerUp]
    /// For Hear It. `nil` when it is not known where in the recording the word is.
    public var audioSlice: YapHearItSlice?

    var utf16FromCursorToEnd: Int

    public func replacement(with text: String) -> YapSecondHearingReplacement {
        YapSecondHearingReplacement(
            moveCursorUTF16: utf16FromCursorToEnd,
            deleteBackwardCount: word.length,
            insertText: text,
            restoreCursorUTF16: max(0, -utf16FromCursorToEnd),
            undoRestoreText: word.text
        )
    }
}

/// Second Hearing: what a dictated word may have been instead, and where it is in the audio.
public struct YapSecondHearingEngine: Sendable {
    /// Below this the recognizer was guessing.
    public static let uncertainConfidence = 0.65
    /// Above this no names are looked up for a word ahead of time.
    static let certainConfidence = 0.85
    static let nameScore = 0.74
    /// A name this close is likely what was said, unless the recognizer was sure.
    static let tellingNameScore = 0.9
    public static let maximumRunnerUps = 4
    /// Names are looked up for this many words at most, the least certain first.
    static let maximumLookups = 40

    private let lexicon: YapPhoneticLexicon

    public init(lexiconNames: [String] = []) {
        lexicon = YapPhoneticLexicon(lexiconNames)
    }

    public init(lexicon: YapPhoneticLexicon) {
        self.lexicon = lexicon
    }

    // MARK: In the App

    /// Made when a dictation ends. `recordingStartUptime` is the uptime of the first sample of
    /// its audio.
    public func evidence(
        tokens: [YapTimedSpeechToken], recordingStartUptime: TimeInterval,
        dictationID: UUID = UUID(), createdAt: Date = Date()
    ) -> YapLastDictationEvidence {
        let single = Array(tokens.flatMap(Self.singleWords).suffix(YapLastDictationEvidence.maximumWords))
        let doubtful = single.indices
            .filter { single[$0].confidence < Self.certainConfidence }
            .sorted { (single[$0].confidence, $0) < (single[$1].confidence, $1) }
            .prefix(Self.maximumLookups)
        let lookedUp = Set(doubtful)
        let words = single.enumerated().map { index, token -> YapDictatedWord in
            let runnerUps = runnerUps(for: token, usesLexicon: lookedUp.contains(index))
            let hasTellingName = runnerUps.contains { $0.source == .lexicon && $0.score >= Self.tellingNameScore }
            return YapDictatedWord(
                token: token,
                startSec: max(0, token.startUptime - recordingStartUptime),
                endSec: max(0, token.endUptime - recordingStartUptime),
                runnerUps: runnerUps,
                isUncertain: token.confidence < Self.uncertainConfidence || hasTellingName
            )
        }
        return YapLastDictationEvidence(dictationID: dictationID, createdAt: createdAt, words: words)
    }

    /// What else a word may have been: the recognizer's other guesses, and names that sound
    /// like it whether or not the recognizer had any.
    public func runnerUps(for token: YapTimedSpeechToken) -> [YapAcousticRunnerUp] {
        runnerUps(for: token, usesLexicon: true)
    }

    private func runnerUps(for token: YapTimedSpeechToken, usesLexicon: Bool) -> [YapAcousticRunnerUp] {
        guard let word = YapVoiceMagicText.words(in: token.text).first else { return [] }
        let (stem, possessive) = YapVoiceMagicText.splittingPossessive(word.core)
        var found: [YapAcousticRunnerUp] = []
        func add(_ runnerUp: YapAcousticRunnerUp) {
            guard YapVoiceMagicText.hasWords(runnerUp.text), runnerUp.text.count <= 48,
                  runnerUp.text.lowercased() != word.core.lowercased() else { return }
            if let index = found.firstIndex(where: { $0.text.lowercased() == runnerUp.text.lowercased() }) {
                // Both think so. The name knows how it is written.
                found[index].score = min(1, max(found[index].score, runnerUp.score) + 0.05)
                if runnerUp.source == .lexicon { found[index].text = runnerUp.text }
            } else {
                found.append(runnerUp)
            }
        }
        for (rank, alternate) in token.alternates.prefix(Self.maximumRunnerUps).enumerated() {
            let text = alternate.trimmingCharacters(in: .whitespacesAndNewlines)
            add(YapAcousticRunnerUp(text: text, score: 0.88 - 0.05 * Double(rank), source: .recognizer))
        }
        if usesLexicon, word.isContent {
            for match in lexicon.matches(for: stem, minimumScore: Self.nameScore, limit: Self.maximumRunnerUps) {
                add(YapAcousticRunnerUp(text: match.name + possessive, score: match.score, source: .lexicon))
            }
        }
        found = found.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element)
        return Array(found.prefix(Self.maximumRunnerUps))
    }

    /// A token of several words as one for each, the time shared out by their length.
    private static func singleWords(_ token: YapTimedSpeechToken) -> [YapTimedSpeechToken] {
        let words = YapVoiceMagicText.words(in: token.text)
        guard words.count > 1 else { return words.isEmpty ? [] : [token] }
        let total = Double(words.reduce(0) { $0 + $1.core.count })
        var start = token.startUptime
        return words.map { word in
            let end = start + (token.endUptime - token.startUptime) * Double(word.core.count) / total
            defer { start = end }
            return YapTimedSpeechToken(text: word.core, startUptime: start, endUptime: end, confidence: token.confidence)
        }
    }

    // MARK: In the Keyboard

    /// The dictated word the caret is on, or `nil` when it is on none.
    ///
    /// A word counts as dictated only when the words around it are those of the dictation,
    /// so an ordinary "the" elsewhere in the text is not taken for one.
    ///
    /// - Parameter cursorOffset: where the caret is in `documentContextBeforeInput`, in
    ///   grapheme clusters. `nil` is its end, where the caret always is in a live field.
    public func match(
        in evidence: YapLastDictationEvidence?,
        documentContextBeforeInput: String?,
        documentContextAfterInput: String? = nil,
        cursorOffset: Int? = nil,
        isPrivacyLocked: Bool,
        isSensitiveField: Bool,
        now: Date = Date()
    ) -> YapSecondHearingMatch? {
        guard let evidence, !isPrivacyLocked, !isSensitiveField, !evidence.isExpired(now: now) else { return nil }
        let text = Visible(before: documentContextBeforeInput, after: documentContextAfterInput)
        let caret = min(max(cursorOffset ?? text.beforeCount, 0), text.beforeCount)
        guard let index = text.words.firstIndex(where: { $0.start <= caret && caret <= $0.end + $0.trailing.count }) else {
            return nil
        }
        return match(at: index, in: text, evidence: evidence, heard: evidence.words.map(Heard.init), onlyUncertain: false)
    }

    /// Every word on screen that the recognizer was unsure of, in the order they are written.
    public func uncertainWords(
        in evidence: YapLastDictationEvidence?,
        documentContextBeforeInput: String?,
        documentContextAfterInput: String? = nil,
        isPrivacyLocked: Bool,
        isSensitiveField: Bool,
        now: Date = Date()
    ) -> [YapSecondHearingMatch] {
        guard let evidence, !isPrivacyLocked, !isSensitiveField, !evidence.isExpired(now: now),
              evidence.words.contains(where: \.isUncertain) else { return [] }
        let text = Visible(before: documentContextBeforeInput, after: documentContextAfterInput)
        let heard = evidence.words.map(Heard.init)
        return text.words.indices.compactMap { index in
            match(at: index, in: text, evidence: evidence, heard: heard, onlyUncertain: true)
        }
    }

    /// The text around the cursor, cut into words.
    private struct Visible {
        /// As much as a dictation of `maximumWords` may take.
        static let limit = 4_000

        var characters: [Character]
        var beforeCount: Int
        var words: [YapVoiceMagicText.Word]

        init(before: String?, after: String?) {
            let before = before ?? ""
            beforeCount = before.count
            characters = Array(before + (after ?? "").prefix(Self.limit))
            // A joined emoji at the cursor would make one of two; there is no word in that.
            beforeCount = min(beforeCount, characters.count)
            let cut = max(0, beforeCount - Self.limit)
            words = YapVoiceMagicText.words(in: Array(characters[cut...]))
            for index in words.indices {
                words[index].start += cut
                words[index].end += cut
            }
        }
    }

    /// A dictated word ready to be compared with those in the text.
    private struct Heard {
        var normalized: String
        /// What it may since have been changed to.
        var others: [String]
        var isUncertain: Bool

        init(_ word: YapDictatedWord) {
            normalized = YapVoiceMagicText.words(in: word.token.text).first?.normalized ?? ""
            others = word.runnerUps.compactMap { YapVoiceMagicText.words(in: $0.text).first?.normalized }
            isUncertain = word.isUncertain
        }

        func agrees(with normalized: String) -> Bool {
            self.normalized == normalized || others.contains(normalized)
        }
    }

    private func match(
        at index: Int, in text: Visible, evidence: YapLastDictationEvidence, heard: [Heard], onlyUncertain: Bool
    ) -> YapSecondHearingMatch? {
        let word = text.words[index]
        guard let place = place(of: index, in: text.words, evidence: evidence, heard: heard, onlyUncertain: onlyUncertain) else {
            return nil
        }
        let dictated = evidence.words[place]
        // When it has been changed, it is not what the recognizer was unsure of any more.
        let isAsHeard = heard[place].normalized == word.normalized

        var runnerUps = dictated.runnerUps
        for extra in self.runnerUps(for: dictated.token)
        where !runnerUps.contains(where: { $0.text.lowercased() == extra.text.lowercased() }) {
            runnerUps.append(extra)
        }
        if !isAsHeard, let original = YapVoiceMagicText.words(in: dictated.token.text).first {
            runnerUps.append(YapAcousticRunnerUp(
                text: original.core, score: min(max(dictated.token.confidence, 0), 1), source: .recognizer
            ))
        }
        runnerUps = runnerUps
            .enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map { _, runnerUp in
                guard word.startsSentence else { return runnerUp }
                return YapAcousticRunnerUp(
                    text: YapVoiceMagicText.hasOwnSpelling(runnerUp.text)
                        ? runnerUp.text : YapVoiceMagicText.capitalizingFirst(runnerUp.text),
                    score: runnerUp.score, source: runnerUp.source
                )
            }
            .filter { $0.text != word.core }

        let cursor = text.beforeCount
        let distance = word.end >= cursor
            ? String(text.characters[cursor..<word.end]).utf16.count
            : -String(text.characters[word.end..<cursor]).utf16.count
        return YapSecondHearingMatch(
            wordIndex: place,
            word: YapVoiceTextSpan(text: word.core, offset: word.start),
            confidence: dictated.token.confidence,
            isUncertain: dictated.isUncertain && isAsHeard,
            runnerUps: Array(runnerUps.prefix(Self.maximumRunnerUps)),
            audioSlice: YapHearItSlice(dictationID: evidence.dictationID, startSec: dictated.startSec, endSec: dictated.endSec),
            utf16FromCursorToEnd: distance
        )
    }

    /// Which dictated word the one at `index` is: the one whose neighbors are its neighbors.
    private func place(
        of index: Int, in words: [YapVoiceMagicText.Word], evidence: YapLastDictationEvidence, heard: [Heard],
        onlyUncertain: Bool
    ) -> Int? {
        let word = words[index]
        let required = min(2, heard.count - 1)
        var best: (place: Int, agreeing: Int, drift: Int)?
        for place in heard.indices {
            if onlyUncertain, !heard[place].isUncertain || heard[place].normalized != word.normalized { continue }
            var agreeing = 0
            for step in [-3, -2, -1, 1, 2, 3] {
                guard heard.indices.contains(place + step), words.indices.contains(index + step) else { continue }
                if heard[place + step].agrees(with: words[index + step].normalized) { agreeing += 1 }
            }
            guard agreeing >= required else { continue }
            guard heard[place].agrees(with: word.normalized)
                    || YapPhoneticDistance.similarity(word.core, evidence.words[place].token.text) >= Self.nameScore else { continue }
            // Said twice in the same company: the one as far from the end as this one is.
            let drift = abs((words.count - index) - (heard.count - place))
            if let current = best, (current.agreeing, -current.drift) >= (agreeing, -drift) { continue }
            best = (place, agreeing, drift)
        }
        return best?.place
    }
}
