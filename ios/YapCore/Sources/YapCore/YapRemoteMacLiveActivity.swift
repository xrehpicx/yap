import Foundation

// A paired computer's session as a Live Activity of its own, next to this iPhone's.
//
// Yap has one kind of Live Activity (`YapLiveActivityAttributes`) and, from Build 8, two
// owners of it. This iPhone's own session (Ambient Listening, a meeting, a dictation, the
// keyboard voice bridge) has one, as before. A session a paired computer is running has
// another, started and ended on its own: either can be there without the other, and
// neither is ever ended for the other's sake.
//
// Everything that decides is here, where it is unit tested: what the attributes carry and
// how an older activity reads, whose an activity is, what a computer's status looks like as
// an activity's state (never with words under Privacy Lock), which buttons it has, whether
// it is shown at all, and where Quick Catch-Up comes from.

// MARK: - Whose an Activity Is

/// Which of Yap's two managers an activity belongs to.
public enum YapLiveActivityOwner: String, Codable, Sendable {
    /// A session on this iPhone.
    case thisDevice
    /// A session a paired computer is running.
    case pairedComputer
}

/// What `YapLiveActivityAttributes` carries, and how it is read and written.
///
/// The four `remote…` fields were added in Build 8. An activity that was started by a
/// build before then has none of them and reads as this iPhone's own: its Stop button
/// still stops this iPhone's session. One missing or malformed field costs that field.
///
/// `remoteIconSymbolName` came with the symbol picker. An activity from before it has
/// none, and is drawn with the symbol its computer's name suggests.
public struct YapLiveActivityIdentity: Codable, Hashable, Sendable {
    /// Identifies the app launch that started the activity.
    public var launchId: String
    /// The session is a paired computer's, not this iPhone's.
    public var isRemoteMac: Bool
    /// `YapPairedMac.id.uuidString`: this iPhone's id for the pairing.
    public var remoteMacId: String?
    /// The computer's name, as the user knows it. Shown on the activity.
    public var remoteMacName: String?
    /// One id for one session on one computer (`YapRemoteMacSession.id`).
    public var remoteSessionId: String?
    /// The symbol the computer went by when the activity was started, one of
    /// `YapDeviceIconCatalog.all`. Attributes cannot change while an activity is up, so the
    /// state carries the symbol as well (`YapLiveActivityContent.remoteIconSymbolName`),
    /// and that one wins: this is what is drawn when the state has none.
    public var remoteIconSymbolName: String?

    public init(
        launchId: String,
        isRemoteMac: Bool = false,
        remoteMacId: String? = nil,
        remoteMacName: String? = nil,
        remoteSessionId: String? = nil,
        remoteIconSymbolName: String? = nil
    ) {
        self.launchId = launchId
        self.isRemoteMac = isRemoteMac
        // A local activity names no computer, whatever it was handed.
        self.remoteMacId = isRemoteMac ? Self.clean(remoteMacId) : nil
        self.remoteMacName = isRemoteMac
            ? Self.clean(remoteMacName).map { YapLiveActivityPayload.clip($0, maxBytes: YapLiveActivityPayload.maximumNameBytes) }
            : nil
        self.remoteSessionId = isRemoteMac ? Self.clean(remoteSessionId) : nil
        // Only a symbol on the list is carried: nothing else is ever handed to the system.
        self.remoteIconSymbolName = isRemoteMac ? YapDeviceIconCatalog.validated(remoteIconSymbolName) : nil
    }

