import Foundation

// A paired Mac's session on this iPhone, and Paired Mac Compute as a stream.
//
// A Mac that is listening (Ambient) or recording a meeting says so, and takes the same few
// commands its own menu offers:
//
//   GET  /v1/remote/status?windowMinutes=5&includeCatchUp=true  → YapRemoteMacStatus
//   POST /v1/remote/action          YapRemoteMacActionRequest → YapRemoteMacActionResponse
//   GET  /v1/remote/selection       → YapReachSelectionResponse, the text selected there
//
// And a dictation no longer has to be finished before a Mac hears it. The audio goes over in
// short pieces while the user is still talking, and the Mac answers each with the words so
// far:
//
//   POST /v1/compute/stream/chunk   YapComputeStreamChunkRequest → YapComputeStreamChunkResponse
//   POST /v1/compute/stream/finish  YapComputeStreamFinishRequest → YapComputeStreamFinishResponse
//   POST /v1/compute/stream/cancel  YapComputeStreamCancelRequest
//
// All of it is `Authorization: Bearer <token>` over the same transport as Yap Sync, and all
// of it answers with the statuses of `YapMacComputeAPI`: `403 disabled`, `503 busy` and
// `503 unavailable` hand the work back to this iPhone, and `404` is a Mac from before this.

// MARK: - What a Mac Is Doing

public enum YapRemoteMacSessionMode: String, Codable, CaseIterable, Sendable {
    /// Neither listening nor recording.
    case idle
    case ambient
    case meeting

    /// A mode a newer Mac has and this build does not know is nothing to show: idle.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = YapRemoteMacSessionMode(rawValue: raw.lowercased()) ?? .idle
    }

    /// There is a session to show and to control.
    public var isActive: Bool {
        self != .idle
    }

    public var displayName: String {
        switch self {
        case .idle: return "Idle"
        case .ambient: return "Ambient"
        case .meeting: return "Meeting"
        }
    }

    /// The same symbols `YapLiveSessionMode` uses for this iPhone's own sessions.
    public var symbolName: String {
        switch self {
        case .idle: return "desktopcomputer"
        case .ambient: return "waveform"
        case .meeting: return "person.2.wave.2"
        }
    }
}

/// Body of `GET /v1/remote/status`, and `status` in the answer to an action.
public struct YapRemoteMacStatus: Codable, Equatable, Sendable {
    /// The Mac's own name for itself. Empty from a Mac that does not say; the request
    /// fills in the paired Mac's id then.
    public var macId: String
    public var macName: String
    public var mode: YapRemoteMacSessionMode
    public var isPaused: Bool
    /// When the session began, in seconds since 1970. It does not change while the session
    /// runs, which is what tells one session from the next. `nil` when idle.
    public var startedAt: Double?
    /// Moments marked in this session.
    public var markCount: Int
    /// The Mac's Ambient Vault is locked: it sends no words, and none are kept here.
    public var vaultLocked: Bool {
        didSet { dropWordsIfHidden() }
    }
    /// This iPhone's Privacy Lock took the words out of this status. It stays so: the mark
    /// is written with the status and read back with it, and nothing puts the words back,
    /// whoever keeps, copies or stores it afterwards. A status with its words comes only
    /// from asking the Mac again once Privacy Lock is off.
    public private(set) var isPrivacyRedacted: Bool
    /// The latest line heard. Never present with `vaultLocked` or `isPrivacyRedacted`: one
    /// written onto such a status is dropped.
    public var recentLine: String? {
        didSet { dropWordsIfHidden() }
    }
    /// The window `catchUpBullets` covers, in minutes.
    public var catchUpWindowMinutes: Int?
    /// Quick Catch-Up of that window. Empty unless it was asked for, and with `vaultLocked`
    /// or `isPrivacyRedacted`.
    public var catchUpBullets: [String] {
        didSet { dropWordsIfHidden() }
    }
    /// The same as a card, with who said what and what it was made of. From a Mac that has it, and
    /// with the same rules as the bullets.
    public var catchUp: YapCatchUpDigest? {
        didSet { dropWordsIfHidden() }
    }
    /// The Mac's clock when it answered, in seconds since 1970.
    public var updatedAt: Double
    /// Another number than last time: there is something about the Yapper ID on that Mac to ask it for.
    /// Read from its answer, and not kept with the status.
    public private(set) var yapperStamp: Int?

    public init(
        macId: String = "",
        macName: String,
        mode: YapRemoteMacSessionMode = .idle,
        isPaused: Bool = false,
        startedAt: Double? = nil,
        markCount: Int = 0,
        vaultLocked: Bool = false,
        isPrivacyRedacted: Bool = false,
        recentLine: String? = nil,
        catchUpWindowMinutes: Int? = nil,
        catchUpBullets: [String] = [],
        catchUp: YapCatchUpDigest? = nil,
        updatedAt: Double = 0
    ) {
        self.macId = macId
        self.macName = macName
        self.mode = mode
        self.isPaused = isPaused
        self.startedAt = startedAt
        self.markCount = max(0, markCount)
        self.vaultLocked = vaultLocked
        self.isPrivacyRedacted = isPrivacyRedacted
        // A locked vault's words are not kept, wherever they came from, and neither are
        // the words of a status Privacy Lock has been over.
        let hidden = vaultLocked || isPrivacyRedacted
        self.recentLine = hidden ? nil : Self.clean(recentLine)
        self.catchUpWindowMinutes = catchUpWindowMinutes
        self.catchUpBullets = hidden ? [] : Self.clean(catchUpBullets)
        self.catchUp = hidden ? nil : catchUp
        self.updatedAt = updatedAt
    }

