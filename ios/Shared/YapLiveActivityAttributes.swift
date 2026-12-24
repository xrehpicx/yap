import ActivityKit
import AppIntents
import Foundation
import WidgetKit
import YapCore

// Compiled into both Yap and the YapLiveActivity widget extension. Nothing here may
// import FluidAudio or CoreML: the extension has to stay small.

/// The Live Activity shown while Ambient Listening, a meeting recording or the keyboard
/// voice bridge is running, and for an Action Button dictation from start to result.
///
/// From Build 8 there can be a second one beside it: the session a paired computer is
/// running (`isRemoteMac`), with that computer's name on it and buttons that go to that
/// computer. The two are started and ended separately (`YapLiveActivityManager`,
/// `YapRemoteMacLiveActivityManager`), each only ever touching its own.
struct YapLiveActivityAttributes: ActivityAttributes {
    typealias Mode = YapLiveSessionMode

    /// What the activity shows. Plain data in YapCore, where it is unit tested.
    typealias ContentState = YapLiveActivityContent

    /// Identifies the app launch that started the activity.
    var launchId: String
    /// The session is a paired computer's, not this iPhone's.
    var isRemoteMac: Bool = false
    /// `YapPairedMac.id.uuidString`: which paired computer.
    var remoteMacId: String? = nil
    /// The computer's name, as the user knows it. Shown on the activity.
    var remoteMacName: String? = nil
    /// One id for one session on one computer (`YapRemoteMacSession.id`).
    var remoteSessionId: String? = nil
    /// The symbol the computer went by when the activity was started. The state carries
    /// the one it goes by now, and that one is drawn (`YapLiveActivityIdentity`).
    var remoteIconSymbolName: String? = nil

    /// This iPhone's own session.
    init(launchId: String) {
        self.launchId = launchId
    }

    /// What is written and read is `YapLiveActivityIdentity`, in YapCore, where it is unit
    /// tested: an activity started by a build from before the `remote…` fields has none of
    /// them and reads as this iPhone's own.
    init(_ identity: YapLiveActivityIdentity) {
        launchId = identity.launchId
        isRemoteMac = identity.isRemoteMac
        remoteMacId = identity.remoteMacId
        remoteMacName = identity.remoteMacName
        remoteSessionId = identity.remoteSessionId
        remoteIconSymbolName = identity.remoteIconSymbolName
    }

    var identity: YapLiveActivityIdentity {
        YapLiveActivityIdentity(
            launchId: launchId,
            isRemoteMac: isRemoteMac,
            remoteMacId: remoteMacId,
            remoteMacName: remoteMacName,
            remoteSessionId: remoteSessionId,
            remoteIconSymbolName: remoteIconSymbolName
        )
    }