    /// The attributes of the activity that shows `session`.
    public init(launchId: String, session: YapRemoteMacSession) {
        self.init(
            launchId: launchId,
            isRemoteMac: true,
            remoteMacId: session.macID.uuidString,
            remoteMacName: session.macName,
            remoteSessionId: session.id,
            remoteIconSymbolName: session.resolvedIconSymbolName
        )
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            launchId: (try? c.decodeIfPresent(String.self, forKey: .launchId)) ?? "",
            isRemoteMac: (try? c.decodeIfPresent(Bool.self, forKey: .isRemoteMac)) ?? false,
            remoteMacId: try? c.decodeIfPresent(String.self, forKey: .remoteMacId),
            remoteMacName: try? c.decodeIfPresent(String.self, forKey: .remoteMacName),
            remoteSessionId: try? c.decodeIfPresent(String.self, forKey: .remoteSessionId),
            remoteIconSymbolName: try? c.decodeIfPresent(String.self, forKey: .remoteIconSymbolName)
        )
    }

    public var owner: YapLiveActivityOwner {
        isRemoteMac ? .pairedComputer : .thisDevice
    }

    /// The paired computer this activity is for, as this iPhone knows it.
    public var remoteMacUUID: UUID? {
        remoteMacId.flatMap(UUID.init(uuidString:))
    }

    /// The name on the badge: the computer's own, or a plain word where it gave none.
    public var remoteDisplayName: String {
        remoteMacName ?? Self.fallbackComputerName
    }

    public static let fallbackComputerName = "Computer"

    /// The symbol on the badge when the state names none: the one the activity was started
    /// with, or, for an activity from before the picker, the one its computer's name
    /// suggests ("laptopcomputer" when the name says nothing).
    public var resolvedRemoteIconSymbolName: String {
        YapDeviceIconCatalog.resolvedSymbolName(chosen: remoteIconSymbolName, name: remoteMacName ?? "")
    }

    /// The symbol to draw now. `current` is the state's (`remoteIconSymbolName` of
    /// `YapLiveActivityContent`), which follows the picker while the activity is up.
    public func resolvedRemoteIconSymbolName(current: String?) -> String {
        YapDeviceIconCatalog.validated(current) ?? resolvedRemoteIconSymbolName
    }

    private static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Two managers, one kind of activity: each ends only what is its own.
public enum YapLiveActivityCoexistence {
    /// The activities `owner`'s manager ends when it has just started, or is keeping,
    /// `kept`: its own leftovers and nothing else. A paired computer's activity is never in
    /// the list for this iPhone's manager, and the other way round.
    ///
    /// - Parameters:
    ///   - kept: the activity that stays. `nil` ends every activity of `owner`.
    ///   - activities: every activity of Yap's that exists, with whose it is.
    public static func activitiesToEnd<ID: Hashable>(
        by owner: YapLiveActivityOwner,
        keeping kept: ID?,
        among activities: [(id: ID, identity: YapLiveActivityIdentity)]
    ) -> [ID] {
        activities
            .filter { $0.identity.owner == owner && $0.id != kept }
            .map(\.id)
    }

    /// Whether `identity` is the activity of `session`.
    public static func shows(_ identity: YapLiveActivityIdentity, session: YapRemoteMacSession) -> Bool {
        identity.isRemoteMac && identity.remoteSessionId == session.id
    }
}

// MARK: - A Computer's Status as an Activity's State

