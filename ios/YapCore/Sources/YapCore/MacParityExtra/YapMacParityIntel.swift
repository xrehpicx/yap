import Foundation

// Meeting intelligence and the full-archive search.

// MARK: - Asking for intelligence

public enum YapMeetingIntelMode: String, Codable, CaseIterable, Sendable {
    /// The brief, a title, the marked moments and the cleaned turns.
    case fullBrief
    case quickRecap
    case titleOnly
    case moments
    /// The turns with the Mac's vocabulary applied, and no language model.
    case vocabClean
}

/// One turn as a Mac is sent it. `start` and `end` are seconds into the meeting.
public struct YapMeetingIntelTurn: Codable, Equatable, Sendable {
    public var id: String
    public var speaker: String
    public var start: Double
    public var end: Double
    public var text: String

    public init(id: String, speaker: String, start: Double, end: Double, text: String) {
        self.id = id
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct YapMeetingIntelRequest: Encodable, Equatable, Sendable {
    public static let maxTurns = 2_000
    public static let maxTurnCharacters = 4_000
    public static let maxCharacters = 400_000
    public static let maxMarks = 50
    /// The latest a turn may end or a mark may be, in seconds into the meeting: a day.
    public static let maxSeconds: Double = 24 * 60 * 60

    public var requestId: String
    public var meetingId: String
    public var mode: YapMeetingIntelMode
    public var title: String?
    /// Seconds since 1970.
    public var startedAt: Double?
    public var turns: [YapMeetingIntelTurn]
    /// Moments the user marked, in seconds into the meeting.
    public var marks: [Double]

    public init(
        requestId: String = UUID().uuidString, meetingId: String, mode: YapMeetingIntelMode, title: String? = nil,
        startedAt: Date? = nil, turns: [YapMeetingIntelTurn], marks: [Double] = []
    ) {
        self.requestId = requestId
        self.meetingId = meetingId
        self.mode = mode
        self.title = title
        self.startedAt = startedAt?.timeIntervalSince1970
        self.turns = turns
        self.marks = marks
    }

    /// The Mac's own limits, checked here so that a meeting it would refuse is never sent.
    func validate() throws {
        guard YapParityText.id(meetingId) != nil, !turns.isEmpty,
              turns.allSatisfy({
                  YapParityText.id($0.id) != nil && $0.start.isFinite && $0.end.isFinite && $0.start >= 0
                      && $0.end >= $0.start && $0.end <= Self.maxSeconds
              }),
              Set(turns.map(\.id)).count == turns.count,
              marks.allSatisfy({ $0.isFinite && (0...Self.maxSeconds).contains($0) })
        else { throw YapMacParityExtraFailure.invalid }
        guard turns.count <= Self.maxTurns, marks.count <= Self.maxMarks,
              turns.allSatisfy({ $0.text.count <= Self.maxTurnCharacters }),
              turns.reduce(0, { $0 + $1.text.count }) <= Self.maxCharacters
        else { throw YapMacParityExtraFailure.tooLarge }
    }
}

// MARK: - What comes back

public struct YapMeetingIntelAction: Codable, Equatable, Sendable {
    public var text: String
    public var owner: String?
    public var due: String?

    public init(text: String, owner: String? = nil, due: String? = nil) {
        self.text = text
        self.owner = owner
        self.due = due
    }
}

public struct YapMeetingIntelMoment: Codable, Equatable, Sendable {
    public var offsetSeconds: Double
    public var note: String
    /// The user wrote this note. No Mac ever replaces it.
    public var isUserNote: Bool

    public init(offsetSeconds: Double, note: String, isUserNote: Bool = false) {
        self.offsetSeconds = offsetSeconds
        self.note = note
        self.isUserNote = isUserNote
    }

    private enum CodingKeys: String, CodingKey { case offsetSeconds, note, isUserNote }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        offsetSeconds = try c.decode(Double.self, forKey: .offsetSeconds)
        note = try c.decode(String.self, forKey: .note)
        isUserNote = try c.decodeIfPresent(Bool.self, forKey: .isUserNote) ?? false
    }
}

public struct YapMeetingIntelResponse: Equatable, Sendable, Decodable {
    public struct CleanedTurn: Codable, Equatable, Sendable {
        public var id: String
        public var text: String