    /// One missing or malformed field costs that field, never the answer.
    ///
    /// Under `privacyLockedUserInfoKey` the words are not read at all, and what comes out
    /// is marked `isPrivacyRedacted`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A Mac that cannot say whether its vault is open is taken to have it locked only
        // when it says so: older Macs have no vault to lock.
        let vaultLocked = (try? c.decodeIfPresent(Bool.self, forKey: .vaultLocked)) ?? false
        let isPrivacyRedacted = Self.isPrivacyLocked(decoder.userInfo)
            || ((try? c.decodeIfPresent(Bool.self, forKey: .privacyRedacted)) ?? false)
        // Words that are not to be kept are left where they are: not one is decoded.
        let readsWords = !(vaultLocked || isPrivacyRedacted)
        self.init(
            macId: (try? c.decodeIfPresent(String.self, forKey: .macId)) ?? "",
            macName: (try? c.decodeIfPresent(String.self, forKey: .macName)) ?? "",
            mode: (try? c.decodeIfPresent(YapRemoteMacSessionMode.self, forKey: .mode)) ?? .idle,
            isPaused: (try? c.decodeIfPresent(Bool.self, forKey: .isPaused)) ?? false,
            startedAt: try? c.decodeIfPresent(Double.self, forKey: .startedAt),
            markCount: (try? c.decodeIfPresent(Int.self, forKey: .markCount)) ?? 0,
            vaultLocked: vaultLocked,
            isPrivacyRedacted: isPrivacyRedacted,
            recentLine: readsWords ? (try? c.decodeIfPresent(String.self, forKey: .recentLine)) : nil,
            catchUpWindowMinutes: try? c.decodeIfPresent(Int.self, forKey: .catchUpWindowMinutes),
            catchUpBullets: readsWords ? ((try? c.decodeIfPresent([String].self, forKey: .catchUpBullets)) ?? []) : [],
            catchUp: readsWords ? (try? c.decodeIfPresent(YapCatchUpDigest.self, forKey: .catchUp)) : nil,
            updatedAt: (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? 0
        )
        yapperStamp = try? c.decodeIfPresent(Int.self, forKey: .yapperStamp)
    }

    /// Under `privacyLockedUserInfoKey` the words are left out and the status is written
    /// as `isPrivacyRedacted`, whatever it holds.
    public func encode(to encoder: Encoder) throws {
        let redacted = isPrivacyRedacted || Self.isPrivacyLocked(encoder.userInfo)
        let hidden = vaultLocked || redacted
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(macId, forKey: .macId)
        try c.encode(macName, forKey: .macName)
        try c.encode(mode, forKey: .mode)
        try c.encode(isPaused, forKey: .isPaused)
        try c.encodeIfPresent(startedAt, forKey: .startedAt)
        try c.encode(markCount, forKey: .markCount)
        try c.encode(vaultLocked, forKey: .vaultLocked)
        // Written only when set: what a Mac sends and what is kept of it otherwise read alike.
        if redacted {
            try c.encode(true, forKey: .privacyRedacted)
        }
        try c.encodeIfPresent(hidden ? nil : recentLine, forKey: .recentLine)
        try c.encodeIfPresent(catchUpWindowMinutes, forKey: .catchUpWindowMinutes)
        try c.encode(hidden ? [] : catchUpBullets, forKey: .catchUpBullets)
        try c.encodeIfPresent(hidden ? nil : catchUp, forKey: .catchUp)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case macId, macName, mode, isPaused, startedAt, markCount, vaultLocked, privacyRedacted, recentLine
        case catchUpWindowMinutes, catchUpBullets, catchUp, updatedAt, yapperStamp
    }

    // MARK: Privacy Lock

    /// Set to `true` in a coder's `userInfo`, this has every status that coder reads or
    /// writes, on its own or inside another answer, treated as under Privacy Lock.
    public static let privacyLockedUserInfoKey = CodingUserInfoKey(rawValue: "yap.remoteMacStatus.privacyLocked")!

    private static func isPrivacyLocked(_ userInfo: [CodingUserInfoKey: Any]) -> Bool {
        userInfo[privacyLockedUserInfoKey] as? Bool ?? false
    }

