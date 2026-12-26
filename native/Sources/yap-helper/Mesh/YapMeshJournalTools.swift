import Foundation
#if canImport(YapCore)
import YapCore
#endif

// Shared read-only journal tool layer backing both Makima's multi-step agent loop (iOS & Mac)
// and the `yap journal <tool> --json` CLI. Every call fails closed under Privacy Lock and never
// reads sealed meetings (reporting metadata / sealed counts only).

// MARK: - Data Records

public struct YapJournalTurn: Codable, Equatable, Sendable {
    public var id: String
    public var speaker: String
    public var text: String
    public var at: Date
    public var offsetSeconds: Double

    public init(id: String, speaker: String, text: String, at: Date, offsetSeconds: Double = 0) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.at = at
        self.offsetSeconds = offsetSeconds
    }
}

public struct YapJournalMeeting: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var startedAt: Date
    public var durationSeconds: Double
    public var isAmbient: Bool
    public var isSealed: Bool
    public var speakers: [String]
    public var summary: String
    public var decisions: [String]
    public var actions: [String]
    public var notes: String
    public var turns: [YapJournalTurn]

    public init(
        id: String, title: String, startedAt: Date, durationSeconds: Double = 0, isAmbient: Bool = false,
        isSealed: Bool = false, speakers: [String] = [], summary: String = "", decisions: [String] = [],
        actions: [String] = [], notes: String = "", turns: [YapJournalTurn] = []
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.isAmbient = isAmbient
        self.isSealed = isSealed
        self.speakers = speakers
        self.summary = summary
        self.decisions = decisions
        self.actions = actions
        self.notes = notes
        self.turns = isSealed ? [] : turns
    }
}

public struct YapJournalNote: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var text: String
    public var updatedAt: Date

    public init(id: String, title: String, text: String, updatedAt: Date) {
        self.id = id
        self.title = title
        self.text = text
        self.updatedAt = updatedAt
    }
}

public struct YapJournalPhoto: Codable, Equatable, Sendable {
    public var id: String
    public var sessionId: String?
    public var kind: String
    public var caption: String
    public var ocrText: String
    public var capturedAt: Date
    public var isLocked: Bool

    public init(
        id: String, sessionId: String? = nil, kind: String = "photo", caption: String = "",
        ocrText: String = "", capturedAt: Date, isLocked: Bool = false
    ) {
        self.id = id
        self.sessionId = sessionId
        self.kind = kind
        self.caption = caption
        self.ocrText = ocrText
        self.capturedAt = capturedAt
        self.isLocked = isLocked
    }
}

public struct YapJournalDictation: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var app: String
    public var at: Date

    public init(id: String, text: String, app: String = "", at: Date) {
        self.id = id
        self.text = text
        self.app = app
        self.at = at
    }
}

public struct YapJournalPerson: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var role: String
    public var notes: String
    public var conversationCount: Int

    public init(id: String, name: String, role: String = "", notes: String = "", conversationCount: Int = 0) {
        self.id = id
        self.name = name
        self.role = role
        self.notes = notes
        self.conversationCount = conversationCount
    }
}

public struct YapJournalLoop: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var completed: Bool
    public var withSpeaker: String
    public var sessionId: String
    public var sessionTitle: String
    public var spokenAt: Date
    public var contextSummary: String
    public var suggestedDoneQuote: String

    public init(
        id: String, text: String, completed: Bool = false, withSpeaker: String = "", sessionId: String = "",
        sessionTitle: String = "", spokenAt: Date, contextSummary: String = "", suggestedDoneQuote: String = ""
    ) {
        self.id = id
        self.text = text
        self.completed = completed
        self.withSpeaker = withSpeaker
        self.sessionId = sessionId
        self.sessionTitle = sessionTitle
        self.spokenAt = spokenAt
        self.contextSummary = contextSummary
        self.suggestedDoneQuote = suggestedDoneQuote
    }
}

public struct YapJournalChatMessage: Codable, Equatable, Sendable {
    public var id: String
    public var chatId: String
    public var chatTitle: String
    public var sender: String
    public var isMine: Bool
    public var text: String
    public var at: Date

    public init(
        id: String, chatId: String, chatTitle: String, sender: String, isMine: Bool = false, text: String, at: Date
    ) {
        self.id = id
        self.chatId = chatId
        self.chatTitle = chatTitle
        self.sender = sender
        self.isMine = isMine
        self.text = text
        self.at = at
    }
}

/// Complete read-only journal snapshot loaded by either the app or the CLI (always empty when locked).
public struct YapJournalSnapshot: Sendable {
    public var meetings: [YapJournalMeeting]
    public var notes: [YapJournalNote]
    public var photos: [YapJournalPhoto]
    public var dictations: [YapJournalDictation]
    public var people: [YapJournalPerson]
    public var loops: [YapJournalLoop]
    public var chats: [YapJournalChatMessage]
    /// Messages of the current Mesh chat when Makima is triggered inline via `@makima` / `@lyla`.
    public var activeThreadMessages: [YapJournalChatMessage]

    public init(
        meetings: [YapJournalMeeting] = [],
        notes: [YapJournalNote] = [],
        photos: [YapJournalPhoto] = [],
        dictations: [YapJournalDictation] = [],
        people: [YapJournalPerson] = [],
        loops: [YapJournalLoop] = [],
        chats: [YapJournalChatMessage] = [],
        activeThreadMessages: [YapJournalChatMessage] = []
    ) {
        self.meetings = meetings
        self.notes = notes
        self.photos = photos
        self.dictations = dictations
        self.people = people
        self.loops = loops
        self.chats = chats
        self.activeThreadMessages = activeThreadMessages
    }
}

// MARK: - Tool Schema & Calls

public enum YapJournalToolName: String, CaseIterable, Codable, Sendable {
    case day = "journal_day"
    case search = "journal_search"
    case meetingsList = "meetings_list"
    case meetingRead = "meeting_read"
    case ambientRead = "ambient_read"
    case peopleGet = "people_get"
    case loopsList = "loops_list"
    case notesRead = "notes_read"
    case photosList = "photos_list"
    case dictationsList = "dictations_list"
    case chatsSearch = "chats_search"

    public static func parse(_ raw: String) -> YapJournalToolName? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: "-", with: "_")
        if let exact = YapJournalToolName(rawValue: normalized) { return exact }
        switch normalized {
        case "day", "listrecentactivity": return .day
        case "search", "searchjournal": return .search
        case "meetings", "meetings_list": return .meetingsList
        case "meeting", "meeting_read", "meeting_show": return .meetingRead
        case "ambient", "ambient_read": return .ambientRead
        case "people", "person", "people_get": return .peopleGet
        case "loops", "loops_list": return .loopsList
        case "notes", "note", "notes_read": return .notesRead
        case "photos", "photo", "photos_list", "photos_read", "visuals": return .photosList
        case "dictations", "dictation", "history", "dictations_list": return .dictationsList
        case "chats", "chat", "chats_search", "mesh_chats": return .chatsSearch
        default: return nil
        }
    }
}