        public init(id: String, text: String) {
            self.id = id
            self.text = text
        }
    }

    public var meetingId: String
    public var mode: YapMeetingIntelMode
    public var title: String?
    public var summary: String?
    public var recap: [String]
    public var decisions: [String]
    public var openQuestions: [String]
    public var actionItems: [YapMeetingIntelAction]
    public var moments: [YapMeetingIntelMoment]
    public var cleanedTurns: [CleanedTurn]

    public init(
        meetingId: String, mode: YapMeetingIntelMode, title: String? = nil, summary: String? = nil,
        recap: [String] = [], decisions: [String] = [], openQuestions: [String] = [],
        actionItems: [YapMeetingIntelAction] = [], moments: [YapMeetingIntelMoment] = [],
        cleanedTurns: [CleanedTurn] = []
    ) {
        self.meetingId = meetingId
        self.mode = mode
        self.title = title
        self.summary = summary
        self.recap = recap
        self.decisions = decisions
        self.openQuestions = openQuestions
        self.actionItems = actionItems
        self.moments = moments
        self.cleanedTurns = cleanedTurns
    }

    private enum CodingKeys: String, CodingKey {
        case meetingId, mode, title, summary, recap, decisions, openQuestions, actionItems, moments, cleanedTurns
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func list<Element: Decodable>(_ key: CodingKeys, _ type: Element.Type = Element.self) throws -> [Element] {
            try c.decodeIfPresent(YapParityLossyList<Element>.self, forKey: key)?.elements ?? []
        }
        meetingId = try c.decode(String.self, forKey: .meetingId)
        mode = try c.decode(YapMeetingIntelMode.self, forKey: .mode)
        title = YapParityText.line(try c.decodeIfPresent(String.self, forKey: .title), limit: 120)
        summary = YapParityText.line(try c.decodeIfPresent(String.self, forKey: .summary), limit: 1_000)
        recap = YapParityText.lines(try list(.recap), count: 8, limit: 400)
        decisions = YapParityText.lines(try list(.decisions), count: 20, limit: 400)
        openQuestions = YapParityText.lines(try list(.openQuestions), count: 20, limit: 400)
        actionItems = Array(try list(.actionItems, YapMeetingIntelAction.self).prefix(30))
        moments = Array(try list(.moments, YapMeetingIntelMoment.self).prefix(YapMeetingIntelRequest.maxMarks))
        cleanedTurns = Array(try list(.cleanedTurns, CleanedTurn.self).prefix(YapMeetingIntelRequest.maxTurns))
    }
}

// MARK: - Putting it into a meeting

/// What this iPhone knows about a meeting, as far as a Mac can add to it.
public struct YapMeetingIntelNotes: Equatable, Sendable {
    public var meetingId: String
    public var title: String
    /// The user typed this title.
    public var isTitleUserEdited: Bool
    public var summary: String?
    public var recap: [String]
    public var decisions: [String]
    public var openQuestions: [String]
    public var actionItems: [YapMeetingIntelAction]
    public var moments: [YapMeetingIntelMoment]
    public var turns: [YapMeetingIntelTurn]

    public init(
        meetingId: String, title: String, isTitleUserEdited: Bool = false, summary: String? = nil, recap: [String] = [],
        decisions: [String] = [], openQuestions: [String] = [], actionItems: [YapMeetingIntelAction] = [],
        moments: [YapMeetingIntelMoment] = [], turns: [YapMeetingIntelTurn] = []
    ) {
        self.meetingId = meetingId
        self.title = title
        self.isTitleUserEdited = isTitleUserEdited
        self.summary = summary
        self.recap = recap
        self.decisions = decisions
        self.openQuestions = openQuestions
        self.actionItems = actionItems
        self.moments = moments
        self.turns = turns
    }

    /// Two marks this close are the same moment.
    static let momentTolerance = 2.0