public extension YapLiveActivityContent {
    /// What the Live Activity of a paired computer's session shows: the same state this
    /// iPhone's own sessions use, filled in from what the computer said.
    ///
    /// With `privacyLocked`, or with the computer's own vault locked, nothing that was said
    /// is in it: the line is the lock text, Catch-Up is the lock text, and the count of
    /// marked moments is zero. That is decided here, before the state is handed to
    /// ActivityKit, so no word of it reaches the system.
    ///
    /// - Parameters:
    ///   - privacyLocked: this iPhone's Privacy Lock, as the store has it right now.
    ///   - showsCatchUp: the Catch-Up button was pressed: the bullets take the line's place.
    ///   - iconSymbolName: the symbol the computer goes by right now. It is in the state so
    ///     that choosing another one redraws an activity that is already up.
    /// - Returns: `nil` for a computer that is neither listening nor recording.
    static func remoteMac(
        _ status: YapRemoteMacStatus,
        privacyLocked: Bool,
        showsCatchUp: Bool = false,
        catchUpWindow: YapCatchUpWindow = .fiveMinutes,
        iconSymbolName: String? = nil,
        now: Date = Date()
    ) -> YapLiveActivityContent? {
        let mode: YapLiveSessionMode
        switch status.mode {
        case .idle: return nil
        case .ambient: mode = .ambient
        case .meeting: mode = .meeting
        }
        let hidesWords = status.hidesWords(privacyLocked: privacyLocked)
        let line = YapLiveActivityLine(speaker: nil, text: status.recentLine, privacyLockEnabled: hidesWords)
        let startedAt = status.startedAt.map(Date.init(timeIntervalSince1970:)) ?? now
        let catchUp: YapLiveActivityCatchUp? = showsCatchUp
            ? YapLiveActivityCatchUp(
                bullets: status.catchUpBullets,
                window: YapCatchUpWindow(rawValue: status.catchUpWindowMinutes ?? catchUpWindow.minutes) ?? catchUpWindow,
                privacyLockEnabled: hidesWords
            )
            : nil
        // The computer's own clock when it answered is when the pause was seen.
        let asOf = status.updatedAt > 0 ? Date(timeIntervalSince1970: status.updatedAt) : now
        let frozen = status.isPaused ? max(0, Int(asOf.timeIntervalSince(startedAt))) : nil
        return YapLiveActivityContent(
            mode: mode,
            startedAt: startedAt,
            isPaused: status.isPaused,
            turnCount: 0,
            latestSpeaker: nil,
            latestSnippet: line.snippet,
            isListening: !status.isPaused,
            isPrivacyLocked: hidesWords,
            bookmarkCount: hidesWords ? 0 : status.markCount,
            showingCatchUp: catchUp != nil,
            catchUpWindowMinutes: catchUp?.windowMinutes ?? 0,
            catchUpBullets: catchUp?.bullets ?? [],
            pausedByUser: status.isPaused,
            frozenElapsed: frozen,
            remoteIconSymbolName: iconSymbolName
        )
        .fittedToPayload()
    }
}

// MARK: - Buttons

/// The buttons on a paired computer's Live Activity and on its card in the Ambient tab.
public enum YapRemoteMacActivityButton: String, CaseIterable, Sendable {
    case catchUp = "catch-up"
    /// "Live": back from Catch-Up to the latest line.
    case liveLine = "live-line"
    case startMeeting = "start-meeting"
    case markMoment = "mark-moment"
    case pause
    case resume
    case stop
    /// Sends the activity away for this session. Nothing is sent to the computer.
    case dismiss

    /// What the computer is asked to do. `nil` for the two that only change what this
    /// iPhone shows.
    public var action: YapRemoteMacActionKind? {
        switch self {
        case .catchUp: return .catchUp
        case .startMeeting: return .startMeeting
        case .markMoment: return .markMoment
        case .pause, .resume: return .togglePause
        case .stop: return .stopSession
        case .liveLine, .dismiss: return nil
        }
    }

    public var title: String {
        switch self {
        case .catchUp: return "Catch-Up"
        case .liveLine: return "Live"
        case .startMeeting: return "Meeting"
        case .markMoment: return "Mark"
        case .pause: return "Pause"
        case .resume: return "Resume"
        case .stop: return "Stop"
        case .dismiss: return "Dismiss"
        }
    }

    public var symbolName: String {
        switch self {
        case .catchUp: return "sparkles"
        case .liveLine: return "waveform"
        case .startMeeting: return "record.circle"
        case .markMoment: return "bookmark"
        case .pause: return "pause.fill"
        case .resume: return "play.fill"
        case .stop: return "stop.fill"
        case .dismiss: return "xmark"
        }
    }