    /// A decoder for what a Mac answered, or for a status that was kept. With
    /// `privacyLocked` nothing that was said is read from the bytes.
    public static func decoder(privacyLocked: Bool) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[privacyLockedUserInfoKey] = privacyLocked
        return decoder
    }

    /// Reads a status with Privacy Lock as it is right now: pass what the store says at the
    /// moment of reading. With it on, the words in `data` are never decoded.
    public static func decode(from data: Data, privacyLocked: Bool) throws -> YapRemoteMacStatus {
        try decoder(privacyLocked: privacyLocked).decode(YapRemoteMacStatus.self, from: data)
    }

    /// The status as JSON, to keep or to hand to a Live Activity. With `privacyLocked`
    /// nothing that was said is in it, and reading it back gives a status that is
    /// `isPrivacyRedacted`, with Privacy Lock on or off by then.
    public func encode(privacyLocked: Bool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.userInfo[Self.privacyLockedUserInfoKey] = privacyLocked
        return try encoder.encode(self)
    }

    /// The Mac is listening or recording.
    public var hasActiveSession: Bool {
        mode.isActive
    }

    /// This iPhone's Privacy Lock, or the Mac's vault, keeps what was said off the screen.
    public func hidesWords(privacyLocked: Bool) -> Bool {
        vaultLocked || isPrivacyRedacted || privacyLocked
    }

    /// The same status with nothing that was said in it, marked `isPrivacyRedacted`: what
    /// a Live Activity may carry while Privacy Lock is on. The mode, the clock and the
    /// count of marks stay.
    public func redacted() -> YapRemoteMacStatus {
        var copy = self
        copy.isPrivacyRedacted = true
        copy.dropWordsIfHidden()
        return copy
    }

    /// What to show for this status with Privacy Lock as it is. A status that hides its
    /// words already has none.
    public func presented(privacyLocked: Bool) -> YapRemoteMacStatus {
        privacyLocked ? redacted() : self
    }

    /// Words do not stay on a status that hides them, however they got there.
    private mutating func dropWordsIfHidden() {
        guard vaultLocked || isPrivacyRedacted else { return }
        if recentLine != nil { recentLine = nil }
        if !catchUpBullets.isEmpty { catchUpBullets = [] }
        if catchUp != nil { catchUp = nil }
    }

    /// "Meeting", "Meeting · Paused", "Ambient".
    public var title: String {
        guard mode.isActive else { return mode.displayName }
        return isPaused ? "\(mode.displayName) · Paused" : mode.displayName
    }

    private static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func clean(_ lines: [String]) -> [String] {
        lines.compactMap { clean($0) }
    }
}

// MARK: - Telling a Mac What to Do

public enum YapRemoteMacActionKind: String, Codable, CaseIterable, Sendable {
    case startMeeting
    /// Switches Ambient Listening on. A Mac from before this refuses it as an action it does
    /// not know (`YapRemoteMacActionOutcome.unsupported`).
    case startAmbient
    /// Ends whatever is running: the meeting is saved, Ambient is switched off.
    case stopSession
    case togglePause
    case markMoment
    /// Asks for Quick Catch-Up of the last `windowMinutes`.
    case catchUp

    public var title: String {
        switch self {
        case .startMeeting: return "Start Meeting"
        case .startAmbient: return "Listen"
        case .stopSession: return "Stop"
        case .togglePause: return "Pause"
        case .markMoment: return "Mark"
        case .catchUp: return "Catch-Up"
        }
    }

    public var symbolName: String {
        switch self {
        case .startMeeting: return "person.2.wave.2"
        case .startAmbient: return "waveform"
        case .stopSession: return "stop.fill"
        case .togglePause: return "pause.fill"
        case .markMoment: return "bookmark.fill"
        case .catchUp: return "text.line.first.and.arrowtriangle.forward"
        }
    }
}

/// Body of `POST /v1/remote/action`.
public struct YapRemoteMacActionRequest: Codable, Equatable, Sendable {
    public var action: YapRemoteMacActionKind
    /// For `.catchUp`: how far back to look. Left out for everything else.
    public var windowMinutes: Int?

    public init(action: YapRemoteMacActionKind, windowMinutes: Int? = nil) {
        self.action = action
        self.windowMinutes = windowMinutes
    }
}

/// `200 OK` body of `POST /v1/remote/action`.
public struct YapRemoteMacActionResponse: Codable, Equatable, Sendable {
    /// `false`: the Mac heard the request and did not do it. `message` says why.
    public var ok: Bool
    public var message: String?
    /// What the Mac is doing now that the action is done.
    public var status: YapRemoteMacStatus?

    public init(ok: Bool, message: String? = nil, status: YapRemoteMacStatus? = nil) {
        self.ok = ok
        self.message = message
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Without `ok` there is no telling whether it was done: it is not an answer.
        ok = try c.decode(Bool.self, forKey: .ok)
        message = try? c.decodeIfPresent(String.self, forKey: .message)
        status = try? c.decodeIfPresent(YapRemoteMacStatus.self, forKey: .status)
    }

    /// Reads an answer with Privacy Lock as it is right now. With it on, the words of the
    /// status inside are never decoded.
    public static func decode(from data: Data, privacyLocked: Bool) throws -> YapRemoteMacActionResponse {
        try YapRemoteMacStatus.decoder(privacyLocked: privacyLocked).decode(YapRemoteMacActionResponse.self, from: data)
    }
}

// MARK: - Showing a Mac's Session as a Live Activity