    /// Adds what a Mac made of this meeting. What it left empty stays as it was, a note the user
    /// wrote stays theirs, and so does a title they typed unless `replacingUserTitle` is true.
    /// An answer about another meeting changes nothing.
    public func merging(_ answer: YapMeetingIntelResponse, replacingUserTitle: Bool = false) -> YapMeetingIntelNotes {
        guard answer.meetingId == meetingId else { return self }
        var notes = self
        if let title = answer.title, !isTitleUserEdited || replacingUserTitle {
            notes.title = title
            notes.isTitleUserEdited = false
        }
        if answer.mode == .fullBrief, let summary = answer.summary {
            // One brief is one piece of writing: its lists replace the old ones even where empty.
            notes.summary = summary
            notes.decisions = answer.decisions
            notes.openQuestions = answer.openQuestions
            notes.actionItems = answer.actionItems
        }
        if !answer.recap.isEmpty { notes.recap = answer.recap }
        for moment in answer.moments {
            guard moment.offsetSeconds.isFinite, moment.offsetSeconds >= 0,
                  let note = YapParityText.line(moment.note, limit: 400)
            else { continue }
            let nearest = notes.moments.indices
                .min { abs(notes.moments[$0].offsetSeconds - moment.offsetSeconds)
                    < abs(notes.moments[$1].offsetSeconds - moment.offsetSeconds) }
            if let nearest, abs(notes.moments[nearest].offsetSeconds - moment.offsetSeconds) <= Self.momentTolerance {
                if !notes.moments[nearest].isUserNote { notes.moments[nearest].note = note }
            } else {
                notes.moments.append(YapMeetingIntelMoment(offsetSeconds: moment.offsetSeconds, note: note))
            }
        }
        notes.moments.sort { $0.offsetSeconds < $1.offsetSeconds }
        let texts = Dictionary(answer.cleanedTurns.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        for index in notes.turns.indices {
            if let text = YapParityText.line(texts[notes.turns[index].id], limit: YapMeetingIntelRequest.maxTurnCharacters) {
                notes.turns[index].text = text
            }
        }
        return notes
    }
}

public extension YapMacParityClient {
    func meetingIntel(_ request: YapMeetingIntelRequest, on mac: YapPairedMac) async throws -> YapMeetingIntelResponse {
        try request.validate()
        let answer: YapMeetingIntelResponse = try await post(.meetingIntel, request, to: mac)
        guard answer.meetingId == request.meetingId, answer.mode == request.mode else {
            throw YapMacParityExtraFailure.badResponse
        }
        return answer
    }
}

// MARK: - Search

public enum YapArchiveSearchScope: String, Codable, CaseIterable, Sendable {
    case all, ambient, meetings, saved
}

public struct YapArchiveSearchQuery: Encodable, Equatable, Sendable {
    public static let limits = 1...50
    public static let maxCharacters = 200

    public var query: String
    public var scope: YapArchiveSearchScope
    /// Seconds since 1970.
    public var from: Double?
    public var to: Double?
    public var limit: Int
    /// Lets the Mac send a plain factual question to a public search engine. Off unless the user
    /// asked for it.
    public var allowWebAnswers: Bool

    public init(
        _ query: String, scope: YapArchiveSearchScope = .all, from: Date? = nil, to: Date? = nil, limit: Int = 20,
        allowWebAnswers: Bool = false
    ) {
        self.query = query
        self.scope = scope
        self.from = from?.timeIntervalSince1970
        self.to = to?.timeIntervalSince1970
        self.limit = min(Self.limits.upperBound, max(Self.limits.lowerBound, limit))
        self.allowWebAnswers = allowWebAnswers
    }
}

public struct YapArchiveSearchHit: Decodable, Equatable, Identifiable, Sendable {
    public enum Source: String, Codable, Sendable { case ambient, meeting, saved }
    public enum Origin: Equatable, Sendable { case thisPhone, mac }

    public var momentID: String
    public var sessionID: String
    public var source: Source
    public var title: String
    public var snippet: String
    /// When it was said, in seconds since 1970.
    public var timestamp: Double
    public var offsetSeconds: Double
    /// 0...1.
    public var score: Double
    public var origin: Origin

    public var id: String { momentID }

    public init(
        momentID: String, sessionID: String, source: Source, title: String, snippet: String, timestamp: Double,
        offsetSeconds: Double = 0, score: Double, origin: Origin = .thisPhone
    ) {
        self.momentID = momentID
        self.sessionID = sessionID
        self.source = source
        self.title = title
        self.snippet = snippet
        self.timestamp = timestamp
        self.offsetSeconds = offsetSeconds
        self.score = score
        self.origin = origin
    }

    private enum CodingKeys: String, CodingKey {
        case momentID, sessionID, source, title, snippet, timestamp, offsetSeconds, score
    }

