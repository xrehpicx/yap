import Foundation

// Meeting intelligence and the full-archive search.

// MARK: - A meeting on the wire

/// One turn of an iPhone's meeting. `start` and `end` are seconds into it.
struct PhoneSyncIntelTurn: Codable, Equatable, Sendable {
    var id: String
    var speaker: String
    var start: Double
    var end: Double
    var text: String
}

/// A meeting that passed the limits below.
struct PhoneSyncIntelMeeting: Equatable, Sendable {
    static let maxTurns = 2_000
    static let maxTurnCharacters = 4_000
    static let maxCharacters = 400_000
    static let maxMarks = 50

    var id: String
    var title: String?
    var startedAt: Date
    var turns: [PhoneSyncIntelTurn]
    /// Moments the user marked, in seconds into the meeting.
    var marks: [Double] = []

    /// Turns with an identifier each, times that are times, and bounded text. Anything else is
    /// refused rather than trimmed: a brief of half a meeting would read like one of all of it.
    static func checked(_ raw: [PhoneSyncIntelTurn], maxTurns: Int = maxTurns) throws -> [PhoneSyncIntelTurn] {
        guard !raw.isEmpty else { throw PhoneSyncParityFailure.invalid }
        guard raw.count <= maxTurns else { throw PhoneSyncParityFailure.tooLarge }
        var seen = Set<String>()
        var characters = 0
        return try raw.map { turn in
            guard let id = PhoneSyncParityText.id(turn.id), seen.insert(id).inserted, turn.start.isFinite,
                  turn.end.isFinite, turn.start >= 0, turn.end >= turn.start, turn.end <= PhoneSyncMoodRibbon.maxSeconds
            else { throw PhoneSyncParityFailure.invalid }
            characters += turn.text.count
            guard turn.text.count <= maxTurnCharacters, characters <= maxCharacters else {
                throw PhoneSyncParityFailure.tooLarge
            }
            var clean = turn
            clean.speaker = PhoneSyncParityText.line(turn.speaker, limit: 80) ?? "Speaker"
            clean.text = PhoneSyncParityText.line(turn.text, limit: maxTurnCharacters) ?? ""
            return clean
        }
    }
}

// MARK: - Meeting intelligence

enum PhoneSyncIntelMode: String, Codable, CaseIterable, Sendable {
    /// The brief, a title, the marked moments and the cleaned turns.
    case fullBrief
    case quickRecap
    case titleOnly
    case moments
    /// The turns with this Mac's vocabulary applied, and no language model.
    case vocabClean
}

/// `POST /v1/compute/meeting-intel` body.
struct PhoneSyncMeetingIntelRequest: Decodable, Sendable {
    var requestId: String?
    var meetingId: String
    var mode: PhoneSyncIntelMode
    var title: String?
    /// Seconds since 1970.
    var startedAt: Double?
    var turns: [PhoneSyncIntelTurn]
    var marks: [Double]?
}

struct PhoneSyncIntelMoment: Codable, Equatable, Sendable {
    var offsetSeconds: Double
    var note: String
}

struct PhoneSyncMeetingIntelResponse: Codable, Equatable, Sendable {
    struct Action: Codable, Equatable, Sendable {
        var text: String
        var owner: String?
        var due: String?
    }

    struct CleanedTurn: Codable, Equatable, Sendable {
        var id: String
        var text: String
    }

    var requestId: String?
    var meetingId: String
    var mode: PhoneSyncIntelMode
    var title: String?
    var summary: String?
    var recap: [String] = []
    var decisions: [String] = []
    var openQuestions: [String] = []
    var actionItems: [Action] = []
    var moments: [PhoneSyncIntelMoment] = []
    /// Only the turns whose text changed.
    var cleanedTurns: [CleanedTurn] = []
    var elapsedMs = 0
}

/// The generators this Mac already has. Nil or empty is "nothing to say", an error is a failure.
struct PhoneSyncIntelGenerators {
    var brief: (PhoneSyncIntelMeeting) async throws -> MeetingBrief? = { _ in throw PhoneSyncParityFailure.unavailable }
    var recap: (PhoneSyncIntelMeeting) async throws -> [String] = { _ in throw PhoneSyncParityFailure.unavailable }
    var title: (PhoneSyncIntelMeeting) async throws -> String? = { _ in throw PhoneSyncParityFailure.unavailable }
    var moments: (PhoneSyncIntelMeeting) async throws -> [PhoneSyncIntelMoment] = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
    /// The same turns with their spelling corrected.
    var clean: ([PhoneSyncIntelTurn]) async throws -> [PhoneSyncIntelTurn] = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
}

