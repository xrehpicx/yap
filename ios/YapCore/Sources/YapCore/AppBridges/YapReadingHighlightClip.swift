import Foundation

// A passage picked out in Safari, a reader or Mail and shared to Yap. It sits in the Ambient
// timeline between what was said that day, and is not mistaken for something said: it has
// no speaker, and counts towards nobody's words.

// MARK: - The Clip

public struct YapReadingHighlightClip: Codable, Equatable, Identifiable, Sendable {
    public enum Invalid: Error, Equatable, Sendable {
        case emptyQuote
        /// Not a web page: a file, a script, an address without a host, or one of absurd length.
        case unsupportedURL
    }

    public static let quoteLimit = 2_000
    public static let heardLimit = 8

    public let id: UUID
    public let quoteText: String
    /// The quote was longer and ends in "…".
    public let isShortened: Bool
    /// `nil` for a passage from Mail, which has no page to go back to.
    public let sourceURL: URL?
    public let articleTitle: String?
    public let author: String?
    public let clippedAt: Date
    /// Words of the passage that had also been said aloud. They tell what a conversation was
    /// about, so they are read through `heardTerms(isPrivacyLocked:)`.
    private let heardTerms: [String]

    /// - Parameters:
    ///   - turns: what was said around that time, to find the words that came up in both.
    ///   - isPrivacyLocked: nothing that was said is looked at then.
    public init(
        id: UUID = UUID(),
        quoteText: String,
        sourceURL: URL? = nil,
        articleTitle: String? = nil,
        author: String? = nil,
        clippedAt: Date,
        heardIn turns: [YapTranscriptTurn] = [],
        isPrivacyLocked: Bool
    ) throws {
        let quote = Self.cleanedQuote(quoteText)
        try self.init(
            id: id, quote: quote.text, isShortened: quote.isShortened, sourceURL: sourceURL, articleTitle: articleTitle,
            author: author, clippedAt: clippedAt,
            heardTerms: isPrivacyLocked ? [] : YapHeardTerms.shared(by: quote.text, and: turns, limit: Self.heardLimit)
        )
    }

    private init(
        id: UUID, quote: String, isShortened: Bool, sourceURL: URL?, articleTitle: String?, author: String?,
        clippedAt: Date, heardTerms: [String]
    ) throws {
        guard !quote.isEmpty else { throw Invalid.emptyQuote }
        self.id = id
        quoteText = quote
        self.isShortened = isShortened
        self.sourceURL = try sourceURL.map(Self.webPage)
        self.articleTitle = YapBridgeText.line(articleTitle, limit: 200)
        self.author = YapBridgeText.line(author, limit: 100)
        self.clippedAt = clippedAt
        self.heardTerms = heardTerms.prefix(Self.heardLimit).compactMap { YapBridgeText.line($0, limit: 80) }
    }