public struct YapJournalToolCall: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var arguments: [String: String]

    public init(id: String = UUID().uuidString, name: String, arguments: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    /// Parses a loosely typed JSON object (`{"query": "...", "limit": 10}`) into string arguments.
    public static func parseArguments(from jsonText: String) -> [String: String] {
        guard let data = jsonText.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return stringify(raw)
    }

    public static func stringify(_ raw: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in raw {
            switch value {
            case let s as String: out[key] = s
            case let b as Bool: out[key] = b ? "true" : "false"
            case let n as NSNumber:
                // CFBoolean is bridged as NSNumber in Foundation JSONSerialization.
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    out[key] = n.boolValue ? "true" : "false"
                } else {
                    out[key] = n.stringValue
                }
            case let arr as [Any]:
                let pieces = arr.compactMap { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }
                if !pieces.isEmpty { out[key] = pieces.joined(separator: ", ") }
            default: break
            }
        }
        return out
    }
}

public struct YapJournalToolOutput: Sendable {
    public var callID: String
    public var toolName: String
    public var jsonText: String
    public var sources: [YapMakimaSource]
    public var refMap: [String: YapMakimaSource]
    public var sealedCount: Int
    public var stageLabel: String

    public init(
        callID: String, toolName: String, jsonText: String, sources: [YapMakimaSource] = [],
        refMap: [String: YapMakimaSource] = [:], sealedCount: Int = 0, stageLabel: String = "Looking through your journal…"
    ) {
        self.callID = callID
        self.toolName = toolName
        self.jsonText = jsonText
        self.sources = sources
        self.refMap = refMap
        self.sealedCount = sealedCount
        self.stageLabel = stageLabel
    }
}

/// OpenAI-compatible JSON Schema descriptors for all journal tools, ready for `/v1/compute/chat`.
public enum YapJournalToolSchemas {
    public static func openAITools() -> [[String: Any]] {
        func tool(_ name: YapJournalToolName, _ description: String, properties: [String: [String: Any]], required: [String] = []) -> [String: Any] {
            var params: [String: Any] = ["type": "object", "properties": properties]
            if !required.isEmpty { params["required"] = required }
            return [
                "type": "function",
                "function": [
                    "name": name.rawValue,
                    "description": description,
                    "parameters": params,
                ],
            ]
        }
        func str(_ desc: String) -> [String: Any] { ["type": "string", "description": desc] }
        func int(_ desc: String) -> [String: Any] { ["type": "integer", "description": desc] }
        func bool(_ desc: String) -> [String: Any] { ["type": "boolean", "description": desc] }

        return [
            tool(.day, "Get everything captured on a day or across the last N days: meetings (including sealed markers), ambient turns, notes, photos/OCR, dictations, open loops, and encrypted mesh chats.", properties: [
                "day": str("YYYY-MM-DD, today, yesterday, or a weekday (e.g. friday). Defaults to today."),
                "days": int("Number of days ending on `day` (default 1, max 14). Use 7 for a weekly catch-up."),
            ]),
            tool(.search, "Search across meetings, ambient speech, notes, photo OCR, dictations, people, open loops, and mesh chats. Supports multiple OR/synonym terms (e.g. 'keys chaabi चाबी') and neighboring turn context.", properties: [
                "query": str("Search words or phrases. Pass synonyms/transliterations separated by spaces or commas."),
                "kind": str("Filter by kind: all, meeting, ambient, note, photo, dictation, person, loop, chat."),
                "on": str("Single day filter: YYYY-MM-DD, today, yesterday, or weekday."),
                "from": str("Inclusive start day (YYYY-MM-DD or relative)."),
                "through": str("Inclusive end day (YYYY-MM-DD or relative)."),
                "speaker": str("Filter by speaker or sender name."),
                "context": int("Neighboring turns before and after each transcript match (0..3, default 1)."),
                "limit": int("Maximum results (default 25, max 80)."),
            ], required: ["query"]),
            tool(.meetingsList, "List recorded meetings (newest first) with id, title, date, speakers, turn count, and whether sealed. Sealed meetings show metadata only.", properties: [
                "from": str("Inclusive start day."),
                "through": str("Inclusive end day."),
                "limit": int("Maximum meetings (default 25)."),
            ]),
            tool(.meetingRead, "Read a meeting's full diarized transcript (paged), summary, decisions, actions, and notes. If multiple meetings share a title, also lists other matching meetings. Never reads sealed meetings.", properties: [
                "id": str("Meeting id or title (exact or partial)."),
                "date": str("Optional day disambiguator (YYYY-MM-DD or weekday) when multiple meetings share a title."),
                "offset": int("Turn offset for paging (default 0)."),
                "limit": int("Max turns per page (default 80, max 200)."),
            ], required: ["id"]),
            tool(.ambientRead, "Read ambient conversation turns in a date range or timestamp window (useful after finding a photo timestamp or checking a specific conversation).", properties: [
                "on": str("Single day (YYYY-MM-DD, today, yesterday, weekday)."),
                "from": str("Inclusive start day."),
                "through": str("Inclusive end day."),
                "after": str("ISO-8601 start timestamp (inclusive)."),
                "before": str("ISO-8601 end timestamp (inclusive)."),
                "speaker": str("Filter by speaker name."),
                "limit": int("Maximum turns (default 60, max 200)."),
            ]),
            tool(.peopleGet, "Look up one or more people (disambiguating shared first names like Pooja Rao vs Pooja Shah) along with their role, notes, and recent mentions across meetings, ambient, loops, and chats.", properties: [
                "name": str("Person name or partial name. Omit to list all known people."),
            ]),
            tool(.loopsList, "List open loops / commitments heard by Yap, optionally including completed ones.", properties: [
                "all": bool("Include completed loops when true (default false)."),
                "speaker": str("Filter by person involved."),
                "limit": int("Maximum loops (default 40)."),
            ]),
            tool(.notesRead, "Read or search saved notes.", properties: [
                "query": str("Optional filter query."),
                "from": str("Inclusive start day."),
                "through": str("Inclusive end day."),
                "limit": int("Maximum notes (default 30)."),
            ]),
            tool(.photosList, "List or search captured photos, whiteboards, receipts, and signs with their OCR text, captions, and timestamps.", properties: [
                "query": str("Optional filter query matching caption, OCR text, or kind."),
                "on": str("Single day filter."),
                "from": str("Inclusive start day."),
                "through": str("Inclusive end day."),
                "session": str("Filter by meeting/ambient session id."),
                "limit": int("Maximum photos (default 30)."),
            ]),
            tool(.dictationsList, "List or search the user's dictated text history (including sent emails, messages, and notes).", properties: [
                "query": str("Optional search filter."),
                "on": str("Single day filter."),
                "from": str("Inclusive start day."),
                "through": str("Inclusive end day."),
                "limit": int("Maximum dictations (default 40)."),
            ]),
            tool(.chatsSearch, "Search or read messages from Yap's encrypted Mesh peer/group chats (available only when Privacy Lock is off).", properties: [
                "query": str("Optional search words."),
                "chat": str("Filter by chat or group title (e.g. 'Kestrel crew')."),
                "from": str("Inclusive start day."),
                "through": str("Inclusive end day."),
                "limit": int("Maximum messages (default 40)."),
            ]),
        ]
    }
}

