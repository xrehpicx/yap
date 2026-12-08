import Foundation

// MARK: - Event types

/// Lifecycle events Yap can hand to local hook commands. Subscriptions are explicit (no `*`).
enum HookEventType: String, Codable, CaseIterable, Sendable, Identifiable {
    case meetingStarted = "meeting.started"
    case meetingStopped = "meeting.stopped"
    case meetingFinalized = "meeting.finalized"
    case meetingMomentAdded = "meeting.moment_added"
    case meetingNotesUpdated = "meeting.notes_updated"
    case ambientEpisodeFinalized = "ambient.episode_finalized"
    case dictationCompleted = "dictation.completed"
    case meetingTodoToggled = "meeting.todo_toggled"

    var id: String { rawValue }

    var defaultTimeoutSeconds: Int {
        switch self {
        case .dictationCompleted: return 10
        default: return 600  // 10 min: enough for LLM/coding-agent summarization
        }
    }

    var maxTimeoutSeconds: Int {
        switch self {
        case .dictationCompleted: return 60
        default: return 1800  // 30 min hard cap
        }
    }

    /// Short human label for the Settings UI.
    var label: String {
        switch self {
        case .meetingStarted: return "Meeting started"
        case .meetingStopped: return "Meeting stopped"
        case .meetingFinalized: return "Meeting ready"
        case .meetingMomentAdded: return "Moment added"
        case .meetingNotesUpdated: return "Notes updated"
        case .ambientEpisodeFinalized: return "Ambient episode"
        case .dictationCompleted: return "Dictation"
        case .meetingTodoToggled: return "To-do toggled"
        }
    }

    /// Events whose payload carries a meeting folder (and therefore the `YAP_MEETING_*` env vars).
    var isMeetingScoped: Bool { self != .dictationCompleted }

    /// Effective timeout for a hook, clamped to `1...maxTimeoutSeconds`.
    func clampedTimeout(_ requested: Int?) -> Int {
        max(1, min(maxTimeoutSeconds, requested ?? defaultTimeoutSeconds))
    }
}

enum MeetingFinalizedReason: String, Codable, Sendable {
    case initial
    case resumed
    case roomUpgrade = "room_upgrade"
    case recovered
    case combined
}

// MARK: - Hook definitions (`~/.config/yap/hooks.json`)

struct HookFilter: Codable, Equatable, Sendable {
    var minDurationSeconds: Double?
    var minWordCount: Int?
    var appBundleIDs: [String]?
    var panelIds: [String]?

    var isEmpty: Bool {
        minDurationSeconds == nil && minWordCount == nil && (appBundleIDs ?? []).isEmpty && (panelIds ?? []).isEmpty
    }
}