/// Whether a Mac's session is mirrored on this iPhone, and which sessions the user sent away.
///
/// A session that was dismissed stays dismissed: the next status from the Mac still says it
/// is running, and must not bring its Live Activity back. A session that begins later on the
/// same Mac is a new one and is shown.
public struct YapRemoteLiveMirrorPreference: Codable, Equatable, Sendable {
    /// `Bool`, on unless the user switched it off. Read in the App Group's defaults.
    public static let enabledKey = "yap.remoteMacLiveActivityEnabled"
    /// `[String: Double]`: a paired Mac's id to the `startedAt` of the session dismissed there.
    public static let dismissedSessionsKey = "yap.remoteMacLiveActivityDismissedSessions"
    /// Two reports of one session's start that differ by less than this are the same start.
    public static let sameSessionTolerance: Double = 1.0
    /// What is written for a session whose Mac did not say when it began.
    public static let unknownSessionStart: Double = 0

    public var isEnabled: Bool
    /// A paired Mac's id (`YapPairedMac.id.uuidString`) to the `startedAt` of the session
    /// the user dismissed on it.
    public var dismissedSessionStartedAtByMac: [String: Double]

    public init(isEnabled: Bool = true, dismissedSessionStartedAtByMac: [String: Double] = [:]) {
        self.isEnabled = isEnabled
        self.dismissedSessionStartedAtByMac = dismissedSessionStartedAtByMac
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
        dismissedSessionStartedAtByMac =
            (try? c.decodeIfPresent([String: Double].self, forKey: .dismissedSessionStartedAtByMac)) ?? [:]
    }

    /// Whether the session that began at `sessionStartedAt` on `macID` was sent away.
    public func isDismissed(macID: String, sessionStartedAt: Double?) -> Bool {
        guard let dismissed = dismissedSessionStartedAtByMac[macID] else { return false }
        // The Mac did not say when either began: the one dismissal covers whatever runs
        // there until the Mac reports idle.
        guard let sessionStartedAt, dismissed != Self.unknownSessionStart else { return true }
        return abs(sessionStartedAt - dismissed) < Self.sameSessionTolerance
    }

    /// Whether to show a Live Activity for that session.
    public func shouldMirror(macID: String, sessionStartedAt: Double?) -> Bool {
        isEnabled && !isDismissed(macID: macID, sessionStartedAt: sessionStartedAt)
    }

    public func shouldMirror(macID: UUID, status: YapRemoteMacStatus) -> Bool {
        status.hasActiveSession && shouldMirror(macID: macID.uuidString, sessionStartedAt: status.startedAt)
    }

    /// The user swiped the Live Activity away, or switched it off for this session.
    public mutating func dismiss(macID: String, sessionStartedAt: Double?) {
        dismissedSessionStartedAtByMac[macID] = sessionStartedAt ?? Self.unknownSessionStart
    }

    /// The switch in Settings. Turning it back on is asking to see what is running, so
    /// nothing stays dismissed.
    public mutating func setEnabled(_ enabled: Bool) {
        if enabled, !isEnabled {
            dismissedSessionStartedAtByMac.removeAll()
        }
        isEnabled = enabled
    }

    /// `macID` answered that nothing is running: the session that was dismissed there is
    /// over, and the next one is shown. Returns whether anything changed.
    @discardableResult
    public mutating func noteIdle(macID: String) -> Bool {
        dismissedSessionStartedAtByMac.removeValue(forKey: macID) != nil
    }

    /// Takes in what a Mac just said. A dismissal is kept only while the session it was for
    /// is the one running. Returns whether anything changed.
    @discardableResult
    public mutating func note(_ status: YapRemoteMacStatus, macID: String) -> Bool {
        guard dismissedSessionStartedAtByMac[macID] != nil else { return false }
        if !status.hasActiveSession { return noteIdle(macID: macID) }
        if !isDismissed(macID: macID, sessionStartedAt: status.startedAt) { return noteIdle(macID: macID) }
        return false
    }

    /// Forgets Macs that are no longer paired. Returns whether anything changed.
    @discardableResult
    public mutating func prune(to macs: [YapPairedMac]) -> Bool {
        let known = Set(macs.map(\.id.uuidString))
        let before = dismissedSessionStartedAtByMac.count
        dismissedSessionStartedAtByMac = dismissedSessionStartedAtByMac.filter { known.contains($0.key) }
        return dismissedSessionStartedAtByMac.count != before
    }

    // MARK: Storage

    /// Reads the two keys. The switch is on where it was never written.
    public static func load(from defaults: UserDefaults) -> YapRemoteLiveMirrorPreference {
        let enabled = defaults.object(forKey: enabledKey) as? Bool ?? true
        let stored = defaults.dictionary(forKey: dismissedSessionsKey) ?? [:]
        let dismissed = stored.compactMapValues { ($0 as? NSNumber)?.doubleValue }
        return YapRemoteLiveMirrorPreference(isEnabled: enabled, dismissedSessionStartedAtByMac: dismissed)
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(isEnabled, forKey: Self.enabledKey)
        if dismissedSessionStartedAtByMac.isEmpty {
            defaults.removeObject(forKey: Self.dismissedSessionsKey)
        } else {
            defaults.set(dismissedSessionStartedAtByMac, forKey: Self.dismissedSessionsKey)
        }
    }
}