// MARK: - Fail-Closed Journal Tool Engine

/// Stateful per-turn citation registry so every item returned across multiple tool calls keeps a unique,
/// stable ref (`M1`, `A1`, `N1`, `P1`, `D1`, `L1`, `C1`, `U1`) mapped directly to its `YapMakimaSource`.
public final class YapJournalRefLedger: @unchecked Sendable {
    private var counters: [String: Int] = [:]
    private var idToRef: [String: String] = [:]
    public private(set) var refMap: [String: YapMakimaSource] = [:]
    public private(set) var orderedSources: [YapMakimaSource] = []

    public init() {}

    public func register(_ source: YapMakimaSource) -> String {
        if let existing = idToRef[source.id] { return existing }
        let prefix: String
        switch source.kind {
        case .meeting: prefix = "M"
        case .ambient: prefix = "A"
        case .note: prefix = "N"
        case .visual: prefix = "P"
        case .dictation: prefix = "D"
        case .loop: prefix = "L"
        case .chat: prefix = "C"
        case .person: prefix = "U"
        }
        let next = (counters[prefix] ?? 0) + 1
        counters[prefix] = next
        let ref = "\(prefix)\(next)"
        idToRef[source.id] = ref
        refMap[ref] = source
        orderedSources.append(source)
        return ref
    }
}

public enum YapJournalError: Error, Equatable, Sendable {
    case privacyLocked
    case unknownTool(String)
}

/// Executes any `YapJournalToolCall` against a `YapJournalSnapshot` with strict fail-closed Privacy Lock checks.
public final class YapJournalEngine: @unchecked Sendable {
    private let snapshotProvider: @Sendable () async -> YapJournalSnapshot?
    private let isLocked: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let calendar: Calendar

    public init(
        isLocked: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current,
        snapshot: @escaping @Sendable () async -> YapJournalSnapshot?
    ) {
        self.isLocked = isLocked
        self.now = now
        self.calendar = calendar
        self.snapshotProvider = snapshot
    }

    public convenience init(
        snapshot: YapJournalSnapshot,
        isLocked: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current
    ) {
        self.init(isLocked: isLocked, now: now, calendar: calendar, snapshot: { snapshot })
    }

    /// Human-friendly status line shown while a tool runs.
    public static func stageLabel(for call: YapJournalToolCall) -> String {
        guard let tool = YapJournalToolName.parse(call.name) else { return "Checking your journal…" }
        let arg = call.arguments
        switch tool {
        case .day:
            if let d = arg["day"], !d.isEmpty { return "Checking \(d)…" }
            if let days = arg["days"], Int(days) ?? 1 > 1 { return "Reviewing the last \(days) days…" }
            return "Checking today…"
        case .search:
            if let q = arg["query"], !q.isEmpty { return "Searching “\(String(q.prefix(32)))”…" }
            return "Searching your journal…"
        case .meetingsList: return "Checking your meetings…"
        case .meetingRead:
            if let id = arg["id"], !id.isEmpty { return "Reading \(String(id.prefix(32)))…" }
            return "Reading meeting transcript…"
        case .ambientRead: return "Reading ambient turns…"
        case .peopleGet:
            if let n = arg["name"], !n.isEmpty { return "Looking up \(String(n.prefix(28)))…" }
            return "Checking people…"
        case .loopsList: return "Checking open loops…"
        case .notesRead: return "Reading your notes…"
        case .photosList: return "Checking captured photos…"
        case .dictationsList: return "Checking dictation history…"
        case .chatsSearch:
            if let c = arg["chat"], !c.isEmpty { return "Searching \(String(c.prefix(28)))…" }
            return "Searching encrypted chats…"
        }
    }

    /// Executes a single tool call, failing closed before AND after reading the snapshot.
    public func execute(_ call: YapJournalToolCall, ledger: YapJournalRefLedger) async throws -> YapJournalToolOutput {
        guard !isLocked() else { throw YapJournalError.privacyLocked }
        guard let tool = YapJournalToolName.parse(call.name) else {
            throw YapJournalError.unknownTool(call.name)
        }
        guard let snapshot = await snapshotProvider(), !isLocked() else {
            throw YapJournalError.privacyLocked
        }
        let stage = Self.stageLabel(for: call)
        let (payload, localSources, localRefs, sealedCount) = run(tool, args: call.arguments, snapshot: snapshot, ledger: ledger)
        guard !isLocked() else { throw YapJournalError.privacyLocked }
        let jsonText = Self.encodeJSON(payload)
        return YapJournalToolOutput(
            callID: call.id, toolName: tool.rawValue, jsonText: jsonText, sources: localSources,
            refMap: localRefs, sealedCount: sealedCount, stageLabel: stage)
    }

    // MARK: - Tool Implementations