    /// What VoiceOver says. `name` is the computer's, as the user knows it.
    public func accessibilityLabel(computerName name: String) -> String {
        switch self {
        case .catchUp: return "Show Catch-Up from \(name)"
        case .liveLine: return "Show latest line"
        case .startMeeting: return "Record meeting on \(name)"
        case .markMoment: return "Mark this moment on \(name)"
        case .pause: return "Pause recording on \(name)"
        case .resume: return "Resume recording on \(name)"
        case .stop: return "Stop on \(name)"
        case .dismiss: return "Hide this Live Activity"
        }
    }

    /// The row of buttons, in order: what this iPhone's own session shows for the same
    /// mode. Ambient has Catch-Up, Meeting, Mark and Stop; a meeting has Pause (or Resume)
    /// where Ambient has Meeting. While Catch-Up is showing its button reads "Live".
    /// Dismiss is not in the row: it is the small cross beside the clock.
    public static func row(
        for mode: YapRemoteMacSessionMode,
        isPaused: Bool,
        showingCatchUp: Bool
    ) -> [YapRemoteMacActivityButton] {
        let catchUp: YapRemoteMacActivityButton = showingCatchUp ? .liveLine : .catchUp
        switch mode {
        case .idle:
            return []
        case .ambient:
            return [catchUp, .startMeeting, .markMoment, .stop]
        case .meeting:
            return [isPaused ? .resume : .pause, catchUp, .markMoment, .stop]
        }
    }

    /// The row for a Live Activity's state, which says the same in its own words.
    public static func row(for content: YapLiveActivityContent) -> [YapRemoteMacActivityButton] {
        row(
            for: content.mode == .meeting ? .meeting : (content.mode == .ambient ? .ambient : .idle),
            isPaused: content.pausedByUser,
            showingCatchUp: content.showingCatchUp
        )
    }
}

// MARK: - Whether It Is Shown

public extension YapRemoteLiveMirrorPreference {
    /// "Show Live Activity" on the computer's card: the session that was sent away is
    /// shown again. Returns whether anything changed.
    @discardableResult
    mutating func restore(macID: String) -> Bool {
        dismissedSessionStartedAtByMac.removeValue(forKey: macID) != nil
    }
}

public extension YapSharedStore {
    /// "Show Live Activity": the session on `macID` that was sent away comes back.
    func restoreRemoteMacLiveActivity(macID: UUID, defaults: UserDefaults? = nil) {
        var preference = loadRemoteLiveMirrorPreference(defaults: defaults)
        if preference.restore(macID: macID.uuidString) {
            saveRemoteLiveMirrorPreference(preference, defaults: defaults)
        }
    }
}

/// How a paired computer's session stands with its Live Activity, for its card.
public enum YapRemoteMacMirrorState: String, Equatable, Sendable {
    /// Its Live Activity is, or is about to be, on the Lock Screen.
    case mirrored
    /// The user sent this session's activity away. The card offers to show it again.
    case dismissed
    /// "Mirror Paired Computer Sessions" is off in Settings.
    case off
    /// Live Activities are not allowed for Yap.
    case unavailable

    public static func resolve(
        session: YapRemoteMacSession,
        preference: YapRemoteLiveMirrorPreference,
        activitiesAllowed: Bool
    ) -> YapRemoteMacMirrorState {
        guard activitiesAllowed else { return .unavailable }
        guard preference.isEnabled else { return .off }
        return preference.isDismissed(macID: session.macID.uuidString, sessionStartedAt: session.status.startedAt)
            ? .dismissed
            : .mirrored
    }

    /// The card offers "Show Live Activity".
    public var offersShow: Bool {
        self == .dismissed
    }
}

/// What the manager of the paired computer's Live Activity does next.
public enum YapRemoteMacActivityStep: Equatable, Sendable {
    case none
    /// No activity of this session exists: request one. One of another session, if there
    /// is one, is ended once this one is up.
    case start(YapRemoteMacSession)
    /// The activity of this session is up: bring its state up to date.
    case update(YapRemoteMacSession)
    /// Nothing is to be shown, and something is.
    case end
}

