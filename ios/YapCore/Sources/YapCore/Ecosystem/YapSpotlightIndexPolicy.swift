import Foundation

// What of Yap can be found from the Home Screen's search. Spotlight keeps its own copy of
// whatever it is given and shows it without asking Yap, so the rule is simple: while
// Privacy Lock is on, or the vault is locked, or the switch is off, there is nothing of
// Yap's in it at all.

/// One entry in Spotlight. The app makes a `CSSearchableItem` of it.
public struct YapSpotlightItem: Equatable, Sendable {
    public var uniqueIdentifier: String
    public var domainIdentifier: String
    public var title: String
    public var contentDescription: String
    public var keywords: [String]
    public var timestamp: Date
    public var deepLinkURL: URL
}

public struct YapSpotlightMeeting: Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var durationSeconds: Double
    /// The brief's summary. Never the transcript.
    public var summary: String?
    public var participants: [String]
    /// The meeting itself is locked, on this iPhone or on the Mac it came from.
    public var isLocked: Bool

    public init(
        id: UUID, title: String, startedAt: Date, durationSeconds: Double = 0,
        summary: String? = nil, participants: [String] = [], isLocked: Bool = false
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.summary = summary
        self.participants = participants
        self.isLocked = isLocked
    }
}

/// A moment marked in a meeting.
public struct YapSpotlightMoment: Equatable, Sendable {
    public var id: UUID
    public var meetingID: UUID
    public var timestamp: Date
    public var offsetSeconds: Double
    public var note: String?

    public init(id: UUID, meetingID: UUID, timestamp: Date, offsetSeconds: Double, note: String? = nil) {
        self.id = id
        self.meetingID = meetingID
        self.timestamp = timestamp
        self.offsetSeconds = offsetSeconds
        self.note = note
    }
}

/// What is written on a whiteboard or a slide, or was said about it.
public struct YapSpotlightWhiteboard: Equatable, Sendable {
    public var id: UUID
    /// `nil` for a photo taken during Ambient Listening.
    public var meetingID: UUID?
    public var capturedAt: Date
    public var offsetSeconds: Double?
    public var caption: String
    public var keywords: [String]

    public init(
        id: UUID, meetingID: UUID? = nil, capturedAt: Date, offsetSeconds: Double? = nil,
        caption: String, keywords: [String] = []
    ) {
        self.id = id
        self.meetingID = meetingID
        self.capturedAt = capturedAt
        self.offsetSeconds = offsetSeconds
        self.caption = caption
        self.keywords = keywords
    }
}

/// What the app does to Spotlight's index.
public enum YapSpotlightDirective: Equatable, Sendable {
    /// Delete everything of Yap's (`deleteAllSearchableItems`) and add nothing.
    case purgeAll
    /// Delete `removing`, then add or replace `items`.
    case update(items: [YapSpotlightItem], removing: [String])

    /// What may be in the index afterwards.
    public var items: [YapSpotlightItem] {
        switch self {
        case .purgeAll: return []
        case .update(let items, _): return items
        }
    }

    /// The identifiers to remember, and to hand back as `indexed` the next time.
    public var indexedIdentifiers: Set<String> {
        Set(items.map(\.uniqueIdentifier))
    }
}

public enum YapSpotlightIndexPolicy {
    public static let meetingsDomain = "yap.meetings"
    public static let momentsDomain = "yap.moments"
    public static let whiteboardsDomain = "yap.whiteboards"

    /// The newest this many are kept.
    public static let maxItems = 500
    static let maxTitleLength = 80
    static let maxDescriptionLength = 200
    static let maxKeywords = 12
    /// What is read of a text to get one line out of it.
    static let maxTextBytes = 8 * 1024