    private func run(
        _ tool: YapJournalToolName, args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> (payload: [String: Any], sources: [YapMakimaSource], refs: [String: YapMakimaSource], sealed: Int) {
        switch tool {
        case .day: return runDay(args, snapshot: snapshot, ledger: ledger)
        case .search: return runSearch(args, snapshot: snapshot, ledger: ledger)
        case .meetingsList: return runMeetingsList(args, snapshot: snapshot, ledger: ledger)
        case .meetingRead: return runMeetingRead(args, snapshot: snapshot, ledger: ledger)
        case .ambientRead: return runAmbientRead(args, snapshot: snapshot, ledger: ledger)
        case .peopleGet: return runPeopleGet(args, snapshot: snapshot, ledger: ledger)
        case .loopsList: return runLoopsList(args, snapshot: snapshot, ledger: ledger)
        case .notesRead: return runNotesRead(args, snapshot: snapshot, ledger: ledger)
        case .photosList: return runPhotosList(args, snapshot: snapshot, ledger: ledger)
        case .dictationsList: return runDictationsList(args, snapshot: snapshot, ledger: ledger)
        case .chatsSearch: return runChatsSearch(args, snapshot: snapshot, ledger: ledger)
        }
    }

    private func runDay(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let nowDate = now()
        let endDay = parseDay(args["day"] ?? "today", now: nowDate) ?? calendar.startOfDay(for: nowDate)
        let daysCount = max(1, min(14, Int(args["days"] ?? "1") ?? 1))
        let startDate = calendar.date(byAdding: .day, value: -(daysCount - 1), to: endDay) ?? endDay
        let endExclusive = calendar.date(byAdding: .day, value: 1, to: endDay) ?? endDay.addingTimeInterval(86_400)
        let span = startDate..<endExclusive

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        func track(_ source: YapMakimaSource) -> String {
            let r = ledger.register(source)
            if refs[r] == nil {
                refs[r] = source
                sources.append(source)
            }
            return r
        }

        var sealedCount = 0
        var meetingRows: [[String: Any]] = []
        var ambientRows: [[String: Any]] = []
        for m in snapshot.meetings.sorted(by: { $0.startedAt < $1.startedAt }) {
            let inSpan = span.contains(m.startedAt) || m.turns.contains { span.contains($0.at) }
            guard inSpan else { continue }
            if m.isSealed {
                sealedCount += 1
                meetingRows.append([
                    "id": m.id, "title": m.title, "startedAt": iso(m.startedAt), "day": dayLabel(m.startedAt),
                    "sealed": true, "note": "This meeting is sealed and cannot be read.",
                ])
                continue
            }
            if m.isAmbient {
                for t in m.turns where span.contains(t.at) {
                    let s = YapMakimaSource(kind: .ambient, session: m.id, item: t.id, title: m.title, speaker: t.speaker, text: t.text, at: t.at, offset: t.offsetSeconds)
                    let ref = track(s)
                    ambientRows.append([
                        "ref": ref, "sessionId": m.id, "title": m.title, "at": iso(t.at), "time": timeLabel(t.at),
                        "speaker": t.speaker, "text": t.text,
                    ])
                }
            } else {
                let summaryText = [m.summary, m.decisions.joined(separator: "; "), m.actions.joined(separator: "; "), m.notes]
                    .filter { !$0.isEmpty }.joined(separator: " | ")
                let metaSource = YapMakimaSource(
                    kind: .meeting, session: m.id, item: "\(m.id)#meta", title: m.title,
                    speaker: m.speakers.joined(separator: ", "),
                    text: summaryText.isEmpty ? "Meeting: \(m.title)" : summaryText, at: m.startedAt)
                let ref = track(metaSource)
                var row: [String: Any] = [
                    "ref": ref, "id": m.id, "title": m.title, "startedAt": iso(m.startedAt), "day": dayLabel(m.startedAt),
                    "speakers": m.speakers, "turnCount": m.turns.count, "sealed": false,
                ]
                if !m.summary.isEmpty { row["summary"] = m.summary }
                if !m.decisions.isEmpty { row["decisions"] = m.decisions }
                if !m.actions.isEmpty { row["actions"] = m.actions }
                if !m.notes.isEmpty { row["notes"] = m.notes }
                meetingRows.append(row)
            }
        }

        let noteRows: [[String: Any]] = snapshot.notes.filter { span.contains($0.updatedAt) }
            .sorted(by: { $0.updatedAt < $1.updatedAt }).map { n in
                let s = YapMakimaSource(kind: .note, item: n.id, title: n.title, text: n.text, at: n.updatedAt)
                let ref = track(s)
                return ["ref": ref, "id": n.id, "title": n.title, "updatedAt": iso(n.updatedAt), "text": n.text]
            }

        let photoRows: [[String: Any]] = snapshot.photos.filter { !$0.isLocked && span.contains($0.capturedAt) }
            .sorted(by: { $0.capturedAt < $1.capturedAt }).map { p in
                let combined = [p.caption, p.ocrText].filter { !$0.isEmpty }.joined(separator: " · ")
                let s = YapMakimaSource(kind: .visual, session: p.sessionId, item: p.id, title: p.caption, text: combined, at: p.capturedAt)
                let ref = track(s)
                return [
                    "ref": ref, "id": p.id, "kind": p.kind, "capturedAt": iso(p.capturedAt),
                    "sessionId": p.sessionId ?? "", "caption": p.caption, "ocrText": p.ocrText,
                ]
            }

        let dictationRows: [[String: Any]] = snapshot.dictations.filter { span.contains($0.at) }
            .sorted(by: { $0.at < $1.at }).map { d in
                let s = YapMakimaSource(kind: .dictation, item: d.id, title: d.app, speaker: "You", text: d.text, at: d.at)
                let ref = track(s)
                return ["ref": ref, "id": d.id, "at": iso(d.at), "time": timeLabel(d.at), "app": d.app, "text": d.text]
            }

        let loopRows: [[String: Any]] = snapshot.loops.filter { span.contains($0.spokenAt) || !$0.completed }
            .sorted(by: { $0.spokenAt > $1.spokenAt }).prefix(20).map { l in
                let s = YapMakimaSource(kind: .loop, session: l.sessionId, item: l.id, title: l.sessionTitle, speaker: l.withSpeaker, text: l.text, at: l.spokenAt)
                let ref = track(s)
                return [
                    "ref": ref, "id": l.id, "text": l.text, "completed": l.completed,
                    "withSpeaker": l.withSpeaker, "sessionTitle": l.sessionTitle, "spokenAt": iso(l.spokenAt),
                    "suggestedDoneQuote": l.suggestedDoneQuote,
                ]
            }

        let chatRows: [[String: Any]] = snapshot.chats.filter { span.contains($0.at) }
            .sorted(by: { $0.at < $1.at }).map { c in
                let s = YapMakimaSource(kind: .chat, session: c.chatId, item: c.id, title: c.chatTitle, speaker: c.sender, text: c.text, at: c.at)
                let ref = track(s)
                return [
                    "ref": ref, "chatTitle": c.chatTitle, "sender": c.sender, "at": iso(c.at),
                    "time": timeLabel(c.at), "text": c.text,
                ]
            }

        let payload: [String: Any] = [
            "now": iso(nowDate),
            "from": dayKey(startDate),
            "through": dayKey(endDay),
            "sealedCount": sealedCount,
            "meetings": meetingRows,
            "ambient": ambientRows,
            "notes": noteRows,
            "photos": photoRows,
            "dictations": dictationRows,
            "openLoops": loopRows,
            "chats": chatRows,
        ]
        return (payload, sources, refs, sealedCount)
    }

    private func runSearch(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let rawQuery = (args["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kindFilter = (args["kind"] ?? "all").lowercased()
        let speakerFilter = (args["speaker"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let contextWindow = max(0, min(3, Int(args["context"] ?? "1") ?? 1))
        let limit = max(1, min(80, Int(args["limit"] ?? "25") ?? 25))
        let span = parseSpan(args)

        let queryTokens = tokenizeQuery(rawQuery)
        let queryLower = rawQuery.lowercased()

        struct ScoredHit {
            let score: Double
            let at: Date
            let source: YapMakimaSource
            let kindLabel: String
            let extra: [String: Any]
        }

        var scored: [ScoredHit] = []
        var sealedMatches: [[String: Any]] = []
        var sealedCount = 0

        func scoreText(_ haystack: String, speaker: String = "", title: String = "") -> Double {
            if !speakerFilter.isEmpty {
                let sLower = speaker.lowercased()
                let tLower = haystack.lowercased()
                guard sLower.contains(speakerFilter) || tLower.contains(speakerFilter) else { return 0 }
            }
            guard !queryTokens.isEmpty else { return 1.0 }
            let combined = "\(title) \(speaker) \(haystack)".lowercased()
            var hits = 0.0
            for token in queryTokens {
                if combined.contains(token) {
                    hits += 1.0
                } else if token.count >= 5, combined.contains(String(token.prefix(5))) {
                    hits += 0.65
                }
            }
            guard hits > 0 else { return 0 }
            var score = hits / Double(queryTokens.count) + hits * 0.25
            if !queryLower.isEmpty, combined.contains(queryLower) { score += 1.5 }
            return score
        }

        // 1. Meetings & Ambient
        for m in snapshot.meetings {
            if m.isSealed {
                let s = scoreText(m.title, speaker: m.speakers.joined(separator: " "), title: m.title)
                if s > 0 {
                    sealedCount += 1
                    sealedMatches.append([
                        "id": m.id, "title": m.title, "startedAt": iso(m.startedAt), "day": dayLabel(m.startedAt),
                        "sealed": true, "note": "This meeting is sealed and cannot be read.",
                    ])
                }
                continue
            }
            let wantsThisKind = m.isAmbient ? (kindFilter == "all" || kindFilter == "ambient") : (kindFilter == "all" || kindFilter == "meeting")
            guard wantsThisKind else { continue }

            // Check meeting metadata/summary/decisions/actions/notes
            if !m.isAmbient, span?.contains(m.startedAt) ?? true {
                let metaText = [m.summary, m.decisions.joined(separator: "; "), m.actions.joined(separator: "; "), m.notes]
                    .filter { !$0.isEmpty }.joined(separator: " | ")
                let sc = scoreText(metaText, speaker: m.speakers.joined(separator: ", "), title: m.title)
                if sc > 0 {
                    let src = YapMakimaSource(
                        kind: .meeting, session: m.id, item: "\(m.id)#meta", title: m.title,
                        speaker: m.speakers.joined(separator: ", "),
                        text: metaText.isEmpty ? "Meeting: \(m.title)" : metaText, at: m.startedAt)
                    scored.append(ScoredHit(score: sc + 0.1, at: m.startedAt, source: src, kindLabel: "meeting_summary", extra: [
                        "sessionId": m.id, "title": m.title, "day": dayLabel(m.startedAt),
                    ]))
                }
            }

            // Check individual turns with neighboring context
            for (idx, t) in m.turns.enumerated() {
                if let span, !span.contains(t.at) { continue }
                let sc = scoreText(t.text, speaker: t.speaker, title: m.title)
                guard sc > 0 else { continue }
                let src = YapMakimaSource(
                    kind: m.isAmbient ? .ambient : .meeting, session: m.id, item: t.id, title: m.title,
                    speaker: t.speaker, text: t.text, at: t.at, offset: t.offsetSeconds)
                var extra: [String: Any] = [
                    "sessionId": m.id, "title": m.title, "day": dayLabel(t.at), "time": timeLabel(t.at),
                    "offsetSeconds": Int(t.offsetSeconds),
                ]
                if contextWindow > 0 {
                    let beforeStart = max(0, idx - contextWindow)
                    let afterEnd = min(m.turns.count - 1, idx + contextWindow)
                    if beforeStart < idx {
                        extra["before"] = m.turns[beforeStart..<idx].map { ["speaker": $0.speaker, "text": $0.text, "time": timeLabel($0.at)] }
                    }
                    if idx < afterEnd {
                        extra["after"] = m.turns[(idx + 1)...afterEnd].map { ["speaker": $0.speaker, "text": $0.text, "time": timeLabel($0.at)] }
                    }
                }
                scored.append(ScoredHit(score: sc, at: t.at, source: src, kindLabel: m.isAmbient ? "ambient" : "meeting", extra: extra))
            }
        }

        // 2. Notes
        if kindFilter == "all" || kindFilter == "note" || kindFilter == "notes" {
            for n in snapshot.notes {
                if let span, !span.contains(n.updatedAt) { continue }
                let sc = scoreText(n.text, title: n.title)
                guard sc > 0 else { continue }
                let src = YapMakimaSource(kind: .note, item: n.id, title: n.title, text: n.text, at: n.updatedAt)
                scored.append(ScoredHit(score: sc + 0.15, at: n.updatedAt, source: src, kindLabel: "note", extra: [
                    "title": n.title, "day": dayLabel(n.updatedAt),
                ]))
            }
        }

        // 3. Photos / OCR
        if kindFilter == "all" || kindFilter == "photo" || kindFilter == "photos" || kindFilter == "visual" {
            for p in snapshot.photos where !p.isLocked {
                if let span, !span.contains(p.capturedAt) { continue }
                let combined = [p.caption, p.ocrText, p.kind].filter { !$0.isEmpty }.joined(separator: " · ")
                let sc = scoreText(combined, title: p.caption)
                guard sc > 0 else { continue }
                let src = YapMakimaSource(kind: .visual, session: p.sessionId, item: p.id, title: p.caption, text: combined, at: p.capturedAt)
                scored.append(ScoredHit(score: sc + 0.2, at: p.capturedAt, source: src, kindLabel: "photo", extra: [
                    "sessionId": p.sessionId ?? "", "caption": p.caption, "ocrText": p.ocrText,
                    "day": dayLabel(p.capturedAt), "time": timeLabel(p.capturedAt),
                ]))
            }
        }

        // 4. Dictations
        if kindFilter == "all" || kindFilter == "dictation" || kindFilter == "dictations" {
            for d in snapshot.dictations {
                if let span, !span.contains(d.at) { continue }
                let sc = scoreText(d.text, speaker: "You", title: d.app)
                guard sc > 0 else { continue }
                let src = YapMakimaSource(kind: .dictation, item: d.id, title: d.app, speaker: "You", text: d.text, at: d.at)
                scored.append(ScoredHit(score: sc + 0.1, at: d.at, source: src, kindLabel: "dictation", extra: [
                    "app": d.app, "day": dayLabel(d.at), "time": timeLabel(d.at),
                ]))
            }
        }

        // 5. People
        if kindFilter == "all" || kindFilter == "person" || kindFilter == "people" {
            for person in snapshot.people {
                let about = [person.role, person.notes].filter { !$0.isEmpty }.joined(separator: " — ")
                let sc = scoreText(about, speaker: person.name, title: person.name)
                guard sc > 0 else { continue }
                let src = YapMakimaSource(kind: .person, item: person.id, title: person.name, speaker: person.name, text: about.isEmpty ? person.name : "\(person.name): \(about)", at: now())
                scored.append(ScoredHit(score: sc + 0.1, at: now(), source: src, kindLabel: "person", extra: [
                    "name": person.name, "role": person.role, "conversationCount": person.conversationCount,
                ]))
            }
        }

        // 6. Open loops
        if kindFilter == "all" || kindFilter == "loop" || kindFilter == "loops" {
            for l in snapshot.loops {
                if let span, !span.contains(l.spokenAt) { continue }
                let combined = [l.text, l.contextSummary, l.suggestedDoneQuote].filter { !$0.isEmpty }.joined(separator: " — ")
                let sc = scoreText(combined, speaker: l.withSpeaker, title: l.sessionTitle)
                guard sc > 0 else { continue }
                let src = YapMakimaSource(kind: .loop, session: l.sessionId, item: l.id, title: l.sessionTitle, speaker: l.withSpeaker, text: l.text, at: l.spokenAt)
                scored.append(ScoredHit(score: sc + 0.15, at: l.spokenAt, source: src, kindLabel: "loop", extra: [
                    "completed": l.completed, "withSpeaker": l.withSpeaker, "sessionTitle": l.sessionTitle, "day": dayLabel(l.spokenAt),
                ]))
            }
        }

        // 7. Encrypted Mesh Chats
        if kindFilter == "all" || kindFilter == "chat" || kindFilter == "chats" {
            let allChats = snapshot.chats + snapshot.activeThreadMessages
            var seenChatIDs = Set<String>()
            for c in allChats where seenChatIDs.insert(c.id).inserted {
                if let span, !span.contains(c.at) { continue }
                let sc = scoreText(c.text, speaker: c.sender, title: c.chatTitle)
                guard sc > 0 else { continue }
                let src = YapMakimaSource(kind: .chat, session: c.chatId, item: c.id, title: c.chatTitle, speaker: c.sender, text: c.text, at: c.at)
                scored.append(ScoredHit(score: sc + 0.15, at: c.at, source: src, kindLabel: "chat", extra: [
                    "chatTitle": c.chatTitle, "day": dayLabel(c.at), "time": timeLabel(c.at),
                ]))
            }
        }

        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.at != b.at { return a.at > b.at }
            return a.source.id < b.source.id
        }

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        var rows: [[String: Any]] = []
        for hit in scored.prefix(limit) {
            let ref = ledger.register(hit.source)
            if refs[ref] == nil {
                refs[ref] = hit.source
                sources.append(hit.source)
            }
            var row = hit.extra
            row["ref"] = ref
            row["kind"] = hit.kindLabel
            row["speaker"] = hit.source.speaker
            row["text"] = hit.source.text
            row["at"] = iso(hit.at)
            rows.append(row)
        }

        var payload: [String: Any] = [
            "query": rawQuery,
            "total": scored.count,
            "returned": rows.count,
            "sealedCount": sealedCount,
            "results": rows,
        ]
        if !sealedMatches.isEmpty { payload["sealedMatches"] = sealedMatches }
        return (payload, sources, refs, sealedCount)
    }

    private func runMeetingsList(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let limit = max(1, min(100, Int(args["limit"] ?? "25") ?? 25))
        let span = parseSpan(args)
        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        var sealedCount = 0
        var rows: [[String: Any]] = []

        let meetings = snapshot.meetings.filter { (!$0.isAmbient || $0.isSealed) && (span?.contains($0.startedAt) ?? true) }
            .sorted(by: { $0.startedAt > $1.startedAt })

        for m in meetings.prefix(limit) {
            if m.isSealed {
                sealedCount += 1
                rows.append([
                    "id": m.id, "title": m.title, "startedAt": iso(m.startedAt), "day": dayLabel(m.startedAt),
                    "sealed": true, "note": "This meeting is sealed and cannot be read.",
                ])
                continue
            }
            let src = YapMakimaSource(
                kind: .meeting, session: m.id, item: "\(m.id)#meta", title: m.title,
                speaker: m.speakers.joined(separator: ", "),
                text: m.summary.isEmpty ? "Meeting: \(m.title)" : m.summary, at: m.startedAt)
            let ref = ledger.register(src)
            if refs[ref] == nil {
                refs[ref] = src
                sources.append(src)
            }
            var row: [String: Any] = [
                "ref": ref, "id": m.id, "title": m.title, "startedAt": iso(m.startedAt), "day": dayLabel(m.startedAt),
                "durationSeconds": Int(m.durationSeconds), "speakers": m.speakers, "turnCount": m.turns.count, "sealed": false,
            ]
            if !m.summary.isEmpty { row["summary"] = m.summary }
            rows.append(row)
        }
        return (["count": rows.count, "sealedCount": sealedCount, "meetings": rows], sources, refs, sealedCount)
    }

    private func runMeetingRead(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let query = (args["id"] ?? args["meeting_id"] ?? args["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = max(0, Int(args["offset"] ?? "0") ?? 0)
        let limit = max(1, min(200, Int(args["limit"] ?? "80") ?? 80))
        let dateFilter = args["date"].flatMap { parseDay($0, now: now()) }

        let allMeetings = snapshot.meetings.filter { !$0.isAmbient || $0.isSealed }.sorted(by: { $0.startedAt > $1.startedAt })
        let lower = query.lowercased()
        let matches: [YapJournalMeeting]
        if let exact = allMeetings.first(where: { $0.id == query || $0.id.lowercased() == lower }) {
            matches = [exact]
        } else {
            matches = allMeetings.filter { m in
                m.id.lowercased().hasPrefix(lower) || m.title.lowercased().contains(lower)
            }
        }
        let filtered: [YapJournalMeeting]
        if let dateFilter {
            let nextDay = calendar.date(byAdding: .day, value: 1, to: dateFilter) ?? dateFilter.addingTimeInterval(86_400)
            let byDate = matches.filter { $0.startedAt >= dateFilter && $0.startedAt < nextDay }
            filtered = byDate.isEmpty ? matches : byDate
        } else {
            filtered = matches
        }

        guard let meeting = filtered.first else {
            return (["error": "No meeting found matching \"\(query)\"."], [], [:], 0)
        }
        if meeting.isSealed {
            return ([
                "id": meeting.id, "title": meeting.title, "startedAt": iso(meeting.startedAt), "day": dayLabel(meeting.startedAt),
                "sealed": true, "error": "This meeting is sealed and cannot be read.",
            ], [], [:], 1)
        }

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        func track(_ source: YapMakimaSource) -> String {
            let r = ledger.register(source)
            if refs[r] == nil {
                refs[r] = source
                sources.append(source)
            }
            return r
        }

        let summaryText = [meeting.summary, meeting.decisions.joined(separator: "; "), meeting.actions.joined(separator: "; "), meeting.notes]
            .filter { !$0.isEmpty }.joined(separator: " | ")
        let metaRef = track(YapMakimaSource(
            kind: .meeting, session: meeting.id, item: "\(meeting.id)#meta", title: meeting.title,
            speaker: meeting.speakers.joined(separator: ", "),
            text: summaryText.isEmpty ? "Meeting: \(meeting.title)" : summaryText, at: meeting.startedAt))

        let page = Array(meeting.turns.dropFirst(offset).prefix(limit))
        let turnRows: [[String: Any]] = page.map { t in
            let s = YapMakimaSource(kind: .meeting, session: meeting.id, item: t.id, title: meeting.title, speaker: t.speaker, text: t.text, at: t.at, offset: t.offsetSeconds)
            let ref = track(s)
            return [
                "ref": ref, "at": iso(t.at), "time": timeLabel(t.at), "offsetSeconds": Int(t.offsetSeconds),
                "speaker": t.speaker, "text": t.text,
            ]
        }

        var payload: [String: Any] = [
            "ref": metaRef, "id": meeting.id, "title": meeting.title, "startedAt": iso(meeting.startedAt),
            "day": dayLabel(meeting.startedAt), "speakers": meeting.speakers, "sealed": false,
            "summary": meeting.summary, "decisions": meeting.decisions, "actions": meeting.actions, "notes": meeting.notes,
            "totalTurns": meeting.turns.count, "offset": offset, "returnedTurns": turnRows.count,
            "turns": turnRows,
        ]
        if offset + turnRows.count < meeting.turns.count {
            payload["nextOffset"] = offset + turnRows.count
        }
        let others = matches.filter { $0.id != meeting.id }
        if !others.isEmpty {
            payload["otherMatchingMeetings"] = others.map {
                ["id": $0.id, "title": $0.title, "startedAt": iso($0.startedAt), "day": dayLabel($0.startedAt), "sealed": $0.isSealed]
            }
        }
        return (payload, sources, refs, 0)
    }

    private func runAmbientRead(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let limit = max(1, min(200, Int(args["limit"] ?? "60") ?? 60))
        let speakerFilter = (args["speaker"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let span = parseSpan(args)
        let afterDate = args["after"].flatMap(parseISO)
        let beforeDate = args["before"].flatMap(parseISO)

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        var rows: [[String: Any]] = []
        var sealedCount = 0

        for m in snapshot.meetings where m.isAmbient {
            if m.isSealed {
                sealedCount += 1
                continue
            }
            for t in m.turns {
                if let span, !span.contains(t.at) { continue }
                if let afterDate, t.at < afterDate { continue }
                if let beforeDate, t.at > beforeDate { continue }
                if !speakerFilter.isEmpty, !t.speaker.lowercased().contains(speakerFilter), !t.text.lowercased().contains(speakerFilter) { continue }
                let s = YapMakimaSource(kind: .ambient, session: m.id, item: t.id, title: m.title, speaker: t.speaker, text: t.text, at: t.at, offset: t.offsetSeconds)
                let ref = ledger.register(s)
                if refs[ref] == nil {
                    refs[ref] = s
                    sources.append(s)
                }
                rows.append([
                    "ref": ref, "sessionId": m.id, "title": m.title, "at": iso(t.at), "day": dayLabel(t.at),
                    "time": timeLabel(t.at), "speaker": t.speaker, "text": t.text,
                ])
            }
        }
        rows.sort { ($0["at"] as? String ?? "") < ($1["at"] as? String ?? "") }
        let limited = Array(rows.prefix(limit))
        return (["count": limited.count, "total": rows.count, "sealedCount": sealedCount, "turns": limited], sources, refs, sealedCount)
    }

    private func runPeopleGet(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let query = (args["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        func track(_ source: YapMakimaSource) -> String {
            let r = ledger.register(source)
            if refs[r] == nil {
                refs[r] = source
                sources.append(source)
            }
            return r
        }

        let matchedPeople = query.isEmpty ? snapshot.people : snapshot.people.filter {
            $0.name.lowercased().contains(query) || $0.role.lowercased().contains(query) || $0.notes.lowercased().contains(query)
        }

        let firstNameCounts: [String: Int] = snapshot.people.reduce(into: [:]) { acc, person in
            if let first = person.name.split(separator: " ").first?.lowercased() {
                acc[first, default: 0] += 1
            }
        }

        func matchesPerson(_ text: String, fullName: String, firstName: String, ambiguousFirst: Bool) -> Bool {
            let lower = text.lowercased()
            if lower.contains(fullName) { return true }
            guard !ambiguousFirst else { return false }
            let words = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
            return words.contains(firstName)
        }

        var rows: [[String: Any]] = []
        for p in matchedPeople {
            let about = [p.role, p.notes].filter { !$0.isEmpty }.joined(separator: " — ")
            let src = YapMakimaSource(kind: .person, item: p.id, title: p.name, speaker: p.name, text: about.isEmpty ? p.name : "\(p.name) — \(about)", at: now())
            let ref = track(src)
            let nameLower = p.name.lowercased()
            let firstName = p.name.split(separator: " ").first.map { $0.lowercased() } ?? nameLower
            let ambiguousFirst = (firstNameCounts[firstName] ?? 0) > 1
            let relatedMeetings = snapshot.meetings.filter {
                !$0.isSealed && !$0.isAmbient
                    && $0.speakers.contains(where: { matchesPerson($0, fullName: nameLower, firstName: firstName, ambiguousFirst: ambiguousFirst) })
            }
            .sorted(by: { $0.startedAt > $1.startedAt }).prefix(5).map { ["id": $0.id, "title": $0.title, "day": dayLabel($0.startedAt)] }
            let relatedLoops = snapshot.loops.filter {
                matchesPerson($0.withSpeaker, fullName: nameLower, firstName: firstName, ambiguousFirst: ambiguousFirst)
                    || matchesPerson($0.text, fullName: nameLower, firstName: firstName, ambiguousFirst: ambiguousFirst)
            }
            .prefix(8).map { l -> [String: Any] in
                let lr = track(YapMakimaSource(kind: .loop, session: l.sessionId, item: l.id, title: l.sessionTitle, speaker: l.withSpeaker, text: l.text, at: l.spokenAt))
                return ["ref": lr, "text": l.text, "completed": l.completed, "day": dayLabel(l.spokenAt)]
            }
            rows.append([
                "ref": ref, "id": p.id, "name": p.name, "role": p.role, "notes": p.notes,
                "conversationCount": p.conversationCount, "meetings": relatedMeetings, "loops": relatedLoops,
            ])
        }

        var payload: [String: Any] = ["count": rows.count, "people": rows]
        if matchedPeople.count > 1, !query.isEmpty {
            payload["disambiguationNote"] = "Multiple people match \"\(query)\": \(matchedPeople.map(\.name).joined(separator: ", "))."
        }
        return (payload, sources, refs, 0)
    }

    private func runLoopsList(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let includeAll = (args["all"] ?? "false").lowercased() == "true"
        let speakerFilter = (args["speaker"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let limit = max(1, min(100, Int(args["limit"] ?? "40") ?? 40))

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        let filtered = snapshot.loops.filter { l in
            guard includeAll || !l.completed else { return false }
            if !speakerFilter.isEmpty {
                return l.withSpeaker.lowercased().contains(speakerFilter) || l.text.lowercased().contains(speakerFilter)
            }
            return true
        }.sorted(by: { $0.spokenAt > $1.spokenAt })

        let rows: [[String: Any]] = filtered.prefix(limit).map { l in
            let s = YapMakimaSource(kind: .loop, session: l.sessionId, item: l.id, title: l.sessionTitle, speaker: l.withSpeaker, text: l.text, at: l.spokenAt)
            let ref = ledger.register(s)
            if refs[ref] == nil {
                refs[ref] = s
                sources.append(s)
            }
            return [
                "ref": ref, "id": l.id, "text": l.text, "completed": l.completed,
                "withSpeaker": l.withSpeaker, "sessionId": l.sessionId, "sessionTitle": l.sessionTitle,
                "spokenAt": iso(l.spokenAt), "day": dayLabel(l.spokenAt),
                "contextSummary": l.contextSummary, "suggestedDoneQuote": l.suggestedDoneQuote,
            ]
        }
        return (["count": rows.count, "includeCompleted": includeAll, "loops": rows], sources, refs, 0)
    }

    private func runNotesRead(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let query = (args["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenizeQuery(query)
        let span = parseSpan(args)
        let limit = max(1, min(60, Int(args["limit"] ?? "30") ?? 30))

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        let filtered = snapshot.notes.filter { n in
            if let span, !span.contains(n.updatedAt) { return false }
            guard !tokens.isEmpty else { return true }
            let combined = "\(n.title) \(n.text)".lowercased()
            return tokens.contains { combined.contains($0) }
        }.sorted(by: { $0.updatedAt > $1.updatedAt })

        let rows: [[String: Any]] = filtered.prefix(limit).map { n in
            let s = YapMakimaSource(kind: .note, item: n.id, title: n.title, text: n.text, at: n.updatedAt)
            let ref = ledger.register(s)
            if refs[ref] == nil {
                refs[ref] = s
                sources.append(s)
            }
            return [
                "ref": ref, "id": n.id, "title": n.title, "updatedAt": iso(n.updatedAt),
                "day": dayLabel(n.updatedAt), "text": n.text,
            ]
        }
        return (["count": rows.count, "notes": rows], sources, refs, 0)
    }

    private func runPhotosList(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let query = (args["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenizeQuery(query)
        let sessionFilter = (args["session"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let span = parseSpan(args)
        let limit = max(1, min(60, Int(args["limit"] ?? "30") ?? 30))

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        let filtered = snapshot.photos.filter { p in
            guard !p.isLocked else { return false }
            if let span, !span.contains(p.capturedAt) { return false }
            if !sessionFilter.isEmpty, p.sessionId != sessionFilter { return false }
            guard !tokens.isEmpty else { return true }
            let combined = "\(p.kind) \(p.caption) \(p.ocrText)".lowercased()
            return tokens.contains { combined.contains($0) }
        }.sorted(by: { $0.capturedAt > $1.capturedAt })

        let rows: [[String: Any]] = filtered.prefix(limit).map { p in
            let combined = [p.caption, p.ocrText].filter { !$0.isEmpty }.joined(separator: " · ")
            let s = YapMakimaSource(kind: .visual, session: p.sessionId, item: p.id, title: p.caption, text: combined, at: p.capturedAt)
            let ref = ledger.register(s)
            if refs[ref] == nil {
                refs[ref] = s
                sources.append(s)
            }
            return [
                "ref": ref, "id": p.id, "kind": p.kind, "sessionId": p.sessionId ?? "",
                "capturedAt": iso(p.capturedAt), "day": dayLabel(p.capturedAt), "time": timeLabel(p.capturedAt),
                "caption": p.caption, "ocrText": p.ocrText,
            ]
        }
        return (["count": rows.count, "photos": rows], sources, refs, 0)
    }

    private func runDictationsList(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let query = (args["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenizeQuery(query)
        let span = parseSpan(args)
        let limit = max(1, min(100, Int(args["limit"] ?? "40") ?? 40))

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        let filtered = snapshot.dictations.filter { d in
            if let span, !span.contains(d.at) { return false }
            guard !tokens.isEmpty else { return true }
            let combined = "\(d.app) \(d.text)".lowercased()
            return tokens.contains { combined.contains($0) }
        }.sorted(by: { $0.at > $1.at })

        let rows: [[String: Any]] = filtered.prefix(limit).map { d in
            let s = YapMakimaSource(kind: .dictation, item: d.id, title: d.app, speaker: "You", text: d.text, at: d.at)
            let ref = ledger.register(s)
            if refs[ref] == nil {
                refs[ref] = s
                sources.append(s)
            }
            return [
                "ref": ref, "id": d.id, "at": iso(d.at), "day": dayLabel(d.at), "time": timeLabel(d.at),
                "app": d.app, "text": d.text,
            ]
        }
        return (["count": rows.count, "dictations": rows], sources, refs, 0)
    }

    private func runChatsSearch(
        _ args: [String: String], snapshot: YapJournalSnapshot, ledger: YapJournalRefLedger
    ) -> ([String: Any], [YapMakimaSource], [String: YapMakimaSource], Int) {
        let query = (args["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenizeQuery(query)
        let chatFilter = (args["chat"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let span = parseSpan(args)
        let limit = max(1, min(100, Int(args["limit"] ?? "40") ?? 40))

        var seen = Set<String>()
        let all = (snapshot.chats + snapshot.activeThreadMessages).filter { seen.insert($0.id).inserted }
        let filtered = all.filter { c in
            if let span, !span.contains(c.at) { return false }
            if !chatFilter.isEmpty, !c.chatTitle.lowercased().contains(chatFilter) { return false }
            guard !tokens.isEmpty else { return true }
            let combined = "\(c.chatTitle) \(c.sender) \(c.text)".lowercased()
            return tokens.contains { combined.contains($0) }
        }.sorted(by: { $0.at < $1.at })

        var sources: [YapMakimaSource] = [], refs: [String: YapMakimaSource] = [:]
        let rows: [[String: Any]] = filtered.suffix(limit).map { c in
            let s = YapMakimaSource(kind: .chat, session: c.chatId, item: c.id, title: c.chatTitle, speaker: c.sender, text: c.text, at: c.at)
            let ref = ledger.register(s)
            if refs[ref] == nil {
                refs[ref] = s
                sources.append(s)
            }
            return [
                "ref": ref, "id": c.id, "chatTitle": c.chatTitle, "sender": c.sender,
                "at": iso(c.at), "day": dayLabel(c.at), "time": timeLabel(c.at), "text": c.text,
            ]
        }
        return (["count": rows.count, "messages": rows], sources, refs, 0)
    }

    // MARK: - Date & Text Helpers

    private func tokenizeQuery(_ raw: String) -> [String] {
        let stop: Set<String> = ["the", "and", "for", "with", "that", "this", "from", "what", "when", "where", "who", "did", "was", "were", "about"]
        let pieces = raw.lowercased()
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "|", with: " ")
            .split { !$0.isLetter && !$0.isNumber && $0 != "-" }
            .map(String.init)
            .filter { !$0.isEmpty && !stop.contains($0) }
        return Array(Set(pieces))
    }

    private func parseSpan(_ args: [String: String]) -> Range<Date>? {
        let nowDate = now()
        if let on = args["on"], !on.isEmpty, let d = parseDay(on, now: nowDate) {
            let next = calendar.date(byAdding: .day, value: 1, to: d) ?? d.addingTimeInterval(86_400)
            return d..<next
        }
        let fromDate = args["from"].flatMap { parseDay($0, now: nowDate) }
        let throughDate = args["through"].flatMap { parseDay($0, now: nowDate) }
        if fromDate == nil, throughDate == nil { return nil }
        let start = fromDate ?? Date.distantPast
        let end = throughDate.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) } ?? Date.distantFuture
        return start < end ? start..<end : nil
    }

    private func parseDay(_ raw: String, now: Date) -> Date? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let today = calendar.startOfDay(for: now)
        if key == "today" { return today }
        if key == "yesterday" { return calendar.date(byAdding: .day, value: -1, to: today) }
        let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        if let idx = weekdays.firstIndex(of: key) {
            let delta = (calendar.component(.weekday, from: today) - 1 - idx + 7) % 7
            return calendar.date(byAdding: .day, value: -delta, to: today)
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd"
        if let parsed = f.date(from: key) { return parsed }
        if let when = YapMakimaWhen.read(raw, now: now, calendar: calendar) {
            return calendar.startOfDay(for: when.range.lowerBound)
        }
        return nil
    }

    private func parseISO(_ raw: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: raw)
    }

    private func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = calendar.timeZone
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private func dayKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private func dayLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "EEE d MMM yyyy"
        return f.string(from: date)
    }

    private func timeLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    public static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