    init(from decoder: Decoder) throws {
        self.init(try YapLiveActivityIdentity(from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        try identity.encode(to: encoder)
    }
}

// MARK: - Buttons

// What became of a press (`YapDictationIntentOutcome`) and what an intent may do about it
// (`YapControlIntentPolicy`) live in YapCore, where they are unit tested.

/// Runs the Live Activity's buttons. `LiveActivityIntent`s execute inside the Yap app
/// process, so the handler the app installs here reaches the running session directly.
@MainActor
final class YapLiveActivityActionCenter {
    static let shared = YapLiveActivityActionCenter()

    /// Installed by the app once its model exists. Returns once the Live Activity shows
    /// the result, so a button's effect is on screen by the time its intent finishes.
    var handler: ((YapLiveActivityAction) async -> Void)?
    /// Starts a Dynamic Island dictation, or finishes the one that is running. Starting
    /// returns once the microphone and the Live Activity are up, which is what lets iOS
    /// keep recording. Finishing returns once the text has been delivered: iOS keeps Yap
    /// awake for exactly as long as the intent that called this is running.
    var dictationToggle: (() async -> YapDictationIntentOutcome)?
    /// The same, for a control that says which state it wants.
    var dictationSetter: ((Bool) async -> YapDictationIntentOutcome)?
    /// Starts a dictation on Yap's own listening sheet, once Yap has come forward.
    var foregroundDictation: (() -> Void)?
    /// Starts a meeting recording, or stops and saves the one that is running. Like
    /// `dictationSetter`, starting returns once the Live Activity and the microphone are up.
    var meetingSetter: ((Bool) async -> YapDictationIntentOutcome)?
    /// Starts the meeting recording from the Ambient tab, once Yap has come forward.
    var foregroundMeeting: (() -> Void)?
    /// Starts, stops or toggles a meeting recording for the Shortcuts action. Started
    /// while Ambient Listening is on, the meeting is recorded on the microphone Ambient
    /// already has; stopped, it is saved before this returns.
    var meetingRunner: ((YapSessionToggleAction) async -> YapDictationIntentOutcome)?
    /// Starts, stops or toggles Ambient Listening, for the Yap Ambient control and the
    /// Shortcuts action. Starting returns once the Live Activity and the microphone are
    /// up. Stopping only ever stops Ambient Listening: a meeting goes on being recorded.
    var ambientRunner: ((YapSessionToggleAction) async -> YapDictationIntentOutcome)?
    /// Turns Ambient Listening on from the Ambient tab, once Yap has come forward.
    var foregroundAmbient: (() -> Void)?
    /// Turns Ghost Mode on or off, for its control. Returns whether Yap has to come to the front for
    /// it: the user has to be asked something first.
    var ghostSetter: ((Bool) async -> Bool)?
    /// Turns Ghost Mode on, once Yap has come forward.
    var foregroundGhost: (() -> Void)?
    /// Runs a button of a paired computer's Live Activity: sends it to that computer, or,
    /// for Live and Dismiss, changes what this iPhone shows. Returns once the activity
    /// shows the result. Handed the button, the paired computer's id and the session's.
    var remoteHandler: ((YapRemoteMacActivityButton, _ computerID: String, _ sessionID: String) async -> Void)?

    private init() {}

    /// iOS can run an intent in a process it has only just launched, before the app has
    /// built its model. Waiting a moment beats answering a button press with nothing.
    private func waitForApp() async -> Bool {
        if dictationToggle != nil { return true }
        let deadline = Date().addingTimeInterval(YapIslandDictationTiming.launchWait)
        while dictationToggle == nil, Date() < deadline {
            // Over at once in an intent iOS has cancelled, instead of spinning.
            guard await YapPolling.pause(0.025) else { break }
        }
        return dictationToggle != nil
    }

    func toggleDictation() async -> YapDictationIntentOutcome {
        let ready = await waitForApp()
        yapLog(.island, "intent.dictate", ["has_app": ready])
        guard ready, let dictationToggle else { return .appNotReady }
        let outcome = await dictationToggle()
        yapLog(.island, "intent.dictate_done", ["outcome": String(describing: outcome)])
        return outcome
    }

    func setDictation(active: Bool) async -> YapDictationIntentOutcome {
        let ready = await waitForApp()
        yapLog(.island, "intent.set_dictation", ["on": active, "has_app": ready])
        guard ready, let dictationSetter else { return .appNotReady }
        let outcome = await dictationSetter(active)
        yapLog(.island, "intent.dictate_done", ["outcome": String(describing: outcome)])
        return outcome
    }

    func setMeeting(active: Bool) async -> YapDictationIntentOutcome {
        let ready = await waitForApp()
        yapLog(.island, "intent.set_meeting", ["on": active, "has_app": ready])
        guard ready, let meetingSetter else { return .appNotReady }
        let outcome = await meetingSetter(active)
        yapLog(.island, "intent.meeting_done", ["outcome": String(describing: outcome)])
        return outcome
    }

    func runMeeting(_ action: YapSessionToggleAction) async -> YapDictationIntentOutcome {
        let ready = await waitForApp()
        yapLog(.island, "intent.run_meeting", ["action": action.rawValue, "has_app": ready])
        guard ready, let meetingRunner else { return .appNotReady }
        let outcome = await meetingRunner(action)
        yapLog(.island, "intent.meeting_done", ["outcome": String(describing: outcome)])
        return outcome
    }

    func runAmbient(_ action: YapSessionToggleAction) async -> YapDictationIntentOutcome {
        let ready = await waitForApp()
        yapLog(.island, "intent.run_ambient", ["action": action.rawValue, "has_app": ready])
        guard ready, let ambientRunner else { return .appNotReady }
        let outcome = await ambientRunner(action)
        yapLog(.island, "intent.ambient_done", ["outcome": String(describing: outcome)])
        return outcome
    }

    /// With nobody there to ask, it stays as it was, and the control says so.
    func setGhost<Intent: AppIntent>(_ isOn: Bool, for intent: Intent) async {
        guard await waitForApp(), let ghostSetter else { return }
        if await ghostSetter(isOn) { await continueInForeground(intent, kind: YapControlKind.ghost) }
    }

    /// What an intent does once the app has answered, or has not been there to answer.
    ///
    /// Only a request to turn something **on** may start a recording. A control that
    /// asks for off in a process iOS has only just launched finds no app model, and used
    /// to be treated like any other "not ready": Yap was brought forward and started
    /// recording. Off now never starts anything. With nobody to ask, it clears the flag a
    /// process that is gone left in the App Group and has the control redrawn; pressing it
    /// again changes nothing.
    ///
    /// - Parameters:
    ///   - requestedOn: what the control asked for. The Action Button's toggle passes
    ///     `true`: with nothing running, a press means start.
    ///   - kind: the control that is redrawn, `YapControlKind.dictate`, `.meeting` or
    ///     `.ambient`. It is also what Yap starts once it has come forward.
    func followUp<Intent: AppIntent>(
        _ intent: Intent,
        after outcome: YapDictationIntentOutcome,
        requestedOn: Bool,
        kind: String
    ) async {
        switch YapControlIntentPolicy.followUp(requestedOn: requestedOn, outcome: outcome) {
        case .none:
            return
        case .clearStaleFlag:
            let changed = YapSharedStore.shared.setControlActive(kind, false)
            yapLog(.island, "intent.off_without_app", ["kind": kind, "was_on": changed])
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: kind)
            }
        case .continueInForeground:
            await continueInForeground(intent, kind: kind)
        }
    }