    /// Either lock empties the index, whatever the switch says.
    ///
    /// - Parameter indexed: the identifiers the last update left in the index. Those that
    ///   are not in this one are removed: a meeting that was deleted, or locked, since.
    public static func directive(
        meetings: [YapSpotlightMeeting],
        moments: [YapSpotlightMoment] = [],
        whiteboards: [YapSpotlightWhiteboard] = [],
        indexed: Set<String> = [],
        isPrivacyLocked: Bool,
        isVaultLocked: Bool,
        spotlightIndexingEnabled: Bool
    ) -> YapSpotlightDirective {
        guard !isPrivacyLocked, !isVaultLocked, spotlightIndexingEnabled else { return .purgeAll }

        // A meeting that is locked, or not in the library, takes its moments and its
        // whiteboards with it.
        let locked = Set(meetings.filter(\.isLocked).map(\.id))
        let open = Dictionary(
            meetings.filter { !locked.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        var seen = Set<String>()
        // Only the newest of each can end up among the newest of all.
        let recent = open.values.sorted { $0.startedAt > $1.startedAt }.prefix(maxItems)
        let items = (recent.map(item(for:))
            + moments.filter { open[$0.meetingID] != nil }
            .sorted { $0.timestamp > $1.timestamp }.prefix(maxItems)
            .compactMap { moment in open[moment.meetingID].map { item(for: moment, in: $0) } }
            + whiteboards.filter { board in board.meetingID.map { open[$0] != nil } ?? true }
            .sorted { $0.capturedAt > $1.capturedAt }.prefix(maxItems)
            .compactMap { board in
                guard let id = board.meetingID else { return item(for: board, in: nil) }
                return open[id].flatMap { item(for: board, in: $0) }
            })
            .sorted { ($0.timestamp, $1.uniqueIdentifier) > ($1.timestamp, $0.uniqueIdentifier) }
            .filter { seen.insert($0.uniqueIdentifier).inserted }
            .prefix(maxItems)
        let kept = Set(items.map(\.uniqueIdentifier))
        return .update(items: Array(items), removing: indexed.subtracting(kept).sorted())
    }

    // MARK: - Entries

    private static func item(for meeting: YapSpotlightMeeting) -> YapSpotlightItem {
        let minutes = meeting.durationSeconds.isFinite ? Int(min(max(0, meeting.durationSeconds), 1e7) / 60) : 0
        let people = names(meeting.participants)
        let facts = [minutes > 0 ? "\(minutes) min" : nil, people.isEmpty ? nil : people.prefix(4).joined(separator: ", ")]
            .compactMap { $0 }.joined(separator: " · ")
        return YapSpotlightItem(
            uniqueIdentifier: "meeting:\(key(meeting.id))",
            domainIdentifier: meetingsDomain,
            title: title(of: meeting),
            contentDescription: clean(meeting.summary, limit: maxDescriptionLength) ?? (facts.isEmpty ? "Meeting" : facts),
            keywords: limited(["meeting"] + people),
            timestamp: meeting.startedAt,
            deepLinkURL: YapSpotlightLink.meeting(meeting.id)
        )
    }

    private static func item(for moment: YapSpotlightMoment, in meeting: YapSpotlightMeeting) -> YapSpotlightItem {
        let seconds = YapSpotlightLink.wholeSeconds(moment.offsetSeconds)
        let title = title(of: meeting)
        let place = seconds.map { "Marked at \(YapLiveActivityFormat.elapsed($0)) in \(title)" } ?? "Marked in \(title)"
        let note = clean(moment.note, limit: maxTitleLength)
        return YapSpotlightItem(
            uniqueIdentifier: "moment:\(key(moment.id)):\(key(meeting.id)):\(seconds.map(String.init) ?? "")",
            domainIdentifier: momentsDomain,
            title: note ?? place,
            contentDescription: note == nil ? "Marked moment" : place,
            keywords: limited(["moment", "marked"] + names(meeting.participants)),
            timestamp: moment.timestamp,
            deepLinkURL: YapSpotlightLink.meeting(meeting.id, at: seconds.map(Double.init))
        )
    }

    /// `nil` when the caption is empty, or all of it had to be left out.
    private static func item(for board: YapSpotlightWhiteboard, in meeting: YapSpotlightMeeting?) -> YapSpotlightItem? {
        guard let caption = clean(board.caption, limit: maxDescriptionLength) else { return nil }
        let words = limited(["whiteboard"] + board.keywords.prefix(50).filter { !YapSensitiveText.containsSecret($0) })
        guard let meeting else {
            return YapSpotlightItem(
                uniqueIdentifier: "whiteboard:\(key(board.id))",
                domainIdentifier: whiteboardsDomain,
                title: "Whiteboard",
                contentDescription: caption,
                keywords: words,
                timestamp: board.capturedAt,
                deepLinkURL: YapWidgetLink.visualNote(id: board.id)
            )
        }
        let offset = board.offsetSeconds ?? board.capturedAt.timeIntervalSince(meeting.startedAt)
        let seconds = YapSpotlightLink.wholeSeconds(offset)
        return YapSpotlightItem(
            uniqueIdentifier: "whiteboard:\(key(board.id)):\(key(meeting.id)):\(seconds.map(String.init) ?? "")",
            domainIdentifier: whiteboardsDomain,
            title: "Whiteboard · \(title(of: meeting))",
            contentDescription: caption,
            keywords: words,
            timestamp: board.capturedAt,
            deepLinkURL: YapSpotlightLink.meeting(meeting.id, at: seconds.map(Double.init))
        )
    }

    private static func key(_ id: UUID) -> String {
        id.uuidString.lowercased()
    }

    private static func title(of meeting: YapSpotlightMeeting) -> String {
        clean(meeting.title, limit: maxTitleLength) ?? "Meeting"
    }

    /// One line, without the lines that hold a password or a key.
    private static func clean(_ text: String?, limit: Int) -> String? {
        guard let text, let safe = YapSensitiveText.redacted(text, maxBytes: maxTextBytes) else { return nil }
        let line = YapEcosystemText.singleLine(safe)
        return line.isEmpty ? nil : YapEcosystemText.shortened(line, limit: limit)
    }

    private static func names(_ participants: [String]) -> [String] {
        participants.prefix(50).compactMap { clean($0, limit: 40) }.filter { $0.lowercased() != "you" }
    }

    private static func limited(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return Array(
            words.compactMap { clean($0, limit: 40) }.filter { seen.insert($0.lowercased()).inserted }.prefix(maxKeywords)
        )
    }
}

/// `yap://meeting/<uuid>?t=<seconds>` and `yap://moment/<uuid>`, both ways.
public enum YapSpotlightLink {
    public struct Destination: Equatable, Sendable {
        public var meetingID: UUID
        /// Where in the meeting to go. `nil` for the meeting as a whole.
        public var seconds: Int?

        public init(meetingID: UUID, seconds: Int? = nil) {
            self.meetingID = meetingID
            self.seconds = seconds
        }
    }

    /// The latest place in a meeting a link can lead to: a day in.
    public static let maxSeconds = 86_400

    /// An offset that is not a place in a meeting is left out, and the link leads to the
    /// meeting as a whole.
    public static func meeting(_ id: UUID, at seconds: Double? = nil) -> URL {
        var parts = URLComponents()
        parts.scheme = YapWidgetLink.scheme
        parts.host = "meeting"
        parts.path = "/\(id.uuidString.lowercased())"
        if let seconds = seconds.flatMap(wholeSeconds) {
            parts.queryItems = [URLQueryItem(name: "t", value: "\(seconds)")]
        }
        // A UUID and a number: there is nothing in it a URL could not hold.
        return parts.url!
    }

    /// `nil` for any other link, `yap://meeting/live` among them, and for one that is not
    /// written the way `meeting(_:at:)` writes it. Any app can open a `yap://` link, so
    /// nothing in one is put right or guessed at.
    public static func destination(for url: URL) -> Destination? {
        // The text itself, not `URLComponents`: that decodes "%74" to "t", and has no word
        // for a "#" or an "&" with nothing behind it.
        let text = url.absoluteString
        let start = "\(YapWidgetLink.scheme)://meeting/"
        guard text.utf8.count <= 100, text.prefix(start.count).lowercased() == start else { return nil }
        let rest = text.dropFirst(start.count)
        guard let id = UUID(uuidString: String(rest.prefix(36))) else { return nil }
        let query = rest.dropFirst(36)
        if query.isEmpty { return Destination(meetingID: id) }
        guard query.hasPrefix("?t="), let seconds = seconds(from: String(query.dropFirst(3))) else { return nil }
        return Destination(meetingID: id, seconds: seconds)
    }

    /// `yap://moment/<uuid>`: a mark, a photo, or something Ambient Listening heard.
    /// `YapSpotlightMomentPlace` finds where that is.
    public static func moment(_ id: UUID) -> URL {
        var parts = URLComponents()
        parts.scheme = YapWidgetLink.scheme
        parts.host = "moment"
        parts.path = "/\(id.uuidString.lowercased())"
        return parts.url!
    }

    /// `nil` for a link that is not written the way `moment(_:)` writes it.
    public static func momentID(for url: URL) -> UUID? {
        let text = url.absoluteString
        let start = "\(YapWidgetLink.scheme)://moment/"
        guard text.utf8.count == start.utf8.count + 36, text.prefix(start.count).lowercased() == start else { return nil }
        return UUID(uuidString: String(text.dropFirst(start.count)))
    }

    /// The link of an entry the user tapped. iOS hands back its identifier and nothing else
    /// (`CSSearchableItemActivityIdentifier`), so the identifier holds all the link needs.
    public static func url(forItemIdentifier identifier: String) -> URL? {
        let parts = identifier.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let id = UUID(uuidString: parts[1]) else { return nil }
        switch (parts[0], parts.count) {
        case ("meeting", 2):
            return meeting(id)
        case ("whiteboard", 2):
            return YapWidgetLink.visualNote(id: id)
        case ("moment", 4), ("whiteboard", 4):
            guard let meetingID = UUID(uuidString: parts[2]) else { return nil }
            if parts[3].isEmpty { return meeting(meetingID) }
            guard let seconds = seconds(from: parts[3]) else { return nil }
            return meeting(meetingID, at: Double(seconds))
        default:
            return nil
        }
    }

    /// `nil` for what is not a place in a meeting: not a number, before its start, or more
    /// than a day in.
    static func wholeSeconds(_ seconds: Double) -> Int? {
        seconds.isFinite && seconds >= 0 && seconds <= Double(maxSeconds) ? Int(seconds) : nil
    }

    /// Digits and nothing else. `Double` would also read "nan", "inf", "1e3" and "0x10".
    private static func seconds(from text: String) -> Int? {
        guard (1...5).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(text).flatMap { $0 <= maxSeconds ? $0 : nil }
    }
}

/// Where the moment of a `yap://moment/<uuid>` link is.
public enum YapSpotlightMomentPlace: Equatable, Sendable {
    /// Marked in a meeting that is on this iPhone.
    case meeting(YapSpotlightLink.Destination)
    /// A photo in the Ambient timeline.
    case photo(UUID)
    /// Something Ambient Listening heard, or a mark on its own: a row of the timeline, and the day
    /// it is on.
    case ambient(day: String, itemID: String)

    /// `nil` for a moment that is not here, or not any more.
    ///
    /// An Ambient moment goes by any of its turns or its marks: it is named after its first turn,
    /// and that can change as it is synced.
    public init?(
        of id: UUID, bookmarks: [YapMomentBookmark], meetings: Set<UUID>, timeline: YapAmbientTimelineSnapshot
    ) {
        if let mark = bookmarks.first(where: { $0.id == id }), mark.source == .meeting {
            guard let meeting = mark.sessionId, meetings.contains(meeting) else { return nil }
            self = .meeting(.init(meetingID: meeting, seconds: YapSpotlightLink.wholeSeconds(mark.offsetSeconds)))
            return
        }
        for day in timeline.days {
            for item in day.items {
                let isHere: Bool
                switch item {
                case .visual(let photo):
                    guard photo.id == id else { continue }
                    self = .photo(id)
                    return
                case .bookmark(let mark):
                    isHere = mark.id == id
                case .episode(let episode):
                    isHere = episode.turns.contains { $0.id == id } || episode.bookmarks.contains { $0.id == id }
                case .meeting, .saved, .quiet:
                    isHere = false
                }
                guard isHere else { continue }
                self = .ambient(day: day.key, itemID: item.id)
                return
            }
        }
        return nil
    }
}