    /// Read from disk as carefully as from the share sheet.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let quote = Self.cleanedQuote(try c.decode(String.self, forKey: .quoteText))
        try self.init(
            id: try c.decode(UUID.self, forKey: .id),
            quote: quote.text,
            isShortened: try c.decodeIfPresent(Bool.self, forKey: .isShortened) ?? quote.isShortened,
            sourceURL: try c.decodeIfPresent(URL.self, forKey: .sourceURL),
            articleTitle: try c.decodeIfPresent(String.self, forKey: .articleTitle),
            author: try c.decodeIfPresent(String.self, forKey: .author),
            clippedAt: try c.decode(Date.self, forKey: .clippedAt),
            heardTerms: try c.decodeIfPresent([String].self, forKey: .heardTerms) ?? []
        )
    }

    public func heardTerms(isPrivacyLocked: Bool) -> [String] {
        isPrivacyLocked ? [] : heardTerms
    }

    /// "Astral Codex Ten · Scott Alexander", or the site when neither is known.
    public var sourceLabel: String? {
        let known = [articleTitle, author].compactMap { $0 }
        if !known.isEmpty { return known.joined(separator: " · ") }
        guard let host = sourceURL?.host?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public var deepLinkURL: URL { YapMomentDeepLink.url(for: id) }

    // MARK: Cleaning Up

    /// The page, without a name and password or the passage itself ("#:~:text=…") in it.
    private static func webPage(_ url: URL) throws -> URL {
        guard url.absoluteString.utf8.count <= YapBridgeText.linkLimit,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              !(parts.host ?? "").isEmpty else { throw Invalid.unsupportedURL }
        parts.user = nil
        parts.password = nil
        if let fragment = parts.percentEncodedFragment, let directive = fragment.range(of: ":~:") {
            let rest = String(fragment[..<directive.lowerBound])
            parts.percentEncodedFragment = rest.isEmpty ? nil : rest
        }
        guard let page = parts.url else { throw Invalid.unsupportedURL }
        return page
    }

    /// Paragraphs stay, the space around them goes.
    private static func cleanedQuote(_ text: String) -> (text: String, isShortened: Bool) {
        let bounded = YapBridgeText.bounded(text, limit: quoteLimit)
        let isHuge = bounded.utf8.count < text.utf8.count
        let quote = bounded.split(whereSeparator: \.isNewline).map { YapBridgeText.flat(String($0)) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        return (YapBridgeText.capped(quote, at: quoteLimit), isHuge || quote.count > quoteLimit)
    }
}

// MARK: - Words That Were Heard as Well

enum YapHeardTerms {
    /// The telling words of `passage` that somebody also said, in the order they are written.
    /// Names, and longer words that are not in every other sentence.
    static func shared(by passage: String, and turns: [YapTranscriptTurn], limit: Int) -> [String] {
        guard !turns.isEmpty else { return [] }
        var said = Set<String>()
        for turn in turns { said.formUnion(words(turn.text).map(key)) }
        var seen = Set<String>()
        return Array(words(passage).filter { word in
            let key = key(word)
            guard said.contains(key), !common.contains(key), !key.allSatisfy(\.isNumber) else { return false }
            let isNamed = word.dropFirst().contains(where: \.isUppercase) || word.contains(where: \.isNumber)
            return (word.count >= 5 || (isNamed && word.count >= 2)) && seen.insert(key).inserted
        }.prefix(limit))
    }

    private static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "’", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "-") }
            .map { word in
                let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
                return bare.lowercased().hasSuffix("'s") ? String(bare.dropLast(2)) : bare
            }
            .filter { !$0.isEmpty }
    }

    private static func key(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static let common: Set<String> = [
        "about", "above", "actually", "after", "again", "against", "almost", "along", "already", "although", "always",
        "among", "another", "anyone", "anything", "around", "aren't", "asked", "because", "become", "been", "before",
        "began", "being", "below", "better", "between", "can't", "certain", "comes", "could", "couldn't", "didn't",
        "different", "doesn't", "doing", "don't", "during", "either", "enough", "every", "everyone", "everything",
        "first", "found", "getting", "given", "going", "great", "hasn't", "haven't", "having", "himself", "however",
        "instead", "isn't", "itself", "later", "least", "little", "looking", "maybe", "might", "myself", "never",
        "nothing", "often", "other", "others", "ourselves", "people", "perhaps", "place", "point", "probably", "quite",
        "rather", "really", "right", "second", "seems", "several", "shall", "should", "shouldn't", "since", "someone",
        "something", "sometimes", "still", "their", "theirs", "them", "themselves", "there", "there's", "these",
        "they", "they're", "thing", "things", "think", "those", "though", "thought", "three", "through", "time",
        "today", "together", "toward", "towards", "under", "until", "using", "usually", "wasn't", "we're", "weren't",
        "what's", "where", "whether", "which", "while", "whole", "whose", "within", "without", "won't", "would",
        "wouldn't", "years", "you're", "yours", "yourself",
    ]
}

// MARK: - Kept on This iPhone

/// The clips on disk, in a file of their own.
public final class YapReadingHighlightStore: Sendable {
    /// Past this many, or past `YapAppBridgeStorage.maxBytes`, the ones clipped longest ago go.
    public static let limit = 2_000

    private struct Clips: YapAppBridgeList {
        /// Oldest first.
        var list: [YapReadingHighlightClip] = []

        init() {}

        init(from decoder: Decoder) throws {
            list = try YapBoundedList.read(
                YapReadingHighlightClip.self, from: decoder, longest: YapReadingHighlightStore.limit * 4
            ).elements.suffix(YapReadingHighlightStore.limit)
        }

        func encode(to encoder: Encoder) throws {
            try list.encode(to: encoder)
        }

        var count: Int { list.count }

        mutating func forgetOldest(_ count: Int) {
            list.removeFirst(min(count, list.count))
        }
    }