    /// The microphone could not be had in the background. Brings Yap forward, where it
    /// can, and starts the dictation on its listening sheet (or the meeting or Ambient
    /// Listening, for their controls and shortcuts). Where iOS will not do that (or the
    /// user says no) the Live Activity is left saying so, and tapping it opens Yap.
    ///
    /// Only ever reached for a request to start: see `followUp`.
    private func continueInForeground<Intent: AppIntent>(_ intent: Intent, kind: String) async {
        guard #available(iOS 26.0, *) else {
            yapLog(.island, "intent.foreground_unsupported")
            return
        }
        do {
            try await intent.continueInForeground(nil, alwaysConfirm: false)
            yapLog(.island, "intent.foreground", ["has_app": foregroundDictation != nil])
            if await waitForApp() {
                switch kind {
                case YapControlKind.meeting: foregroundMeeting?()
                case YapControlKind.ambient: foregroundAmbient?()
                case YapControlKind.ghost: foregroundGhost?()
                default: foregroundDictation?()
                }
            }
        } catch {
            yapLog(.island, "intent.foreground_declined", ["code": YapDiagnosticLog.code(for: error)])
        }
    }

    /// A button on a paired computer's Live Activity.
    ///
    /// iOS can run this in a process it has only just launched. The app's model is made as
    /// the process starts, so a moment's wait finds the handler. Without one there is
    /// nobody to carry a control to the computer: Dismiss still does what it says, since
    /// that is this iPhone's own business, and the rest change nothing.
    func performRemote(_ button: YapRemoteMacActivityButton, computerID: String, sessionID: String) async {
        if remoteHandler == nil {
            let deadline = Date().addingTimeInterval(YapIslandDictationTiming.launchWait)
            while remoteHandler == nil, Date() < deadline {
                guard await YapPolling.pause(0.025) else { break }
            }
        }
        yapLog(.island, "intent.remote_action", ["name": button.rawValue, "has_app": remoteHandler != nil])
        if let remoteHandler {
            await remoteHandler(button, computerID, sessionID)
            return
        }
        guard button == .dismiss else { return }
        for activity in Activity<YapLiveActivityAttributes>.activities
        where activity.attributes.isRemoteMac && activity.attributes.remoteSessionId == sessionID {
            // Remembered, so the next look at that computer does not bring it back.
            if let computer = UUID(uuidString: computerID) {
                YapSharedStore.shared.dismissRemoteMacLiveActivity(
                    macID: computer,
                    sessionStartedAt: Self.sessionStart(in: sessionID)
                )
            }
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// When the session began, as its id says (`YapRemoteMacSession.id` ends in it).
    static func sessionStart(in sessionID: String) -> Double? {
        guard let stamp = sessionID.split(separator: "#").last, let seconds = Double(stamp), seconds > 0 else {
            return nil
        }
        return seconds
    }

    func perform(_ action: YapLiveActivityAction) async {
        yapLog(.island, "intent.action", ["name": action.rawValue, "has_app": handler != nil])
        if let handler {
            await handler(action)
            return
        }
        // Yap was relaunched in the background just for this button, so no session is
        // running any more. Keep the mark, and clear away the activity that outlived it.
        switch action {
        case .markMoment:
            YapSharedStore.shared.appendBookmark(YapMomentBookmark())
        case .stopSession, .finishDictation, .cancelDictation:
            // This iPhone's own activity only. A paired computer's session is still
            // running there, and its activity is not this button's to end.
            for activity in Activity<YapLiveActivityAttributes>.activities where !activity.attributes.isRemoteMac {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        case .catchUp, .liveLine, .startMeeting,
             .pauseDictation, .resumeDictation, .pauseSession, .resumeSession:
            // These need the session, and it is gone.
            break
        }
    }
}

/// "Mark": drops a timestamped bookmark into the running Ambient or Meeting session.
struct YapMarkMomentIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Mark Moment"
    static let description = IntentDescription("Bookmarks this moment in the conversation Yap is capturing.")
    static let isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(.markMoment)
        return .result()
    }
}