extension PhoneSyncParityHandler {
    func meetingIntel(_ request: PhoneSyncMeetingIntelRequest) async throws -> PhoneSyncMeetingIntelResponse {
        let started = Date()
        guard let meetingId = PhoneSyncParityText.id(request.meetingId) else { throw PhoneSyncParityFailure.invalid }
        let marks = request.marks ?? []
        guard marks.count <= PhoneSyncIntelMeeting.maxMarks else { throw PhoneSyncParityFailure.tooLarge }
        guard marks.allSatisfy({ $0.isFinite && (0...PhoneSyncMoodRibbon.maxSeconds).contains($0) }) else {
            throw PhoneSyncParityFailure.invalid
        }
        var startedAt = host.now()
        if let sent = request.startedAt, sent.isFinite, sent > 0 { startedAt = Date(timeIntervalSince1970: sent) }
        let meeting = PhoneSyncIntelMeeting(
            id: meetingId, title: PhoneSyncParityText.line(request.title, limit: 200), startedAt: startedAt,
            turns: try PhoneSyncIntelMeeting.checked(request.turns), marks: marks.sorted())
        let intel = host.intel
        let mode = request.mode
        var response = try await inComputeSlot(.recap) {
            try await Self.generate(mode, meeting, with: intel)
        }
        response.requestId = PhoneSyncParityText.id(request.requestId)
        response.elapsedMs = PhoneSyncComputePipeline.milliseconds(since: started)
        return response
    }

    private static func generate(
        _ mode: PhoneSyncIntelMode, _ meeting: PhoneSyncIntelMeeting, with intel: PhoneSyncIntelGenerators
    ) async throws -> PhoneSyncMeetingIntelResponse {
        var response = PhoneSyncMeetingIntelResponse(meetingId: meeting.id, mode: mode)

        /// Everything but the brief itself is an extra to a full brief: one that fails is left out.
        func extra<Value>(_ fallback: Value, _ work: () async throws -> Value) async throws -> Value {
            do { return try await work() } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                return fallback
            }
        }

        switch mode {
        case .fullBrief:
            var cleaned = meeting
            cleaned.turns = corrected(meeting.turns, by: try await extra(meeting.turns) { try await intel.clean(meeting.turns) })
            response.cleanedTurns = changes(from: meeting.turns, to: cleaned.turns)
            let source = cleaned
            guard let brief = try await intel.brief(source), !brief.isEmpty else {
                throw PhoneSyncParityFailure.unavailable
            }
            fill(&response, from: brief)
            response.title = titled(try await extra(nil) { try await intel.title(source) })
            if !source.marks.isEmpty {
                response.moments = noted(try await extra([]) { try await intel.moments(source) })
            }
        case .quickRecap:
            response.recap = PhoneSyncParityText.lines(try await intel.recap(meeting), count: 8, limit: 400)
        case .titleOnly:
            response.title = titled(try await intel.title(meeting))
        case .moments:
            response.moments = meeting.marks.isEmpty ? [] : noted(try await intel.moments(meeting))
        case .vocabClean:
            let cleaned = corrected(meeting.turns, by: try await intel.clean(meeting.turns))
            response.cleanedTurns = changes(from: meeting.turns, to: cleaned)
        }
        return response
    }

    private static func fill(_ response: inout PhoneSyncMeetingIntelResponse, from brief: MeetingBrief) {
        response.summary = PhoneSyncParityText.line(brief.summary, limit: 1_000)
        response.decisions = PhoneSyncParityText.lines(brief.decisions, count: 20, limit: 400)
        response.openQuestions = PhoneSyncParityText.lines(brief.openQuestions, count: 20, limit: 400)
        response.actionItems = brief.actions.prefix(30).compactMap { action in
            PhoneSyncParityText.line(action.text, limit: 400).map {
                .init(
                    text: $0, owner: PhoneSyncParityText.line(action.owner, limit: 80),
                    due: PhoneSyncParityText.line(action.due, limit: 80))
            }
        }
    }

    private static func titled(_ raw: String?) -> String? { PhoneSyncParityText.line(raw, limit: 120) }

    private static func noted(_ raw: [PhoneSyncIntelMoment]) -> [PhoneSyncIntelMoment] {
        raw.prefix(PhoneSyncIntelMeeting.maxMarks).compactMap { moment in
            guard moment.offsetSeconds.isFinite, moment.offsetSeconds >= 0,
                  let note = PhoneSyncParityText.line(moment.note, limit: 400)
            else { return nil }
            return PhoneSyncIntelMoment(offsetSeconds: moment.offsetSeconds, note: note)
        }
    }

    /// The turns that were sent with the corrected text, matched by identifier. A turn the
    /// corrector lost, emptied or made up changes nothing.
    private static func corrected(
        _ turns: [PhoneSyncIntelTurn], by cleaned: [PhoneSyncIntelTurn]
    ) -> [PhoneSyncIntelTurn] {
        let texts = Dictionary(cleaned.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        return turns.map { turn in
            guard let text = PhoneSyncParityText.line(texts[turn.id], limit: PhoneSyncIntelMeeting.maxTurnCharacters)
            else { return turn }
            var turn = turn
            turn.text = text
            return turn
        }
    }

    private static func changes(
        from old: [PhoneSyncIntelTurn], to new: [PhoneSyncIntelTurn]
    ) -> [PhoneSyncMeetingIntelResponse.CleanedTurn] {
        zip(old, new).filter { $0.text != $1.text }.map { .init(id: $1.id, text: $1.text) }
    }
}

