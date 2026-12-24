import Foundation
import YapCore

/// What a row of the index is. The numbers are in the file: a change of what one means needs
/// another `YapGlobalSearchEngine.schemaVersion`.
public enum YapSearchKind: Int, CaseIterable, Sendable {
    /// One thing somebody said during Ambient Listening.
    case ambientTurn = 0
    /// One thing somebody said in a meeting recorded here.
    case meetingTurn = 1
    /// A meeting itself: its title, who was there, its summary and notes.
    case meeting = 2
    case visual = 3
    case bookmark = 4
    case dictation = 5
    case saved = 6
    case person = 7
    /// A moment a paired Mac heard, of which this iPhone has the summary and not the words.
    case macMoment = 8
    case note = 9

    public var section: YapSearchSection {
        switch self {
        case .ambientTurn, .macMoment: return .ambient
        case .meetingTurn, .meeting: return .meetings
        case .visual: return .visuals
        case .bookmark: return .bookmarks
        case .dictation: return .dictations
        case .saved, .note: return .saved
        case .person: return .people
        }
    }
}

/// The headings of the global search, in the order they are shown.
public enum YapSearchSection: Int, CaseIterable, Identifiable, Sendable {
    case people
    case ambient
    case meetings
    case visuals
    case bookmarks
    case saved
    case dictations

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .people: return "People"
        case .ambient: return "Ambient"
        case .meetings: return "Meetings"
        case .visuals: return "Visuals"
        case .bookmarks: return "Bookmarks"
        case .saved: return "Saved"
        case .dictations: return "Dictations"
        }
    }

    public var kinds: [YapSearchKind] { YapSearchKind.allCases.filter { $0.section == self } }
}

/// A chip under the search field.
public enum YapSearchScope: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case ambient = "Ambient"
    case meetings = "Meetings"
    case visuals = "Visuals"
    case bookmarks = "Bookmarks"
    case saved = "Saved"
    case dictations = "Dictations"
    case people = "People"
    /// Photos and clips from the locked camera. All of them, before anything is typed.
    case whileLocked = "Taken while locked"
    case thisDay = "This Day"

    public var id: String { rawValue }

    /// Over the Ambient timeline.
    public static let timeline: [YapSearchScope] = [.all, .ambient, .meetings, .visuals, .whileLocked, .thisDay]
    /// In the search of everything.
    public static let everything: [YapSearchScope] = [
        .all, .ambient, .meetings, .visuals, .whileLocked, .bookmarks, .saved, .people, .dictations,
    ]

    /// The one section it is about, or `nil` for more than one.
    public var section: YapSearchSection? {
        switch self {
        case .all, .thisDay: return nil
        case .ambient: return .ambient
        case .meetings: return .meetings
        case .visuals, .whileLocked: return .visuals
        case .bookmarks: return .bookmarks
        case .saved: return .saved
        case .dictations: return .dictations
        case .people: return .people
        }
    }

    /// It has something to show with nothing in the field.
    public var listsWithoutWords: Bool { self == .whileLocked }

    public init(_ section: YapSearchSection) {
        self = YapSearchScope.allCases.first { $0.section == section } ?? .all
    }
}

// MARK: - What Goes In

/// One row of the index, as its source has it.
public struct YapSearchRecord: Equatable, Sendable, YapPrivateContent {
    /// The same for the same thing, always: `at:<turn>`, `mt:<turn>`, `mm:<meeting>`.
    public var uid: String
    public var kind: YapSearchKind
    /// The meeting or moment it is part of, by its id in the library.
    public var sessionID: String?
    /// What to open. A mark has the line it was made at, and goes with it.
    public var itemID: String
    /// `yyyy-MM-dd`, the day it is filed under.
    public var day: String
    public var date: Date
    public var offsetSeconds: Double
    public var isFromMac: Bool
    public var speaker: String
    public var title: String
    public var body: String
    public var subtitle: String
    /// What it is part of, to show and not to search: every line of a meeting would otherwise be
    /// found by the meeting's title.
    public var context: String
    /// A photo or a clip taken with the iPhone locked.
    public var capturedWhileLocked: Bool

    public init(
        uid: String, kind: YapSearchKind, sessionID: String? = nil, itemID: String, day: String, date: Date,
        offsetSeconds: Double = 0, isFromMac: Bool = false, speaker: String = "", title: String = "",
        body: String = "", subtitle: String = "", context: String = "", capturedWhileLocked: Bool = false
    ) {
        self.uid = uid
        self.kind = kind
        self.sessionID = sessionID
        self.itemID = itemID
        self.day = day
        self.date = date
        self.offsetSeconds = offsetSeconds
        self.isFromMac = isFromMac
        self.speaker = speaker
        self.title = title
        self.body = body
        self.subtitle = subtitle
        self.context = context
        self.capturedWhileLocked = capturedWhileLocked
    }

    /// The same for the same row, in every launch.
    var fingerprint: Int64 {
        var hash = YapSearchHash()
        for text in [uid, sessionID ?? "", itemID, day, speaker, title, body, subtitle, context] { hash.add(text) }
        hash.add(UInt64(kind.rawValue))
        hash.add(date.timeIntervalSince1970.bitPattern)
        hash.add(offsetSeconds.bitPattern)
        hash.add((isFromMac ? 1 : 0) + (capturedWhileLocked ? 2 : 0))
        return hash.value
    }
}