/// "Catch-Up": shows Quick Catch-Up for the last 5, 10 or 15 minutes right in the Live
/// Activity, in place of the live line. The same button then reads "Live" and goes back.
/// Yap stays closed.
struct YapRefreshCatchUpLiveIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Show Catch-Up"
    static let description = IntentDescription("Shows a short Catch-Up of the conversation Yap is capturing in place of the latest line, or switches back.")
    static let isDiscoverable: Bool = false
    /// Never brings Yap forward: the bullets appear where the button was pressed.
    static let openAppWhenRun: Bool = false

    /// `false` is the "Live" button. Saying which one was pressed, instead of flipping
    /// what is showing, keeps a double tap from undoing itself.
    @Parameter(title: "Show Catch-Up", default: true)
    var showsCatchUp: Bool

    init() {}

    init(showsCatchUp: Bool) {
        self.showsCatchUp = showsCatchUp
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(showsCatchUp ? .catchUp : .liveLine)
        return .result()
    }
}

/// "Meeting" on an Ambient session: starts recording a meeting without opening Yap. The
/// microphone is already running for Ambient Listening and simply carries on.
struct YapStartMeetingLiveIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Start Meeting Recording"
    static let description = IntentDescription("Starts recording a meeting from the Ambient Listening session Yap is running.")
    static let isDiscoverable: Bool = false
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(.startMeeting)
        return .result()
    }
}

/// Keeps the recording going in the background while its Live Activity is showing.
@available(iOS 18.0, *)
extension YapStartMeetingLiveIntent: AudioRecordingIntent {}

/// "Stop": ends the session the Live Activity is showing.
struct YapStopSessionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Session"
    static let description = IntentDescription("Stops Ambient Listening, the meeting recording or the keyboard voice bridge.")
    static let isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(.stopSession)
        return .result()
    }
}

// MARK: - A Paired Computer's Session

/// Every button on the Live Activity of a session a paired computer is running: Meeting,
/// Mark, Catch-Up and Live, Pause and Resume, Stop, and the cross that sends the activity
/// away. One intent, told which button it was and for which computer and session, so a
/// button pressed on an activity that has since changed cannot act on another session.
///
/// It runs in the Yap app process and Yap stays closed: the control is carried to the
/// computer, the answer comes back, and the activity is redrawn where it was pressed.
///
/// App Store Connect rejects a build (ITMS-90626) when an App Intent's title, description
/// or parameters name a product or feature of the platform's maker, so these say "paired
/// computer". The computer's own name is only ever shown in the activity itself.
struct YapRemoteSessionControlIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Control Paired Computer Session"
    static let description = IntentDescription("Sends a control to the session Yap is running on your paired computer, or hides its Live Activity.")
    static let isDiscoverable: Bool = false
    /// Never brings Yap forward: the result appears where the button was pressed.
    static let openAppWhenRun: Bool = false

    /// `YapRemoteMacActivityButton.rawValue`.
    @Parameter(title: "Control")
    var control: String

    /// The paired computer, by the id this device keeps for the pairing.
    @Parameter(title: "Computer")
    var computer: String

    /// The session the button was drawn for.
    @Parameter(title: "Session")
    var session: String

    init() {}

    init(_ button: YapRemoteMacActivityButton, computer: String, session: String) {
        self.control = button.rawValue
        self.computer = computer
        self.session = session
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let button = YapRemoteMacActivityButton(rawValue: control) else { return .result() }
        await YapLiveActivityActionCenter.shared.performRemote(button, computerID: computer, sessionID: session)
        return .result()
    }
}

