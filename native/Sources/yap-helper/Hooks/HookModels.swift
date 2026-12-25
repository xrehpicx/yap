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
    case openLoopChanged = "open_loop.changed"
    case ambientAlert = "ambient.alert"
    case voiceCommand = "voice.command"
    case dictationAnalyzed = "dictation.analyzed"
    case privacyForgotten = "privacy.forgotten"

    var id: String { rawValue }

    var defaultTimeoutSeconds: Int {
        switch self {
        case .dictationCompleted: return 10
        case .ambientAlert, .voiceCommand, .dictationAnalyzed: return 15
        case .privacyForgotten: return 30
        case .openLoopChanged: return 60
        default: return 600  // 10 min: enough for LLM/coding-agent summarization
        }
    }

    var maxTimeoutSeconds: Int {
        switch self {
        case .dictationCompleted, .ambientAlert, .voiceCommand, .dictationAnalyzed: return 60
        case .privacyForgotten: return 120
        case .openLoopChanged: return 600
        default: return 1800  // 30 min hard cap
        }
    }

    /// Payloads that can carry what someone said (or which of it was erased). Their real-run stdout
    /// is never written to `hooks-history.jsonl`.
    var isSensitive: Bool {
        switch self {
        case .dictationCompleted, .dictationAnalyzed, .voiceCommand, .ambientAlert, .openLoopChanged,
            .privacyForgotten:
            return true
        default:
            return false
        }
    }

    /// Dictation-derived events follow the History switch unless a hook sets `allowWhenHistoryOff`.
    var followsHistorySetting: Bool {
        self == .dictationCompleted || self == .dictationAnalyzed || self == .voiceCommand
    }

    /// Response actions this event supports. A hook gets the intersection with its sealed `actions`.
    var supportedActions: Set<HookActionKind> {
        switch self {
        case .openLoopChanged: return [.notify, .hud, .speak, .annotate, .open]
        case .ambientAlert, .voiceCommand: return [.notify, .hud, .speak, .open]
        case .dictationAnalyzed: return [.notify, .hud]
        case .meetingFinalized, .ambientEpisodeFinalized, .meetingMomentAdded, .meetingTodoToggled:
            return [.notify, .hud, .open]
        case .meetingStarted, .meetingStopped, .meetingNotesUpdated, .dictationCompleted, .privacyForgotten:
            return []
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
        case .openLoopChanged: return "Open loop changed"
        case .ambientAlert: return "Ambient alert"
        case .voiceCommand: return "Voice command"
        case .dictationAnalyzed: return "Dictation analyzed"
        case .privacyForgotten: return "Ambient forgotten"
        }
    }

    /// Events built from a meeting transcript (the test fixture loads the latest meeting for them).
    var isMeetingScoped: Bool {
        switch self {
        case .meetingStarted, .meetingStopped, .meetingFinalized, .meetingMomentAdded, .meetingNotesUpdated,
            .ambientEpisodeFinalized, .meetingTodoToggled:
            return true
        default:
            return false
        }
    }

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
    /// Event kinds: alert kind or sound label, voice-command rule id, open-loop change.
    var kinds: [String]?
    /// Speaker names (case-insensitive).
    var speakers: [String]?
    /// Classifier confidence 0…1 (ambient alerts).
    var minConfidence: Double?
    /// `false` skips events whose speaker is an unconfirmed guess (`Mayank ?`).
    var includeUnsure: Bool?
    /// `ambient`, `meeting`, `collab`, `dictation`.
    var sources: [String]?
    /// Local hours the hook may run in; wraps past midnight.
    var hours: HookHourRange?

    init(
        minDurationSeconds: Double? = nil,
        minWordCount: Int? = nil,
        appBundleIDs: [String]? = nil,
        panelIds: [String]? = nil,
        kinds: [String]? = nil,
        speakers: [String]? = nil,
        minConfidence: Double? = nil,
        includeUnsure: Bool? = nil,
        sources: [String]? = nil,
        hours: HookHourRange? = nil
    ) {
        self.minDurationSeconds = minDurationSeconds
        self.minWordCount = minWordCount
        self.appBundleIDs = appBundleIDs
        self.panelIds = panelIds
        self.kinds = kinds
        self.speakers = speakers
        self.minConfidence = minConfidence
        self.includeUnsure = includeUnsure
        self.sources = sources
        self.hours = hours
    }

    var isEmpty: Bool {
        minDurationSeconds == nil && minWordCount == nil && (appBundleIDs ?? []).isEmpty && (panelIds ?? []).isEmpty
            && (kinds ?? []).isEmpty && (speakers ?? []).isEmpty && minConfidence == nil && includeUnsure == nil
            && (sources ?? []).isEmpty && hours == nil
    }
}