/// Where rows come from. Each is handed over whole and by itself.
public enum YapSearchFamily: String, CaseIterable, Sendable {
    case ambient
    case meetings
    case visuals
    case bookmarks
    case saved
    case notes
    case dictations
    case people
}

/// Part of a family that is written again only when something in it is different: a day of
/// Ambient, a meeting.
public struct YapSearchSource: Equatable, Sendable, YapPrivateContent {
    public var key: String
    public var records: [YapSearchRecord]

    public init(key: String, records: [YapSearchRecord]) {
        self.key = key
        self.records = records
    }

    var revision: String {
        var hash = YapSearchHash()
        for record in records { hash.add(UInt64(bitPattern: record.fingerprint)) }
        return "\(records.count)-\(hash.value)"
    }
}

/// FNV-1a. Swift's own hashes are different in every launch.
struct YapSearchHash {
    private var state: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func add(_ text: String) {
        for byte in text.utf8 { state = (state ^ UInt64(byte)) &* 0x100_0000_01b3 }
        // A byte no text has: "ab", "c" is not "a", "bc".
        state = (state ^ 0xff) &* 0x100_0000_01b3
    }

    mutating func add(_ number: UInt64) {
        withUnsafeBytes(of: number.littleEndian) { bytes in
            for byte in bytes { state = (state ^ UInt64(byte)) &* 0x100_0000_01b3 }
        }
    }

    var value: Int64 { Int64(bitPattern: state) }
}

/// What was deleted, and is not to be found again.
public struct YapSearchForgotten: Equatable, Sendable {
    /// Rows by themselves.
    public var uids: Set<String>
    /// Everything about these: a line that was said, and the marks made at it.
    public var items: Set<String>
    /// Everything in these meetings.
    public var sessions: Set<String>
    public private(set) var isEverything = false

    public static let everything: YapSearchForgotten = {
        var all = YapSearchForgotten()
        all.isEverything = true
        return all
    }()

    public init(uids: Set<String> = [], items: Set<String> = [], sessions: Set<String> = []) {
        self.uids = uids
        self.items = items
        self.sessions = sessions
    }

    public var isEmpty: Bool { !isEverything && uids.isEmpty && items.isEmpty && sessions.isEmpty }

    func covers(uid: String, item: String, session: String?) -> Bool {
        isEverything || uids.contains(uid) || items.contains(item) || session.map(sessions.contains) == true
    }

    public func covers(_ hit: YapSearchHit) -> Bool {
        covers(uid: hit.uid, item: hit.itemID, session: hit.sessionID)
    }
}

// MARK: - What Is Asked

public struct YapSearchRequest: Equatable, Sendable, YapPrivateContent {
    public enum Order: Equatable, Sendable {
        /// Newest first, for a timeline.
        case newest
        /// The closest first in each section, and newer before older.
        case best
    }

    public var text: String
    public var kinds: [YapSearchKind]
    /// Only this day, as `yyyy-MM-dd`.
    public var day: String?
    public var order: Order
    /// How many altogether when newest first, and how many of each section when closest first.
    public var limit: Int
    /// For `redaction at the office`: what Ambient Trace has. Only read to find out when that was.
    public var trace: [YapTraceEvent]
    /// Only what was taken with the iPhone locked, and all of that when there are no words.
    public var onlyWhileLocked: Bool

    public init(
        text: String, kinds: [YapSearchKind] = YapSearchKind.allCases, day: String? = nil,
        order: Order = .best, limit: Int = 60, trace: [YapTraceEvent] = [], onlyWhileLocked: Bool = false
    ) {
        self.text = text
        self.kinds = kinds
        self.day = day
        self.order = order
        self.limit = limit
        self.trace = trace
        self.onlyWhileLocked = onlyWhileLocked
    }

    /// A search over the timeline: every day, newest first. A mark is not listed by itself, as the
    /// line it was made at is.
    public static func timeline(
        _ text: String, scope: YapSearchScope = .all, day: String? = nil, trace: [YapTraceEvent] = []
    ) -> YapSearchRequest {
        let kinds = scope.section?.kinds
            ?? [.ambientTurn, .macMoment, .meetingTurn, .meeting, .visual, .saved]
        return YapSearchRequest(
            text: text, kinds: kinds, day: scope == .thisDay ? day : nil, order: .newest, limit: 150, trace: trace,
            onlyWhileLocked: scope == .whileLocked)
    }

    /// A search of everything: a few of each, or many of one.
    public static func everything(_ text: String, scope: YapSearchScope = .all) -> YapSearchRequest {
        YapSearchRequest(
            text: text, kinds: scope.section?.kinds ?? YapSearchKind.allCases, order: .best,
            limit: scope.section == nil ? 5 : 60, onlyWhileLocked: scope == .whileLocked)
    }
}

// MARK: - What Comes Out