public enum YapRemoteMacActivityPolicy {
    /// - Parameters:
    ///   - sessions: every session the paired computers are running, as the last round of
    ///     asking found them.
    ///   - preference: the switch in Settings and the sessions that were sent away.
    ///   - shownSessionID: `remoteSessionId` of the remote activity that exists; `nil`
    ///     when there is none. This iPhone's own activity plays no part: it is never
    ///     counted, and never ended from here.
    ///   - activitiesAllowed: the user allows Live Activities for Yap.
    public static func step(
        sessions: [YapRemoteMacSession],
        preference: YapRemoteLiveMirrorPreference,
        shownSessionID: String?,
        activitiesAllowed: Bool
    ) -> YapRemoteMacActivityStep {
        guard activitiesAllowed, let session = candidate(in: sessions, preference: preference) else {
            return shownSessionID == nil ? .none : .end
        }
        return shownSessionID == session.id ? .update(session) : .start(session)
    }

    /// The one session to show: the switch is on and it was not sent away. A meeting was
    /// started on purpose and Ambient runs all day, so a meeting comes first.
    public static func candidate(
        in sessions: [YapRemoteMacSession],
        preference: YapRemoteLiveMirrorPreference
    ) -> YapRemoteMacSession? {
        let shown = sessions.filter { preference.shouldMirror(macID: $0.macID, status: $0.status) }
        return shown.first { $0.status.mode == .meeting } ?? shown.first
    }

    /// The session the card in the Ambient tab is for: a meeting first, then Ambient.
    /// Whether its Live Activity was sent away plays no part here.
    public static func featured(in sessions: [YapRemoteMacSession]) -> YapRemoteMacSession? {
        let active = sessions.filter(\.status.hasActiveSession)
        return active.first { $0.status.mode == .meeting } ?? active.first
    }
}

// MARK: - The Card in the Ambient Tab

public extension YapRemoteMacSession {
    var isMeeting: Bool {
        status.mode == .meeting
    }

    /// The same session with the symbol its Mac goes by now. A session of a Mac that is
    /// not in `macs` keeps none, and its name decides.
    func withIcon(of macs: [YapPairedMac]) -> YapRemoteMacSession {
        var stamped = self
        stamped.macIconSymbolName = macs.first { $0.id == macID }?.resolvedIconSymbolName
        return stamped
    }

    /// "Recording Meeting", "Ambient Listening", or that it is paused.
    var activityLabel: String {
        if status.isPaused { return isMeeting ? "Meeting Paused" : "Ambient Paused" }
        return isMeeting ? "Recording Meeting" : "Ambient Listening"
    }

    /// "Mac Studio · Recording Meeting".
    var title: String {
        "\(macName) · \(activityLabel)"
    }

    /// Seconds the session has been running by `now`. While it is paused the clock stands
    /// where the computer last reported it.
    func elapsed(at now: Date = Date()) -> TimeInterval {
        guard let startedAt = status.startedAt else { return 0 }
        let reference = status.isPaused && status.updatedAt > 0 ? status.updatedAt : now.timeIntervalSince1970
        return max(0, reference - startedAt)
    }

    /// Whether `other` is drawn exactly as this one is. A computer stamps every answer with
    /// its clock (`updatedAt`), and for a session that is running nothing shown depends on
    /// it, so two answers a few seconds apart are the same session to look at. Paused, the
    /// stamp is where the clock stands, and it counts.
    func showsSame(as other: YapRemoteMacSession) -> Bool {
        var mine = self
        var theirs = other
        if !mine.status.isPaused { mine.status.updatedAt = 0 }
        if !theirs.status.isPaused { theirs.status.updatedAt = 0 }
        return mine == theirs
    }

    /// The line the card shows. `nil` with Privacy Lock on, with the computer's vault
    /// locked, and when nothing was heard yet.
    func previewLine(privacyLocked: Bool) -> String? {
        status.hidesWords(privacyLocked: privacyLocked) ? nil : status.recentLine
    }
}