// MARK: - Dictation in the Dynamic Island

/// "Quick Dictate": the Action Button, the Dictate control and the Shortcuts action. The first press starts recording in the background with only the Dynamic Island
/// showing; a second press (or Done) cleans the text up, copies it, saves it to history and
/// types it where it is wanted: into the app on screen through Yap Keyboard, or on the
/// paired Mac.
///
/// App Store Connect rejects a build (ITMS-90626) when an App Intent's title or description
/// names an Apple product or feature such as the Mac or the Dynamic Island, so these say
/// "your paired computer" and "a Live Activity".
///
/// Compiled into the widget extension as well, because the control there names it as its
/// action. iOS runs `perform()` in the Yap app process: that is what `LiveActivityIntent`
/// and `AudioRecordingIntent` (below) ask for.
struct YapQuickDictateIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Quick Dictate"
    static let description = IntentDescription(
        "Listens in a Live Activity without opening the app, cleans up what you said, copies it to the clipboard, saves it to history, and pastes it on your paired computer when it's in reach. Run it again to finish.",
        categoryName: "Dictation"
    )
    /// Never brings Yap forward: whatever app is on screen stays there.
    static let openAppWhenRun: Bool = false

    /// Runs in the background, and may ask to come forward if the microphone cannot be
    /// started there.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    /// Returns only once a press has done all it was going to do. For the second press
    /// that includes transcribing, cleaning up and delivering the text: iOS keeps Yap
    /// running for as long as this has not returned, and not a moment longer.
    @MainActor
    func perform() async throws -> some IntentResult {
        let center = YapLiveActivityActionCenter.shared
        let outcome = await center.toggleDictation()
        // A toggle in a process that has only just started has nothing to finish.
        await center.followUp(self, after: outcome, requestedOn: true, kind: YapControlKind.dictate)
        return .result()
    }
}

/// Lets the intent start the microphone while Yap is in the background. iOS keeps the
/// recording going for as long as the Live Activity started in `perform()` is showing.
@available(iOS 18.0, *)
extension YapQuickDictateIntent: AudioRecordingIntent {}

/// What the Dictate control runs: the same dictation, told whether to start or finish
/// so the control can show which of the two it is in.
@available(iOS 18.0, *)
struct YapSetDictationIntent: SetValueIntent, LiveActivityIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Set Dictation"
    static let description = IntentDescription("Starts a dictation in a Live Activity, or finishes the one that is running.")
    static let isDiscoverable: Bool = false
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    /// `true` starts listening; `false` finishes.
    @Parameter(title: "Dictating")
    var value: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        let center = YapLiveActivityActionCenter.shared
        // The value the control asked for goes all the way through: only `true` may
        // bring Yap forward and start a recording there.
        let requestedOn = value
        let outcome = await center.setDictation(active: requestedOn)
        await center.followUp(self, after: outcome, requestedOn: requestedOn, kind: YapControlKind.dictate)
        return .result()
    }
}

/// "Done" on the dictation Live Activity. Like the second press of the Action Button, it
/// returns once the text has been delivered.
struct FinishDictationLiveIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Finish Dictation"
    static let description = IntentDescription("Finishes the dictation Yap is recording and copies the text.")
    static let isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(.finishDictation)
        return .result()
    }
}