    /// A hit read off the wire is always the Mac's.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        momentID = try c.decode(String.self, forKey: .momentID)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        source = try c.decode(Source.self, forKey: .source)
        title = YapParityText.line(try c.decode(String.self, forKey: .title), limit: 200) ?? ""
        snippet = YapParityText.line(try c.decode(String.self, forKey: .snippet), limit: 400) ?? ""
        timestamp = try c.decode(Double.self, forKey: .timestamp)
        offsetSeconds = try c.decode(Double.self, forKey: .offsetSeconds)
        score = try c.decode(Double.self, forKey: .score)
        origin = .mac
    }
}

/// A public passage a Mac found. It is not something anybody said, and is shown apart.
public struct YapArchiveWebAnswer: Codable, Equatable, Sendable {
    public var title: String
    public var passage: String
    public var url: String
}

public struct YapArchiveSearchResult: Equatable, Sendable {
    public var hits: [YapArchiveSearchHit]
    public var webAnswer: YapArchiveWebAnswer?
    /// Why the Mac's archive is not in this. Nil when it is.
    public var macFailure: YapMacParityExtraFailure?
}

public enum YapArchiveSearchMerge {
    /// Two hits this close in time are the same words, heard by both devices.
    public static let sameMomentSeconds = 1.0

    /// Both lists as one, best first and then newest. A moment in both is there once: this
    /// iPhone's, which opens here, with the better of the two scores.
    public static func merge(
        local: [YapArchiveSearchHit], mac: [YapArchiveSearchHit], limit: Int
    ) -> [YapArchiveSearchHit] {
        var merged: [YapArchiveSearchHit] = []
        for hit in local + mac where hit.score.isFinite && hit.timestamp.isFinite {
            let known = merged.firstIndex { other in
                if other.momentID == hit.momentID { return true }
                // Within one device, two people talking at once are two moments.
                return other.origin != hit.origin && abs(other.timestamp - hit.timestamp) <= sameMomentSeconds
            }
            if let known {
                merged[known].score = max(merged[known].score, hit.score)
            } else {
                merged.append(hit)
            }
        }
        merged.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
            return $0.momentID < $1.momentID
        }
        return Array(merged.prefix(max(0, limit)))
    }
}

struct YapArchiveSearchResponse: Decodable {
    var hits: YapParityLossyList<YapArchiveSearchHit>
    var webAnswer: YapArchiveWebAnswer?
}

public extension YapMacParityClient {
    /// Searches the archive of `mac` and puts what it finds with `local`, what this iPhone found
    /// itself. Without a Mac, or with one that does not answer, that is `local` alone. With
    /// Privacy Lock on it is nothing at all. Throws only `CancellationError`.
    func searchArchive(
        _ query: YapArchiveSearchQuery, local: [YapArchiveSearchHit], on mac: YapPairedMac?
    ) async throws -> YapArchiveSearchResult {
        func alone(_ failure: YapMacParityExtraFailure) -> YapArchiveSearchResult {
            let hits = failure == .privacyLocked || privacyLocked
                ? [] : YapArchiveSearchMerge.merge(local: local, mac: [], limit: query.limit)
            return YapArchiveSearchResult(hits: hits, macFailure: failure)
        }
        guard !privacyLocked else { return alone(.privacyLocked) }
        guard let mac else { return alone(.unreachable) }
        guard let text = YapParityText.line(query.query, limit: YapArchiveSearchQuery.maxCharacters) else {
            return alone(.invalid)
        }
        var asked = query
        asked.query = text
        asked.limit = min(YapArchiveSearchQuery.limits.upperBound, max(YapArchiveSearchQuery.limits.lowerBound, query.limit))
        do {
            let answer: YapArchiveSearchResponse = try await post(.search, asked, to: mac)
            // A page from the web nobody asked for is not shown, nor one that is not a web page.
            let web = asked.allowWebAnswers && answer.webAnswer?.url.hasPrefix("https://") == true ? answer.webAnswer : nil
            return YapArchiveSearchResult(
                hits: YapArchiveSearchMerge.merge(local: local, mac: answer.hits.elements, limit: asked.limit),
                webAnswer: web)
        } catch {
            if error is CancellationError { throw error }
            return alone(YapMacParityExtraFailure(error))
        }
    }
}