    private let file: YapAppBridgeFile<Clips>

    public init(directory: URL) {
        file = YapAppBridgeFile(url: directory.appendingPathComponent("reading-highlights.json"))
    }

    /// Newest first. None under Privacy Lock.
    public func clips(isPrivacyLocked: Bool) throws -> [YapReadingHighlightClip] {
        guard !isPrivacyLocked else { return [] }
        return try file.load()?.list.reversed() ?? []
    }

    /// `false` when the same passage of the same page is there already.
    @discardableResult
    public func save(_ clip: YapReadingHighlightClip) throws -> Bool {
        try file.update(default: Clips()) { clips in
            guard !clips.list.contains(where: {
                $0.id == clip.id || ($0.quoteText == clip.quoteText && $0.sourceURL == clip.sourceURL)
            }) else { return false }
            clips.list.append(clip)
            clips.list.sort { ($0.clippedAt, $0.id.uuidString) < ($1.clippedAt, $1.id.uuidString) }
            if clips.list.count > Self.limit { clips.list.removeFirst(clips.list.count - Self.limit) }
            return true
        }
    }

    public func remove(id: UUID) throws {
        try file.update(default: Clips()) { clips in clips.list.removeAll { $0.id == id } }
    }

    public func removeAll() throws {
        try file.remove()
    }
}

// MARK: - In the Ambient Timeline

/// A row of the timeline with the clips and the saved places in it.
public enum YapAmbientBridgeRow: Identifiable, Equatable, Sendable {
    case ambient(YapAmbientTimelineItem)
    case highlight(YapReadingHighlightClip)
    case place(YapSavedPlace)

    public var id: String {
        switch self {
        case .ambient(let item): return item.id
        case .highlight(let clip): return "highlight-" + clip.id.uuidString
        case .place(let place): return "place-" + place.id.uuidString
        }
    }

    public var start: Date {
        switch self {
        case .ambient(let item): return item.start
        case .highlight(let clip): return clip.clippedAt
        case .place(let place): return place.savedAt
        }
    }

    public var end: Date {
        if case .ambient(let item) = self { return item.end }
        return start
    }
}

public struct YapAmbientBridgeDay: Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd`.
    public var key: String
    /// Newest first, quiet gaps between them.
    public var rows: [YapAmbientBridgeRow]

    public var id: String { key }
}

public enum YapAmbientBridgeTimeline {
    /// The days of the timeline with the clips and places where they belong, newest first. A
    /// day with nothing but a clip is a day too. Under Privacy Lock neither is added.
    ///
    /// The quiet rows are worked out again: "nothing saved" is not true of a stretch in which
    /// something was clipped.
    public static func days(
        _ days: [YapAmbientDay],
        highlights: [YapReadingHighlightClip],
        places: [YapSavedPlace] = [],
        isPrivacyLocked: Bool,
        calendar: Calendar = .current
    ) -> [YapAmbientBridgeDay] {
        var byDay: [String: [YapAmbientBridgeRow]] = [:]
        for day in days { byDay[day.key] = day.items.filter { !$0.isQuiet }.map(YapAmbientBridgeRow.ambient) }
        if !isPrivacyLocked {
            for row in highlights.map(YapAmbientBridgeRow.highlight) + places.map(YapAmbientBridgeRow.place) {
                byDay[YapVibesDates.dayKey(for: row.start, calendar: calendar), default: []].append(row)
            }
        }
        return byDay.keys.sorted(by: >).map { YapAmbientBridgeDay(key: $0, rows: withQuietGaps(byDay[$0] ?? [])) }
    }

    private static func withQuietGaps(_ rows: [YapAmbientBridgeRow]) -> [YapAmbientBridgeRow] {
        let sorted = rows.sorted { $0.start != $1.start ? $0.start > $1.start : $0.id < $1.id }
        var out: [YapAmbientBridgeRow] = []
        for (index, row) in sorted.enumerated() {
            out.append(row)
            // The latest end of all that began earlier: a clip made during a long talk does
            // not end it.
            guard let end = sorted[(index + 1)...].map(\.end).max(),
                  row.start.timeIntervalSince(end) >= YapAmbientTimeline.quietGap else { continue }
            out.append(.ambient(.quiet(YapAmbientQuietGap(start: end, end: row.start))))
        }
        return out
    }
}