struct EventHook: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String?
    var enabled: Bool = true
    var events: [HookEventType]
    /// Executed via `/bin/sh -c <command>`.
    var command: String
    /// Defaults to `~` (Paths.home).
    var workingDirectory: String?
    /// Static env (includes the caller's PATH captured on `yap hook add`).
    var env: [String: String]?
    /// Overrides the per-event default, clamped to `1...event.maxTimeoutSeconds`.
    var timeoutSeconds: Int?
    var filter: HookFilter?
    /// Only meaningful for `dictation.completed`.
    var allowWhenHistoryOff: Bool = false
    var createdBy: String?
    var createdAt: String?
    /// HMAC-SHA256 hex digest (Keychain key) over the security-relevant fields. Nil or invalid
    /// means the hook is pending and never runs until approved in Yap's own UI.
    var approvalSeal: String?
    /// Set by the circuit breaker when a hook trips the runaway-rate or consecutive-failure limits.
    var autoDisabledReason: String?

    init(
        id: String,
        name: String? = nil,
        enabled: Bool = true,
        events: [HookEventType],
        command: String,
        workingDirectory: String? = nil,
        env: [String: String]? = nil,
        timeoutSeconds: Int? = nil,
        filter: HookFilter? = nil,
        allowWhenHistoryOff: Bool = false,
        createdBy: String? = nil,
        createdAt: String? = nil,
        approvalSeal: String? = nil,
        autoDisabledReason: String? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.events = events
        self.command = command
        self.workingDirectory = workingDirectory
        self.env = env
        self.timeoutSeconds = timeoutSeconds
        self.filter = filter
        self.allowWhenHistoryOff = allowWhenHistoryOff
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.approvalSeal = approvalSeal
        self.autoDisabledReason = autoDisabledReason
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, events, command, workingDirectory, env, timeoutSeconds, filter
        case allowWhenHistoryOff, createdBy, createdAt, approvalSeal, autoDisabledReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = try c.decode(String.self, forKey: .id).trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidID(rawId) else {
            throw DecodingError.dataCorruptedError(
                forKey: .id, in: c, debugDescription: "hook id must be a slug of letters, digits, '-', '_' or '.'")
        }
        id = rawId
        name = try c.decodeIfPresent(String.self, forKey: .name)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        // Unknown event names are a hard error for this entry: silently dropping one would change
        // what an approved hook subscribes to.
        events = try c.decode([HookEventType].self, forKey: .events)
        guard !events.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .events, in: c, debugDescription: "hook has no events")
        }
        command = try c.decode(String.self, forKey: .command)
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .command, in: c, debugDescription: "hook command is empty")
        }
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        env = try c.decodeIfPresent([String: String].self, forKey: .env)
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
        filter = try c.decodeIfPresent(HookFilter.self, forKey: .filter)
        allowWhenHistoryOff = try c.decodeIfPresent(Bool.self, forKey: .allowWhenHistoryOff) ?? false
        createdBy = try c.decodeIfPresent(String.self, forKey: .createdBy)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        approvalSeal = try c.decodeIfPresent(String.self, forKey: .approvalSeal)
        autoDisabledReason = try c.decodeIfPresent(String.self, forKey: .autoDisabledReason)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(events, forKey: .events)
        try c.encode(command, forKey: .command)
        try c.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
        try c.encodeIfPresent(env, forKey: .env)
        try c.encodeIfPresent(timeoutSeconds, forKey: .timeoutSeconds)
        try c.encodeIfPresent(filter, forKey: .filter)
        if allowWhenHistoryOff { try c.encode(allowWhenHistoryOff, forKey: .allowWhenHistoryOff) }
        try c.encodeIfPresent(createdBy, forKey: .createdBy)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(approvalSeal, forKey: .approvalSeal)
        try c.encodeIfPresent(autoDisabledReason, forKey: .autoDisabledReason)
    }

    var displayName: String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }

    /// Slug rule shared by the CLI and the decoder.
    static func isValidID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 64 else { return false }
        return raw.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" || $0 == "."
        }
    }

    /// The fields an approval covers. Changing any of them returns the hook to pending.
    struct SecurityFields: Codable, Equatable {
        var id: String
        var events: [String]
        var command: String
        var workingDirectory: String?
        var env: [String: String]?
        var filter: HookFilter?
        var allowWhenHistoryOff: Bool
    }

    var securityFields: SecurityFields {
        SecurityFields(
            id: id, events: events.map(\.rawValue), command: command, workingDirectory: workingDirectory,
            env: env, filter: filter, allowWhenHistoryOff: allowWhenHistoryOff)
    }
}

struct HookStoreDocument: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int = currentSchemaVersion
    var enabled: Bool = true
    var hooks: [EventHook] = []

    init(schemaVersion: Int = currentSchemaVersion, enabled: Bool = true, hooks: [EventHook] = []) {
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.hooks = hooks
    }
}

enum HookApprovalStatus: String, Codable, Sendable {
    case approved
    case pending
    case invalidSeal = "invalid_seal"

    var isApproved: Bool { self == .approved }
}

// MARK: - Run records (`hooks-history.jsonl`)

enum HookRunStatus: String, Codable, Sendable {
    case succeeded
    case failed
    case timedOut = "timed_out"
    case skippedDepth = "skipped_depth"
    case skippedUnapproved = "skipped_unapproved"
    case skippedQueueFull = "skipped_queue_full"
    case launchError = "launch_error"