public extension YapSharedStore {
    /// The defaults Yap and its Live Activity extension both read: the App Group's where
    /// there is one, and the standard ones where there is not (Simulator, unit tests).
    var remoteLiveMirrorDefaults: UserDefaults {
        guard isUsingAppGroupContainer, let suite = UserDefaults(suiteName: appGroupID) else { return .standard }
        return suite
    }

    /// `defaults` is for a store made with defaults of its own, as tests do.
    func loadRemoteLiveMirrorPreference(defaults: UserDefaults? = nil) -> YapRemoteLiveMirrorPreference {
        YapRemoteLiveMirrorPreference.load(from: defaults ?? remoteLiveMirrorDefaults)
    }

    func saveRemoteLiveMirrorPreference(_ preference: YapRemoteLiveMirrorPreference, defaults: UserDefaults? = nil) {
        preference.save(to: defaults ?? remoteLiveMirrorDefaults)
    }

    /// "Show My Mac's Sessions": the switch in Settings.
    var isRemoteMacLiveActivityEnabled: Bool {
        loadRemoteLiveMirrorPreference().isEnabled
    }

    func setRemoteMacLiveActivityEnabled(_ enabled: Bool, defaults: UserDefaults? = nil) {
        var preference = loadRemoteLiveMirrorPreference(defaults: defaults)
        preference.setEnabled(enabled)
        saveRemoteLiveMirrorPreference(preference, defaults: defaults)
    }

    /// The Live Activity for the session running on `macID` was sent away. It stays away
    /// until that Mac starts another.
    func dismissRemoteMacLiveActivity(macID: UUID, sessionStartedAt: Double?, defaults: UserDefaults? = nil) {
        var preference = loadRemoteLiveMirrorPreference(defaults: defaults)
        preference.dismiss(macID: macID.uuidString, sessionStartedAt: sessionStartedAt)
        saveRemoteLiveMirrorPreference(preference, defaults: defaults)
    }
}

// MARK: - Streaming Compute

/// What the audio of a stream is, which decides what the Mac does with the words.
public enum YapComputeStreamMode: String, Codable, CaseIterable, Sendable {
    case dictation
    case ambient
    case meeting

    /// The Mac gathers the audio and reads it once, whole, when the stream is finished: a
    /// dictation. `false` for Ambient and meetings, where it reads each piece as it arrives,
    /// answers that piece with its words and keeps nothing, so `finish` has no text to give
    /// (macOS 0.1.85 answers it with `rawText: ""`).
    public var gathers: Bool {
        self == .dictation
    }
}

/// Body of `POST /v1/compute/stream/chunk`: the next piece of audio.
public struct YapComputeStreamChunkRequest: Codable, Equatable, Sendable {
    /// One id for every piece of one dictation or session.
    public var sessionId: String
    /// 0, 1, 2, … in the order the audio was captured.
    public var seq: Int
    public var mode: YapComputeStreamMode
    /// `pcm16k`: 16-bit little-endian mono, no header.
    public var format: String
    public var sampleRate: Int
    public var audioBase64: String
    /// Voice was heard somewhere in this piece. `false` lets the Mac pass over silence.
    public var isSpeech: Bool

    public init(
        sessionId: String,
        seq: Int,
        mode: YapComputeStreamMode = .dictation,
        format: String = YapOffloadWireFormat.pcm16k.rawValue,
        sampleRate: Int = YapComputeAudio.sampleRate,
        audioBase64: String,
        isSpeech: Bool = true
    ) {
        self.sessionId = sessionId
        self.seq = seq
        self.mode = mode
        self.format = format
        self.sampleRate = sampleRate
        self.audioBase64 = audioBase64
        self.isSpeech = isSpeech
    }

    /// The audio as it was packed, or `nil` when `audioBase64` is not Base64.
    public var audio: Data? {
        Data(base64Encoded: audioBase64)
    }
}

/// `200 OK` body of `POST /v1/compute/stream/chunk`.
public struct YapComputeStreamChunkResponse: Codable, Equatable, Sendable {
    public var sessionId: String
    /// The piece this answers.
    public var seq: Int
    /// A dictation: what the take so far reads as. It may still change, and `finish` reads
    /// the whole take again. Not sent for Ambient or a meeting.
    public var partialText: String?
    /// Ambient or a meeting: what this piece said, and only this piece. It is final, and it
    /// is the only place those words are ever sent: `finish` does not repeat them. Empty for
    /// a piece nobody spoke in. Not sent for a dictation.
    public var text: String?
    /// Bytes of audio taken from this piece.
    public var acceptedBytes: Int
    /// Audio the Mac holds and has not transcribed yet.
    public var bufferedSeconds: Double
    /// Audio received since the stream began.
    public var durationSeconds: Double
    public var elapsedMs: Int