/// "Pause" and "Resume" on the dictation Live Activity. Pausing stops adding to the
/// recording without ending the dictation; resuming carries on into the same recording,
/// and Done transcribes all of it together.
struct YapTogglePauseDictationLiveIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause or Resume Dictation"
    static let description = IntentDescription("Pauses the dictation Yap is recording, or carries on with it.")
    static let isDiscoverable: Bool = false
    static let openAppWhenRun: Bool = false

    /// `false` is the "Resume" button. Saying which one was pressed, instead of flipping
    /// whatever the dictation is doing, keeps a double tap from undoing itself.
    @Parameter(title: "Pause", default: true)
    var pauses: Bool

    init() {}

    init(pauses: Bool) {
        self.pauses = pauses
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(pauses ? .pauseDictation : .resumeDictation)
        return .result()
    }
}

/// "Pause" and "Resume" on the meeting Live Activity: nothing said in between is recorded.
struct YapTogglePauseSessionLiveIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause or Resume Meeting Recording"
    static let description = IntentDescription("Pauses the meeting Yap is recording, or carries on with it.")
    static let isDiscoverable: Bool = false
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Pause", default: true)
    var pauses: Bool

    init() {}

    init(pauses: Bool) {
        self.pauses = pauses
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(pauses ? .pauseSession : .resumeSession)
        return .result()
    }
}

/// What the Record Meeting control runs: starts recording a meeting with only the Live
/// Activity showing, or stops and saves the one that is running.
///
/// Like every App Intent here, its title and description must not name a product or
/// feature of the platform's maker (ITMS-90626).
@available(iOS 18.0, *)
struct YapSetMeetingIntent: SetValueIntent, LiveActivityIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Set Meeting Recording"
    static let description = IntentDescription("Starts recording a meeting in a Live Activity, or stops and saves the one that is running.")
    static let isDiscoverable: Bool = false
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    /// `true` starts recording; `false` stops and saves.
    @Parameter(title: "Recording")
    var value: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        let center = YapLiveActivityActionCenter.shared
        let requestedOn = value
        let outcome = await center.setMeeting(active: requestedOn)
        await center.followUp(self, after: outcome, requestedOn: requestedOn, kind: YapControlKind.meeting)
        return .result()
    }
}

// MARK: - Ambient Listening and Meetings from a Control or a Shortcut

/// What the Yap Ambient control runs: turns Ambient Listening on with only the Live
/// Activity showing, or off again.
///
/// Off only ever turns Ambient Listening off. A meeting that is being recorded on top of
/// it keeps the microphone and goes on recording. On while a meeting is being recorded
/// joins the microphone the meeting has: Ambient Listening is what is left once the
/// meeting is stopped.
///
/// Like every App Intent here, its title and description must not name a product or
/// feature of the platform's maker (ITMS-90626).
@available(iOS 18.0, *)
struct YapSetAmbientIntent: SetValueIntent, LiveActivityIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Set Ambient Listening"
    static let description = IntentDescription("Turns Ambient Listening on in a Live Activity, or turns it off again.")
    static let isDiscoverable: Bool = false
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    /// `true` starts listening; `false` stops.
    @Parameter(title: "Listening")
    var value: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        let center = YapLiveActivityActionCenter.shared
        // Only `true` may bring Yap forward and start anything there.
        let requestedOn = value
        let outcome = await center.runAmbient(requestedOn ? .start : .stop)
        await center.followUp(self, after: outcome, requestedOn: requestedOn, kind: YapControlKind.ambient)
        return .result()
    }
}

/// What the Ghost Mode control runs: asks the Yap devices nearby not to record, for an hour, or no
/// longer. A `LiveActivityIntent` so that iOS runs it in the app, which has what it takes. It never
/// starts a recording, and opens the app only when the user has yet to be asked about Bluetooth.
@available(iOS 18.0, *)
struct YapSetGhostIntent: SetValueIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Ghost Mode"
    static let description = IntentDescription("Asks nearby devices with Yap not to record, or no longer.")
    static let isDiscoverable: Bool = false
    static let openAppWhenRun: Bool = false

    @Parameter(title: "On")
    var value: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.setGhost(value, for: self)
        return .result()
    }
}

/// What a shortcut does to Ambient Listening or to a meeting recording.
enum YapToggleActionOption: String, AppEnum {
    case toggle
    case start
    case stop

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Action"
    static let caseDisplayRepresentations: [YapToggleActionOption: DisplayRepresentation] = [
        .toggle: "Toggle",
        .start: "Start",
        .stop: "Stop"
    ]