/// Holds a paused session's clock still.
///
/// A paired computer says that its session is paused, not since when, and `updatedAt` in
/// its status is simply when it answered: read as "the clock stood here", a paused meeting
/// would creep forward with every answer. So the answer in which the pause was first seen
/// is the one that counts, for as long as that session stays paused.
public struct YapRemoteMacPauseClock: Equatable, Sendable {
    /// A session's id to the `updatedAt` of the answer its pause was first seen in.
    private var pausedAt: [String: Double] = [:]

    public init() {}

    /// The same sessions, each paused one with `status.updatedAt` held where it was when
    /// the pause was first seen. A session that carries on, or is over, is forgotten.
    public mutating func settle(_ sessions: [YapRemoteMacSession]) -> [YapRemoteMacSession] {
        var seen: [String: Double] = [:]
        let settled = sessions.map { session -> YapRemoteMacSession in
            guard session.status.isPaused, session.status.hasActiveSession else { return session }
            let at = pausedAt[session.id] ?? session.status.updatedAt
            seen[session.id] = at
            var held = session
            held.status.updatedAt = at
            return held
        }
        pausedAt = seen
        return settled
    }
}

// MARK: - Where Quick Catch-Up Comes From

/// Whose conversation Quick Catch-Up sums up.
public enum YapCatchUpSource: Equatable, Sendable {
    /// What this iPhone heard.
    case thisDevice
    /// What a paired computer heard: it is asked over `YapRemoteMacAPI`.
    case pairedComputer(UUID)

    /// This iPhone's own timeline while it is listening or recording. When it is not, and a
    /// paired computer is, that computer's session is what there is to catch up on.
    public static func resolve(
        isListeningHere: Bool,
        isRecordingMeetingHere: Bool,
        remoteSessions: [YapRemoteMacSession]
    ) -> YapCatchUpSource {
        guard !isListeningHere, !isRecordingMeetingHere,
              let remote = YapRemoteMacActivityPolicy.featured(in: remoteSessions) else {
            return .thisDevice
        }
        return .pairedComputer(remote.macID)
    }
}

public extension YapCatchUpSummary {
    /// Quick Catch-Up as a paired computer wrote it, for the same sheet this iPhone's own
    /// is shown on. Locked, it says nothing that was said.
    static func fromPairedComputer(
        _ status: YapRemoteMacStatus,
        computerName: String,
        window: YapCatchUpWindow,
        privacyLocked: Bool,
        now: Date = Date()
    ) -> YapCatchUpSummary {
        let hidden = status.hidesWords(privacyLocked: privacyLocked)
        let bullets = hidden ? [] : status.catchUpBullets
        // A Mac from before there were cards sends the bullets alone.
        let digest = hidden ? nil : status.catchUp
        return YapCatchUpSummary(
            window: window,
            generatedAt: now,
            headline: "\(status.title) on \(computerName)",
            bullets: bullets,
            turnCount: digest?.turnCount ?? 0,
            speakerCount: digest?.speakerCount ?? 0,
            speakers: digest?.speakers.map(\.speaker.displayName) ?? [],
            timeSpanDescription: "Last \(window.displayTitle)",
            engineDescription: "From \(computerName)",
            isPrivacyLocked: hidden,
            digest: digest
        )
    }

    /// What the sheet shows while the computer is being asked.
    static func waitingForPairedComputer(
        computerName: String,
        window: YapCatchUpWindow,
        privacyLocked: Bool,
        now: Date = Date()
    ) -> YapCatchUpSummary {
        YapCatchUpSummary(
            window: window,
            generatedAt: now,
            headline: "Asking \(computerName)…",
            bullets: privacyLocked ? [] : ["Getting Catch-Up from \(computerName)."],
            turnCount: 0,
            speakerCount: 0,
            speakers: [],
            timeSpanDescription: "Last \(window.displayTitle)",
            engineDescription: "From \(computerName)",
            isPrivacyLocked: privacyLocked
        )
    }
}