// MARK: - Search

enum PhoneSyncSearchScope: String, Codable, CaseIterable, Sendable {
    case all, ambient, meetings, saved
}

/// `POST /v1/compute/search` body.
struct PhoneSyncSearchRequest: Decodable, Sendable {
    var requestId: String?
    var query: String
    var scope: PhoneSyncSearchScope?
    /// Seconds since 1970.
    var from: Double?
    var to: Double?
    var limit: Int?
    /// Lets the query itself leave this Mac for a public search engine. Off unless it is asked for.
    var allowWebAnswers: Bool?
}

/// What a searcher is asked, once it is within its limits.
struct PhoneSyncSearchQuery: Equatable, Sendable {
    var text: String
    var from: Date?
    var to: Date?
    var limit: Int

    func covers(_ date: Date) -> Bool {
        if let from, date < from { return false }
        if let to, date > to { return false }
        return true
    }
}

struct PhoneSyncSearchHit: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case ambient, meeting, saved }

    /// The moment this is, the same each time it is found.
    var momentID: String
    var sessionID: String
    var source: Source
    var title: String
    var snippet: String
    /// When it was said, in seconds since 1970.
    var timestamp: Double
    /// Where in its session.
    var offsetSeconds: Double
    var score: Double
}

/// A public passage, apart from anything found on this Mac.
struct PhoneSyncWebAnswer: Codable, Equatable, Sendable {
    var title: String
    var passage: String
    var url: String
}

struct PhoneSyncSearchResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var hits: [PhoneSyncSearchHit]
    var webAnswer: PhoneSyncWebAnswer?
    /// More was found than was asked for.
    var truncated: Bool
    var elapsedMs: Int
}

struct PhoneSyncArchiveSearchers {
    var ambient: (PhoneSyncSearchQuery) async throws -> [PhoneSyncSearchHit] = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
    var meetings: (PhoneSyncSearchQuery) async throws -> [PhoneSyncSearchHit] = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
    var saved: (PhoneSyncSearchQuery) async throws -> [PhoneSyncSearchHit] = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
    /// Asked only when the request allows it.
    var web: (String) async -> PhoneSyncWebAnswer? = { _ in nil }
}

enum PhoneSyncArchiveSearch {
    static let maxQueryCharacters = 200
    static let limits = 1...50
    static let defaultLimit = 20
    static let maxSnippetCharacters = 400

    static func limit(_ asked: Int?) -> Int {
        min(limits.upperBound, max(limits.lowerBound, asked ?? defaultLimit))
    }

    /// Best first, then newest, then by name, so the same finds always read in the same order.
    static func precedes(_ a: PhoneSyncSearchHit, _ b: PhoneSyncSearchHit) -> Bool {
        if a.score != b.score { return a.score > b.score }
        if a.timestamp != b.timestamp { return a.timestamp > b.timestamp }
        return a.momentID < b.momentID
    }