    /// The same choice in YapCore, where what it does is decided and unit tested.
    var sessionAction: YapSessionToggleAction {
        switch self {
        case .toggle: return .toggle
        case .start: return .start
        case .stop: return .stop
        }
    }
}

/// "Ambient Listening": the Shortcuts action, and so anything a shortcut can be put on.
/// Its Action parameter says Toggle, Start or Stop. Turns Ambient Listening on in the background with only its Live Activity
/// showing, or off again; Yap stays closed.
///
/// Stop (and a toggle that stops) only ever ends Ambient Listening, never a meeting that
/// is being recorded on top of it.
///
/// Compiled into the widget extension along with everything else in this file. iOS runs
/// `perform()` in the Yap app process: that is what `LiveActivityIntent` and
/// `AudioRecordingIntent` (below) ask for.
struct YapToggleAmbientIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Ambient Listening"
    static let description = IntentDescription(
        "Starts, stops, or toggles Ambient Listening in the background with a Live Activity.",
        categoryName: "Ambient"
    )
    static let isDiscoverable: Bool = true
    /// Never brings Yap forward: whatever app is on screen stays there.
    static let openAppWhenRun: Bool = false

    /// Runs in the background, and may ask to come forward if the microphone cannot be
    /// started there.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    @Parameter(title: "Action", default: .toggle)
    var action: YapToggleActionOption

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$action) Ambient Listening")
    }

    init() {}

    init(action: YapToggleActionOption) {
        self.action = action
    }

    /// Returns once Ambient Listening and its Live Activity are up, or once it is off.
    @MainActor
    func perform() async throws -> some IntentResult {
        let center = YapLiveActivityActionCenter.shared
        let requested = action.sessionAction
        let outcome = await center.runAmbient(requested)
        // In a process that has only just started nothing is running: a toggle there
        // means start, and a stop never starts anything.
        await center.followUp(
            self,
            after: outcome,
            requestedOn: requested.wantsActiveFromCold,
            kind: YapControlKind.ambient
        )
        return .result()
    }
}

/// Lets the intent start the microphone while Yap is in the background. iOS keeps it
/// going for as long as the Live Activity started in `perform()` is showing.
@available(iOS 18.0, *)
extension YapToggleAmbientIntent: AudioRecordingIntent {}

/// "Record Meeting": the Shortcuts action for a meeting recording. Its Action parameter
/// says Toggle, Start or Stop. Starts one in
/// the background with only its Live Activity showing, or stops and saves the one that is
/// running; Yap stays closed.
///
/// Started while Ambient Listening is on, the meeting is recorded on the microphone
/// Ambient already has, exactly like "Meeting" on the Ambient Live Activity
/// (`YapStartMeetingLiveIntent`). Stopping it leaves Ambient Listening on.
struct YapToggleMeetingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Record Meeting"
    static let description = IntentDescription(
        "Starts, stops, or toggles meeting recording and notes in the background with a Live Activity.",
        categoryName: "Meetings"
    )
    static let isDiscoverable: Bool = true
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    @Parameter(title: "Action", default: .toggle)
    var action: YapToggleActionOption

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$action) Meeting Recording")
    }

    init() {}

    init(action: YapToggleActionOption) {
        self.action = action
    }

    /// Returns once the meeting is being recorded, or once it has been stopped and saved:
    /// iOS keeps Yap awake for exactly as long as this has not returned.
    @MainActor
    func perform() async throws -> some IntentResult {
        let center = YapLiveActivityActionCenter.shared
        let requested = action.sessionAction
        let outcome = await center.runMeeting(requested)
        await center.followUp(
            self,
            after: outcome,
            requestedOn: requested.wantsActiveFromCold,
            kind: YapControlKind.meeting
        )
        return .result()
    }
}

/// Keeps the recording going in the background while its Live Activity is showing.
@available(iOS 18.0, *)
extension YapToggleMeetingIntent: AudioRecordingIntent {}

/// "Cancel" on the dictation Live Activity: nothing is kept.
struct CancelDictationLiveIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Cancel Dictation"
    static let description = IntentDescription("Stops the dictation Yap is recording and discards it.")
    static let isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await YapLiveActivityActionCenter.shared.perform(.cancelDictation)
        return .result()
    }
}
