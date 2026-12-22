import Foundation

// "What I Was Saying When I Saved It": something saved from the Share Sheet keeps the words
// spoken around that moment. When nothing was said, or it may not be kept, the item stands
// alone: no context is ever made up or fetched from further away.

/// Something said near the save, with where it is on its recording.
public struct YapSpokenMoment: Equatable, Sendable {
    public var recordingID: String
    public var text: String
    /// When the first word was said.
    public var startedAt: Date
    /// Where it is on the recording.
    public var span: YapTapeSpan
    /// One for each word of `text`, when the recognizer gave them. Without them the words
    /// are taken to be spread evenly.
    public var words: [YapTapeWord]
    /// Muted, redacted, or from a moment that is not to be kept. Never quoted, and no
    /// quote's audio runs over it.
    public var isSuppressed: Bool

    public init(
        recordingID: String, text: String, startedAt: Date, span: YapTapeSpan,
        words: [YapTapeWord] = [], isSuppressed: Bool = false
    ) {
        self.recordingID = recordingID
        self.text = text
        self.startedAt = startedAt
        self.span = span
        self.words = words
        self.isSuppressed = isSuppressed
    }
}

/// An item from the Share Sheet, with what was being said when there was something.
public struct YapSavedItem: Codable, Equatable, Identifiable, Sendable {
    public struct Rationale: Codable, Equatable, Sendable {
        public let text: String
        public let recordingID: String
        /// Exactly the words in `text`.
        public let span: YapTapeSpan
    }

    public let id: UUID
    public let savedAt: Date
    /// As they were shared: not fetched, not resolved, not rewritten.
    public let urls: [URL]
    public let rationale: Rationale?

    public var spokenRationale: String? { rationale?.text }

    /// Nothing saved from the Share Sheet ever goes to Photos. Not a setting, and what a
    /// saved file says about it is not read.
    public var savedToPhotos: Bool { false }

    init(id: UUID, savedAt: Date, urls: [URL], rationale: Rationale?) {
        self.id = id
        self.savedAt = savedAt
        self.urls = urls
        self.rationale = rationale
    }

    private enum CodingKeys: String, CodingKey {
        case id, savedAt, urls, rationale, savedToPhotos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        savedAt = try c.decode(Date.self, forKey: .savedAt)
        urls = try c.decode([URL].self, forKey: .urls)
        rationale = try? c.decodeIfPresent(Rationale.self, forKey: .rationale)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(savedAt, forKey: .savedAt)
        try c.encode(urls, forKey: .urls)
        try c.encodeIfPresent(rationale, forKey: .rationale)
        try c.encode(savedToPhotos, forKey: .savedToPhotos)
    }
}

public enum YapSavedItemRationaleAttacher {
    /// Speech this far before or after the save belongs to it.
    public static let windowSeconds: Double = 20
    public static let maxExcerptLength = 280
    /// More than anyone says in one turn. Past it the turn is broken, not long.
    static let maxTurnLength = 20_000

    /// - Parameters:
    ///   - isSensitiveMoment: the save happened while Yap was not to remember what was said.
    ///     `nil`, not known, counts as yes.
    public static func item(
        id: UUID = UUID(),
        savedAt: Date,
        urls: [URL],
        nearby: [YapSpokenMoment],
        locks: YapTapeLocks,
        isSensitiveMoment: Bool?
    ) -> YapSavedItem {
        let mayQuote = locks.isOpen && isSensitiveMoment == false
        return YapSavedItem(
            id: id, savedAt: savedAt, urls: urls,
            rationale: mayQuote ? rationale(savedAt: savedAt, nearby: nearby) : nil
        )
    }

    private struct Word {
        var text: String
        /// Seconds from the save: negative before it.
        var start: Double
        var end: Double
        var recordingID: String
        var tape: ClosedRange<Double>

        /// How far from the save. 0 while it was being said.
        var distance: Double { max(0, start, -end) }
    }

    private static func rationale(savedAt: Date, nearby: [YapSpokenMoment]) -> YapSavedItem.Rationale? {
        let saved = savedAt.timeIntervalSinceReferenceDate
        guard saved.isFinite else { return nil }
        let inReach = nearby.filter { moment in
            let start = moment.startedAt.timeIntervalSinceReferenceDate - saved
            return start.isFinite && start <= windowSeconds && start + moment.span.durationSeconds >= -windowSeconds
        }
        let suppressed = inReach.filter(\.isSuppressed).map { moment -> ClosedRange<Double> in
            let start = moment.startedAt.timeIntervalSinceReferenceDate - saved
            return start...(start + moment.span.durationSeconds)
        }

        // Word by word, so a long turn gives only what was said near the save.
        var words = inReach.filter { !$0.isSuppressed && !$0.recordingID.isEmpty && $0.text.count <= maxTurnLength }
            .flatMap { moment -> [Word] in
                // From seconds on the tape to seconds from the save.
                let shift = moment.startedAt.timeIntervalSinceReferenceDate - saved - moment.span.startSeconds
                return YapTapeWords.timed(text: moment.text, span: moment.span, timings: moment.words).compactMap { word in
                    let start = word.startSeconds + shift, end = word.endSeconds + shift
                    guard abs((start + end) / 2) <= windowSeconds else { return nil }
                    // A word half outside the window is quoted, and its audio cut at the edge.
                    let from = max(word.startSeconds, -windowSeconds - shift)
                    let until = max(from, min(word.endSeconds, windowSeconds - shift))
                    return Word(
                        text: word.text, start: start, end: end,
                        recordingID: moment.recordingID, tape: from...until
                    )
                }
            }
            .filter { word in !suppressed.contains { $0.lowerBound < word.end && word.start < $0.upperBound } }

        // One recording, the one that was speaking nearest to the save: a quote has one source.
        guard let nearest = words.min(by: { $0.distance < $1.distance }) else { return nil }
        words = words.filter { $0.recordingID == nearest.recordingID }.sorted { $0.tape.lowerBound < $1.tape.lowerBound }
        guard let seed = words.indices.min(by: { words[$0].distance < words[$1].distance }),
              words[seed].text.count <= maxExcerptLength else { return nil }

        // Grow outward from the save until the quote is full or reaches something suppressed.
        var low = seed, high = seed
        var length = words[seed].text.count
        func canAdd(_ index: Int, next: Int) -> Bool {
            guard words.indices.contains(index), length + 1 + words[index].text.count <= maxExcerptLength else { return false }
            let from = words[min(index, next)].end, until = words[max(index, next)].start
            return !suppressed.contains { $0.lowerBound < until && from < $0.upperBound }
        }
        var growsBack = true, growsForward = true
        while growsBack || growsForward {
            growsBack = growsBack && canAdd(low - 1, next: low)
            growsForward = growsForward && canAdd(high + 1, next: high)
            let takesBack = growsBack && (!growsForward || words[low - 1].distance <= words[high + 1].distance)
            if takesBack {
                low -= 1
                length += 1 + words[low].text.count
            } else if growsForward {
                high += 1
                length += 1 + words[high].text.count
            }
        }

        let quoted = words[low...high]
        guard let first = quoted.first, quoted.contains(where: { $0.text.contains(where: \.isLetter) || $0.text.contains(where: \.isNumber) }),
              let span = YapTapeSpan(
                  startSeconds: first.tape.lowerBound,
                  endSeconds: quoted.map(\.tape.upperBound).max() ?? first.tape.upperBound,
                  maxLength: windowSeconds * 2 + 0.001
              ) else { return nil }
        return YapSavedItem.Rationale(
            text: quoted.map(\.text).joined(separator: " "), recordingID: first.recordingID, span: span
        )
    }
}