    var isSkip: Bool {
        switch self {
        case .skippedDepth, .skippedUnapproved, .skippedQueueFull: return true
        default: return false
        }
    }

    /// Counts toward the consecutive-failure circuit breaker.
    var isFailure: Bool { self == .failed || self == .timedOut || self == .launchError }

    var label: String {
        switch self {
        case .succeeded: return "Succeeded"
        case .failed: return "Failed"
        case .timedOut: return "Timed out"
        case .skippedDepth: return "Skipped (loop guard)"
        case .skippedUnapproved: return "Skipped (needs approval)"
        case .skippedQueueFull: return "Skipped (queue full)"
        case .launchError: return "Could not launch"
        }
    }
}

struct HookRunRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var hookId: String
    var hookName: String
    var event: HookEventType
    var eventId: String
    var startedAt: String
    var durationMs: Int
    var exitCode: Int32?
    var status: HookRunStatus
    /// Nil for `dictation.completed`; max 2048 bytes otherwise.
    var stdoutSnippet: String?
    var stderrSnippet: String?
    var diagnosticHint: String?
    var isTestRun: Bool

    var startedDate: Date? { HookClock.parse(startedAt) }
}

// MARK: - Event payloads

/// JSON value used for the `data` object of the stdin envelope.
enum HookJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([HookJSONValue])
    case object([String: HookJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([HookJSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: HookJSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    static func optional(_ value: String?) -> HookJSONValue { value.map { .string($0) } ?? .null }

    /// Rounds seconds to 0.01 so payloads stay compact and stable.
    static func seconds(_ value: Double) -> HookJSONValue { .double((value * 100).rounded() / 100) }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

/// Values filters are evaluated against. A constraint whose dimension an event does not carry is
/// ignored (e.g. `minDurationSeconds` on `meeting.started`).
struct HookFilterContext: Equatable, Sendable {
    var durationSeconds: Double?
    var wordCount: Int?
    var appBundleID: String?
    var panelId: String?
    /// True for events that are about an app (dictation): an app filter then requires a match even
    /// when the frontmost app is unknown.
    var hasAppDimension = false
}

/// One occurrence of a lifecycle event, before it is fanned out to subscribed hooks.
struct HookEvent: Equatable, Sendable {
    var type: HookEventType
    var id: String
    var timestamp: String
    /// `YAP_HOOK_DEPTH` of whatever caused this event (0 for user actions).
    var depth: Int
    var data: [String: HookJSONValue]
    var context: HookFilterContext
    var meetingId: String?
    var meetingDirectory: String?

    init(
        type: HookEventType,
        id: String = HookEvent.makeID(),
        timestamp: String = HookClock.now(),
        depth: Int = 0,
        data: [String: HookJSONValue],
        context: HookFilterContext = HookFilterContext(),
        meetingId: String? = nil,
        meetingDirectory: String? = nil
    ) {
        self.type = type
        self.id = id
        self.timestamp = timestamp
        self.depth = depth
        self.data = data
        self.context = context
        self.meetingId = meetingId
        self.meetingDirectory = meetingDirectory
    }

    static func makeID() -> String {
        "evt_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20)
    }

    var transcriptPath: String? { meetingDirectory.map { $0 + "/transcript.json" } }
    var notesPath: String? { meetingDirectory.map { $0 + "/notes.md" } }
    var panelsPath: String? { meetingDirectory.map { $0 + "/" + MeetingAgentPanelStore.panelsFileName } }
}

/// The JSON document written to a hook's stdin. Carries identifiers and paths, never whole
/// transcripts, and is capped at `maxBytes`.
struct HookEnvelope: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    static let maxBytes = 8 * 1024

    struct HookRef: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var isTest: Bool
    }

    var schemaVersion: Int = HookEnvelope.schemaVersion
    var event: HookEventType
    var eventId: String
    var timestamp: String
    var yapVersion: String
    var hook: HookRef
    var data: [String: HookJSONValue]

    init(event: HookEvent, hook: EventHook, isTest: Bool, yapVersion: String = HookEnvelope.currentYapVersion) {
        self.event = event.type
        self.eventId = event.id
        self.timestamp = event.timestamp
        self.yapVersion = yapVersion
        self.hook = HookRef(id: hook.id, name: hook.displayName, isTest: isTest)
        self.data = event.data
    }

    static var currentYapVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Sorted-key JSON, with long strings in `data` shortened until the envelope fits `maxBytes`.
    func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var copy = self
        var limit = 4000
        while true {
            if let data = try? encoder.encode(copy), data.count <= Self.maxBytes || limit < 64 {
                var out = data
                out.append(0x0A)
                return out
            }
            copy.data = copy.data.mapValues { Self.shorten($0, to: limit) }
            limit /= 2
        }
    }

    private static func shorten(_ value: HookJSONValue, to limit: Int) -> HookJSONValue {
        switch value {
        case .string(let s) where s.count > limit: return .string(String(s.prefix(limit)) + "…")
        case .array(let a): return .array(a.prefix(50).map { shorten($0, to: limit) })
        case .object(let o): return .object(o.mapValues { shorten($0, to: limit) })
        default: return value
        }
    }
}

// MARK: - Event builders (used by AppDelegate and `yap hook test`)

extension HookEvent {
    private static func meetingDir(_ id: String) -> String { MeetingStore.sessionDirectory(id: id).path }

    private static func pathFields(dir: String) -> [String: HookJSONValue] {
        [
            "directoryPath": .string(dir),
            "transcriptPath": .string(dir + "/transcript.json"),
            "notesPath": .string(dir + "/notes.md"),
            "panelsPath": .string(dir + "/" + MeetingAgentPanelStore.panelsFileName),
        ]
    }

    static func meetingStarted(
        meetingId: String, title: String, captureMode: String, languageMode: String, isCollaborative: Bool,
        resumed: Bool, depth: Int = 0
    ) -> HookEvent {
        let dir = meetingDir(meetingId)
        var data = pathFields(dir: dir)
        data["meetingId"] = .string(meetingId)
        data["title"] = .string(title)
        data["captureMode"] = .string(captureMode)
        data["languageMode"] = .string(languageMode)
        data["isCollaborative"] = .bool(isCollaborative)
        data["resumed"] = .bool(resumed)
        return HookEvent(type: .meetingStarted, depth: depth, data: data, meetingId: meetingId, meetingDirectory: dir)
    }

    static func meetingStopped(
        meetingId: String, title: String, elapsedSeconds: Double, hasNotes: Bool, queuedForFinalization: Bool,
        depth: Int = 0
    ) -> HookEvent {
        let dir = meetingDir(meetingId)
        var data = pathFields(dir: dir)
        data["meetingId"] = .string(meetingId)
        data["title"] = .string(title)
        data["elapsedSeconds"] = .seconds(elapsedSeconds)
        data["hasNotes"] = .bool(hasNotes)
        data["queuedForFinalization"] = .bool(queuedForFinalization)
        return HookEvent(
            type: .meetingStopped, depth: depth, data: data,
            context: HookFilterContext(durationSeconds: elapsedSeconds), meetingId: meetingId, meetingDirectory: dir)
    }

    /// `meeting.finalized` (or `ambient.episode_finalized` when `ambient` is true).
    static func meetingFinalized(
        doc: MeetingTranscriptDocument, reason: MeetingFinalizedReason, hasNotes: Bool, momentCount: Int,
        ambient: Bool = false, depth: Int = 0
    ) -> HookEvent {
        let dir = meetingDir(doc.id)
        var data = pathFields(dir: dir)
        let speakers = doc.speakers.map { doc.resolvedLabel(for: $0.id) }
        let duration = doc.metrics.durationSeconds > 0
            ? doc.metrics.durationSeconds : (doc.segments.last?.end ?? 0)
        data["meetingId"] = .string(doc.id)
        data["title"] = .string(doc.title)
        data["titleIsDefault"] = .bool(MeetingTitleGenerator.isDefaultTitle(doc.title))
        data["durationSeconds"] = .seconds(duration)
        data["wordCount"] = .int(doc.metrics.wordCount)
        data["speakerCount"] = .int(doc.speakers.count)
        data["speakers"] = .array(speakers.prefix(24).map { .string($0) })
        data["hasNotes"] = .bool(hasNotes)
        data["momentCount"] = .int(momentCount)
        data["isAmbient"] = .bool(doc.isAmbient || ambient)
        data["isCollaborative"] = .bool(doc.collab != nil)
        if !ambient { data["reason"] = .string(reason.rawValue) }
        return HookEvent(
            type: ambient ? .ambientEpisodeFinalized : .meetingFinalized, depth: depth, data: data,
            context: HookFilterContext(durationSeconds: duration, wordCount: doc.metrics.wordCount),
            meetingId: doc.id, meetingDirectory: dir)
    }

    static func meetingMomentAdded(
        meetingId: String, momentId: String, timestampSeconds: Double, clockLabel: String, userNote: String?,
        merged: Bool, isNoteUpdate: Bool
    ) -> HookEvent {
        let dir = meetingDir(meetingId)
        var data = pathFields(dir: dir)
        data["meetingId"] = .string(meetingId)
        data["momentId"] = .string(momentId)
        data["timestampSeconds"] = .seconds(timestampSeconds)
        data["clockLabel"] = .string(clockLabel)
        data["userNote"] = .optional(userNote)
        data["merged"] = .bool(merged)
        data["isNoteUpdate"] = .bool(isNoteUpdate)
        return HookEvent(type: .meetingMomentAdded, data: data, meetingId: meetingId, meetingDirectory: dir)
    }

    static func meetingNotesUpdated(meetingId: String, notes: String) -> HookEvent {
        let dir = meetingDir(meetingId)
        var data = pathFields(dir: dir)
        data["meetingId"] = .string(meetingId)
        data["characterCount"] = .int(notes.count)
        data["lineCount"] = .int(notes.isEmpty ? 0 : notes.split(separator: "\n", omittingEmptySubsequences: false).count)
        return HookEvent(type: .meetingNotesUpdated, data: data, meetingId: meetingId, meetingDirectory: dir)
    }

    static func dictationCompleted(
        text: String, appBundleID: String?, delivery: String, audioSeconds: Double, sent: Bool
    ) -> HookEvent {
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        let data: [String: HookJSONValue] = [
            "text": .string(text),
            "wordCount": .int(words),
            "characterCount": .int(text.count),
            "appBundleID": .optional(appBundleID),
            "delivery": .string(delivery),
            "audioSeconds": .seconds(audioSeconds),
            "sent": .bool(sent),
        ]
        return HookEvent(
            type: .dictationCompleted, data: data,
            context: HookFilterContext(
                durationSeconds: audioSeconds, wordCount: words, appBundleID: appBundleID, hasAppDimension: true))
    }

    static func meetingTodoToggled(
        meetingId: String, panelId: String, blockId: String, item: ChecklistItem, checked: Bool, previousChecked: Bool
    ) -> HookEvent {
        let dir = meetingDir(meetingId)
        var data = pathFields(dir: dir)
        data["meetingId"] = .string(meetingId)
        data["panelId"] = .string(panelId)
        data["blockId"] = .string(blockId)
        data["itemId"] = .string(item.id)
        data["text"] = .string(item.text)
        data["checked"] = .bool(checked)
        data["previousChecked"] = .bool(previousChecked)
        data["assignee"] = .optional(item.assignee)
        data["due"] = .optional(item.due)
        return HookEvent(
            type: .meetingTodoToggled, data: data, context: HookFilterContext(panelId: panelId), meetingId: meetingId,
            meetingDirectory: dir)
    }
}

// MARK: - Clock

enum HookClock {
    private static let lock = NSLock()
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func now() -> String { string(from: Date()) }

    static func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }

    static func parse(_ raw: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return formatter.date(from: raw)
    }
}