struct EventHook: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String?
    var enabled: Bool = true
    var events: [HookEventType]
    /// Executed via `/bin/sh -c <command>`.
    var command: String
    var makima: MakimaTrigger?
    /// Defaults to `~` (Paths.home).
    var workingDirectory: String?
    /// Static env (includes the caller's PATH captured on `yap hook add`).
    var env: [String: String]?
    /// Overrides the per-event default, clamped to `1...event.maxTimeoutSeconds`.
    var timeoutSeconds: Int?
    var filter: HookFilter?
    /// Only meaningful for dictation-derived events (`dictation.*`, `voice.command`).
    var allowWhenHistoryOff: Bool = false
    /// Response actions Yap may take for this hook (`{"yap": 1, …}` on stdout). Sealed.
    var actions: [HookActionKind]?
    /// Lets ambient-derived text (open-loop context lines, name-call snippets) into the payload. Sealed.
    var allowAmbientText: Bool = false
    /// Minimum seconds between runs per hook and coalesce key; events inside it are dropped
    /// quietly so a noisy source never trips the circuit breaker. Sealed.
    var cooldownSeconds: Double?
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
        actions: [HookActionKind]? = nil,
        allowAmbientText: Bool = false,
        cooldownSeconds: Double? = nil,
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
        self.actions = actions
        self.allowAmbientText = allowAmbientText
        self.cooldownSeconds = cooldownSeconds
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.approvalSeal = approvalSeal
        self.autoDisabledReason = autoDisabledReason
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, events, command
        /// Persisted JSON key stays `"lyla"` so existing approved `lyla-commands.json` hooks & HMAC seals remain valid.
        case makima = "lyla"
        case workingDirectory, env, timeoutSeconds, filter
        case allowWhenHistoryOff, actions, allowAmbientText, cooldownSeconds
        case createdBy, createdAt, approvalSeal, autoDisabledReason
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
        makima = try c.decodeIfPresent(MakimaTrigger.self, forKey: .makima)
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .command, in: c, debugDescription: "hook command is empty")
        }
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        env = try c.decodeIfPresent([String: String].self, forKey: .env)
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
        filter = try c.decodeIfPresent(HookFilter.self, forKey: .filter)
        allowWhenHistoryOff = try c.decodeIfPresent(Bool.self, forKey: .allowWhenHistoryOff) ?? false
        // Unknown action names are a hard error too: dropping one would change what was approved.
        actions = try c.decodeIfPresent([HookActionKind].self, forKey: .actions)
        allowAmbientText = try c.decodeIfPresent(Bool.self, forKey: .allowAmbientText) ?? false
        cooldownSeconds = try c.decodeIfPresent(Double.self, forKey: .cooldownSeconds)
        if let cd = cooldownSeconds, !cd.isFinite || cd < 0 {
            throw DecodingError.dataCorruptedError(
                forKey: .cooldownSeconds, in: c, debugDescription: "cooldownSeconds must be ≥ 0")
        }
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
        try c.encodeIfPresent(makima, forKey: .makima)
        try c.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
        try c.encodeIfPresent(env, forKey: .env)
        try c.encodeIfPresent(timeoutSeconds, forKey: .timeoutSeconds)
        try c.encodeIfPresent(filter, forKey: .filter)
        if allowWhenHistoryOff { try c.encode(allowWhenHistoryOff, forKey: .allowWhenHistoryOff) }
        try c.encodeIfPresent(actions, forKey: .actions)
        if allowAmbientText { try c.encode(allowAmbientText, forKey: .allowAmbientText) }
        try c.encodeIfPresent(cooldownSeconds, forKey: .cooldownSeconds)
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

    /// Actions this hook may take for `event`: its sealed `actions` that the event supports.
    func effectiveActions(for event: HookEventType) -> Set<HookActionKind> {
        Set(actions ?? []).intersection(event.supportedActions)
    }

    /// The fields an approval covers. Changing any of them returns the hook to pending. Fields added
    /// later are optional and omitted when unset, so seals made before they existed stay valid.
    struct SecurityFields: Codable, Equatable {
        var id: String
        var events: [String]
        var command: String
        var workingDirectory: String?
        var env: [String: String]?
        var filter: HookFilter?
        var allowWhenHistoryOff: Bool
        var actions: [String]?
        var allowAmbientText: Bool?
        var cooldownSeconds: Double?
        var makima: MakimaTrigger?

        private enum CodingKeys: String, CodingKey {
            case id, events, command, workingDirectory, env, filter
            case allowWhenHistoryOff, actions, allowAmbientText, cooldownSeconds
            /// Preserves existing HMAC approval seals written under the `"lyla"` key.
            case makima = "lyla"
        }
    }

    var securityFields: SecurityFields {
        SecurityFields(
            id: id, events: events.map(\.rawValue), command: command, workingDirectory: workingDirectory,
            env: env, filter: filter, allowWhenHistoryOff: allowWhenHistoryOff,
            actions: actions.map { $0.map(\.rawValue) }, allowAmbientText: allowAmbientText ? true : nil,
            cooldownSeconds: cooldownSeconds, makima: makima)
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
    /// Response actions the run asked for (`{"yap": 1, …}`): applied ones for real runs, parsed
    /// ones for test runs (which never act).
    var responseActions: [String]? = nil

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
    /// Identifiers `HookFilter.kinds` matches against; nil when the event has no kind.
    var kinds: [String]?
    /// Speaker names `HookFilter.speakers` matches against; nil when the event has no speaker.
    var speakers: [String]?
    var confidence: Double?
    /// True when the speaker is an unconfirmed guess.
    var isUnsure: Bool?
    var source: HookEventSource?
    /// Local hour (0…23) the event happened in; nil means "now".
    var localHour: Int?

    init(
        durationSeconds: Double? = nil,
        wordCount: Int? = nil,
        appBundleID: String? = nil,
        panelId: String? = nil,
        hasAppDimension: Bool = false,
        kinds: [String]? = nil,
        speakers: [String]? = nil,
        confidence: Double? = nil,
        isUnsure: Bool? = nil,
        source: HookEventSource? = nil,
        localHour: Int? = nil
    ) {
        self.durationSeconds = durationSeconds
        self.wordCount = wordCount
        self.appBundleID = appBundleID
        self.panelId = panelId
        self.hasAppDimension = hasAppDimension
        self.kinds = kinds
        self.speakers = speakers
        self.confidence = confidence
        self.isUnsure = isUnsure
        self.source = source
        self.localHour = localHour
    }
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
    /// A newer queued run with the same key replaces an older one still waiting, and the hook's
    /// `cooldownSeconds` is tracked per key.
    var coalesceKey: String?
    /// `data` keys holding ambient-derived text, removed unless the hook sets `allowAmbientText`.
    var ambientTextKeys: Set<String> = []

    init(
        type: HookEventType,
        id: String = HookEvent.makeID(),
        timestamp: String = HookClock.now(),
        depth: Int = 0,
        data: [String: HookJSONValue],
        context: HookFilterContext = HookFilterContext(),
        meetingId: String? = nil,
        meetingDirectory: String? = nil,
        coalesceKey: String? = nil,
        ambientTextKeys: Set<String> = []
    ) {
        self.type = type
        self.id = id
        self.timestamp = timestamp
        self.depth = depth
        self.data = data
        self.context = context
        self.meetingId = meetingId
        self.meetingDirectory = meetingDirectory
        self.coalesceKey = coalesceKey
        self.ambientTextKeys = ambientTextKeys
    }

    /// The payload a given hook receives: ambient-derived text only when it opted in.
    func data(for hook: EventHook) -> [String: HookJSONValue] {
        guard !hook.allowAmbientText, !ambientTextKeys.isEmpty else { return data }
        return data.filter { !ambientTextKeys.contains($0.key) }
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
        self.data = event.data(for: hook)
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