    /// The finds in that order. A moment found twice is there once, with its better score.
    static func ranked(_ hits: [PhoneSyncSearchHit], query: PhoneSyncSearchQuery) -> [PhoneSyncSearchHit] {
        var seen = Set<String>()
        return hits.compactMap { hit -> PhoneSyncSearchHit? in
            guard let moment = PhoneSyncParityText.id(hit.momentID), let session = PhoneSyncParityText.id(hit.sessionID),
                  hit.score.isFinite, hit.timestamp.isFinite, hit.offsetSeconds.isFinite,
                  query.covers(Date(timeIntervalSince1970: hit.timestamp))
            else { return nil }
            var hit = hit
            hit.momentID = moment
            hit.sessionID = session
            hit.title = PhoneSyncParityText.line(hit.title, limit: 200) ?? ""
            hit.snippet = PhoneSyncParityText.line(hit.snippet, limit: maxSnippetCharacters) ?? ""
            hit.offsetSeconds = max(0, hit.offsetSeconds)
            return hit
        }
        .sorted(by: precedes)
        .filter { seen.insert($0.momentID).inserted }
    }

    static func checked(_ answer: PhoneSyncWebAnswer?) -> PhoneSyncWebAnswer? {
        guard let answer, let title = PhoneSyncParityText.line(answer.title, limit: 200),
              let passage = PhoneSyncParityText.line(answer.passage, limit: 1_000), answer.url.count <= 500,
              let url = URL(string: answer.url), url.scheme == "https", url.host?.isEmpty == false, url.user == nil
        else { return nil }
        return PhoneSyncWebAnswer(title: title, passage: passage, url: answer.url)
    }
}

extension PhoneSyncParityHandler {
    func search(_ request: PhoneSyncSearchRequest) async throws -> PhoneSyncSearchResponse {
        let started = Date()
        guard request.query.count <= PhoneSyncArchiveSearch.maxQueryCharacters else {
            throw PhoneSyncParityFailure.tooLarge
        }
        guard let text = PhoneSyncParityText.line(request.query, limit: PhoneSyncArchiveSearch.maxQueryCharacters),
              text.contains(where: { $0.isLetter || $0.isNumber }),
              [request.from, request.to].allSatisfy({ $0?.isFinite ?? true }),
              (request.from ?? -.infinity) <= (request.to ?? .infinity)
        else { throw PhoneSyncParityFailure.invalid }
        let limit = PhoneSyncArchiveSearch.limit(request.limit)
        let query = PhoneSyncSearchQuery(
            text: text, from: request.from.map(Date.init(timeIntervalSince1970:)),
            to: request.to.map(Date.init(timeIntervalSince1970:)), limit: limit)

        let searchers = host.search
        let asked: [(PhoneSyncSearchQuery) async throws -> [PhoneSyncSearchHit]]
        switch request.scope ?? .all {
        case .all: asked = [searchers.saved, searchers.meetings, searchers.ambient]
        case .ambient: asked = [searchers.ambient]
        case .meetings: asked = [searchers.meetings]
        case .saved: asked = [searchers.saved]
        }
        var found: [PhoneSyncSearchHit] = []
        var failures = 0
        for search in asked {
            // One index that cannot be read does not hide what the others found.
            do { found += try await search(query) } catch { failures += 1 }
            guard !Task.isCancelled else { throw PhoneSyncParityFailure.busy }
        }
        guard failures < asked.count else { throw PhoneSyncParityFailure.unavailable }
        let ranked = PhoneSyncArchiveSearch.ranked(found, query: query)
        var answer: PhoneSyncWebAnswer?
        // The one thing here that sends anything off this Mac, so the gate is asked once more.
        if request.allowWebAnswers == true, await host.gate().refusal(for: .search) == nil {
            answer = PhoneSyncArchiveSearch.checked(await searchers.web(text))
        }
        return PhoneSyncSearchResponse(
            requestId: PhoneSyncParityText.id(request.requestId), hits: Array(ranked.prefix(limit)), webAnswer: answer,
            truncated: ranked.count > limit, elapsedMs: PhoneSyncComputePipeline.milliseconds(since: started))
    }
}