    public init(
        sessionId: String,
        seq: Int,
        partialText: String? = nil,
        text: String? = nil,
        acceptedBytes: Int = 0,
        bufferedSeconds: Double = 0,
        durationSeconds: Double = 0,
        elapsedMs: Int = 0
    ) {
        self.sessionId = sessionId
        self.seq = seq
        self.partialText = partialText
        self.text = text
        self.acceptedBytes = acceptedBytes
        self.bufferedSeconds = bufferedSeconds
        self.durationSeconds = durationSeconds
        self.elapsedMs = elapsedMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // An answer that does not say which piece of which stream it is for answers nothing.
        sessionId = try c.decode(String.self, forKey: .sessionId)
        seq = try c.decode(Int.self, forKey: .seq)
        partialText = try? c.decodeIfPresent(String.self, forKey: .partialText)
        // Words that cannot be read are not "no words": that would pass for a quiet piece. The
        // preview beside them is only shown while talking, so it may go missing.
        text = try c.decodeIfPresent(String.self, forKey: .text)
        acceptedBytes = (try? c.decodeIfPresent(Int.self, forKey: .acceptedBytes)) ?? 0
        bufferedSeconds = (try? c.decodeIfPresent(Double.self, forKey: .bufferedSeconds)) ?? 0
        durationSeconds = (try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)) ?? 0
        elapsedMs = YapComputeStreamWire.wholeMilliseconds(c, .elapsedMs) ?? 0
    }

    /// The words this answer carries, whichever of the two fields they came in.
    public var liveText: String {
        [text, partialText]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Body of `POST /v1/compute/stream/finish`: no more audio is coming.
public struct YapComputeStreamFinishRequest: Codable, Equatable, Sendable {
    public var sessionId: String
    public var mode: YapComputeStreamMode
    /// Run the Mac's language model over the result.
    public var applyPolish: Bool
    /// A BCP 47 tag, when the user chose a language. `nil`: the Mac decides.
    public var language: String?
    /// How long this iPhone still waits. A Mac that knows it leaves out a polish that would come
    /// too late.
    public var budgetMs: Int?

    public init(
        sessionId: String,
        mode: YapComputeStreamMode = .dictation,
        applyPolish: Bool = true,
        language: String? = nil,
        budgetMs: Int? = nil
    ) {
        self.budgetMs = budgetMs
        self.sessionId = sessionId
        self.mode = mode
        self.applyPolish = applyPolish
        self.language = language
    }
}

/// `200 OK` body of `POST /v1/compute/stream/finish`.
///
/// For a dictation this is its text. For Ambient or a meeting macOS 0.1.85 sends
/// `rawText: ""` and `polishedText: null`: the words went out with the pieces, and
/// `YapThinClientStream` puts them back in `rawText` before it hands this over.
public struct YapComputeStreamFinishResponse: Codable, Equatable, Sendable {
    public var sessionId: String
    public var rawText: String
    /// `nil` when the Mac did not polish: it was not asked to, or its polish is off.
    public var polishedText: String?
    /// The model that had the last word.
    public var modelUsed: String?
    public var elapsedMs: Int?
    /// Where the Mac's time went. `nil` from one that does not say.
    public var timingsMs: YapComputeTimings?

    public init(
        sessionId: String,
        rawText: String,
        polishedText: String? = nil,
        modelUsed: String? = nil,
        elapsedMs: Int? = nil,
        timingsMs: YapComputeTimings? = nil
    ) {
        self.timingsMs = timingsMs
        self.sessionId = sessionId
        self.rawText = rawText
        self.polishedText = polishedText
        self.modelUsed = modelUsed
        self.elapsedMs = elapsedMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decodeIfPresent(String.self, forKey: .rawText)
        // A polish that cannot be read costs nothing beside the words that were heard. With no
        // words beside it, the answer does not say what was heard at all.
        let polished: String?
        do {
            polished = try c.decodeIfPresent(String.self, forKey: .polishedText)
        } catch {
            guard raw?.contains(where: { !$0.isWhitespace }) == true else { throw error }
            polished = nil
        }
        // One of the two has to be there: an answer with no text at all is not an answer.
        guard raw != nil || polished != nil else {
            throw DecodingError.keyNotFound(
                CodingKeys.rawText,
                DecodingError.Context(codingPath: c.codingPath, debugDescription: "no text in the answer")
            )
        }
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        rawText = raw ?? polished ?? ""
        polishedText = polished
        modelUsed = try? c.decodeIfPresent(String.self, forKey: .modelUsed)
        elapsedMs = YapComputeStreamWire.wholeMilliseconds(c, .elapsedMs)
        timingsMs = try? c.decodeIfPresent(YapComputeTimings.self, forKey: .timingsMs)
    }

    /// The Mac polished, and something came of it.
    public var polishApplied: Bool {
        !(polishedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// The text to keep: the polish when there is one, what was heard otherwise.
    public var finalText: String {
        polishApplied ? (polishedText ?? rawText) : rawText
    }
}

/// Body of `POST /v1/compute/stream/cancel`: the Mac drops the audio it holds.
public struct YapComputeStreamCancelRequest: Codable, Equatable, Sendable {
    public var sessionId: String

    public init(sessionId: String) {
        self.sessionId = sessionId
    }
}

/// What `GET /v1/compute/capabilities` says about streams, read from the same answer as
/// `YapMacComputeCapabilities`.
public struct YapComputeStreamCapabilities: Codable, Equatable, Sendable {
    /// The Mac takes `/v1/compute/stream/…`. `false` from one that does not say.
    public var supportsStreaming: Bool

    public init(supportsStreaming: Bool = false) {
        self.supportsStreaming = supportsStreaming
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        supportsStreaming = (try? c.decodeIfPresent(Bool.self, forKey: .supportsStreaming)) ?? false
    }
}

enum YapComputeStreamWire {
    /// Whole milliseconds; a Mac that sends fractions is rounded.
    static func wholeMilliseconds<Key: CodingKey>(_ c: KeyedDecodingContainer<Key>, _ key: Key) -> Int? {
        if let whole = try? c.decodeIfPresent(Int.self, forKey: key) { return whole }
        if let fraction = try? c.decodeIfPresent(Double.self, forKey: key), fraction.isFinite {
            return Int(fraction.rounded())
        }
        return nil
    }
}

// MARK: - This iPhone as a Thin Client

/// What is known about one paired Mac at the moment a dictation is about to start.
public struct YapThinClientMacReadiness: Equatable, Sendable {
    public var macID: UUID
    /// An address answered the last check.
    public var isReachable: Bool
    /// Switched on for compute there, with its speech model loaded.
    public var isComputeReady: Bool
    public var supportsStreaming: Bool
    /// Dictating itself, or working for another iPhone: it would answer `503 busy`.
    public var isBusy: Bool
    public var checkedAt: Date

    public init(
        macID: UUID,
        isReachable: Bool,
        isComputeReady: Bool = false,
        supportsStreaming: Bool = false,
        isBusy: Bool = false,
        checkedAt: Date = Date()
    ) {
        self.macID = macID
        self.isReachable = isReachable
        self.isComputeReady = isComputeReady
        self.supportsStreaming = supportsStreaming
        self.isBusy = isBusy
        self.checkedAt = checkedAt
    }

    /// From a check of the Compute screen, and what the same Mac said about streams.
    public init(probe: YapMacComputeProbeResult, supportsStreaming: Bool) {
        self.init(
            macID: probe.macID,
            isReachable: probe.isReachable,
            isComputeReady: probe.isUsable,
            supportsStreaming: supportsStreaming,
            isBusy: probe.isBusy,
            checkedAt: probe.checkedAt
        )
    }

    /// A dictation sent there now would be taken.
    public var canCompute: Bool {
        isReachable && isComputeReady && !isBusy
    }

    /// What a check found is trusted for `YapComputeTiming.knownRouteLifetime`, and not
    /// when it claims to be from the future.
    public func isFresh(now: Date, lifetime: TimeInterval = YapComputeTiming.knownRouteLifetime) -> Bool {
        let age = now.timeIntervalSince(checkedAt)
        return age >= -1 && age <= lifetime
    }
}

/// Where a dictation's audio goes while the user talks.
public enum YapThinClientExecution: Equatable, Sendable {
    /// This iPhone's own recognizer hears it.
    case onDevice
    /// Pieces go to this Mac as they are captured: `/v1/compute/stream/…`.
    case streamToMac(UUID)
    /// The Mac is ready and does not take streams: the whole recording goes to it once the
    /// user stops, as `YapComputeOffloader` does.
    case offloadToMac(UUID)
    /// The one Mac that was chosen cannot be used, and "Fall back to this iPhone" is off.
    case unavailable(UUID)

    /// The Mac that does the work, when one does.
    public var macID: UUID? {
        switch self {
        case .streamToMac(let id), .offloadToMac(let id): return id
        case .onDevice, .unavailable: return nil
        }
    }

    public var usesMac: Bool {
        macID != nil
    }
}

public struct YapThinClientOffloadDecision: Equatable, Sendable {
    public enum Reason: String, Equatable, Sendable {
        /// This iPhone Only: audio is never sent to a Mac.
        case thisDeviceOnly
        case noPairedMac
        /// Macs are paired, and none of them is switched on for compute with a token.
        case noMacForCompute
        /// None of them answered a recent check, or none was checked.
        case noReachableMac
        /// One answered, and its compute is off, busy, or without a speech model.
        case macNotReady
        case macReady
        /// A Mac had the dictation and lost it; this iPhone took over.
        case macFailed

        public var logValue: String { rawValue }
    }

    public var execution: YapThinClientExecution
    /// Do not load this iPhone's Core ML speech model when the microphone starts: a Mac is
    /// about to do the work, and the model is only loaded if that Mac lets go.
    public var shouldSkipEagerLocalModelLoad: Bool
    /// If the Mac is lost on the way, this iPhone loads its own recognizer then and
    /// transcribes the audio it kept. `false` only for a specific Mac chosen without
    /// "Fall back to this iPhone".
    public var fallsBackToDevice: Bool
    /// Every Mac worth trying, in order. `execution` names the first.
    public var candidateMacIDs: [UUID]
    public var reason: Reason

    public init(
        execution: YapThinClientExecution,
        shouldSkipEagerLocalModelLoad: Bool,
        fallsBackToDevice: Bool = true,
        candidateMacIDs: [UUID] = [],
        reason: Reason
    ) {
        self.execution = execution
        self.shouldSkipEagerLocalModelLoad = shouldSkipEagerLocalModelLoad
        self.fallsBackToDevice = fallsBackToDevice
        self.candidateMacIDs = candidateMacIDs
        self.reason = reason
    }

    /// Audio goes to a Mac in pieces while the user talks.
    public var prefersStreamingToMac: Bool {
        if case .streamToMac = execution { return true }
        return false
    }

    /// This iPhone's recognizer is the one that runs.
    public var runsOnDevice: Bool {
        execution == .onDevice
    }

    /// The local model is not loaded up front, and is loaded the moment a Mac fails.
    public var loadsLocalModelLazily: Bool {
        shouldSkipEagerLocalModelLoad && fallsBackToDevice
    }

    static func onDevice(_ reason: Reason) -> YapThinClientOffloadDecision {
        YapThinClientOffloadDecision(execution: .onDevice, shouldSkipEagerLocalModelLoad: false, reason: reason)
    }
}

/// Decides, before the microphone starts, whether this iPhone warms up its own speech model
/// or leaves the work to a paired Mac.
///
/// Loading Parakeet costs memory, heat and a second or two. With a Mac in reach that takes
/// streams, none of that buys anything: the Mac hears the audio as it is spoken. So the
/// load is skipped, and made only if the Mac goes away, by which time
/// `YapAudioStreamChunker` holds everything that was said.
public enum YapThinClientOffloadPolicy {
    /// - Parameters:
    ///   - readiness: what the last check of each Mac found, by `YapPairedMac.id`. A Mac
    ///     that is not in it, or whose check is older than `lifetime`, is not counted on.
    ///   - pairedMacs: with their tokens filled in, as `YapComputeRouter.route` takes them.
    public static func decide(
        preference: YapComputePreference,
        pairedMacs: [YapPairedMac],
        readiness: [UUID: YapThinClientMacReadiness],
        now: Date = Date(),
        lifetime: TimeInterval = YapComputeTiming.knownRouteLifetime
    ) -> YapThinClientOffloadDecision {
        if preference.mode == .thisDeviceOnly { return .onDevice(.thisDeviceOnly) }
        guard !pairedMacs.isEmpty else { return .onDevice(.noPairedMac) }

        let route = YapComputeRouter.route(preference: preference, pairedMacs: pairedMacs)
        guard route.usesMac else {
            // A specific Mac that is gone or switched off leaves nothing waiting on it.
            return .onDevice(.noMacForCompute)
        }

        let known = route.macs.compactMap { mac -> YapThinClientMacReadiness? in
            guard let state = readiness[mac.id], state.isFresh(now: now, lifetime: lifetime) else { return nil }
            return state
        }
        let ready = known.filter(\.canCompute)
        // A Mac that streams comes before one that has to wait for the whole recording,
        // each kind in the route's own order.
        let ordered = ready.filter(\.supportsStreaming) + ready.filter { !$0.supportsStreaming }

        guard let first = ordered.first else {
            let reason: YapThinClientOffloadDecision.Reason =
                known.contains(where: \.isReachable) ? .macNotReady : .noReachableMac
            if !route.fallsBackToDevice, let chosen = route.macs.first {
                // Nothing will run here, so there is nothing to warm up.
                return YapThinClientOffloadDecision(
                    execution: .unavailable(chosen.id),
                    shouldSkipEagerLocalModelLoad: true,
                    fallsBackToDevice: false,
                    reason: reason
                )
            }
            return .onDevice(reason)
        }

        return YapThinClientOffloadDecision(
            execution: first.supportsStreaming ? .streamToMac(first.macID) : .offloadToMac(first.macID),
            shouldSkipEagerLocalModelLoad: true,
            fallsBackToDevice: route.fallsBackToDevice,
            candidateMacIDs: ordered.map(\.macID),
            reason: .macReady
        )
    }

    /// What follows `decision` when the Mac it named could not be reached or gave an error:
    /// the next Mac that was ready, and after the last one this iPhone, which loads its
    /// recognizer now and reads the audio the chunker kept.
    ///
    /// `streamed` is whether any audio had gone to the Mac that failed. A stream that was
    /// under way is not started over on another Mac: that one has heard none of it.
    public static func afterFailure(
        of decision: YapThinClientOffloadDecision,
        streamed: Bool,
        readiness: [UUID: YapThinClientMacReadiness] = [:]
    ) -> YapThinClientOffloadDecision {
        guard let failed = decision.execution.macID else { return decision }
        let rest = decision.candidateMacIDs.filter { $0 != failed }
        if !streamed, let next = rest.first {
            let streams = readiness[next]?.supportsStreaming ?? false
            return YapThinClientOffloadDecision(
                execution: streams ? .streamToMac(next) : .offloadToMac(next),
                shouldSkipEagerLocalModelLoad: true,
                fallsBackToDevice: decision.fallsBackToDevice,
                candidateMacIDs: rest,
                reason: .macReady
            )
        }
        guard decision.fallsBackToDevice else {
            return YapThinClientOffloadDecision(
                execution: .unavailable(failed),
                shouldSkipEagerLocalModelLoad: true,
                fallsBackToDevice: false,
                reason: .macFailed
            )
        }
        return .onDevice(.macFailed)
    }
}