/// A piece of a line, and whether it is what was searched for.
public struct YapSearchSnippet: Equatable, Sendable, YapPrivateContent {
    public struct Run: Equatable, Sendable, YapPrivateContent {
        public let text: String
        public let isMatch: Bool
    }

    public let runs: [Run]

    public var text: String { runs.map(\.text).joined() }
    public var hasMatch: Bool { runs.contains(where: \.isMatch) }
    public var isEmpty: Bool { runs.isEmpty }
}

public struct YapSearchHit: Identifiable, Equatable, Sendable, YapPrivateContent {
    public let uid: String
    public let kind: YapSearchKind
    public let sessionID: String?
    public let itemID: String
    public let day: String
    public let date: Date
    public let offsetSeconds: Double
    public let isFromMac: Bool
    public let speaker: String
    public let subtitle: String
    public let context: String
    public let title: YapSearchSnippet
    public let body: YapSearchSnippet
    public let capturedWhileLocked: Bool

    /// Found by what it means, and not by the words: nothing in it is marked.
    public init(
        related kind: YapSearchKind, sessionID: String?, itemID: String, day: String, date: Date, isFromMac: Bool,
        speaker: String, context: String, line: String
    ) {
        self.init(
            uid: "related:\(itemID)", kind: kind, sessionID: sessionID, itemID: itemID, day: day, date: date, offsetSeconds: 0,
            isFromMac: isFromMac, speaker: speaker, subtitle: "", context: context, title: YapSearchSnippet(runs: []),
            body: YapSearchSnippet(runs: [.init(text: line, isMatch: false)]))
    }

    init(
        uid: String, kind: YapSearchKind, sessionID: String?, itemID: String, day: String, date: Date, offsetSeconds: Double,
        isFromMac: Bool, speaker: String, subtitle: String, context: String, title: YapSearchSnippet, body: YapSearchSnippet,
        capturedWhileLocked: Bool = false
    ) {
        self.uid = uid
        self.kind = kind
        self.sessionID = sessionID
        self.itemID = itemID
        self.day = day
        self.date = date
        self.offsetSeconds = offsetSeconds
        self.isFromMac = isFromMac
        self.speaker = speaker
        self.subtitle = subtitle
        self.context = context
        self.title = title
        self.body = body
        self.capturedWhileLocked = capturedWhileLocked
    }

    public var id: String { uid }
    public var itemUUID: UUID? { UUID(uuidString: itemID) }
}

public struct YapSearchDayGroup: Identifiable, Equatable, Sendable {
    public let day: String
    public let hits: [YapSearchHit]

    public var id: String { day }
}

public struct YapSearchSectionGroup: Identifiable, Equatable, Sendable {
    public let section: YapSearchSection
    public let hits: [YapSearchHit]
    /// How many there are, which may be more than are here.
    public let total: Int

    public var id: Int { section.rawValue }
}

public struct YapSearchResults: Equatable, Sendable, YapPrivateContent {
    /// What they were found for.
    public let request: YapSearchRequest
    public let hits: [YapSearchHit]
    public let totals: [YapSearchSection: Int]
    /// There are more than `request.limit`.
    public let isCut: Bool

    public var isEmpty: Bool { hits.isEmpty }

    init(request: YapSearchRequest, hits: [YapSearchHit] = [], totals: [YapSearchSection: Int] = [:], isCut: Bool = false) {
        self.request = request
        self.hits = hits
        self.totals = totals
        self.isCut = isCut
    }

    /// By day, in the order of the hits: newest first.
    public var days: [YapSearchDayGroup] {
        var order: [String] = []
        var groups: [String: [YapSearchHit]] = [:]
        for hit in hits {
            if groups[hit.day] == nil { order.append(hit.day) }
            groups[hit.day, default: []].append(hit)
        }
        return order.map { YapSearchDayGroup(day: $0, hits: groups[$0] ?? []) }
    }

    public var sections: [YapSearchSectionGroup] {
        let groups = Dictionary(grouping: hits) { $0.kind.section }
        // Somebody's name comes first. Who was only in a conversation of that name comes last.
        let isName = groups[.people]?.contains { $0.title.hasMatch } == true
        let order = YapSearchSection.allCases.filter { $0 != .people }
        return (isName ? [.people] + order : order + [.people]).compactMap { section in
            groups[section].map { YapSearchSectionGroup(section: section, hits: $0, total: totals[section] ?? $0.count) }
        }
    }

    func without(_ forgotten: YapSearchForgotten) -> YapSearchResults {
        let gone = hits.filter(forgotten.covers)
        guard !gone.isEmpty else { return self }
        var totals = totals
        for hit in gone { totals[hit.kind.section, default: 1] -= 1 }
        return YapSearchResults(request: request, hits: hits.filter { !forgotten.covers($0) }, totals: totals, isCut: isCut)
    }
}

public enum YapSearchResponse: Equatable, Sendable {
    case found(YapSearchResults)
    /// Privacy Lock is on, or there is no telling. Nothing was read.
    case locked
    /// Something else was searched for meanwhile.
    case superseded
    /// The index is not there yet, or cannot be opened now. It says when it has changed.
    case unavailable
}
