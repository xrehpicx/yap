import Combine
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit
import YapCore
import YapMesh
import YapSearch
import YapTelemetry

/// The tabs, in tab bar order: Meetings, Ambient, Chats, Vibes, Settings. Yap opens on
/// Meetings. Dictation, which used to be a tab of its own (raw value `0`), is the second
/// half of the Meetings tab (`YapMeetingsSegment.dictation`). The keyboard's page, which
/// used to be a tab too (raw value `2`), is in Settings (`YapSettingsRoute.keyboard`).
enum YapTab: Int, Hashable, CaseIterable {
    case meetings = 0
    case ambient = 1
    /// Makima, and the people of somebody with a Yapper ID (`YapChatsModel.hasIdentity`).
    case chats = 5
    case vibes = 4
    case settings = 3
}

/// The two halves of the Meetings tab, switched between at its top.
enum YapMeetingsSegment: String, Hashable, CaseIterable {
    case meetings = "Meetings"
    case dictation = "Dictation"
}

/// A page of the Meetings tab, pushed on `YapAppModel.meetingsNavigation`.
enum YapMeetingsRoute: Hashable {
    /// The workspace of the meeting being recorded.
    case live
    /// The meeting with contacts that goes on (`YapTableView`).
    case together
    /// One of those that are over, by its id.
    case togetherRecord(UUID)
    /// One meeting, by its id in the library.
    case meeting(String)
    /// The wall of notes, opened from Dictation or by `yap://notes`.
    case notes
    /// One note, over the wall.
    case note(UUID)
    /// One meeting, open at one line of its transcript.
    case meetingTurn(String, UUID)
    /// Contacts: the user's own card, the people whose card they have, and the way to the voices.
    case people
    /// People & Voices: everybody Yap has heard, Quick Sort, Sync History and Remember Voices.
    case voices
    /// One person, by their id there.
    case person(String)
    /// One contact, by their Yapper ID.
    case contact(String)
    case syncHistory

    /// A page of Dictation's, and not of the meetings.
    var isNotes: Bool {
        switch self {
        case .notes, .note: return true
        case .live, .together, .togetherRecord, .meeting, .meetingTurn, .people, .voices, .person, .contact, .syncHistory: return false
        }
    }
}

/// A row of the Ambient timeline, by the day it is on and its id there.
struct YapLinkedMoment: Equatable {
    var day: String
    var itemID: String
}

/// A page of Settings that can be opened from outside it: by a link
/// (`yap://settings/keyboard`), or by a button on another tab.
enum YapSettingsRoute: String, Hashable, CaseIterable {
    case ambient
    case dictation
    case keyboard
    /// The full-screen keyboard to try out. Reached through `keyboard`.
    case keyboardSandbox = "keyboard-sandbox"
    /// The keyboard's themes. Reached through `keyboard`.
    case keyboardThemes = "keyboard-themes"
    /// Saved stickers & iOS sticker importer for Yap Keyboard. Reached through `keyboard`.
    case keyboardStickers = "keyboard-stickers"
    /// Silent & Fast Typing. Reached through `keyboard`.
    case silentTyping = "silent-typing"
    case vibes
    case macSync = "mac-sync"
    case compute
    case models
    case shortcuts
    case privacy
    /// What Privacy Lock does, and what it lets through. Reached through `privacy`.
    case privacyLock = "privacy-lock"
    case sounds
    /// The camera's themes.
    case camera
    /// My Yapper ID, contacts and teams.
    case yapperID = "yapper-id"

    /// The pages on the way to this one, ending with it.
    var path: [YapSettingsRoute] {
        switch self {
        case .keyboardSandbox, .keyboardThemes: return [.keyboard, self]
        case .keyboardStickers: return [.keyboard, self]
        case .silentTyping: return [.keyboard, self]
        case .privacyLock: return [.privacy, self]
        default: return [self]
        }
    }

    /// `yap://settings/<name>`. A few other spellings are taken too.
    init?(linkName: String) {
        switch linkName.lowercased() {
        case "meetings", "ambient-meetings": self = .ambient
        case "dictate": self = .dictation
        case "sandbox", "keyboard_sandbox": self = .keyboardSandbox
        case "themes", "keyboard_themes", "keyboard-theme": self = .keyboardThemes
        case "stickers", "keyboard_stickers", "import-stickers": self = .keyboardStickers
        case "silent", "silent_typing", "shorthand": self = .silentTyping
        case "sync", "macsync", "mac_sync": self = .macSync
        case "speech-models", "storage": self = .models
        case "widgets", "controls", "action-button": self = .shortcuts
        case "sound-effects", "sound-pack": self = .sounds
        case "camera-theme", "camera-themes": self = .camera
        case "yapper", "contacts": self = .yapperID
        default:
            guard let route = YapSettingsRoute(rawValue: linkName.lowercased()) else { return nil }
            self = route
        }
    }
}

/// The Action Button "Dictate & Copy" sheet.
enum YapQuickDictateState: Equatable {
    case listening
    case formatting
    case copied(String)
    case nothingHeard
    case failed(String)
}

/// Where an Action Button dictation ended up, shown under the copied text.
enum YapQuickDelivery: Equatable {
    /// Waiting (at most 1.2 s) to hear whether the paired Mac pasted it.
    case sendingToMac
    case done(YapPasteFeedback)

    static let clipboardOnly = YapQuickDelivery.done(YapPasteFeedback(outcome: nil))
}

/// Central app state and the host side of the keyboard voice bridge
/// (`yap://dictate`, Darwin notifications and the App Group heartbeat).
@MainActor
final class YapAppModel: ObservableObject {
    /// The one model of the running app. Created when the process launches, so an App
    /// Intent that starts Yap in the background, with no window, finds it ready.
    static let shared = YapAppModel()

    @Published var selectedTab: YapTab = .meetings
    /// Which half of the Meetings tab is showing.
    @Published var meetingsSegment: YapMeetingsSegment = .meetings
    /// What is pushed in the Meetings tab. Kept here, like `settingsPath`, so a link can
    /// replace it: a link to the tab itself leaves no meeting's page from before on top
    /// of it (`showMeetingsTab`).
    @Published var meetingsNavigation = YapTabNavigation<YapMeetingsRoute>()
    /// What is pushed in the Ambient tab. A link to that tab empties it (`showAmbientTab`).
    @Published var ambientNavigation = YapTabNavigation<VibeRoute>()
    /// What is pushed in the Chats tab. Emptied by Privacy Lock.
    @Published var chatsNavigation = YapTabNavigation<YapChatsRoute>()
    /// The action items ticked off, and titles and notes given to meetings from the Mac.
    @Published private(set) var meetingAnnotations = YapMeetingAnnotations()
    /// Meetings a paired Mac would have sent, for looking at the library with. Only ever
    /// filled by a Debug build's "Load Sample" menu.
    @Published private(set) var sampleMacMeetings: [YapVibesMeeting] = []
    /// What is pushed in the Settings tab, the page on screen last.
    @Published var settingsPath: [YapSettingsRoute] = []
    /// A QR code of `yap server pair` was opened: Compute & Streaming shows what it says.
    @Published var serverPairing: YapServerPairingLink?
    @Published var history: [YapDictationItem] = []
    @Published var turns: [YapTranscriptTurn] = []
    @Published var meetings: [YapMeetingSession] = []
    @Published var settings: YapSettings = YapSettings()

    // Live Dictation State
    @Published var isDictating: Bool = false {
        didSet {
            if oldValue != isDictating {
                dictationOwnershipChanged()
            }
        }
    }
    /// What happens within a dictation, as it happens. `isDictating` stays on until the
    /// recording has been read, long after it ended.
    enum DictationMoment {
        case heardSpeech, recordingEnded
    }
    let dictationMoments = PassthroughSubject<DictationMoment, Never>()
    @Published var livePartialText: String = ""
    @Published var currentRawText: String = ""
    @Published var currentFormattedText: String = ""
    @Published var audioLevel: Double = 0
    @Published var dictationStatusBanner: String? = nil
    /// The words are in and are being cleaned up: the formatting models, then the polish.
    @Published private(set) var isPolishingDictation: Bool = false
    @Published private(set) var activeDictationSource: YapDictationSource = .app
    @Published private(set) var activeTrigger: YapDictationTrigger = .tap

    // Ambient & Meeting State
    @Published var isAmbientListening: Bool = false
    @Published var activeMeeting: YapMeetingSession? = nil
    /// Why Ambient Listening or a meeting could not take in the microphone.
    @Published var ambientStatusMessage: String? = nil

    // Quick Catch-Up State
    @Published var selectedCatchUpWindow: YapCatchUpWindow = .tenMinutes
    @Published var catchUpSummary: YapCatchUpSummary
    /// What the sheet shows are quotes, and a written summary is on its way.
    @Published private(set) var isImprovingCatchUp = false
    @Published var isShowingCatchUpSheet: Bool = false {
        didSet {
            guard isShowingCatchUpSheet != oldValue else { return }
            if isShowingCatchUpSheet {
                // A language model writes a summary, here or on the paired Mac that is
                // listening, only now that somebody is looking.
                refreshCatchUp()
            } else {
                catchUpMacOverride = nil
                // The next time it is opened, the Mac is asked afresh.
                macCatchUpShown = nil
                // Closed: back to this iPhone's own quotes, which cost nothing to keep.
                isImprovingCatchUp = false
                refreshCatchUp()
            }
        }
    }

    // Keyboard Voice Bridge State
    @Published var keyboardSession: YapKeyboardSessionState = YapKeyboardSessionState()
    /// End of the keep-warm window; `nil` while the bridge is off.
    @Published private(set) var bridgeWarmUntil: Date?
    /// Yap was opened by the keyboard and the user should head back to their app.
    @Published var showsReturnToAppHint: Bool = false
    /// The switch is on and the microphone is still coming up.
    @Published private(set) var isVoiceBridgeStarting: Bool = false
    /// Why the voice bridge could not be turned on, shown under its switch.
    @Published var voiceBridgeMessage: String? = nil
    /// Whether Yap Keyboard has been added and given Full Access.
    @Published private(set) var keyboardSetup: YapKeyboardSetupState = .notAdded
    /// Yap Keyboard's own settings, as they are in the shared store.
    @Published private(set) var keyboardPreferences: YapKeyboardPreferences = .default

    // A Paired Mac's Live Session
    /// What a paired Mac says it is listening to or recording right now; `nil` when none
    /// is. Kept up to date by `remoteMac`, which asks the Macs (`YapRemoteMacSessionService`).
    @Published private(set) var remoteMacSession: YapRemoteMacSession? = nil
    /// How that session stands with its Live Activity: shown, sent away, or switched off.
    @Published private(set) var remoteMacMirrorState: YapRemoteMacMirrorState? = nil
    /// The button of the Mac's card that is on its way to the Mac, so it is not sent twice.
    @Published private(set) var remoteMacPendingButton: YapRemoteMacActivityButton? = nil
    /// How every paired Mac stands: listening, recording, in standby or out of reach.
    @Published private(set) var pairedMacStatuses: [YapPairedMacLiveStatus] = []
    /// The device the Ambient deck shows and controls. Yap opens on this iPhone.
    @Published private(set) var ambientDeckDevice: YapAmbientDeckDevice = .thisDevice
    /// The deck's control that is on its way to a Mac, so it is not sent twice.
    @Published private(set) var pendingDeckAction: YapRemoteMacActionKind? = nil
    /// The Mac whose Catch-Up the sheet was opened for, from that Mac's card.
    private var catchUpMacOverride: UUID?
    /// Whose conversation `catchUpSummary` is of.
    private var shownCatchUpSource: YapCatchUpSource = .thisDevice
    /// The Mac that is being asked for Catch-Up right now, for which window, and the
    /// ticket its answer is good for. It is not asked the same thing twice at once.
    private var macCatchUpRequest: (macID: UUID, window: YapCatchUpWindow, ticket: Int)?
    /// The Mac whose Catch-Up the sheet is showing, for which window, and since when.
    private var macCatchUpShown: (macID: UUID, window: YapCatchUpWindow, at: Date)?
    /// A Mac's Catch-Up is kept this long before that Mac is asked to write another: a
    /// sync, or a setting saved while the sheet is open, is not a reason to.
    private static let macCatchUpFreshFor: TimeInterval = 30
    /// When this iPhone's own was last written, and how long that is left alone.
    private var lastCatchUpRefresh = Date.distantPast
    private static let catchUpRereadAfter: TimeInterval = 30
    private var catchUpReread: Task<Void, Never>?
    /// The summary a model is writing now, and what of.
    private var catchUpWriting: (window: YapCatchUpWindow, turns: [YapTranscriptTurn], ticket: Int, task: Task<Void, Never>)?
    private lazy var catchUpUsesApple = store.loadSettings().useAppleIntelligence
    #if DEBUG
    /// "Show Sample Mac Session" is on: the card shows a made-up session, with no Mac
    /// behind it and no buttons.
    private var isShowingSampleMacSession = false
    #endif
    /// The paired Mac that Ambient Listening and meetings are being streamed to instead of
    /// being processed on this iPhone; `nil` while this iPhone does the work.
    @Published private(set) var ambientStreamingMacName: String? = nil

    // Action Button Quick Dictate
    @Published var quickDictate: YapQuickDictateState? = nil
    @Published private(set) var quickDelivery: YapQuickDelivery = .clipboardOnly
    /// The Action Button dictation running in the Dynamic Island, without Yap on screen.
    @Published private(set) var islandDictation: YapIslandDictation? = nil
    /// Seconds until a quiet Action Button dictation finishes by itself, for its last few
    /// seconds. `nil` the rest of the time.
    @Published private(set) var finishCountdown: Int? = nil
    /// Pause was pressed on the meeting recording.
    @Published private(set) var isMeetingPaused: Bool = false
    /// It was paused by a squeeze of an AirPods stem, which to whoever squeezed is a mute.
    @Published private(set) var isMeetingMicMuted: Bool = false
    /// Flip to Pause: the iPhone was turned face down, and Ambient Listening is paused for it,
    /// or will be once the meeting on top of it is over.
    @Published private(set) var isAmbientFlipPaused = false
    private lazy var flipToPause = YapFlipToPause(situation: { [weak self] in
        YapFlipPause.Situation(
            isEnabled: self?.settings.flipToPauseAmbient == true,
            isAmbientListening: self?.isAmbientListening == true,
            isMeetingActive: self?.activeMeeting != nil,
            isPrivacyLocked: self?.settings.privacyLockEnabled != false
        )
    })
    private var flipObservation: AnyCancellable?
    /// Ambient Listening is on and nothing is being heard: iOS took the microphone, the iPhone
    /// lies face down, or somebody nearby is in Ghost Mode. A meeting is never paused by the second.
    var isAmbientPaused: Bool {
        speechService.isAmbientCapturePaused || isGhostPaused || (isAmbientFlipPaused && activeMeeting == nil)
    }
    /// Somebody nearby is in Ghost Mode, and neither Ambient Listening nor a meeting records.
    /// Only for the screen: what is saved and sent says "paused", as for the Pause button.
    @Published private(set) var isGhostPaused = false
    /// Nothing said is taken into the meeting, whoever paused it.
    var isMeetingHeld: Bool { isMeetingPaused || isGhostPaused }
    private(set) lazy var ghost = YapGhostService(
        store: store, keyring: { [weak self] in self?.sync.ghostKeyring() ?? YapGhostKeyring(roots: []) }, capture: self)
    private var ghostObservation: AnyCancellable?
    private var ghostWatching: AnyCancellable?
    private let meetingStem = YapMeetingStem()
    /// `setMeetingPaused` is being called for a squeeze, and not for the Pause button.
    private var isAnsweringStem = false
    private var stemSettingObservation: AnyCancellable?
    private var stemLockObservation: AnyCancellable?
    /// The meeting that was just stopped, while its speakers are gone over once more: its
    /// page says "Identifying speakers…" until this is `nil` again.
    @Published private(set) var identifyingSpeakersMeetingID: UUID? = nil

    // Marked Moments (Ambient & Meetings)
    @Published private(set) var bookmarks: [YapMomentBookmark] = []
    /// When nothing was recorded, and why, for the timelines (`YapAmbientInterlude`).
    @Published private(set) var timelineGaps: [YapTimelineGapSpan] = []
    /// Sound-alikes learned on the Mac and synced here, without the forgotten ones.
    @Published private(set) var learnedCorrections: [YapLearnedCorrection] = []

    // Keyboard Sandbox
    @Published var sandboxLastResult: String? = nil

    // Widgets
    /// The place a widget's link asked for, until the tab that shows it has taken it.
    @Published var widgetDestination: YapWidgetLink.Destination? = nil
    /// The place in a meeting a card of Makima's leads to, until the page that shows it has taken it.
    @Published var tapeDestination: YapMakimaSource? = nil
    /// The place in a meeting a link asked for, until that meeting's page has taken it.
    @Published var linkedPlace: YapSpotlightLink.Destination? = nil
    /// The row of the Ambient timeline a link asked for, until the tab has taken it.
    @Published var linkedMoment: YapLinkedMoment? = nil

    // Search
    /// The search of everything is up.
    @Published var isShowingGlobalSearch = false
    /// Nothing may be searched: Privacy Lock is on, or there is no telling.
    @Published private(set) var isSearchLocked = true
    /// What the Ambient tab is to show, until it has taken it.
    @Published var ambientReveal: YapAmbientReveal?
    /// What was found and is shown once the search sheet is gone.
    var pendingSearchHit: YapSearchHit?

    let store: YapSharedStore
    let formatter = YapTextFormatter()
    /// Catch-Up reads the text of recent whiteboard and slide photos along with the turns.
    let recapEngine = YapQuickRecapEngine(
        models: [YapCatchUpAppleEngine(
            isWanted: { YapSharedStore.shared.loadSettings().useAppleIntelligence },
            // None while Privacy Lock is on, and taken back once it was, also if it is off again.
            pass: {
                let before = YapSharedStore.shared.loadSettings()
                guard !before.privacyLockEnabled else { return nil }
                return {
                    let now = YapSharedStore.shared.loadSettings()
                    return !now.privacyLockEnabled && now.privacyLockGeneration == before.privacyLockGeneration
                }
            }
        )],
        // Not the ones that were deleted and can still be brought back.
        visualMomentSource: { YapVisualCaptureService.deletions.visible { YapSharedStore.shared.loadVisualMoments() } }
    )
    let speechService = YapSpeechService()
    let sync: YapSyncManager
    let modelStorage: YapModelStorageManager
    let liveActivity = YapLiveActivityManager()
    /// Follows the sessions the paired Macs are running, keeps their Live Activity (which
    /// is separate from this iPhone's own) and carries their controls to them.
    let remoteMac: YapRemoteMacSessionService
    let notifier = YapLocalNotifier.shared
    /// What the Vibes tab shows; follows this model and `sync`.
    let vibes = YapVibesModel()
    /// What the Meetings and Ambient tabs list; follows this model and `vibes`.
    let library = YapEditorialLibraryModel()
    /// Search over all of it; follows this model, `library`, `people` and `notes`.
    let search: YapGlobalSearchModel
    /// The notes, for the pages under Dictation. On this iPhone only.
    let notes: YapNotesModel
    private let moodAnalyzer = YapMoodAnalyzer()
    /// Remembers when each Ambient Alert rule last fired.
    private var alertEngine = YapAmbientAlertEngine()

    /// The dictation, or the meeting, being recorded began with a sound, so it ends with one.
    private var dictationStartWasHeard = false
    private var meetingStartWasHeard = false

    private struct DictationContext {
        let id = UUID()
        var source: YapDictationSource
        var requestId: UUID?
        var trigger: YapDictationTrigger
        var startedAt: Date
        var isSandbox: Bool
        var onSandboxResult: ((String) -> Void)?
        /// Shown in the Dynamic Island instead of in Yap.
        var isIsland: Bool = false
        /// The note it is spoken into. Its words go there and nowhere else.
        var note: YapNoteDictation?
        /// The same, asked for on Yap Keyboard's note card: the words go in when they are done.
        var keyboardNote: YapNoteSpeech?
        /// It is a Murmur: its words go here and nowhere else. `nil` when there will be none.
        var onMurmur: (@MainActor (String?) -> Void)?
        /// When the microphone closed; `nil` while it is recording.
        var endedAt: Date?
        /// Started in Yap, which was then left for another app: Yap Keyboard can finish it there.
        var isHandedToKeyboard = false

        /// `text` as it is typed, copied or sent. History keeps it as it was said.
        func textForDelivery(_ text: String) -> String {
            YapRelativeDateResolver.textForDelivery(text, startedAt: startedAt, endedAt: endedAt)
        }
    }

    /// A dictation whose words are in and are being cleaned up.
    private struct FinishingDictation {
        var id: UUID
        var context: DictationContext
        /// The work cleaning it up.
        var task: Task<Void, Never>
        /// What the recognizer heard, and how long it was. Kept so that a clean-up that
        /// does not finish in time costs the polish, never the words.
        var rawText: String
        var usedEngine: YapSpeechEngine
        var recordedSeconds: TimeInterval
    }

    /// A meeting that has been stopped and is being saved: what its Live Activity shows
    /// for the moment that takes.
    private struct FinishingMeeting {
        /// The meeting's own id. Its save answers for this meeting and no other.
        var id: UUID { meeting.id }
        var meeting: YapMeetingSession
        /// The meeting's clock, stopped where the recording ended.
        var clock: YapRecordingClock?
        var waveform: YapWaveformBars
    }

    /// Everything the Live Activity's Catch-Up depends on. It is worked out again only
    /// when one of these changes, not on every audio level the model publishes.
    private struct LiveCatchUpKey: Equatable {
        var turnCount: Int
        var latestTurn: UUID?
        var window: YapCatchUpWindow
        var privacyLockEnabled: Bool
        /// Turns drop out of the window as time passes, even when nobody speaks.
        var minute: Int
        /// A photo's text is part of the summary.
        var visualRevision: Int
    }

    private var context: DictationContext?
    /// The dictation whose text is still going through the pipeline, and the work doing it.
    private var finishing: FinishingDictation?
    /// All those for Yap Keyboard's note card that are being cleaned up. `finishing` only knows the
    /// last dictation, and Privacy Lock calls off every one of these.
    private var keyboardNoteTasks: [UUID: Task<Void, Never>] = [:]
    /// A dictation that was cancelled on the keyboard a moment ago, for Undo there.
    private struct CancelledDictation {
        var take: YapCancelledTake
        var context: DictationContext
        var recording: YapCancelledRecording
        /// Leave to write it, from before Privacy Lock could come on.
        var speech: YapNoteSpeech
    }
    private var cancelledDictation: CancelledDictation?
    private var cancelledExpiry: Task<Void, Never>?
    private var cancelledHold: YapBackgroundHold?
    /// The draft of a dictation that is going on in Yap after "Continue in Yap" (`YapContinuedDraftView`).
    @Published private(set) var continuedDraft: UUID?
    /// Those that Raise to Talk started. Kept here and not on the Dictation page, which may be
    /// gone before their words are in.
    private var raisedDictations = YapRaisedDictations()
    /// What the keyboard is told while it waits for a dictation that was stopped, and what keeps
    /// Yap awake until it is done.
    private var keyboardProgress: YapKeyboardProgress?
    private var progressTask: Task<Void, Never>?
    private var progressHold: YapBackgroundHold?
    private var ambientDemoTask: Task<Void, Never>?
    private var bridgeTimer: Timer?
    private var observerTokens: [(UUID, YapDarwinNotification)] = []
    private var lastSessionWrite = Date.distantPast
    private var speechObservation: AnyCancellable?
    private var liveActivityObservation: AnyCancellable?
    /// Whether the Ambient or Meeting activity shows its latest line or Quick Catch-Up.
    private var liveActivityPresentation = YapLiveActivityPresentation()
    /// The Catch-Up the activity is showing, and what it was worked out from.
    private var liveActivityCatchUp: (key: LiveCatchUpKey, value: YapLiveActivityCatchUp)?
    private var quickPasteTask: Task<Void, Never>?
    private var islandEndTask: Task<Void, Never>?
    /// Settings that could not be saved yet: see `retrySettingsSave`.
    private var settingsSaveRetry: Task<Void, Never>?
    /// The settings as they were last read or saved: what is different in `settings` was
    /// changed here since.
    private var storedSettings: YapSettingsBaseline
    /// The user turned Privacy Lock off, and that is not saved yet. Every save says so until it is:
    /// without it the store keeps the lock on.
    private var unlockWaitsToBeSaved = false
    private var islandCaptureStarted = false
    /// The microphone could not be started for the Dynamic Island dictation in progress.
    private var islandStartFailed = false
    /// A Dynamic Island dictation that has been asked for and is not recording yet. It
    /// counts as running from the press that asked for it, so a second On does not start
    /// another one and Off calls it off.
    private var islandStart = YapIslandStartGate()
    /// What the Yap Dictate, Yap Meeting and Yap Ambient controls were last told, and when.
    private var dictationControl = YapControlActivityPublisher()
    private var meetingControl = YapControlActivityPublisher()
    private var ambientControl = YapControlActivityPublisher()
    /// Writes the Yap Dictate control's flag again while a dictation is recording or paused.
    private var dictationHeartbeat: Timer?
    /// Writes the Yap Ambient control's flag again while Ambient Listening is on.
    private var ambientHeartbeat: Timer?
    private var islandBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// How long the Dynamic Island dictation has recorded, and how long it was paused.
    private var islandClock: YapRecordingClock?
    /// The dictation's waveform strip, built from the microphone's level.
    private var islandWaveform = YapWaveformMeter()
    private var meetingClock: YapRecordingClock?
    private var meetingWaveform = YapWaveformMeter()
    private var meetingLevelTimer: Timer?
    /// The meeting that was just stopped, while its last words are still on their way.
    private var finishingMeeting: FinishingMeeting?
    /// Saves that meeting once they are in. An intent that stopped it waits on this.
    private var meetingStopTask: Task<Void, Never>?
    /// Who is who in each meeting being recorded or saved: what every utterance sounded
    /// like, and which speaker that makes it. In memory only, and thrown away the moment
    /// the meeting is saved or deleted.
    private var speakerSessions: [UUID: YapMeetingSpeakerSession] = [:]
    /// Who is speaking in Ambient Listening. In memory only.
    private var ambientSpeakers = YapAmbientSpeakerSession()
    /// People & Voices, Quick Sort and Sync History.
    let people: YapPeopleModel
    /// My Yapper ID, and the lock it asks from any thread.
    let yapper: YapperModel
    let yapperLock: YapYapperLock
    /// Keeps it the same on the paired Macs.
    let yapperSync: YapperAutoSync
    /// The setup of a Yapper ID is open: one sheet, whichever page asked for it.
    @Published var isSettingUpYapperID = false
    /// What the setup asked for on its way out, done once its sheet is gone.
    var afterYapperSetup: (() -> Void)?
    /// Holds the people of People & Voices to what the contact book says of them.
    var yapperLinks: AnyCancellable?
    /// Chats with devices nearby. Opens nothing before somebody comes to the tab, or has left Nearby on.
    private(set) lazy var chats = YapChatsModel(app: self)
    /// Spaces, their Dimensions and the table. Nothing is looked for before somebody opens them.
    private(set) lazy var spaces = YapSpacesModel(app: self)
    /// This iPhone takes down what its owner says at a table.
    @Published var isAtTable = false
    /// The meetings a title is being worked out for.
    @Published private(set) var namingMeetingIDs: Set<UUID> = []
    /// Meetings Yap has tried to name by itself since it was opened. Once each.
    private var nameAttempts: Set<UUID> = []
    /// The work on those titles, to be called off when somebody types one.
    private var namingTasks: [UUID: Task<Bool, Never>] = [:]
    /// The requests to a paired Mac for a title, to be called off when Privacy Lock comes on.
    private var macTitleRequests: [UUID: Task<String?, Never>] = [:]
    #if targetEnvironment(simulator)
    private var simulatedMeetingTicks = 0
    #endif
    private var ambientStartedAt: Date?
    /// Notices when a meeting or Ambient Listening stops taking audio in, and why.
    private var gapRecorder = YapTimelineGapRecorder()
    /// "Auto-Start on App Open": one look per launch.
    private var ambientAutoStart = YapAmbientAutoStart()
    /// The session that just ended, so its last words still land in it.
    private var ambientEndedAt: Date?
    private var bridgeStartedAt: Date?
    private var bridgeTicks = 0
    /// Numbers Catch-Up summaries, so one that comes back after Privacy Lock was switched
    /// on, or the window changed, is dropped.
    private var summaryTickets = YapSummaryTickets()
    /// Privacy Lock with a memory: what a model or a Mac was asked for before the lock came on is
    /// not used after it went off again. An iPhone has no vault.
    let privacyShutter = YapPrivacyShutter(isVaultLocked: false)
    /// What the widgets show that the sync manager and the camera keep: the Vibes, where
    /// voice is processed, the paired computers and the photos.
    private var widgetObservations = Set<AnyCancellable>()
    /// The paired computers the widgets were last drawn with.
    private var widgetComputerIDs: Set<UUID> = []
    /// Whether the widgets were last told the keyboard voice bridge is warm.
    private var widgetBridgeIsWarm = false
    /// What Yap is doing, for the resource monitor to name its samples with.
    private var resourceActivityObservation: AnyCancellable?
    /// The microphone is being brought back after Yap came forward (`reviveMicrophoneIfLost`).
    private var isRevivingMicrophone = false
    /// Makes one reload of a burst of `storeUpdated` notices.
    private let storeNotices = YapBurstCoalescer()

    init(store: YapSharedStore = .shared) {
        self.store = store
        let people = YapPeopleModel(store: store, isLocked: store.loadSettings().privacyLockEnabled)
        self.people = people
        let yapperLock = YapYapperLock(store: store)
        self.yapperLock = yapperLock
        let yapper = YapperModel.app(lock: yapperLock)
        self.yapper = yapper
        self.yapperSync = .app(yapper, lock: yapperLock)
        self.search = YapGlobalSearchModel(store: store)
        let sync = YapSyncManager(store: store, versions: .standard)
        sync.journal = people.journal
        self.sync = sync
        self.remoteMac = YapRemoteMacSessionService(store: store, api: sync.remoteAPI)
        self.modelStorage = YapModelStorageManager(speech: speechService, tasks: .shared)
        let loadedSettings = store.loadSettings()
        let loadedTurns = store.loadTurns()
        self.notes = YapNotesModel(store: store, isPrivacyLocked: loadedSettings.privacyLockEnabled)
        self.settings = loadedSettings
        self.storedSettings = YapSettingsBaseline(loadedSettings)
        self.history = store.loadHistory()
        self.turns = loadedTurns
        self.meetings = store.loadMeetings()
        self.bookmarks = store.loadBookmarks()
        self.timelineGaps = store.loadTimelineGaps()
        self.meetingAnnotations = store.loadMeetingAnnotations()
        self.learnedCorrections = store.loadActiveLearnedCorrections()
        self.keyboardPreferences = store.loadKeyboardPreferences()
        self.selectedCatchUpWindow = loadedSettings.defaultCatchUpWindow
        self.catchUpSummary = recapEngine.summarize(
            turns: loadedTurns,
            window: loadedSettings.defaultCatchUpWindow,
            privacyLockEnabled: loadedSettings.privacyLockEnabled
        )
        YapMeetingPlaybackGate.shared.setLocked(loadedSettings.privacyLockEnabled)
        privacyShutter.setPrivacyLocked(loadedSettings.privacyLockEnabled)
        speechService.setPrivacyLocked(loadedSettings.privacyLockEnabled)
        YapOfflineTranslationService.shared.setPrivacyLocked(loadedSettings.privacyLockEnabled)
        sync.setPrivacyLocked(loadedSettings.privacyLockEnabled)
        yapperLock.say(loadedSettings.privacyLockEnabled)
        yapper.setLocked(yapperLock.isLocked)

        // A fresh launch is never a warm bridge, whatever an earlier process left behind.
        store.clearBridgeStatus()
        store.clearPendingKeyboardCommand()
        var session = store.loadKeyboardSession()
        if session.status == .listening || session.status == .connecting || session.status == .processing {
            session.status = .idle
            session.partialText = ""
            store.saveKeyboardSession(session)
        }
        self.keyboardSession = session

        // Views read engine and model status through this object, so republish its changes.
        speechObservation = speechService.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        speechService.onEngineLost = { [weak self] in
            self?.bridgeDidCool()
        }
        // A squeeze of an AirPods stem mutes the meeting, or marks the moment. A dictation
        // during a muted meeting is heard all the same. Off by default, and followed from here
        // on: switched in Settings during a meeting, it takes effect in that meeting. While
        // Privacy Lock is on, the meeting is neither paused, resumed nor marked by one.
        meetingStem.onPauseChange = { [weak self] paused in
            guard let self, !self.settings.privacyLockEnabled else { return }
            self.isAnsweringStem = true
            defer { self.isAnsweringStem = false }
            self.setMeetingPaused(paused)
        }
        meetingStem.onMark = { [weak self] in
            guard let self, !self.settings.privacyLockEnabled else { return }
            self.markMoment()
        }
        // Followed like the switch below, so that no way of locking Yap goes past it. Before the
        // switch: the stem knows of the lock before it listens for anything.
        stemLockObservation = $settings.map(\.privacyLockEnabled)
            .removeDuplicates()
            .sink { [weak self] locked in
                self?.meetingStem.setPrivacyLocked(locked)
            }
        stemSettingObservation = $settings.map(\.airPodsStemPinch.activeMode)
            .removeDuplicates()
            .sink { [weak self] mode in
                self?.meetingStem.setMode(mode)
            }
        notes.onForgotten = { [weak self] in self?.chats.makima.forget(item: $0) }
        notes.onDictationLost = { [weak self] in
            self?.cancelNoteDictation()
        }
        speechService.onDictationHoldsMicrophone = { [weak self] holds in
            self?.meetingStem.setDictating(holds)
        }
        YapSoundEffects.shared.activateAudioSession = { [speech = speechService] claim, switchOn, completion in
            speech.activatePreviewAudioSession(claim, switchOn: switchOn, completion: completion)
        }
        YapSoundEffects.shared.deactivateAudioSession = { [speech = speechService] claim in
            speech.releaseAudioSession(claim)
        }
        // A call, or another app recording: the meeting's clock stands still for it.
        speechService.onAmbientCapturePausedChanged = { [weak self] paused in
            self?.setMeetingClockPaused(paused, reason: .interruption)
            self?.noteTimelineGap()
            // Paused for a call or carrying on after one, Ambient Listening is still on:
            // the control is told again, which is exactly when its flag gets old.
            self?.renewAmbientActivity(force: true)
        }
        // The call is over. "Resume After Calls & Interruptions" says whether Ambient Listening
        // is picked up again.
        speechService.onInterruptionEnded = { [weak self] systemAllowsResume in
            self?.microphoneCameBack(systemAllowsResume: systemAllowsResume) ?? systemAllowsResume
        }
        sync.isAutoSyncEnabled = { [weak self] in
            self?.settings.autoSyncEnabled ?? true
        }
        sync.computeGateInMemory = { [weak self] in
            guard let settings = self?.settings else { return .closed }
            return YapComputeLockGate(
                isLocked: settings.privacyLockEnabled, allowsPairedMacs: settings.lockAllowsPairedMacs,
                allowsComputeServers: settings.lockAllowsComputeServers)
        }
        sync.extraHost = { [weak self] in
            guard let self else { return "" }
            // The new primary's, even while Settings could not be saved with it.
            let settings = self.sync.state.correctingAwayHost(in: self.settings)
            guard !settings.macCompanionHost.isEmpty else { return "" }
            return "\(settings.macCompanionHost):\(settings.macCompanionPort)"
        }
        sync.onDataMerged = { [weak self] in
            guard let self else { return }
            self.reloadFromStore()
            self.people.reload()
            // Sync History may be open.
            if !self.settings.privacyLockEnabled { self.people.reloadSyncs(quietly: true) }
        }
        people.speech = speechService
        people.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }
        people.recordingMeeting = { [weak self] in self?.activeMeeting?.id ?? self?.finishingMeeting?.id }
        people.onTurnsChanged = { [weak self] in
            guard let self else { return }
            self.reloadFromStore()
            self.recapEngine.clearCache()
            self.sync.requestAutoSync(after: 6)
        }
        // Or their name would go on being put to what is said in Ambient Listening.
        people.onVoicesForgotten = { [weak self] in self?.forgetAmbientVoices() }
        people.onVoicesChanged = { [weak self] asked in self?.sync.requestVoiceSync(always: asked) }
        setupYapperSync()
        sync.onVoicesDue = { [weak people] mac, client, isCurrent in
            await people?.syncVoices(with: mac, over: client, isCurrent: isCurrent)
        }
        people.onSyncDecided = { [weak self] in
            self?.reloadFromStore()
            self?.sync.requestAutoSync(after: 2)
        }
        // A paired Mac may take a dictation's audio before the on-device models run.
        var computeHook = sync.computeHook
        // An Action Button or Dynamic Island dictation has to be transcribed, cleaned up and
        // delivered before its App Intent returns: the Macs get less time for it.
        computeHook.finishesInsideIntent = { [weak self] in
            guard let context = self?.context else { return false }
            return context.isIsland || context.source == .actionButton
        }
        // One the keyboard waits for has as long as it takes, within reason, and this iPhone
        // reads it as well when the Mac takes a while.
        computeHook.isForKeyboard = { [weak self] in self?.context?.requestId != nil }
        speechService.pairedMacCompute = computeHook
        speechService.onFinishStage = { [weak self] stage in
            self?.noteFinishing(stage, requestId: self?.context?.requestId)
        }
        // "Streaming to Mac Studio" on the Ambient tab, while a Mac is doing the recognizing.
        speechService.onAmbientStreamTargetChanged = { [weak self] macName in
            self?.setAmbientStreamingMac(macName)
        }
        setupDarwinObservers()
        setupLiveActivity()
        setupFlipToPause()
        setupGhostMode()
        setupRemoteMacSessions()
        refreshKeyboardSetup()
        refreshSpeechVocabulary()
        // Nothing is being dictated or recorded in a process that has only just started.
        publishDictationActivity(false)
        publishMeetingActivity(false)
        publishAmbientActivity(false)
        notifier.activate()
        vibes.attach(to: self)
        YapVisualCaptureService.shared.attach(to: self)
        YapDeckMeter.shared.attach(to: self)
        YapMurmurService.shared.attach(to: self)
        // Audio kept for a meeting that is no longer here goes, and the oldest when
        // there is too much of it.
        YapMeetingAudioRecorder.shared.prune(meetings: Set(meetings.map(\.id)))
        YapShareInboxCoordinator.shared.attach(to: self)
        search.onLockChanged = { [weak self] locked in
            guard let self else { return }
            self.isSearchLocked = locked
            guard locked else { return }
            self.isShowingGlobalSearch = false
            self.pendingSearchHit = nil
            self.ambientReveal = nil
        }
        // Before the library, so that the index is closed before anything else hears of the lock.
        search.attach(to: self)
        library.attach(to: self)
        YapShelfTaggerService.shared.attach(to: self)
        YapHeadphoneMotionService.shared.attach(to: self)
        // After the library, whose meetings it goes by.
        YapSpotlightService.shared.attach(to: self)
        setupWidgetReloads()
        setupResourceMonitor()

        let info = Bundle.main.infoDictionary
        yapLog(.app, "launch", [
            "version": info?["CFBundleShortVersionString"] as? String,
            "build": info?["CFBundleVersion"] as? String,
            "os": UIDevice.current.systemVersion,
            "app_group": store.isUsingAppGroupContainer,
            "paired": sync.isPaired
        ])
        // Which of the on-device engines this build and this iPhone actually have.
        yapLog(.app, "neural.status", [
            "formatter": YapNeuralPipeline.isBundled(.formatter),
            "repair": YapNeuralPipeline.isBundled(.repair),
            "sound_tagger": YapNeuralPipeline.isBundled(.soundTagger),
            "polish": YapOnDeviceRewriter.availability.logValue,
            "neural_on": loadedSettings.neuralFormattingEnabled,
            "polish_on": loadedSettings.smartRewriteEnabled
        ])
    }

    deinit {
        for (token, name) in observerTokens {
            YapDarwinNotifier.shared.removeObserver(token, for: name)
        }
    }

    // MARK: - Resource Usage

    /// Starts measuring what Yap costs this iPhone, and tells the monitor what Yap is doing
    /// whenever that changes: the one activity that outranks the others going on at the time
    /// (`YapResourceActivityState`). A recording starting or stopping gets a sample of its
    /// own, and the monitor hands what it measured to `sync` to send to the paired Mac.
    private func setupResourceMonitor() {
        let monitor = YapResourceMonitor.shared
        monitor.flush = { [weak self] reason in
            await self?.sync.flushResourceTelemetry(reason: reason)
        }
        let visual = YapVisualCaptureService.shared
        // A dictation is one from the first word to the last of its clean-up.
        let dictating = $isDictating.combineLatest($isPolishingDictation) { $0 || $1 }.removeDuplicates()
        let recording = Publishers.CombineLatest4(
            dictating,
            $isAmbientListening.removeDuplicates(),
            $activeMeeting.map { $0 != nil }.removeDuplicates(),
            $identifyingSpeakersMeetingID.map { $0 != nil }.removeDuplicates()
        )
        let other = Publishers.CombineLatest4(
            visual.$readingIDs.map { !$0.isEmpty }.removeDuplicates(),
            visual.$isCameraPresented.removeDuplicates(),
            sync.$activity.map { $0 == .syncing }.removeDuplicates(),
            speechService.$isSpeakingCatchUp.removeDuplicates()
        )
        resourceActivityObservation = recording.combineLatest(other)
            .map { recording, other in
                YapResourceActivityState(
                    isDictating: recording.0,
                    isAmbientListening: recording.1,
                    isRecordingMeeting: recording.2,
                    isIdentifyingSpeakers: recording.3,
                    isReadingText: other.0,
                    isCameraOpen: other.1,
                    isSyncing: other.2,
                    isReadingAloud: other.3
                ).tag
            }
            .removeDuplicates()
            .sink { tag in
                monitor.setActivity(tag)
            }
        monitor.start()
    }

    // MARK: - App Lifecycle

    func sceneDidBecomeActive() {
        yapLog(.app, "scene.active", [
            "bridge_on": bridgeWarmUntil != nil,
            "engine_hot": speechService.isEngineHot,
            "ambient": isAmbientListening
        ])
        takeDictationBack()
        reloadFromStore()
        // Yap may have been suspended while its keyboard wrote in them.
        notes.refresh()
        reviveMicrophoneIfLost()
        ghost.refresh()
        sync.requestAutoSync(after: 0.4)
        // What the paired Macs are doing right now: their card, and their Live Activity.
        followRemoteMacSessions()
        // And what they can do, so the next dictation knows whether one takes a stream
        // before this iPhone loads a speech model for it.
        sync.refreshThinClientReadiness()
        Task { @MainActor in
            await self.modelStorage.refresh()
        }
    }

    // MARK: - Leaving Yap in the Middle of a Dictation

    /// Yap was left while it was taking a dictation of its own. It goes on, and the keyboard in
    /// the app that is in front now shows it, finishes it and has the text behind Insert. Without
    /// that the microphone key there would start another, and cut this one off.
    func sceneDidEnterBackground() {
        saveWaitingSettings()
        guard isDictating, let mine = context, mine.source == .app, mine.requestId == nil, !mine.isSandbox,
              !mine.isIsland, mine.note == nil, mine.keyboardNote == nil,
              // Asked of the store too: the lock may have come on without Yap having heard yet.
              !settings.privacyLockEnabled, !store.loadPrivacyLockEnabled() else { return }
        // It names no field: nobody has said where the words go. The keyboard always asks.
        var request = YapKeyboardPendingRequest(startedAt: mine.startedAt)
        request.anchorLoss = .startedInYap
        context?.requestId = request.id
        context?.isHandedToKeyboard = true
        store.savePendingKeyboardRequest(request)
        publishSession(status: .listening, requestId: request.id, partial: livePartialText, level: audioLevel)
        yapLog(.app, "dictation.handed_to_keyboard", ["request": request.id])
    }

    /// Back in Yap, and still talking: it is Yap's own again. One that was finished on the
    /// keyboard stays the keyboard's.
    private func takeDictationBack() {
        guard isDictating, let mine = context, mine.isHandedToKeyboard, let requestId = mine.requestId,
              keyboardSession.status == .listening else { return }
        context?.requestId = nil
        context?.isHandedToKeyboard = false
        if store.loadPendingKeyboardRequest()?.id == requestId {
            store.clearPendingKeyboardRequest()
        }
        publishSession(status: .idle, requestId: requestId)
        yapLog(.app, "dictation.taken_back", ["request": requestId])
    }

    // MARK: - Telling the Keyboard That It Is Being Worked On

    /// However it was ended: the keyboard knows of its own Done, and not of a long quiet.
    private func keyboardDictationIsFinishing() {
        guard let requestId = context?.requestId, keyboardSession.status == .listening else { return }
        publishSession(status: .processing, requestId: requestId, partial: livePartialText)
    }

    /// A stopped dictation has come this far. From the first of these on the keyboard is told
    /// every couple of seconds that Yap is at work, until the session says how it ended: one that
    /// hears nothing gives up after a while (`YapFinishWatch`). Nothing of what was said is in it.
    private func noteFinishing(_ stage: YapFinishStage, requestId: UUID?) {
        guard let requestId else { return }
        if keyboardProgress?.requestId != requestId {
            endFinishing()
            let startedAt = context?.startedAt ?? Date()
            keyboardProgress = YapKeyboardProgress(
                requestId: requestId, stage: stage, audioSeconds: Date().timeIntervalSince(startedAt))
            progressHold = YapBackgroundHold(name: "yap.dictation.finish")
            progressTask = Task { @MainActor [weak self] in
                // Longer than any keyboard waits.
                for _ in 0..<30 {
                    try? await Task.sleep(for: .seconds(YapBridgeTiming.progressInterval))
                    guard !Task.isCancelled, let self, self.keyboardProgress?.requestId == requestId else { return }
                    self.stampProgress()
                }
                self?.endFinishing()
            }
        }
        keyboardProgress?.stage = stage
        stampProgress()
    }

    private func stampProgress() {
        guard var progress = keyboardProgress else { return }
        progress.stampedAt = Date().timeIntervalSince1970
        keyboardProgress = progress
        store.saveKeyboardProgress(progress)
    }

    private func endFinishing() {
        guard keyboardProgress != nil else { return }
        keyboardProgress = nil
        progressTask?.cancel()
        progressTask = nil
        progressHold?.end()
        progressHold = nil
        store.clearKeyboardProgress()
    }

    /// Brings the microphone engine back if iOS took it while Yap was in the background.
    ///
    /// Not waited for: activating the audio session and starting the engine can take
    /// seconds (a Bluetooth route, another app letting go of the microphone), and this is
    /// called in the moment Yap comes forward. They run off the main thread
    /// (`YapSpeechService`), and Yap is drawn and takes touches meanwhile.
    private func reviveMicrophoneIfLost() {
        // One at a time: the scene can become active twice in a row.
        guard !isRevivingMicrophone else { return }
        guard microphoneNeedsReviving else { return }
        isRevivingMicrophone = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isRevivingMicrophone = false }
            // Looked at again here: iOS may have said the interruption is over, or the
            // bridge may have been switched off, since the scene became active.
            guard self.microphoneNeedsReviving else { return }
            // A capture that a call interrupted, with no word from iOS that the call is
            // over: this is where it ends. It is answered as an interruption, so "Resume
            // After Calls & Interruptions" holds here as it does there.
            let revived = self.speechService.isAmbientCaptureInterrupted
                ? await self.speechService.interruptionEnded(systemAllowsResume: true)
                : await self.speechService.reviveEngineIfNeeded()
            if revived {
                self.bridgeTick()
            }
        }
    }

    /// The engine is not running, and the keyboard's bridge or a capture needs it.
    private var microphoneNeedsReviving: Bool {
        let bridgeIsDue = bridgeWarmUntil.map { Date() < $0 } ?? false
        return !speechService.isEngineHot && (bridgeIsDue || speechService.isAmbientCapturing)
    }

    func reloadFromStore() {
        adoptStoredSettings()
        adoptStoredKeyboardPreferences()
        adoptStoredTimeline()
        YapStoredValue.adopt(store.loadActiveLearnedCorrections(), over: learnedCorrections) {
            learnedCorrections = $0
        }
        refreshKeyboardSetup()
        refreshSpeechVocabulary()
        refreshCatchUp()
    }

    /// Takes the turns, the dictations and the marks over from the shared container. The
    /// widgets that show them are drawn again when they are not what Yap already had: a
    /// sync merged in what was dictated on a paired computer.
    ///
    /// Each of the three is taken over only when it differs from what Yap has
    /// (`YapStoredValue`). Assigning it publishes it, and every publication rebuilds
    /// Vibes, the Meetings library and the Ambient days from every turn, on the main
    /// thread. This runs each time Yap comes forward and each time anything is saved,
    /// here or by Yap Keyboard, and what it finds is nearly always what Yap already has:
    /// with a full timeline that was a quarter of a second of rebuilding for nothing,
    /// every time, in the moment the first touch arrives.
    private func adoptStoredTimeline() {
        YapStoredValue.adopt(store.loadTurns(), over: turns) {
            YapWidgetReloader.shared.note(.turnPersisted)
            turns = $0
        }
        YapStoredValue.adopt(store.loadHistory(), over: history) {
            YapWidgetReloader.shared.note(.dictationsChanged)
            history = $0
        }
        YapStoredValue.adopt(store.loadBookmarks(), over: bookmarks) {
            YapWidgetReloader.shared.note(.bookmarksChanged)
            bookmarks = $0
        }
    }

    /// Hands Apple's recognizers the words the user taught Yap, as hints.
    private func refreshSpeechVocabulary() {
        YapSpeechVocabulary.shared.set(
            settings.activeVocabulary.map(\.replacement) + learnedCorrections.map(\.intended)
        )
    }

    /// Tells the Yap Dictate control whether an Action Button dictation is running, and
    /// has it redrawn when what it shows is no longer true.
    ///
    /// The flag is written every time, which is also what renews it: it carries the time
    /// it was written, and one that has not been written for eleven minutes is read as
    /// left behind by a crash. The control is redrawn when the store's answer changed
    /// *or* when this is not what the control was last told. The second part matters at
    /// the end of a long dictation: if the flag had run out by then, the store says
    /// nothing changed, and the control would go on showing "Listening".
    ///
    /// - Parameter forcesReload: redraw whatever the bookkeeping says. For a request that
    ///   was turned down: the control was just pressed and must not be left showing "on".
    private func publishDictationActivity(_ isDictating: Bool, forcesReload: Bool = false) {
        let changed = store.setDictationActive(isDictating)
        if changed {
            YapWidgetReloader.shared.note(.sessionChanged)
        }
        let needsReload = dictationControl.publish(isDictating, storeChanged: changed)
        if needsReload || forcesReload, #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(ofKind: YapControlKind.dictate)
        }
        if isDictating {
            startDictationHeartbeat()
        } else {
            stopDictationHeartbeat()
        }
    }

    /// Tells the Yap Meeting control whether a meeting is being recorded. See
    /// `publishDictationActivity`.
    private func publishMeetingActivity(_ isRecording: Bool, forcesReload: Bool = false) {
        let changed = store.setMeetingActive(isRecording)
        if changed {
            YapWidgetReloader.shared.note(.sessionChanged)
        }
        let needsReload = meetingControl.publish(isRecording, storeChanged: changed)
        if needsReload || forcesReload, #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(ofKind: YapControlKind.meeting)
        }
    }

    /// Tells the Yap Ambient control whether Ambient Listening is on. See
    /// `publishDictationActivity`. While it is on the flag is written again once a
    /// minute, so that it is never taken for one a process that is gone left behind.
    private func publishAmbientActivity(_ isListening: Bool, forcesReload: Bool = false) {
        let changed = store.setAmbientActive(isListening)
        if changed {
            YapWidgetReloader.shared.note(.sessionChanged)
        }
        let needsReload = ambientControl.publish(isListening, storeChanged: changed)
        if needsReload || forcesReload, #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(ofKind: YapControlKind.ambient)
        }
        if isListening {
            startAmbientHeartbeat()
        } else {
            stopAmbientHeartbeat()
        }
    }

    private func startAmbientHeartbeat() {
        guard ambientHeartbeat == nil else { return }
        ambientHeartbeat = Timer.scheduledTimer(
            withTimeInterval: YapControlActivityPublisher.renewalInterval / 2,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.renewAmbientActivity()
            }
        }
    }

    private func stopAmbientHeartbeat() {
        ambientHeartbeat?.invalidate()
        ambientHeartbeat = nil
    }

    /// Writes the Yap Ambient control's flag again: once a minute for as long as Ambient
    /// Listening is on, and at once (`force`) whenever what it is doing changes without
    /// it going off. That is a meeting started on top of it, paused, carried on with or
    /// stopped, and iOS taking the microphone for a call or giving it back.
    private func renewAmbientActivity(force: Bool = false) {
        guard isAmbientListening else {
            stopAmbientHeartbeat()
            return
        }
        guard force || ambientControl.isRenewalDue() else { return }
        publishAmbientActivity(true)
    }

    /// Ambient Listening and the meeting recording, as the controls and shortcuts see them.
    private var sessionControlState: YapSessionControlState {
        YapSessionControlState(
            isAmbientListening: isAmbientListening,
            isMeetingRecording: activeMeeting != nil
        )
    }

    /// An Action Button dictation is recording, paused, being transcribed, or on its way
    /// to starting.
    private var isActionButtonDictationRunning: Bool {
        islandStart.isRunning(isRecording: isDictating && context?.source == .actionButton)
    }

    private func startDictationHeartbeat() {
        guard dictationHeartbeat == nil else { return }
        dictationHeartbeat = Timer.scheduledTimer(
            withTimeInterval: YapControlActivityPublisher.renewalInterval / 2,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.renewDictationActivity()
            }
        }
    }

    private func stopDictationHeartbeat() {
        dictationHeartbeat?.invalidate()
        dictationHeartbeat = nil
    }

    /// Writes the Yap Dictate control's flag again. Once a minute for as long as the
    /// dictation lasts, paused or not, and at once (`force`) whenever it is paused or
    /// carries on: a pause is exactly when a dictation gets old.
    private func renewDictationActivity(force: Bool = false) {
        guard isActionButtonDictationRunning else {
            stopDictationHeartbeat()
            return
        }
        guard force || dictationControl.isRenewalDue() else { return }
        publishDictationActivity(true)
    }

    /// Takes over settings another process saved: Yap Keyboard changes the Catch-Up window.
    ///
    /// While what was chosen here is not saved yet, every setting changed here stays as it
    /// is, and only the others are taken over. Saving it would otherwise undo them.
    private func adoptStoredSettings() {
        // Before anything is compared: copies that do not agree are a lock to the camera, and may
        // be no change here.
        YapVisualCaptureService.shared.refreshPrivacyLock()
        let stored = store.loadSettingsWithSource()
        // The lock may have been on and off again since Yap last looked, which is no change below.
        // The take knows what the count was when it was cancelled. `settings` need not: it is not
        // counted up when the lock is switched in here.
        if let cancelled = cancelledDictation,
           !cancelled.take.isUntouchedByLock(generation: store.draftsUnlockedGeneration) {
            forgetCancelledDictation()
        }
        let loaded = storedSettings.adopt(stored, over: settings, isWaiting: settingsSaveRetry != nil)
        guard loaded != settings else { return }
        let wasLocked = settings.privacyLockEnabled
        settings = loaded
        if selectedCatchUpWindow != loaded.defaultCatchUpWindow {
            selectedCatchUpWindow = loaded.defaultCatchUpWindow
            liveActivityCatchUp = nil
        }
        applyPrivacyLockEffects(YapPrivacyLock.effects(wasEnabled: wasLocked, isEnabled: loaded.privacyLockEnabled))
        syncRemoteMacMirrorSwitch()
    }

    /// Before settings are saved while others still wait to be: what was saved meanwhile may
    /// not have been taken over yet, and saving would undo it.
    func adoptStoredSettingsIfWaiting() {
        if settingsSaveRetry != nil { adoptStoredSettings() }
    }

    /// Takes over keyboard preferences another process saved.
    private func adoptStoredKeyboardPreferences() {
        let loaded = store.loadKeyboardPreferences()
        if loaded != keyboardPreferences {
            keyboardPreferences = loaded
        }
    }

    // MARK: - Widgets

    /// Has the widgets drawn again for what changes outside this model: the Vibes a
    /// paired computer sent, where voice is processed, the paired computers themselves,
    /// and the photos. Everything this model changes itself says so where it changes it.
    ///
    /// The widgets read the shared container, not this model, and `@Published` announces
    /// a change before it is stored. The paired computers are saved before they are
    /// published, so unpairing can reload in the same turn; the rest wait a second or two
    /// (`YapWidgetReloadEvent.timing`), by which time they are saved as well.
    private func setupWidgetReloads() {
        widgetComputerIDs = Set(sync.state.macs.map(\.id))
        sync.$state
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] state in
                self?.pairedComputersChanged(to: state)
            }
            .store(in: &widgetObservations)
        sync.$computePreference
            .dropFirst()
            .removeDuplicates()
            .sink { _ in
                YapWidgetReloader.shared.note(.computeChanged)
            }
            .store(in: &widgetObservations)
        sync.$macVibes
            .dropFirst()
            .removeDuplicates()
            .sink { _ in
                YapWidgetReloader.shared.note(.vibesChanged)
            }
            .store(in: &widgetObservations)
        // A photo was saved, read, captioned, made a cover or deleted.
        YapVisualCaptureService.shared.$moments
            .dropFirst()
            .removeDuplicates()
            .sink { _ in
                YapWidgetReloader.shared.note(.visualMomentsChanged)
            }
            .store(in: &widgetObservations)
    }

    /// A computer was synced with, paired or removed. One that was removed takes its name
    /// and its covers off every widget now (`unpaired()`), whether or not another is
    /// still paired; anything else waits a moment with the other changes. The covers'
    /// files go a moment after the Vibes that named them, and the cache says so itself
    /// when they are gone (`YapArtworkCache.widgetArtworkDidChange`).
    private func pairedComputersChanged(to state: YapSyncState) {
        let ids = Set(state.macs.map(\.id))
        let wasRemoved = !widgetComputerIDs.isSubset(of: ids)
        widgetComputerIDs = ids
        if wasRemoved {
            YapWidgetReloader.shared.unpaired()
        } else {
            YapWidgetReloader.shared.note(.computeChanged)
        }
    }

    // MARK: - Yap Keyboard Setup

    private static let keyboardBundleID = (Bundle.main.bundleIdentifier ?? "com.yap-dictate.ios") + ".keyboard"

    /// Whether Yap Keyboard is switched on in Settings → Keyboards. iOS keeps the list of
    /// enabled keyboards in the global defaults; `nil` when it is not there.
    private static var isKeyboardEnabledInSettings: Bool? {
        guard let keyboards = UserDefaults.standard.object(forKey: "AppleKeyboards") as? [String] else {
            return nil
        }
        return keyboards.contains(keyboardBundleID)
    }

    func refreshKeyboardSetup() {
        let state = YapKeyboardSetupLogic.state(
            isEnabledInSettings: Self.isKeyboardEnabledInSettings,
            status: store.loadKeyboardSetupStatus()
        )
        if state != keyboardSetup {
            keyboardSetup = state
            yapLog(.app, "keyboard.setup", ["state": String(describing: state)])
        }
    }

    // MARK: - Deep Links
    // `yap://dictate`, `yap://quick-dictate`, `yap://island-dictate`, `yap://catchup`,
    // `yap://keyboard`, `yap://camera`, `yap://lip-read`, and from the Live Activity: `yap://mark-moment`,
    // `yap://stop-session`, `yap://finish-dictation`, `yap://cancel-dictation`,
    // `yap://pause-dictation`, `yap://resume-dictation`, `yap://pause-session`,
    // `yap://resume-session`, `yap://live-session`. From a widget, besides those:
    // `yap://vibes`, `yap://history`, `yap://ambient` and `yap://compute`, which name a
    // place in Yap (`YapWidgetLink.destination(for:)`). And `yap://notes`, the wall of notes.
    // `yap://id/…`, the same card as `https://yap.raj.how/id#…`, and a `.yapper` file are somebody's
    // Yapper ID (`openYapperID`).
    // `yap://pair-server?…` is the QR code of `yap server pair`: it fills in Add Linux Server.
    // From Spotlight: `yap://meeting/<uuid>?t=<seconds>`, and `yap://moment/<uuid>`.

    func handleIncomingURL(_ url: URL) {
        if openYapperID(url) { return }
        guard url.scheme?.lowercased() == "yap" else { return }
        let host = url.host?.lowercased() ?? ""
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            query.first(where: { $0.name == name })?.value
        }
        yapLog(.app, "deeplink", ["host": host, "source": value("source")])

        // Before `dictate` is looked at: one that is cut short must not start a recording.
        if host == YapKeyboardWakeLink.host, value("continue") != nil {
            if case .continueDraft(let requestId, let noteID)? = YapKeyboardWakeLink.request(from: url) {
                continueDraft(requestId: requestId, noteID: noteID)
            }
            return
        }

        switch host {
        case "dictate":
            if YapKeyboardWakeLink.request(from: url) == .wakeOnly {
                // Yap Keyboard asked for the microphone and nothing else (`wake=1`): warm
                // the bridge and show the way back. See `YapKeyboardWakeReturn.swift`.
                handleKeyboardWake()
                break
            }
            showMeetingsTab(.dictation)
            if value("source") == "keyboard" {
                // Cold wake from Yap Keyboard: take the microphone now, keep it warm, and let
                // the user go straight back to the app they were typing in.
                let requestId = value("request").flatMap(UUID.init(uuidString:))
                showsReturnToAppHint = true
                startVoiceBridge()
                startDictation(source: .keyboard, requestId: requestId, trigger: .tap)
            } else {
                startDictation(source: .app)
            }
        case "quick-dictate":
            beginQuickDictate()
        case "island-dictate":
            // The Dynamic Island dictation, for a Shortcut that opens a URL. Yap comes
            // forward for a moment; the dictation itself lives in the Live Activity.
            var autoStops = true
            #if targetEnvironment(simulator)
            // The Simulator's scripted voice stops by itself after a few seconds. `hold=1`
            // keeps it listening until Done, so the listening state can be looked at.
            autoStops = value("hold") != "1"
            #endif
            Task { @MainActor in
                // One at a time: a second link while the first is recording, or still
                // starting, changes nothing.
                guard !self.isActionButtonDictationRunning else { return }
                await self.startIslandDictation(autoStops: autoStops)
            }
        case "catchup":
            if let minutes = value("window").flatMap(Int.init), let window = YapCatchUpWindow(rawValue: minutes) {
                setCatchUpWindow(window)
            }
            showCatchUp()
        case "keyboard":
            // The keyboard's page was a tab once. Links to it land on the same page, in Settings.
            openSettings(.keyboard)
        case "settings":
            // `yap://settings`, `yap://settings/keyboard`, `yap://settings/keyboard-sandbox`,
            // `yap://settings/compute`, `yap://settings/mac-sync`, `yap://settings/shortcuts`…
            let name = url.pathComponents.first(where: { $0 != "/" }) ?? ""
            openSettings(YapSettingsRoute(linkName: name))
        case YapServerPairingLink.host:
            // Anybody can make such a link. Nothing is contacted before Pair is tapped, and nothing
            // is paired before both ends are said to show the same number.
            guard let link = YapServerPairingLink(url) else { break }
            openSettings(.compute)
            serverPairing = link
        case "camera":
            YapVisualCaptureService.shared.openCamera(from: .link)
        case YapLipReadLink.host:
            // From Yap Keyboard (`?source=keyboard`), which may not use the camera itself.
            YapLipReadingService.shared.open(in: self, link: YapLipReadLink.request(from: url))
        case "meeting", "meetings":
            // `yap://meeting/<uuid>`: that meeting, and with `?t=` the place in it.
            if let place = YapSpotlightLink.destination(for: url) {
                open(place)
                break
            }
            // The Meetings tab, on its list. `yap://meeting/live` opens the workspace of
            // the meeting being recorded, when there is one.
            let page = url.pathComponents.first(where: { $0 != "/" })?.lowercased()
            showMeetingsTab(.meetings, route: page == "live" && activeMeeting != nil ? .live : nil)
        case "moment":
            openMoment(YapSpotlightLink.momentID(for: url))
        case "notes":
            openNotes()
        case "vibes", "history", "ambient", "compute":
            // From a widget: a place in Yap, and what to show there.
            if let destination = YapWidgetLink.destination(for: url) {
                open(destination)
            }
        #if DEBUG
        case "neural-self-test":
            // Runs each bundled Core ML model once and logs the outcome. Debug builds only.
            YapNeuralPipeline.runSelfTest()
        #endif
        case YapLiveActivityAction.markMoment.rawValue:
            // The mark is made in the session that is running: a meeting's is on the
            // Meetings tab, Ambient Listening's on the Ambient tab. The live workspace
            // stays open, since the mark is counted there; another meeting's page does not,
            // and neither does a day's or a meeting's page pushed on the Ambient tab.
            if activeMeeting != nil {
                showMeetingsTab(.meetings, route: meetingsNavigation.path == [.live] ? .live : nil)
            } else {
                showAmbientTab()
            }
            markMoment()
        case YapLiveActivityAction.stopSession.rawValue:
            stopLiveSession()
        case YapLiveActivityAction.finishDictation.rawValue:
            finishIslandDictation()
        case YapLiveActivityAction.cancelDictation.rawValue:
            cancelIslandDictation()
        case YapLiveActivityAction.pauseDictation.rawValue:
            setIslandDictationPaused(true)
        case YapLiveActivityAction.resumeDictation.rawValue:
            setIslandDictationPaused(false)
        case YapLiveActivityAction.pauseSession.rawValue:
            setMeetingPaused(true)
        case YapLiveActivityAction.resumeSession.rawValue:
            setMeetingPaused(false)
        case "live-session":
            // Tapping the Live Activity itself: show the session it belongs to.
            if case .completed(_, _, let completion) = islandDictation,
               completion.kind == .meetingSaved || completion.title == YapDictationCompletion.nothingRecordedTitle {
                // "Meeting Saved": the list it was saved to.
                showMeetingsTab(.meetings)
            } else if islandDictation != nil {
                showMeetingsTab(.dictation)
            } else if activeMeeting != nil {
                // The meeting being recorded: its live workspace.
                showMeetingsTab(.meetings, route: .live)
            } else if isAmbientListening {
                showAmbientTab()
            } else {
                showMeetingsTab(.dictation)
            }
        default:
            break
        }
    }

    /// Brings the Meetings tab forward on one of its halves: the meetings themselves, or
    /// Dictation. `route` is a page of the tab to open on top.
    ///
    /// Whatever was pushed there before is replaced, as `openSettings` replaces it: with
    /// no `route` the tab is shown from its top. A link to the tab (`yap://meetings`,
    /// `yap://dictate`, the Live Activity's tap) used to arrive under the meeting that
    /// had been open when Yap was last looked at.
    func showMeetingsTab(_ segment: YapMeetingsSegment, route: YapMeetingsRoute? = nil) {
        selectedTab = .meetings
        meetingsSegment = segment
        meetingsNavigation.show(route)
    }

    /// The wall of notes, over Dictation, whatever was open on the tab.
    func openNotes() {
        // Quick Catch-Up's sheet would be left covering it.
        isShowingCatchUpSheet = false
        // From the tab's top first, which also takes down a dictation that was opened there.
        showMeetingsTab(.dictation)
        meetingsNavigation.show(.notes)
    }

    /// Brings the Ambient tab forward from its top: a day's or a meeting's page that was
    /// pushed there is not left over what a link asked for.
    func showAmbientTab() {
        selectedTab = .ambient
        ambientNavigation.show()
    }

    /// Brings Settings forward on `route`, or on its first page for `nil` or a page that
    /// does not exist. Whatever was pushed there before is replaced.
    func openSettings(_ route: YapSettingsRoute?) {
        selectedTab = .settings
        let path = route?.path ?? []
        if settingsPath != path {
            settingsPath = path
        }
    }

    /// Goes to the place a widget's link names: `yap://vibes` (`?day=`, `?focus=`),
    /// `yap://history` (`?id=`), `yap://ambient` (`?section=visuals`, `&id=` or
    /// `?visual=`) and `yap://compute`.
    ///
    /// The tab comes forward here. What to show on it (a day, a dictation, a photo,
    /// Compute) is left in `widgetDestination` for that tab's view, which takes it once
    /// it is on screen: a link that launched Yap arrives before any tab has been drawn.
    func open(_ destination: YapWidgetLink.Destination) {
        // Quick Catch-Up's sheet would be left covering it.
        isShowingCatchUpSheet = false
        switch destination {
        case .vibes:
            selectedTab = .vibes
        case .history:
            // Dictation is the top of the Meetings tab: no meeting's page is left over it.
            showMeetingsTab(.dictation)
        case .ambient, .visualNotes:
            // The timeline, where a photo is opened from, and not a page pushed on it.
            showAmbientTab()
        case .compute:
            selectedTab = .settings
            // Compute is shown from the top of Settings, whatever page was open there.
            if !settingsPath.isEmpty {
                settingsPath = []
            }
        }
        // The Ambient tab by itself has nothing more to show.
        widgetDestination = destination == .ambient ? nil : destination
    }

    /// Goes to a meeting recorded on this iPhone, and with `seconds` has its playhead put there.
    /// Nothing starts to play. The place is left in `linkedPlace` for the meeting's page, which
    /// may not have been drawn yet. Under Privacy Lock no meeting's page is opened, the one being
    /// recorded included: the page has its title and its cover. The link leads to the list.
    func open(_ place: YapSpotlightLink.Destination) {
        isShowingCatchUpSheet = false
        guard !isPrivacyLockOnOrUnknown else {
            linkedPlace = nil
            showMeetingsTab(.meetings)
            return
        }
        guard activeMeeting?.id != place.meetingID else {
            linkedPlace = nil
            showMeetingsTab(.meetings, route: .live)
            return
        }
        linkedPlace = place.seconds == nil ? nil : place
        showMeetingsTab(.meetings, route: .meeting(YapMeetingLibrary.localID(place.meetingID)))
    }

    /// Goes to a mark, a photo or something Ambient Listening heard. One that is not here, or not any
    /// more, leads to the Ambient tab, and so does every one under Privacy Lock.
    private func openMoment(_ id: UUID?) {
        isShowingCatchUpSheet = false
        linkedMoment = nil
        let place = isPrivacyLockOnOrUnknown ? nil : id.flatMap {
            YapSpotlightMomentPlace(of: $0, bookmarks: bookmarks, meetings: Set(meetings.map(\.id)), timeline: library.ambient)
        }
        switch place {
        case .meeting(let destination):
            open(destination)
        case .photo(let id):
            open(.visualNotes(id: id))
        case .ambient(let day, let itemID):
            showAmbientTab()
            linkedMoment = YapLinkedMoment(day: day, itemID: itemID)
        case nil:
            showAmbientTab()
        }
    }

    /// - Parameter macID: asked for on a paired Mac's card: that Mac's Catch-Up, whatever
    ///   this iPhone is doing itself. `nil` is Quick Catch-Up from anywhere else, which is
    ///   this iPhone's own unless it is not listening and a Mac is (`catchUpSource`).
    func showCatchUp(window: YapCatchUpWindow? = nil, fromMac macID: UUID? = nil) {
        catchUpMacOverride = macID
        if let window {
            setCatchUpWindow(window)
        }
        selectedTab = .ambient
        refreshCatchUp()
        isShowingCatchUpSheet = true
    }

    // MARK: - Dictation

    func toggleDictation(source: YapDictationSource = .app) {
        if isDictating {
            stopDictation()
        } else {
            startDictation(source: source)
        }
    }

    func startDictation(
        source: YapDictationSource = .app,
        requestId: UUID? = nil,
        trigger: YapDictationTrigger = .tap,
        isSandbox: Bool = false,
        onSandboxResult: ((String) -> Void)? = nil,
        isIsland: Bool = false,
        autoStops: Bool = true,
        startedAt: Date? = nil,
        touchDownUptime: TimeInterval? = nil,
        note: YapNoteDictation? = nil,
        keyboardNote: YapNoteSpeech? = nil,
        onMurmur: (@MainActor (String?) -> Void)? = nil
    ) {
        // Wherever this one was begun, the one before it cannot be had back any more.
        forgetCancelledDictation()
        // What is said into a note is in that note and nowhere else.
        let isForNote = note != nil || keyboardNote != nil
        if isDictating {
            // The same keyboard request arriving twice (URL plus Darwin command) is one dictation.
            if let requestId, context?.requestId == requestId { return }
            speechService.cancelDictation()
            if context?.keyboardNote != nil { continuedDraft = nil }
            if let previous = context?.note {
                notes.endDictation(previous)
            }
            if let previous = context?.requestId {
                publishSession(status: .idle, requestId: previous)
            }
            if let context {
                raisedDictations.settle(context.id)
                context.onMurmur?(nil)
            }
        }

        context = DictationContext(
            source: source,
            requestId: requestId,
            trigger: trigger,
            startedAt: startedAt ?? Date(),
            isSandbox: isSandbox,
            onSandboxResult: onSandboxResult,
            isIsland: isIsland,
            note: note,
            keyboardNote: keyboardNote,
            onMurmur: onMurmur
        )
        finishCountdown = nil
        dictationStartWasHeard = false
        isDictating = true
        activeDictationSource = source
        activeTrigger = trigger
        livePartialText = ""
        audioLevel = 0.2
        dictationStatusBanner = nil
        yapLog(isIsland ? .island : .app, "dictation.start", [
            "source": source.rawValue,
            "trigger": trigger.rawValue,
            "request": requestId,
            "sandbox": isSandbox,
            "engine_hot": speechService.isEngineHot
        ])
        // Load the formatting models and wake the language model while the user talks, so
        // none of that is waited for when they stop. Not while a paired Mac is taking the
        // dictation as a stream and "Skip Eager iPhone Model Load" is on: the Mac cleans
        // it up, and these are loaded only if it lets go.
        if isForNote || onMurmur != nil {
            // Never on a Mac: this iPhone will be the one to clean it up.
            YapNeuralPipeline.prewarmForDictation(settings: settings)
        } else if sync.skipsEagerLocalModelLoad {
            yapLog(.app, "neural.prewarm_skipped", ["why": "thin_client"])
        } else {
            YapNeuralPipeline.prewarmForDictation(settings: settings)
        }

        YapOfflineTranslationService.shared.warmUp()

        if requestId != nil {
            publishSession(status: .listening, requestId: requestId)
        }
        if requestId != nil || onMurmur != nil { extendVoiceBridge() }

        // The Action Button is press to start, press again to stop; a long quiet after speech
        // is only its safety net. An auto-listen that hears nothing gives up quietly; a
        // session started by waking Yap allows time to switch back.
        if source == .actionButton {
            publishDictationActivity(true)
            // Find the fastest way to the Mac while the user is still talking.
            if pastesToMac {
                sync.warmMacEndpoints()
            }
        }
        var autoStop: TimeInterval?
        var giveUp: TimeInterval?
        switch (source, trigger) {
        case (.actionButton, _) where autoStops:
            autoStop = YapIslandDictationTiming.autoStopSilence
            giveUp = YapIslandDictationTiming.giveUpIfSilent
        case (.keyboard, .autoListen):
            giveUp = 6.0
        case (.keyboard, .tap) where requestId != nil:
            giveUp = 45.0
        default:
            break
        }

        speechService.startDictation(
            preferredEngine: settings.speechEngine,
            autoStopAfterSilence: autoStop,
            giveUpIfSilentFor: giveUp,
            // Nobody is looking at Yap during a Dynamic Island dictation, so it does not
            // transcribe while the user talks: it records, meters the level for the
            // waveform, and is transcribed once when it is stopped. In Yap and in Yap
            // Keyboard the words still appear as they are spoken.
            livePartials: !isIsland,
            // What is said into a note stays on this iPhone, whatever Settings → Compute says.
            // Audio that was on its way to a Mac would still get there after Privacy Lock came on.
            // Nor does a Murmur leave it.
            usesPairedMac: !isForNote && onMurmur == nil,
            touchDownUptime: touchDownUptime,
            onCaptureStarted: { [weak self] in
                guard let self else { return }
                self.islandCaptureStarted = true
                // Only now, with the microphone really open: a haptic before that says
                // "go" too early. The first quarter second of audio is ignored by the
                // speech detector, so the tap itself is never taken for a voice.
                if source == .actionButton {
                    YapHaptics.medium()
                }
                // A Murmur is for where nothing is to be heard.
                self.dictationStartWasHeard = onMurmur == nil && self.playSound(.start(source: source, trigger: trigger))
            },
            onFinishing: { [weak self] in
                self?.dictationMoments.send(.recordingEnded)
                self?.islandDictationIsFinishing()
                self?.keyboardDictationIsFinishing()
            },
            onSpeechHeard: { [weak self] in
                self?.dictationMoments.send(.heardSpeech)
            },
            onCaptureStopped: { [weak self] in
                self?.context?.endedAt = Date()
                self?.playDictationStopSound()
            },
            onCountdown: { [weak self] seconds in
                guard let self, self.context?.source == .actionButton || seconds == nil else { return }
                if self.finishCountdown != seconds {
                    self.finishCountdown = seconds
                }
            },
            onPartial: { [weak self] partial, level in
                guard let self, self.isDictating else { return }
                let textChanged = !partial.isEmpty && partial != self.livePartialText
                if textChanged {
                    self.livePartialText = partial
                    self.dictationMoments.send(.heardSpeech)
                    if let note = self.context?.note, !self.notes.hear(partial, in: note) {
                        // Its place in the note is gone. Nothing is recorded for nowhere.
                        self.cancelDictation()
                        return
                    }
                }
                self.audioLevel = level
                if self.context?.isIsland == true {
                    self.meterIslandLevel(level)
                }
                guard let requestId = self.context?.requestId else { return }
                // Level-only updates are throttled; new words go out immediately.
                let now = Date()
                if textChanged || now.timeIntervalSince(self.lastSessionWrite) >= 0.2 {
                    self.lastSessionWrite = now
                    self.publishSession(
                        status: .listening,
                        requestId: requestId,
                        partial: self.livePartialText,
                        level: level
                    )
                }
            },
            onComplete: { [weak self] rawText, usedEngine, recordedSeconds in
                self?.finishDictation(rawText: rawText, usedEngine: usedEngine, recordedSeconds: recordedSeconds)
            },
            onError: { [weak self] message in
                self?.failDictation(message)
            }
        )
    }

    func stopDictation() {
        guard isDictating else { return }
        yapLog(.app, "dictation.stop", ["request": context?.requestId])
        if let requestId = context?.requestId {
            publishSession(status: .processing, requestId: requestId, partial: livePartialText)
        }
        if quickDictate == .listening {
            quickDictate = .formatting
        }
        // Wakes the language model again while the words are being transcribed: after a
        // long dictation it may have gone back to sleep.
        let options = YapDictationOptions(settings: settings)
        if options.runsRewrite {
            YapOnDeviceRewriter.rewarmAfterLongDictation(style: options.style)
        }
        speechService.stopDictation()
    }

    /// Stops listening and discards the audio.
    func cancelDictation() {
        guard isDictating else { return }
        playDictationStopSound()
        speechService.cancelDictation()
        YapOnDeviceRewriter.discardPrewarmedSession()
        if let context { raisedDictations.settle(context.id) }
        let requestId = context?.requestId
        yapLog(.app, "dictation.cancel", ["request": requestId])
        if context?.source == .actionButton {
            publishDictationActivity(false)
        }
        if let note = context?.note {
            notes.endDictation(note)
        }
        let onMurmur = context?.onMurmur
        if context?.keyboardNote != nil { continuedDraft = nil }
        context = nil
        showsReturnToAppHint = false
        isDictating = false
        finishCountdown = nil
        audioLevel = 0
        livePartialText = ""
        if let requestId {
            publishSession(status: .idle, requestId: requestId)
        }
        onMurmur?(nil)
    }

    /// Murmur: a dictation that lifting the iPhone to the ear started over a text field. Privacy Lock
    /// throws it away as it does any that was raised.
    ///
    /// Its words are handed to `onWords` and are in no history, on no clipboard and on no Mac: they
    /// may be thrown away on the keyboard yet.
    func startMurmur(onWords: @escaping @MainActor (String?) -> Void) {
        startDictation(source: .keyboard, trigger: .hold, onMurmur: onWords)
        dictationWasRaised()
    }

    /// The recognizer has handed over what it heard. The text now goes through the pipeline
    /// (`YapNeuralPipeline`) off the main thread; `deliverDictation` takes it from there.
    ///
    /// - Parameter recordedSeconds: the audio that was recorded: no pauses in it, and
    ///   none of the time the transcription took.
    private func finishDictation(rawText: String, usedEngine: YapSpeechEngine, recordedSeconds: TimeInterval) {
        // Set when a paired Mac has already transcribed and cleaned this one up.
        let remote = speechService.takeRemoteComputeResult()
        let macMiss = speechService.takeMacMissSeconds()
        guard let context else { return }
        let lastPartial = livePartialText
        self.context = nil
        showsReturnToAppHint = false
        isDictating = false
        finishCountdown = nil
        audioLevel = 0
        livePartialText = ""
        if context.source == .actionButton {
            publishDictationActivity(false)
        }

        // Nothing was heard: there is nothing for a model to do.
        guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            deliverDictation(
                YapDictationResult(text: ""),
                rawText: rawText,
                usedEngine: usedEngine,
                context: context,
                recordedSeconds: recordedSeconds
            )
            return
        }

        // The Mac ran the whole pipeline: nothing is left for this iPhone's models to do,
        // unless the dictation is to be translated, which only happens here.
        let translation = YapOfflineTranslationService.shared
        if let remote, !remote.needsLocalFormatting, !translation.dictation.isEnabled {
            deliverRemoteDictation(
                remote,
                usedEngine: usedEngine,
                context: context,
                recordedSeconds: recordedSeconds
            )
            return
        }

        if let requestId = context.requestId {
            publishSession(status: .processing, requestId: requestId, partial: lastPartial)
        }
        noteFinishing(.formatting, requestId: context.requestId)
        if context.source == .actionButton, !context.isIsland, quickDictate == .listening {
            quickDictate = .formatting
        }

        var options = YapDictationOptions(settings: settings, learned: store.loadLearnedCorrections())
        if let macMiss, macMiss >= YapComputeTiming.missThatSkipsPolish, options.runsRewrite {
            // A Mac was waited for, in vain. The polish would be up to five seconds more: the
            // text goes out as the rules and the small models leave it.
            options.smartRewriteEnabled = false
            yapLog(.app, "polish.skipped", ["why": "mac_miss", "waited_ms": Int(macMiss * 1000)])
        }
        // A Linux server heard it, and that is all: the user's own words are only known here.
        var spoken = rawText
        if let remote, remote.needsLocalFormatting {
            (spoken, options) = YapDictationPipeline.continuing(
                rawText: remote.rawText, polishedText: remote.polishApplied ? remote.formattedText : nil, options: options)
        }
        let id = UUID()
        let task = Task { @MainActor [weak self, spoken, options] in
            var result: YapDictationResult
            if let remote, !remote.needsLocalFormatting {
                result = Self.result(of: remote)
            } else {
                result = await YapNeuralPipeline.finish(spoken, options: options, source: context.source.rawValue)
            }
            // Here, in the app, before the text goes anywhere: the keyboard is handed words
            // that are ready to type. As they were said when there is no pack for them.
            let translated = await translation.translateDictation(result.text)
            result.text = translated.text
            guard let self else { return }
            self.keyboardNoteTasks[id] = nil
            if self.finishing?.id == id {
                self.finishing = nil
                self.isPolishingDictation = false
            }
            // Dismissed or cancelled while it was being cleaned up: nothing is kept.
            guard !Task.isCancelled else { return }
            self.deliverDictation(
                result,
                rawText: remote?.rawText ?? rawText,
                usedEngine: usedEngine,
                context: context,
                recordedSeconds: recordedSeconds,
                processedBy: remote?.processedBy
            )
            if let notice = translated.notice {
                self.dictationStatusBanner = notice
            }
        }
        if context.keyboardNote != nil { keyboardNoteTasks[id] = task }
        finishing = FinishingDictation(
            id: id,
            context: context,
            task: task,
            rawText: rawText,
            usedEngine: usedEngine,
            recordedSeconds: recordedSeconds
        )
        isPolishingDictation = true
    }

    /// The dictation that has just been started is one that lifting the iPhone started.
    func dictationWasRaised() {
        guard isDictating, let context else { return }
        raisedDictations.started(context.id)
    }

    /// Privacy Lock came on: what a raise recorded is thrown away, whether it is being recorded,
    /// read or cleaned up. Nothing of it is written down or copied, and no other dictation is
    /// touched.
    private func discardRaisedDictations() {
        let raised = raisedDictations.discardAll()
        guard !raised.isEmpty else { return }
        yapLog(.app, "raise.locked")
        if let context, raised.contains(context.id) {
            cancelDictation()
        }
        // Only the last one being cleaned up is known here. One before it is turned away by
        // `deliverDictation` when it is done.
        discardFinishingDictation { raised.contains($0.id) }
    }

    /// Throws away a dictation that is still being cleaned up, if it is one `matching` says.
    private func discardFinishingDictation(where matching: (DictationContext) -> Bool) {
        guard let finishing, matching(finishing.context) else { return }
        finishing.task.cancel()
        raisedDictations.settle(finishing.context.id)
        self.finishing = nil
        isPolishingDictation = false
        yapLog(.app, "dictation.discarded", ["source": finishing.context.source.rawValue])
        if let note = finishing.context.note {
            notes.endDictation(note)
        }
        if let requestId = finishing.context.requestId {
            publishSession(status: .idle, requestId: requestId)
        }
        finishing.context.onMurmur?(nil)
    }

    private func deliverDictation(
        _ result: YapDictationResult,
        rawText: String,
        usedEngine: YapSpeechEngine,
        context: DictationContext,
        recordedSeconds: TimeInterval,
        processedBy: String? = nil
    ) {
        // The one way a raise's words get into history and onto the clipboard, whether this
        // iPhone read them or a Mac did.
        guard raisedDictations.settle(context.id) else { return }

        // How long the user spoke for. Measured from the start to now it would also
        // count every pause, the transcription and the clean-up, and a dictation of ten
        // seconds with a four-minute pause in it would go into history as four minutes.
        let duration = YapDictationDuration.saved(recordedSeconds)
        let formatted = result.text

        yapLog(context.isIsland ? .island : .app, "dictation.finish", [
            "source": context.source.rawValue,
            "request": context.requestId,
            "engine": usedEngine.rawValue,
            "processor": processedBy == nil ? "iphone" : "mac",
            "ms": Int(duration * 1000),
            "words": YapLiveActivityFormat.wordCount(formatted),
            "empty": formatted.isEmpty
        ])

        // Spoken into a note: it is in the note and nowhere else. History is what the widgets
        // show and what a Mac is sent, and a note is in neither.
        if let note = context.note {
            let isHeard = notes.hear(context.textForDelivery(formatted), in: note)
            notes.endDictation(note, message: formatted.isEmpty ? "Nothing heard" : nil)
            if isHeard, !formatted.isEmpty {
                YapHaptics.success()
            }
            return
        }

        if let speech = context.keyboardNote {
            deliverToKeyboardNote(context.textForDelivery(formatted), speech: speech, requestId: context.requestId)
            return
        }

        if let onMurmur = context.onMurmur {
            onMurmur(context.textForDelivery(formatted))
            return
        }

        // A keyboard request that has since been replaced by another is not answered: the
        // keyboard is waiting on the new one.
        let keyboardIsWaiting = context.requestId != nil
            && (self.context?.requestId == nil || self.context?.requestId == context.requestId)

        guard !formatted.isEmpty else {
            if let requestId = context.requestId, keyboardIsWaiting {
                publishSession(status: .idle, requestId: requestId)
            }
            if context.isIsland {
                showIslandResult(startedAt: context.startedAt, text: "", completion: .nothingHeard)
            } else if context.source == .actionButton {
                quickDictate = .nothingHeard
            }
            return
        }

        if !context.isSandbox {
            currentRawText = rawText
            currentFormattedText = formatted
        }

        let item = YapDictationItem(
            rawText: rawText,
            formattedText: formatted,
            durationSeconds: duration,
            engineUsed: usedEngine,
            source: context.source,
            processedBy: processedBy ?? YapProcessedBy.onDevice(engine: usedEngine)
        )
        store.appendDictation(item)
        // "Tomorrow" is another day by now if midnight came in between. Only where the text
        // goes: what was stored just now is what was said.
        let delivered = context.textForDelivery(formatted)
        var outgoing = item
        outgoing.formattedText = delivered
        history = store.loadHistory()
        YapWidgetReloader.shared.note(.dictationsChanged)

        if let requestId = context.requestId, keyboardIsWaiting {
            keyboardSession = YapKeyboardSessionState(
                status: .completed,
                finalText: delivered,
                finalTextId: item.id,
                engineLabel: usedEngine.shortName,
                requestId: requestId
            )
            store.saveKeyboardSession(keyboardSession)
            endFinishing()
            extendVoiceBridge()
        }

        switch context.source {
        case .actionButton where context.isIsland:
            // The clipboard and history always get the text; the Mac is extra.
            copyAutomatically(delivered)
            deliverIslandDictation(outgoing, startedAt: context.startedAt)
            sync.requestAutoSync()
            return
        case .actionButton:
            copyAutomatically(delivered)
            quickDictate = .copied(delivered)
            deliverToMac(outgoing)
        case .app where settings.autoCopyDictations:
            copyAutomatically(delivered)
        default:
            break
        }

        if context.isSandbox {
            sandboxLastResult = delivered
            if settings.autoCopyDictations {
                copyAutomatically(delivered)
            }
            context.onSandboxResult?(delivered)
        }

        YapHaptics.success()
        sync.requestAutoSync()
    }

    /// What was said on Yap Keyboard's note card goes in the note. The keyboard is told that it is
    /// there, and not what it says.
    private func deliverToKeyboardNote(_ text: String, speech: YapNoteSpeech, requestId: UUID?) {
        let isWaiting = requestId != nil && (context?.requestId == nil || context?.requestId == requestId)
        let isContinued = continuedDraft == speech.noteID
        if isContinued { continuedDraft = nil }
        // Asked of the store: the lock may have come on without Yap having heard yet.
        guard !text.isEmpty, !settings.privacyLockEnabled, !store.loadPrivacyLockEnabled() else {
            if isContinued, text.isEmpty { dictationStatusBanner = "Nothing heard" }
            if isWaiting { publishSession(status: .idle, requestId: requestId) }
            return
        }
        let error = notes.add(text, for: speech)
        yapLog(.app, "keyboard.note", ["request": requestId, "saved": error == nil])
        // Its page is where the user has been reading it all along.
        if isContinued, error == nil { openDraft(speech.noteID) }
        guard isWaiting else { return }
        switch error {
        case nil: publishSession(status: .completed, requestId: requestId)
        // It came on just now, or since this was begun, and what was said is gone.
        case .privacyLocked?: publishSession(status: .idle, requestId: requestId)
        case .storage?: publishSession(status: .error, requestId: requestId, error: "Couldn’t save the note")
        }
        extendVoiceBridge()
    }

    private func failDictation(_ message: String) {
        let failed = context
        if failed?.keyboardNote != nil { continuedDraft = nil }
        if let failed { raisedDictations.settle(failed.id) }
        context = nil
        showsReturnToAppHint = false
        isDictating = false
        finishCountdown = nil
        if failed?.source == .actionButton {
            publishDictationActivity(false)
        }
        audioLevel = 0
        livePartialText = ""
        if let note = failed?.note {
            notes.endDictation(note, message: message)
        } else {
            dictationStatusBanner = message
        }
        failed?.onMurmur?(nil)
        yapLog(.app, "dictation.fail", ["source": failed?.source.rawValue, "request": failed?.requestId])
        if let requestId = failed?.requestId {
            publishSession(status: .error, requestId: requestId, error: message)
        }
        if let failed, failed.isIsland {
            islandStartFailed = true
            showIslandResult(startedAt: failed.startedAt, text: "", completion: .failed(message))
        } else if failed?.source == .actionButton {
            quickDictate = .failed(message)
        }
    }

    private func publishSession(
        status: YapKeyboardSessionStatus,
        requestId: UUID?,
        partial: String = "",
        level: Double = 0,
        error: String? = nil
    ) {
        keyboardSession = YapKeyboardSessionState(
            status: status,
            partialText: partial,
            audioLevel: level,
            errorMessage: error,
            engineLabel: settings.speechEngine.shortName,
            requestId: requestId
        )
        store.saveKeyboardSession(keyboardSession)
        // Anything but this is an end to it, or a new dictation.
        if status != .processing { endFinishing() }
    }

    func clearCurrentOutput() {
        currentRawText = ""
        currentFormattedText = ""
        livePartialText = ""
    }

    func deleteHistoryItem(_ item: YapDictationItem) {
        store.deleteDictation(id: item.id)
        search.forget(YapSearchForgotten(items: [item.id.uuidString]))
        history = store.loadHistory()
        YapWidgetReloader.shared.note(.dictationsChanged)
    }

    /// "Clear Dictation History": every dictation goes, and each is remembered as deleted
    /// so a later sync with a Mac does not bring it back.
    func clearDictationHistory() {
        let removed = store.loadHistory().map(\.id)
        guard !removed.isEmpty else { return }
        store.saveHistory([])
        var syncState = store.loadSyncState()
        for id in removed {
            syncState.rememberDeletedDictation(id)
        }
        store.saveSyncState(syncState)
        search.forget(YapSearchForgotten(items: Set(removed.map(\.uuidString))))
        history = []
        YapWidgetReloader.shared.note(.dictationsChanged)
        yapLog(.app, "history.cleared", ["count": removed.count])
    }

    /// A Copy button. What was copied on purpose goes wherever the clipboard goes, a Mac
    /// nearby included (Universal Clipboard).
    func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
        YapHaptics.light()
    }

    /// Copy, of something Privacy Lock hides. A menu that was opened before the lock came on is still
    /// there after it, so the saved settings are read again. Returns whether it was copied.
    func copyUnlessLocked(_ text: String) -> Bool {
        guard !isPrivacyLockOnOrUnknown else {
            YapVisualCaptureService.shared.refreshPrivacyLock()
            return false
        }
        copyToClipboard(text)
        return true
    }

    /// A finished dictation, copied without anybody pressing Copy. It stays on this iPhone:
    /// a dictation here never replaces what was just copied on a Mac.
    private func copyAutomatically(_ text: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
    }

    // MARK: - Action Button: Dictate & Copy

    /// The full-screen listening sheet: "Open Yap Dictation Screen", `yap://quick-dictate`
    /// and Try Quick Dictate. Asking again while listening finishes.
    func beginQuickDictate() {
        if isDictating, context?.source == .actionButton, quickDictate == .listening || context?.isIsland == true {
            stopDictation()
            return
        }
        // The sheet takes over from a Dynamic Island result that is still showing.
        if islandDictation != nil {
            cancelIslandDictation()
        }
        quickPasteTask?.cancel()
        quickDelivery = .clipboardOnly
        quickDictate = .listening
        startDictation(source: .actionButton)
    }

    func finishQuickDictate() {
        guard quickDictate == .listening else { return }
        stopDictation()
    }

    func dismissQuickDictate() {
        // Only the sheet's own dictation. One that has just been started in the Dynamic
        // Island, while the sheet was still showing an earlier result, is not the sheet's
        // to cancel as it goes away.
        if isDictating, context?.source == .actionButton, context?.isIsland != true {
            cancelDictation()
        }
        discardFinishingDictation { $0.source == .actionButton && !$0.isIsland }
        quickPasteTask?.cancel()
        quickDictate = nil
    }

    /// Whether an Action Button dictation is also sent to the paired Mac.
    var pastesToMac: Bool {
        sync.isPaired && settings.autoPasteToMacEnabled
    }

    /// Asks the paired Mac to paste the dictation into its focused field, alongside the
    /// clipboard copy that has already happened. Away from the Mac this ends quietly as
    /// "Copied to Clipboard".
    private func deliverToMac(_ item: YapDictationItem) {
        quickPasteTask?.cancel()
        guard pastesToMac else {
            quickDelivery = .clipboardOnly
            return
        }
        quickDelivery = .sendingToMac
        quickPasteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.sync.pasteToMac(
                id: item.id,
                text: item.formattedText,
                rawText: item.rawText,
                source: .actionButton
            )
            // A newer dictation, or closing the sheet, replaces this result.
            guard !Task.isCancelled, self.quickDictate == .copied(item.formattedText) else { return }
            self.quickDelivery = .done(YapPasteFeedback(outcome: outcome))
            if outcome.didPaste {
                YapHaptics.success()
            }
        }
    }

    // MARK: - Action Button: Dictation in the Dynamic Island

    /// Called by `YapQuickDictateIntent`: the Action Button and the Shortcuts action. The
    /// first press starts recording with only the Dynamic Island showing; the next one
    /// finishes.
    ///
    /// Starting returns once the Live Activity and the microphone are up, which is what
    /// lets iOS keep recording in the background. Finishing returns once the text has been
    /// transcribed, cleaned up and delivered: iOS keeps Yap awake while the intent that
    /// called this runs, and may suspend it the moment it returns.
    func toggleIslandDictation() async -> YapDictationIntentOutcome {
        await setIslandDictation(active: !isActionButtonDictationRunning)
    }

    /// The same for the Yap Dictate control, which says which of the two it wants.
    ///
    /// A dictation counts as running from the press that asked for it, not from the
    /// moment the microphone is up (`YapIslandStartGate`). In between, the Live Activity
    /// is being requested and nothing is recording yet:
    ///
    /// - a second On changes nothing, instead of starting a second session;
    /// - Off calls the start off. The press that started it then reports `.unchanged`,
    ///   never "the microphone failed", so Yap is not brought forward to record after all.
    func setIslandDictation(active: Bool) async -> YapDictationIntentOutcome {
        let isRecording = isDictating && context?.source == .actionButton
        switch islandStart.decide(wantsActive: active, isRecording: isRecording) {
        case .unchanged:
            // Already there. Make sure the control shows it.
            publishDictationActivity(active)
            return .unchanged
        case .cancelPendingStart:
            yapLog(.island, "dictation.start_called_off")
            cancelIslandDictation()
            await liveActivity.settle()
            return .unchanged
        case .finish:
            stopDictation()
            await awaitIslandDelivery()
            return .finished
        case .start:
            // With Yap on screen there is no Dynamic Island to look at: use the sheet.
            if UIApplication.shared.applicationState == .active {
                beginQuickDictate()
                return .openedInApp
            }
            return await startIslandDictation().intentOutcome
        }
    }

    /// The microphone could not be had in the background and iOS has brought Yap forward
    /// instead: the same dictation, on the listening sheet.
    func continueDictationInForeground() {
        yapLog(.island, "dictation.foreground_fallback")
        if islandDictation != nil {
            cancelIslandDictation()
        }
        guard !(isDictating && context?.source == .actionButton) else { return }
        beginQuickDictate()
    }

    /// Starts a dictation in the Dynamic Island. Returns how that went: started, called
    /// off before the microphone was touched, or no microphone.
    @discardableResult
    func startIslandDictation(autoStops: Bool = true) async -> YapIslandStartGate.StartResult {
        quickPasteTask?.cancel()
        islandEndTask?.cancel()
        if quickDictate != nil {
            // A result left on the sheet from an earlier dictation.
            quickDictate = nil
        }

        // The Live Activity first, and all the way into ActivityKit, before the audio
        // engine is touched. It is what entitles a recording started from the background
        // to keep running; an engine that starts ahead of it can be refused or cut off.
        let began = Date()
        // On record before the first wait, so that whatever is pressed during it finds a
        // dictation that is running.
        let startID = islandStart.begin()
        islandCaptureStarted = false
        islandStartFailed = false
        islandClock = YapRecordingClock(startedAt: began)
        islandWaveform = YapWaveformMeter(
            interval: YapWaveformMeter.interval(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        )
        islandDictation = .listening(startedAt: began)
        // The Yap Dictate control lights up at once, not when the microphone is up.
        publishDictationActivity(true)
        refreshLiveActivity()
        await liveActivity.settle()
        // Called off (Off, Cancel, the listening sheet taking over) or replaced while the
        // activity was being requested. Whoever did that has put everything back; this
        // start has nothing left to do, and the microphone was never asked for.
        guard islandStart.isPending(startID), islandDictation == .listening(startedAt: began) else {
            islandStart.finish(startID)
            yapLog(.island, "dictation.start_abandoned")
            return .cancelled
        }

        // `isDictating` is true from here, in the same turn the start comes off the
        // record: there is no moment in which the dictation is neither.
        startDictation(source: .actionButton, isIsland: true, autoStops: autoStops, startedAt: began)
        islandStart.finish(startID)
        yapLog(.island, "dictation.listening", ["auto_stops": autoStops, "activity": liveActivity.isShowing])

        // The microphone comes up a moment later: a permission check, the audio session,
        // and up to three attempts at starting the engine.
        let deadline = Date().addingTimeInterval(3.5)
        while !islandCaptureStarted, islandDictation == .listening(startedAt: began), Date() < deadline {
            // Over at once in a cancelled intent, instead of spinning on the main actor.
            // The dictation carries on; it is only the intent nobody waits for.
            guard await YapPolling.pause(0.04) else { break }
        }
        // Only a microphone that would not start counts as a failure. A dictation that
        // was finished or cancelled again while it was coming up is not one.
        return islandStartFailed ? .microphoneUnavailable : .started
    }

    /// "Done" in the Live Activity. A paused dictation is finished like any other: what
    /// was recorded before and after its pauses is transcribed together.
    func finishIslandDictation() {
        guard case .listening = islandDictation, isDictating, context?.isIsland == true else { return }
        stopDictation()
    }

    /// "Pause" and "Resume" in the Live Activity. While it is paused nothing is added to
    /// the recording and its clock stands still; the dictation itself stays open, so
    /// Resume carries on into the same recording.
    func setIslandDictationPaused(_ paused: Bool) {
        guard case .listening = islandDictation, isDictating, context?.isIsland == true else { return }
        guard islandClock?.isPaused != paused else { return }
        speechService.setDictationPaused(paused)
        // A pause is when a dictation gets old: the control is told again that it is
        // still going, now and once a minute for as long as the pause lasts.
        renewDictationActivity(force: true)
        let now = Date()
        if paused {
            islandClock?.pause(at: now)
            islandWaveform.hold()
        } else {
            islandClock?.resume(at: now)
        }
        finishCountdown = nil
        audioLevel = 0
        yapLog(.island, paused ? "dictation.paused" : "dictation.resumed", [
            "recorded_ms": islandClock.map { Int($0.elapsed(at: now) * 1000) }
        ])
        YapHaptics.light()
        refreshLiveActivity()
        YapWidgetReloader.shared.note(.sessionChanged)
    }

    /// One reading of the microphone's level, for the dictation's waveform. A finished
    /// bar goes to the Live Activity straight away; that is at most every 0.4 seconds.
    private func meterIslandLevel(_ level: Double) {
        guard case .listening = islandDictation, islandClock?.isPaused != true else { return }
        if islandWaveform.ingest(level: level, at: ProcessInfo.processInfo.systemUptime) {
            refreshLiveActivity()
        }
    }

    /// Waits until a stopped Action Button dictation has been delivered and its result is
    /// showing, or `YapIslandDictationTiming.finishSafetyCap` has passed.
    ///
    /// This is what keeps Yap running through the transcription, the clean-up and the
    /// paste: an App Intent's process is only guaranteed to stay awake until `perform()`
    /// returns.
    ///
    /// When the time runs out with the dictation still being finished, it is given up on
    /// here, before the intent returns. iOS may suspend Yap the moment it does, and the
    /// Live Activity would otherwise stay on "Transcribing…" with nothing left to press.
    func awaitIslandDelivery() async {
        let startedAt = Date()
        let outcome = await YapIslandDeliveryWait.run { self.isIslandDeliveryPending }
        switch outcome {
        case .delivered:
            break
        case .timedOut:
            abandonStalledIslandDelivery()
        case .cancelled:
            // iOS gave up on the intent. The dictation is still being delivered, and it
            // still must not be left on "Transcribing…" for ever.
            watchIslandDeliveryToItsEnd(since: startedAt)
        }
        if outcome != .cancelled {
            await liveActivity.settle()
        }
        yapLog(.island, "dictation.delivery_awaited", [
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000),
            "timed_out": outcome == .timedOut,
            "cancelled": outcome == .cancelled
        ])
    }

    /// The intent that was waiting for a delivery was cancelled, and has returned. What is
    /// left of `finishSafetyCap` is waited out here, in a task of its own that nobody can
    /// cancel, and a delivery that is still pending then is given up on as it would have
    /// been. Yap is kept awake for it by the background time a finishing dictation holds
    /// (`islandDictationIsFinishing`).
    private func watchIslandDeliveryToItsEnd(since startedAt: Date) {
        guard let dictation = islandDictation?.startedAt else { return }
        let left = YapIslandDictationTiming.finishSafetyCap - Date().timeIntervalSince(startedAt)
        Task { @MainActor [weak self] in
            // The same dictation, and not one started since: that one has its own wait.
            let outcome = await YapIslandDeliveryWait.run(cap: left) {
                self?.islandDictation?.startedAt == dictation && self?.isIslandDeliveryPending == true
            }
            guard outcome == .timedOut, let self, self.islandDictation?.startedAt == dictation else { return }
            self.abandonStalledIslandDelivery()
        }
    }

    /// The time an App Intent has is up and the Dynamic Island dictation is still being
    /// finished. Whatever was holding it up is called off and the activity is given a
    /// result (`YapIslandDictation.timedOut`), so it ends like any other dictation.
    ///
    /// What the result says depends on how far the dictation had got:
    ///
    /// - still with the recognizer: there are no words. "Couldn't Dictate".
    /// - being cleaned up: the words are kept as the recognizer heard them, unpolished.
    /// - on its way to the Mac or the keyboard: the words are already in history and on
    ///   the clipboard. "Copied to Clipboard", which is where they are.
    private func abandonStalledIslandDelivery() {
        guard let island = islandDictation, case .finishing(_, let pendingText) = island else { return }
        let stage: String
        var savedText: String?
        if isDictating, context?.isIsland == true {
            stage = "transcribing"
            // The recognizer's answer, if it ever comes, is for a dictation that is gone.
            cancelDictation()
        } else if let polishing = finishing, polishing.context.isIsland {
            stage = "polishing"
            discardFinishingDictation { $0.isIsland }
            savedText = keepUnpolishedDictation(polishing)
        } else {
            stage = "delivering"
            quickPasteTask?.cancel()
            savedText = pendingText
        }
        // Nothing is recording and nothing will be: the Yap Dictate control is redrawn as
        // off whatever it was last told. (Unless Yap's own listening sheet has started
        // a dictation of its own in the meantime, which is the control's to show.)
        if !(isDictating && context?.source == .actionButton) {
            publishDictationActivity(false, forcesReload: true)
        }
        yapLog(.island, "dictation.delivery_timed_out", ["stage": stage, "kept_text": savedText != nil])
        guard case .completed(let startedAt, let text, let completion)? = island.timedOut(savedText: savedText) else {
            return
        }
        showIslandResult(startedAt: startedAt, text: text, completion: completion)
    }

    /// A dictation whose clean-up was called off: what the recognizer heard goes to
    /// history and the clipboard as it is. Returns the text that was kept.
    private func keepUnpolishedDictation(_ polishing: FinishingDictation) -> String? {
        let text = polishing.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        currentRawText = polishing.rawText
        currentFormattedText = text
        store.appendDictation(YapDictationItem(
            rawText: polishing.rawText,
            formattedText: text,
            durationSeconds: YapDictationDuration.saved(polishing.recordedSeconds),
            engineUsed: polishing.usedEngine,
            source: polishing.context.source
        ))
        history = store.loadHistory()
        let delivered = polishing.context.textForDelivery(text)
        copyAutomatically(delivered)
        sync.requestAutoSync()
        return delivered
    }

    /// An Action Button dictation has been stopped and its text is still on its way.
    private var isIslandDeliveryPending: Bool {
        if isDictating, context?.source == .actionButton { return true }
        if let finishing, finishing.context.source == .actionButton { return true }
        if case .finishing = islandDictation { return true }
        return quickDelivery == .sendingToMac
    }

    /// "Cancel" in the Live Activity: nothing is kept.
    func cancelIslandDictation() {
        guard islandDictation != nil else { return }
        // A start that is still waiting for its Live Activity finds this out when it
        // comes back, and goes no further.
        islandStart.cancel()
        if isDictating, context?.isIsland == true {
            cancelDictation()
        } else if !(isDictating && context?.source == .actionButton) {
            // Cancelled before the microphone was up: the control goes dark again too.
            publishDictationActivity(false)
        }
        discardFinishingDictation { $0.isIsland }
        quickPasteTask?.cancel()
        islandEndTask?.cancel()
        islandDictation = nil
        islandClock = nil
        refreshLiveActivity()
        releaseIslandBackgroundTime()
    }

    /// The microphone has stopped, by a pause, a second press or Done.
    private func islandDictationIsFinishing() {
        guard context?.isIsland == true, case .listening(let startedAt) = islandDictation else { return }
        // Recording is what kept Yap running in the background; the clean-up, the paste
        // and the result still have to happen.
        holdIslandBackgroundTime()
        // Whatever the clock says now is what was recorded.
        islandClock?.resume(at: Date())
        islandDictation = .finishing(startedAt: startedAt, text: livePartialText)
        refreshLiveActivity()
    }

    /// Delivers the dictation and shows where it went.
    ///
    /// If Yap Keyboard is on screen in the app in front, the text is typed there at the
    /// cursor: no app switch, and nothing sent to the Mac, which is not where the user is
    /// looking. Otherwise the paired Mac is asked to paste it. The clipboard and history
    /// have it either way.
    private func deliverIslandDictation(_ item: YapDictationItem, startedAt: Date) {
        quickPasteTask?.cancel()
        holdIslandBackgroundTime()
        let text = item.formattedText
        // Which paired Mac transcribed and cleaned it up, when one did: the result says so.
        let processedBy = item.processedBy
        let route = YapKeyboardDirectInsert.route(presence: store.loadActiveKeyboardPresence())
        guard pastesToMac || route != .standard else {
            showIslandResult(
                startedAt: startedAt,
                text: text,
                completion: YapDictationCompletion(outcome: nil, text: text).processed(by: processedBy)
            )
            return
        }
        islandDictation = .finishing(startedAt: startedAt, text: text)
        refreshLiveActivity()
        quickPasteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if case .keyboard(let documentID) = route {
                let handled = await self.insertThroughKeyboard(item, documentID: documentID)
                guard !Task.isCancelled, self.islandDictation == .finishing(startedAt: startedAt, text: text) else { return }
                if handled {
                    self.showIslandResult(
                        startedAt: startedAt,
                        text: text,
                        completion: .insertedInKeyboard(text: text).processed(by: processedBy)
                    )
                    return
                }
            }
            var outcome: YapMacPasteOutcome?
            if self.pastesToMac {
                outcome = await self.sync.pasteToMac(
                    id: item.id,
                    text: text,
                    rawText: item.rawText,
                    source: .actionButton
                )
            }
            // A newer dictation, or Cancel, replaces this result.
            guard !Task.isCancelled, self.islandDictation == .finishing(startedAt: startedAt, text: text) else { return }
            self.showIslandResult(
                startedAt: startedAt,
                text: text,
                completion: YapDictationCompletion(outcome: outcome, text: text).processed(by: processedBy)
            )
        }
    }

    /// Hands the text to Yap Keyboard and waits a moment to hear that it has it. Returns
    /// `false` when the keyboard did not answer: it has gone away since, and the text goes
    /// the usual way instead.
    private func insertThroughKeyboard(_ item: YapDictationItem, documentID: String) async -> Bool {
        let startedAt = Date()
        store.postKeyboardDelivery(YapKeyboardDirectDelivery(
            id: item.id,
            text: item.formattedText,
            documentID: documentID
        ))
        let deadline = startedAt.addingTimeInterval(YapKeyboardDirectInsert.ackTimeout)
        var ack = store.loadKeyboardDeliveryAck()
        while !YapKeyboardDirectInsert.isHandled(ack, for: item.id), ack?.id != item.id, Date() < deadline {
            // Over at once in a cancelled task, like a keyboard that did not answer in
            // time: the text is withdrawn below and delivered the usual way.
            guard await YapPolling.pause(0.03) else { break }
            ack = store.loadKeyboardDeliveryAck()
        }
        var handled = YapKeyboardDirectInsert.isHandled(ack, for: item.id)
        if !handled, ack?.id != item.id {
            // Withdrawn, so a keyboard that wakes up late does not type it after all. If
            // it is no longer there to withdraw, the keyboard took it a moment ago and
            // its answer is still on the way: it has the text.
            handled = store.consumeKeyboardDelivery() == nil
        }
        yapLog(.island, "keyboard.direct_insert", [
            "outcome": ack?.id == item.id ? ack?.outcome.rawValue : "no_answer",
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])
        return handled
    }

    /// Shows the result for a few seconds, then ends the Live Activity. The same for a
    /// meeting that was just saved.
    ///
    /// The first time the activity shows a result it is sent with an alert, which opens
    /// the Dynamic Island by itself: the user was not looking at Yap, and this is how they
    /// learn that the text is on the clipboard.
    private func showIslandResult(startedAt: Date, text: String, completion: YapDictationCompletion) {
        holdIslandBackgroundTime()
        islandClock = nil
        islandDictation = .completed(startedAt: startedAt, text: text, completion: completion)
        yapLog(.island, "dictation.result", ["kind": completion.kind.rawValue, "words": completion.wordCount])
        if completion.isSuccess {
            YapHaptics.success()
        } else {
            YapHaptics.warning()
        }
        refreshLiveActivity()

        islandEndTask?.cancel()
        islandEndTask = Task { @MainActor [weak self] in
            // The seconds the result stays up are counted from the moment it is up. With
            // updates still waiting in front of it, counting from now would take the
            // result away again before anybody had seen it.
            await self?.liveActivity.settle()
            try? await Task.sleep(for: .milliseconds(Int(YapIslandDictationTiming.completedDisplay * 1000)))
            guard !Task.isCancelled, let self else { return }
            guard let island = self.islandDictation, island.isCompleted, island.startedAt == startedAt else { return }
            await self.endIslandDictation(island)
        }
    }

    /// The result has been shown. The activity goes back to the session running underneath,
    /// or ends: out of the Dynamic Island at once, off the Lock Screen a few seconds later.
    private func endIslandDictation(_ island: YapIslandDictation) async {
        islandDictation = nil
        if currentLiveSession() != nil {
            refreshLiveActivity()
        } else {
            liveActivity.end(
                showing: islandSnapshot(island),
                until: Date().addingTimeInterval(YapIslandDictationTiming.lockScreenLinger)
            )
        }
        await liveActivity.settle()
        releaseIslandBackgroundTime()
    }

    private func islandSnapshot(_ island: YapIslandDictation) -> YapLiveSessionSnapshot {
        let locked = settings.privacyLockEnabled
        switch island {
        case .listening(let startedAt):
            return .dictating(
                startedAt: startedAt,
                isListening: true,
                privacyLockEnabled: locked,
                finishCountdown: finishCountdown,
                waveform: islandWaveform.bars,
                clock: islandClock
            )
        case .finishing(let startedAt, _):
            // No words until the result: the activity shows that it is working.
            return .dictating(
                startedAt: startedAt,
                isListening: false,
                privacyLockEnabled: locked,
                waveform: islandWaveform.bars,
                clock: islandClock
            )
        case .completed(let startedAt, let text, let completion):
            return .completed(
                startedAt: startedAt,
                text: text,
                completion: completion,
                privacyLockEnabled: locked
            )
        }
    }

    private func holdIslandBackgroundTime() {
        guard islandBackgroundTask == .invalid else { return }
        islandBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Yap dictation result") { [weak self] in
            // Ended before the handler returns. iOS suspends Yap the moment it does, and
            // ends an app whose background task is still open then: a task started from
            // here would be run too late, or not at all.
            self?.releaseIslandBackgroundTime()
        }
    }

    private func releaseIslandBackgroundTime() {
        guard islandBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(islandBackgroundTask)
        islandBackgroundTask = .invalid
    }

    // MARK: - Keyboard Sandbox

    /// The in-app sandbox drives the same dictation pipeline directly, with no app switch.
    var sandboxPhase: YapKeyboardVoicePhase {
        guard isDictating, context?.isSandbox == true else { return .ready }
        return .listening(hold: activeTrigger == .hold)
    }

    func sandboxStart(trigger: YapDictationTrigger, onResult: @escaping (String) -> Void) {
        startDictation(source: .keyboard, trigger: trigger, isSandbox: true, onSandboxResult: onResult)
    }

    // MARK: - Notes

    /// The microphone on a note's page: starts a dictation into that note, or finishes the one
    /// it has.
    func toggleNoteDictation(_ id: UUID) {
        if let note = notes.page.dictation, note.noteID == id {
            // Already finished, it is being cleaned up: there is nothing to press for.
            if isDictating, context?.note == note { stopDictation() }
            return
        }
        guard !settings.privacyLockEnabled, let note = notes.beginDictation(in: id) else { return }
        startDictation(source: .app, note: note)
    }

    /// The page of a note goes away, and its dictation with it.
    func closeNote(_ id: UUID) {
        cancelNoteDictation()
        notes.closePage(id)
    }

    func deleteNote(_ id: UUID) {
        if notes.page.dictation?.noteID == id {
            cancelNoteDictation()
        }
        notes.remove(id)
        search.forget(YapSearchForgotten(items: [id.uuidString]))
    }

    /// Stops the dictation into a note, wherever it has got to. Any other goes on. What was
    /// heard so far stays in the note: words that only wait to be cleaned up are put there as
    /// they were said.
    private func cancelNoteDictation() {
        if isDictating, context?.note != nil {
            cancelDictation()
        }
        if let finishing, let note = finishing.context.note {
            notes.hear(finishing.context.textForDelivery(finishing.rawText), in: note)
        }
        discardFinishingDictation { $0.note != nil }
    }

    /// The same for what is said on Yap Keyboard's note card, for when Privacy Lock comes on.
    /// Nothing of it is in the note yet, and nothing of it gets there.
    private func cancelKeyboardNoteDictation() {
        if isDictating, context?.keyboardNote != nil {
            cancelDictation()
        }
        discardFinishingDictation { $0.keyboardNote != nil }
        keyboardNoteTasks.values.forEach { $0.cancel() }
        keyboardNoteTasks = [:]
        forgetCancelledDictation()
        continuedDraft = nil
    }

    // MARK: - Scratchpad Drafts from Yap Keyboard

    /// The dictation being taken goes into this note from here on: not into a field, nor into
    /// history, nor on the clipboard, nor to a paired Mac. Everything said so far goes with it.
    ///
    /// Said twice it is done once. Returns whether that is where it goes now: never once Privacy
    /// Lock is on, also if it was going there before.
    private func retargetDictation(_ requestId: UUID?, into noteID: UUID?, isDraft: Bool) -> Bool {
        guard let requestId, let noteID, isDictating, let mine = context, mine.requestId == requestId,
              mine.note == nil else { return false }
        // Asked of the store too: the lock may have come on without Yap having heard yet.
        guard !settings.privacyLockEnabled, !store.loadPrivacyLockEnabled(), store.draftsUnlockedGeneration != nil
        else { return false }
        if mine.keyboardNote?.noteID == noteID { return true }
        guard let speech = notes.listen(for: noteID, asDraft: isDraft) else { return false }
        context?.keyboardNote = speech
        speechService.keepDictationOnThisIPhone()
        yapLog(.app, "dictation.retargeted", ["request": requestId, "draft": isDraft])
        return true
    }

    /// Does what a command says of where its dictation goes, if it says anything. One that may not go
    /// into its draft is thrown away, and the keyboard is told. It is never finished as one for the
    /// field instead: that would type it, keep it in history and send it to a paired Mac.
    ///
    /// - Returns: `false` when it was thrown away.
    private func putWhereItGoes(_ command: YapKeyboardCommand) -> Bool {
        guard command.noteID != nil, isDictating, let requestId = command.requestId,
              context?.requestId == requestId else { return true }
        guard !retargetDictation(requestId, into: command.noteID, isDraft: command.isDraft == true) else { return true }
        yapLog(.app, "dictation.draft_refused", ["request": requestId])
        cancelDictation()
        publishSession(status: .idle, requestId: requestId)
        return false
    }

    /// What has to be there for Undo, taken right before the dictation is cancelled.
    private func dictationToKeep(for command: YapKeyboardCommand) -> CancelledDictation? {
        guard let noteID = command.noteID, let mine = context, let requestId = mine.requestId,
              !settings.privacyLockEnabled,
              // From before Privacy Lock could come on: the writer takes nothing that is not.
              let speech = notes.listen(for: noteID, asDraft: command.isDraft == true),
              let recording = speechService.recordingToKeep(),
              let take = YapCancelledTake(
                  requestID: requestId, noteID: noteID, isDraft: command.isDraft == true, heard: livePartialText,
                  startedAt: mine.startedAt, wasListening: true, generation: store.draftsUnlockedGeneration,
                  isSpoken: UIAccessibility.isVoiceOverRunning)
        else { return nil }
        var ended = mine
        ended.endedAt = Date()
        return CancelledDictation(take: take, context: ended, recording: recording, speech: speech)
    }

    /// Holds on to it for as long as Undo is on the keyboard's bar. In memory: it is on no disk, and
    /// nobody has read it.
    private func keepCancelledDictation(_ cancelled: CancelledDictation?) {
        forgetCancelledDictation()
        guard let cancelled else { return }
        cancelledDictation = cancelled
        // Or a Yap that is suspended would have it for as long as that lasts.
        cancelledHold = YapBackgroundHold(name: "yap.dictation.undo")
        cancelledExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(cancelled.take.window + YapCancelledTake.grace))
            guard !Task.isCancelled else { return }
            self?.forgetCancelledDictation()
        }
    }

    private func forgetCancelledDictation() {
        cancelledExpiry?.cancel()
        cancelledExpiry = nil
        cancelledDictation = nil
        cancelledHold?.end()
        cancelledHold = nil
    }

    /// Undo on the keyboard: the dictation is read after all, and goes into the draft that was named
    /// as it was cancelled.
    private func restoreCancelledDictation(_ command: YapKeyboardCommand) {
        guard let requestId = command.requestId, let cancelledId = command.cancelledRequestId else { return }
        if isDictating, context?.requestId == cancelledId {
            // Undo took the place of Cancel before Yap had read that: it is still being taken.
            guard retargetDictation(cancelledId, into: command.noteID, isDraft: command.isDraft == true) else {
                cancelDictation()
                return publishSession(status: .idle, requestId: requestId)
            }
            context?.requestId = requestId
            return stopDictation()
        }
        let cancelled = cancelledDictation
        forgetCancelledDictation()
        guard let cancelled, cancelled.take.requestID == cancelledId, !settings.privacyLockEnabled,
              cancelled.take.isRestorable(generation: store.draftsUnlockedGeneration, grace: YapCancelledTake.grace) else {
            yapLog(.app, "dictation.not_restored", ["request": requestId])
            return publishSession(status: .idle, requestId: requestId)
        }
        yapLog(.app, "dictation.restored", ["request": requestId, "ms": Int(cancelled.recording.seconds * 1000)])
        publishSession(status: .processing, requestId: requestId)
        noteFinishing(.local, requestId: requestId)
        keyboardProgress?.audioSeconds = cancelled.recording.seconds
        stampProgress()
        let options = YapDictationOptions(settings: settings, learned: store.loadLearnedCorrections())
        let id = UUID()
        keyboardNoteTasks[id] = Task { @MainActor [weak self] in
            var text = await self?.speechService.read(cancelled.recording) ?? ""
            if !Task.isCancelled, text.contains(where: { !$0.isWhitespace }) {
                self?.noteFinishing(.formatting, requestId: requestId)
                text = await YapNeuralPipeline.finish(text, options: options, source: cancelled.context.source.rawValue).text
                text = await YapOfflineTranslationService.shared.translateDictation(text).text
            }
            guard let self else { return }
            self.keyboardNoteTasks[id] = nil
            // Privacy Lock came on, or was on for a moment without Yap having heard: nothing is kept.
            guard !Task.isCancelled,
                  cancelled.take.isUntouchedByLock(generation: self.store.draftsUnlockedGeneration) else {
                if self.keyboardSession.requestId == requestId { self.publishSession(status: .idle, requestId: requestId) }
                return
            }
            self.deliverToKeyboardNote(
                cancelled.context.textForDelivery(text), speech: cancelled.speech, requestId: requestId)
        }
    }

    /// "Continue in Yap" on the keyboard: a dictation that is still being taken goes on here, on a
    /// page of its own, and becomes the draft it is for. A draft that is done opens.
    private func continueDraft(requestId: UUID, noteID: UUID) {
        isShowingCatchUpSheet = false
        guard !settings.privacyLockEnabled, store.draftsUnlockedGeneration != nil else {
            // The wall says that it is locked, and nothing of it.
            return openNotes()
        }
        let isRunning = retargetDictation(requestId, into: noteID, isDraft: true)
        yapLog(.app, "draft.continued", ["request": requestId, "running": isRunning])
        if isRunning || finishing?.context.keyboardNote?.noteID == noteID {
            continuedDraft = noteID
        } else {
            openDraft(noteID)
        }
    }

    /// The draft on its page, over the wall.
    private func openDraft(_ noteID: UUID) {
        continuedDraft = nil
        notes.open()
        // The keyboard may have written it a moment ago.
        notes.refresh()
        openNotes()
        meetingsNavigation.path.append(.note(noteID))
    }

    // MARK: - Warm Voice Bridge

    var isVoiceBridgeWarm: Bool {
        guard let bridgeWarmUntil else { return false }
        return speechService.isEngineHot && Date() < bridgeWarmUntil
    }

    private var keepWarmInterval: TimeInterval {
        TimeInterval(max(1, settings.bridgeKeepWarmMinutes) * 60)
    }

    /// Opens the microphone engine and starts stamping the heartbeat the keyboard looks for.
    /// Has to begin while Yap is in the foreground; from then on it survives in the background.
    func startVoiceBridge() {
        if bridgeWarmUntil == nil {
            bridgeStartedAt = Date()
        }
        voiceBridgeMessage = nil
        bridgeWarmUntil = Date().addingTimeInterval(keepWarmInterval)
        yapLog(.app, "bridge.start", ["minutes": settings.bridgeKeepWarmMinutes])
        isVoiceBridgeStarting = true
        Task { @MainActor in
            let started = await self.speechService.beginKeepingWarm()
            self.isVoiceBridgeStarting = false
            // Turned off again while the microphone, or its prompt, was coming up. The
            // microphone is started off the main thread, so there is time for that: it
            // is not reported as a microphone that could not be had.
            guard self.bridgeWarmUntil != nil else {
                self.speechService.stopKeepingWarm()
                return
            }
            guard started else {
                self.bridgeWarmUntil = nil
                self.bridgeStartedAt = nil
                self.store.clearBridgeStatus()
                let message = "Yap needs microphone access to dictate from the keyboard."
                self.dictationStatusBanner = message
                self.voiceBridgeMessage = message
                yapLog(.app, "bridge.start_failed")
                return
            }
            self.bridgeTicks = 0
            self.bridgeTick()
            self.scheduleBridgeHeartbeat()
        }
    }

    private func scheduleBridgeHeartbeat() {
        bridgeTimer?.invalidate()
        bridgeTimer = Timer.scheduledTimer(
            withTimeInterval: YapBridgeTiming.heartbeatInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.bridgeTick()
            }
        }
    }

    func stopVoiceBridge() {
        if bridgeWarmUntil != nil {
            yapLog(.app, "bridge.stop", [
                "seconds": bridgeStartedAt.map { Int(Date().timeIntervalSince($0)) }
            ])
        }
        bridgeTimer?.invalidate()
        bridgeTimer = nil
        bridgeWarmUntil = nil
        bridgeStartedAt = nil
        showsReturnToAppHint = false
        speechService.stopKeepingWarm()
        store.clearBridgeStatus()
        noteVoiceBridge(isWarm: false)
    }

    /// Each keyboard dictation pushes the end of the keep-warm window out again.
    private func extendVoiceBridge() {
        guard bridgeWarmUntil != nil else { return }
        bridgeWarmUntil = Date().addingTimeInterval(keepWarmInterval)
    }

    private func bridgeTick() {
        guard let until = bridgeWarmUntil else { return }
        let now = Date()
        if now >= until, !isDictating {
            yapLog(.app, "bridge.timeout")
            stopVoiceBridge()
            return
        }
        bridgeTicks += 1
        // One line a minute: enough to see in the log when the heartbeat stopped.
        if bridgeTicks % 30 == 1 {
            yapLog(.app, "bridge.heartbeat", [
                "engine_hot": speechService.isEngineHot,
                "remaining_s": Int(until.timeIntervalSince(now)),
                "capturing": isDictating
            ])
        }
        guard speechService.isEngineHot else {
            // The engine is gone; say so, so the keyboard offers a wake instead of waiting.
            store.clearBridgeStatus()
            noteVoiceBridge(isWarm: false)
            return
        }
        store.writeBridgeHeartbeat(
            now: now,
            warmUntil: max(until, now.addingTimeInterval(YapBridgeTiming.heartbeatFreshness)),
            isCapturing: isDictating
        )
        noteVoiceBridge(isWarm: true)
    }

    private func bridgeDidCool() {
        yapLog(.app, "bridge.engine_lost", ["bridge_on": bridgeWarmUntil != nil])
        store.clearBridgeStatus()
        noteVoiceBridge(isWarm: false)
    }

    /// Has the widgets that show the voice bridge drawn again when it warms up or cools
    /// down. The heartbeats in between, one every second or two, are not passed on: no
    /// widget shows them, and the system allows only so many reloads a day.
    private func noteVoiceBridge(isWarm: Bool) {
        guard isWarm != widgetBridgeIsWarm else { return }
        widgetBridgeIsWarm = isWarm
        YapWidgetReloader.shared.note(.computeChanged)
    }

    // MARK: - Ambient & Meetings

    func toggleAmbientListening() {
        if isAmbientListening {
            endAmbientListening()
        } else {
            beginAmbientListening()
            startConversationCapture()
        }
    }

    /// Sets Ambient Listening up as on. The microphone is started by the caller.
    private func beginAmbientListening() {
        isAmbientListening = true
        settings.ambientListeningEnabled = true
        saveSettings()

        yapLog(.app, "ambient.toggle", ["on": true])
        ambientStartedAt = Date()
        ambientEndedAt = nil
        ambientStatusMessage = nil
        noteTimelineGap()
        publishAmbientActivity(true)
    }

    /// Turns Ambient Listening off, and nothing else. A meeting that is being recorded
    /// on top of it keeps the microphone (`stopConversationCaptureIfIdle`) and goes on.
    private func endAmbientListening() {
        // Its last words are about to be kept. A meeting on top of it goes on recording.
        if activeMeeting == nil { ghost.settleHold() }
        isAmbientListening = false
        settings.ambientListeningEnabled = false
        saveSettings()

        yapLog(.app, "ambient.toggle", ["on": false, "meeting": activeMeeting != nil])
        let startedAt = ambientStartedAt
        ambientStartedAt = nil
        ambientEndedAt = Date()
        forgetAmbientVoices()
        noteTimelineGap()
        publishAmbientActivity(false)
        stopConversationCaptureIfIdle()
        finalizeSession(named: "Ambient Session", startedAt: startedAt)
    }

    /// What the voices of Ambient Listening sounded like, and the speaker model with them.
    private func forgetAmbientVoices() {
        ambientSpeakers = YapAmbientSpeakerSession()
        Task { [weak self] in
            await YapMobileDiarizer.shared.end(meeting: YapMobileDiarizer.ambientSession)
            // The last words were still being measured, and that had the model loaded again.
            try? await Task.sleep(for: .seconds(15))
            guard let self, !self.isAmbientListening || self.settings.privacyLockEnabled else { return }
            await YapMobileDiarizer.shared.end(meeting: YapMobileDiarizer.ambientSession)
        }
    }

    /// Called by the Yap Ambient control and the Ambient Listening shortcut, which say
    /// whether they want it started, stopped or toggled.
    ///
    /// Starting from the background has the same order as a meeting started there
    /// (`setMeetingRecording`): the Live Activity first, all the way into ActivityKit, and
    /// only then the microphone. Returns once both are up, or once it is off.
    ///
    /// Only Ambient Listening is ever touched (`YapSessionControlPolicy.ambient`). Off
    /// under a meeting that is being recorded leaves the meeting recording; on under one
    /// joins the microphone the meeting already has.
    func runAmbientListening(_ action: YapSessionToggleAction) async -> YapDictationIntentOutcome {
        guard let step = YapSessionControlPolicy.ambient(action, in: sessionControlState) else {
            // Already there. The control was just pressed: make sure it shows it.
            publishAmbientActivity(isAmbientListening, forcesReload: true)
            return .unchanged
        }
        guard step == .startAmbient else {
            endAmbientListening()
            refreshLiveActivity()
            await liveActivity.settle()
            return .finished
        }
        beginAmbientListening()
        let startedAt = ambientStartedAt
        refreshLiveActivity()
        await liveActivity.settle()
        // Turned off again while the Live Activity was coming up.
        guard isAmbientListening, ambientStartedAt == startedAt else { return .unchanged }
        #if targetEnvironment(simulator)
        startConversationCapture()
        return .started
        #else
        if let failure = await beginConversationCapture() {
            conversationCaptureFailed(failure)
            refreshLiveActivity()
            await liveActivity.settle()
            return .microphoneUnavailable
        }
        // Turned off again while the microphone was coming up. That is not a microphone
        // that failed: Yap is not brought forward for it.
        guard isAmbientListening, ambientStartedAt == startedAt else { return .unchanged }
        return .started
        #endif
    }

    /// The microphone could not be had in the background and iOS has brought Yap forward
    /// instead: Ambient Listening is turned on from here, on the Ambient tab.
    func startAmbientInForeground() {
        yapLog(.app, "ambient.foreground_fallback")
        showAmbientTab()
        guard !isAmbientListening else { return }
        toggleAmbientListening()
    }

    /// iOS has given the microphone back after a call, Siri, or another app's recording.
    /// With "Resume After Calls & Interruptions" off, Ambient Listening ends here instead of
    /// being picked up again: it is turned off the way the Stop button turns it off, its
    /// session is saved, and its Live Activity goes. A meeting that is being recorded is
    /// not Ambient Listening and carries on. Returns whether the audio engine is to be
    /// brought back (`YapAmbientResumePolicy`).
    private func microphoneCameBack(systemAllowsResume: Bool) -> Bool {
        let decision = YapAmbientResumePolicy.afterInterruption(
            autoResume: settings.autoResumeAmbientAfterInterruption,
            isAmbientListening: isAmbientListening,
            isMeetingActive: activeMeeting != nil,
            keepsBridgeWarm: speechService.keepsEngineWarm,
            systemAllowsResume: systemAllowsResume
        )
        if decision.endsAmbientListening {
            yapLog(.app, "ambient.not_resumed", [
                "meeting": activeMeeting != nil,
                "should_resume": systemAllowsResume
            ])
            toggleAmbientListening()
            ambientStatusMessage = YapAmbientResumePolicy.stoppedMessage
            refreshLiveActivity()
        }
        return decision.revivesEngine
    }

    /// "Auto-Start on App Open": Ambient Listening comes on when Yap is opened, once per
    /// launch. Not while something else has the microphone or the screen: a dictation, the
    /// keyboard waiting for one, or the Action Button's sheet. Asked at launch, or once the
    /// setup guide is off the screen when that was shown first.
    func startAmbientAtLaunchIfAsked() {
        let starts = ambientAutoStart.consider(
            isEnabled: settings.autoStartAmbientOnLaunch,
            isAmbientListening: isAmbientListening,
            isMeetingActive: activeMeeting != nil,
            isMicrophoneOrScreenTaken: isDictating || showsReturnToAppHint
                || quickDictate != nil || islandDictation != nil
        )
        guard starts else { return }
        yapLog(.app, "ambient.auto_start")
        toggleAmbientListening()
    }

    func toggleMeetingRecording() {
        if activeMeeting != nil {
            stopMeetingRecording()
        } else if beginMeetingRecording() {
            startConversationCapture()
        }
    }

    /// Sets a meeting up as being recorded. The microphone is started by the caller.
    /// Returns `false` when no meeting was started: one is running already, or a
    /// dictation has the microphone.
    ///
    /// A meeting is not started while a dictation is running (`YapMicrophoneOwnership`).
    /// It would begin with no microphone, a clock counting time in which nothing is
    /// recorded, and "Meeting Saved" at the end of it for a meeting with nothing in it.
    /// The other way round is fine: a dictation started during a meeting pauses it.
    ///
    /// Nor is one started while the meeting before it is still being saved
    /// (`YapMeetingSave`). That is over in `YapMeetingTiming.drainTimeout` seconds at
    /// most; until then the activity is the earlier meeting's, showing "Saving Meeting…".
    @discardableResult
    private func beginMeetingRecording() -> Bool {
        guard activeMeeting == nil else { return false }
        // Whoever is in a meeting with contacts was told that only words are taken down. This would take their voices.
        // Nor while they are being let into one.
        if let obstacle = spaces.recordingObstacle {
            ambientStatusMessage = obstacle
            publishMeetingActivity(false, forcesReload: true)
            YapHaptics.warning()
            return false
        }
        let start = YapMicrophoneOwnership.meetingStart(
            isDictating: isDictating || islandStart.isStarting,
            isSavingMeeting: finishingMeeting != nil
        )
        guard start == .start else {
            let isSaving = start == .rejectedWhileSaving
            yapLog(.app, "meeting.rejected", ["why": isSaving ? "saving" : "dictating"])
            ambientStatusMessage = isSaving
                ? YapMicrophoneOwnership.savingMessage
                : YapMicrophoneOwnership.dictatingMessage
            // The control that asked is put back to off: nothing is being recorded.
            publishMeetingActivity(false, forcesReload: true)
            YapHaptics.warning()
            return false
        }
        // Nobody can let them in any more once this records. They can still join afterwards.
        if spaces.table.session.phase == .unheard { spaces.table.session.leave() }
        yapLog(.app, "meeting.toggle", ["on": true])
        let now = Date()
        let meeting = YapMeetingSession(
            // Until it is over and named after what was said (`nameMeeting`).
            title: YapMeetingTitle.placeholder(for: now),
            startedAt: now,
            isActive: true,
            participants: ["You", "Maya", "Alex"]
        )
        activeMeeting = meeting
        meetings.insert(meeting, at: 0)
        store.saveMeetings(meetings)
        ambientStatusMessage = nil
        isMeetingPaused = false
        isMeetingMicMuted = false
        var clock = YapRecordingClock(startedAt: now)
        if speechService.isAmbientCapturePaused {
            // Ambient Listening is on underneath and iOS has its microphone (a call).
            clock.pause(at: now, reason: .interruption)
        }
        if isGhostPaused { clock.pause(at: now, reason: .user) }
        meetingClock = clock
        noteTimelineGap(at: now)
        meetingWaveform = YapWaveformMeter(
            interval: YapWaveformMeter.interval(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        )
        // Every utterance cut from now on is this meeting's. The one being said right
        // now, to Ambient Listening, is cut here and stays Ambient's.
        // Its audio is kept for its page to play back when that is switched on. Set
        // up before the first buffer is the meeting's.
        if settings.keepMeetingAudio {
            YapMeetingAudioRecorder.shared.begin(meeting: meeting.id)
        }
        speechService.setCaptureMeeting(meeting.id)
        meetingStem.begin()
        // Its speakers are told apart from the first sentence on. The speaker model, if
        // this iPhone has it, is loaded now, off the main thread, so it is there before
        // that sentence ends.
        speakerSessions[meeting.id] = YapMeetingSpeakerSession(meetingID: meeting.id)
        let meetingID = meeting.id
        Task.detached(priority: .utility) {
            await YapMobileDiarizer.shared.begin(meeting: meetingID)
        }
        startMeetingLevelTimer()
        publishMeetingActivity(true)
        // Ambient Listening, if on, carries on underneath: its control stays lit.
        renewAmbientActivity(force: true)
        // Heard at once when the microphone is already on. Otherwise once it is.
        meetingStartWasHeard = playSound(.press)
        return true
    }

    /// Stops the meeting and saves it. Returns the work that saves it, for a caller
    /// that has to wait for it; `nil` when no meeting was being recorded.
    ///
    /// The recording ends here, at once. The meeting is saved a moment later: its last
    /// sentence has been cut from the microphone but is still being transcribed, and
    /// counting the turns and saying "Meeting Saved" before it is in gave the wrong
    /// count and a transcript without its ending. The wait is short and has a limit
    /// (`YapMeetingTiming.drainTimeout`), and runs under a background task so that
    /// locking the iPhone does not cut it off. Words that arrive after the limit still
    /// go to this meeting, never to the next: each utterance carries the meeting it was
    /// said in.
    ///
    /// - Parameter announces: show "Meeting Saved" in the Live Activity, with the alert
    ///   that opens the Dynamic Island. Not for a meeting that never got a microphone.
    @discardableResult
    private func stopMeetingRecording(announces: Bool = true) -> Task<Void, Never>? {
        guard var meeting = activeMeeting else { return nil }
        // Its last words and its audio are about to be saved.
        ghost.settleHold()
        yapLog(.app, "meeting.toggle", ["on": false, "paused": isMeetingPaused])
        let now = Date()
        meeting.isActive = false
        meeting.endedAt = now
        if let idx = meetings.firstIndex(where: { $0.id == meeting.id }) {
            meetings[idx] = meeting
        } else {
            meetings.insert(meeting, at: 0)
        }
        // The time on the meeting's clock, not on the wall: what was spent paused, in a
        // call, or in a dictation that had the microphone is not part of the recording.
        let recorded = meetingClock?.elapsed(at: now) ?? now.timeIntervalSince(meeting.startedAt)
        var stoppedClock = meetingClock
        stoppedClock?.pause(at: now, reason: .user)
        if isMeetingPaused {
            // Ambient Listening underneath, if it is on, hears again.
            speechService.setAmbientCaptureHeld(false)
        }
        meetingStem.end()
        activeMeeting = nil
        isMeetingPaused = false
        isMeetingMicMuted = false
        meetingClock = nil
        noteTimelineGap(at: now)
        stopMeetingLevelTimer()
        store.saveMeetings(meetings)
        publishMeetingActivity(false)
        // Back to Ambient Listening, if that is on underneath.
        renewAmbientActivity(force: true)
        // What was being said is cut here and handed over as this meeting's last
        // utterance. Nothing said after this is.
        speechService.setCaptureMeeting(nil)
        // And its audio ends here with it.
        YapMeetingAudioRecorder.shared.end(meeting: meeting.id)
        YapMeetingAudioRecorder.shared.prune(meetings: Set(meetings.map(\.id)))
        // Not in the recording, and before the microphone and its audio session go.
        if meetingStartWasHeard {
            meetingStartWasHeard = false
            playSound(.release)
        }
        stopConversationCaptureIfIdle()

        finishingMeeting = FinishingMeeting(meeting: meeting, clock: stoppedClock, waveform: meetingWaveform.bars)
        if speakerSessions[meeting.id] != nil {
            identifyingSpeakersMeetingID = meeting.id
        }
        refreshLiveActivity()

        let background = YapBackgroundHold(name: "Yap meeting save")
        let saving = Task { @MainActor [weak self] in
            defer { background.end() }
            guard let self else { return }
            let drained = await self.speechService.awaitAmbientDrain(meetingId: meeting.id)
            // With every word in, the speakers are gone over once more, and what was
            // measured of their voices is thrown away.
            await self.settleSpeakers(ofMeeting: meeting.id)
            // Deleted while its last words were on their way: nothing is announced as saved.
            let kept = self.meetings.contains { $0.id == meeting.id }
            self.finishMeetingRecording(meeting, recorded: recorded, announces: announces && kept, drained: drained)
        }
        meetingStopTask = saving
        return saving
    }

    /// The stopped meeting's last words are in (or have taken too long): count its
    /// turns, save it, and say so.
    private func finishMeetingRecording(
        _ meeting: YapMeetingSession,
        recorded: TimeInterval,
        announces: Bool,
        drained: Bool
    ) {
        // This save speaks for the Live Activity only while it is still the one on
        // record and nothing newer is being recorded (`YapMeetingSave`). The meeting is
        // saved either way: it went into `meetings` when it was stopped, and its turns
        // are stamped with its id.
        let presentsResult = YapMeetingSave.presentsResult(
            saved: meeting.id,
            saving: finishingMeeting?.id,
            recording: activeMeeting?.id
        )
        // Only its own record is cleared, never a later meeting's.
        if YapMeetingSave.savingAfter(saved: meeting.id, saving: finishingMeeting?.id) == nil {
            finishingMeeting = nil
        }
        if finishingMeeting == nil, ambientStatusMessage == YapMicrophoneOwnership.savingMessage {
            // A meeting can be started again.
            ambientStatusMessage = nil
        }
        // Counted now, with the last turn in.
        let turnCount = turns.filter { $0.sessionId == meeting.id }.count
        yapLog(.app, "meeting.saved", [
            "turns": turnCount,
            "recorded_ms": Int(recorded * 1000),
            "drained": drained
        ])
        finalizeSession(named: "Meeting", startedAt: meeting.startedAt)
        nameMeeting(meeting.id)
        // A dictation's own activity, if one is up, is not interrupted for this, and
        // neither is a newer meeting's.
        if announces, presentsResult, islandDictation == nil {
            showIslandResult(
                startedAt: meeting.startedAt,
                text: "",
                completion: .meetingEnded(turnCount: turnCount, duration: recorded)
            )
        } else {
            refreshLiveActivity()
        }
    }

    // MARK: - Who Is Speaking

    /// Who said the turn that is about to be written down in a meeting: "Speaker 1" for
    /// the first voice heard, "Speaker 2" for the next, or the name the user has given
    /// that speaker meanwhile.
    ///
    /// A turn that arrives after its meeting was saved (its transcription took longer
    /// than the save waits) goes to whoever spoke last: what the voices sounded like is
    /// gone by then.
    private func speakerName(for voiceprint: YapVoiceprint?, meeting: UUID, turnID: UUID) -> String {
        if speakerSessions[meeting] != nil {
            return speakerSessions[meeting]?.speaker(for: voiceprint, turnID: turnID) ?? YapSpeakerLabel.generated(0)
        }
        return turns.last { $0.sessionId == meeting }?.speaker ?? YapSpeakerLabel.generated(0)
    }

    /// The meeting is over and its last words are in: every utterance is looked at
    /// again next to all the others, fragments of one voice are joined, and the turns
    /// get the speakers that come out of it. Then everything measured of the voices is
    /// forgotten, unless the user turned on Remember Voices (`YapPeopleModel.remember`).
    ///
    /// The looking takes a moment and is done off the main thread, and the user can do
    /// two things in that moment. Name a speaker: the name stays. Delete the meeting:
    /// nothing more is written for it.
    private func settleSpeakers(ofMeeting id: UUID) async {
        defer {
            speakerSessions[id] = nil
            if identifyingSpeakersMeetingID == id {
                identifyingSpeakersMeetingID = nil
            }
            Task.detached(priority: .utility) {
                await YapMobileDiarizer.shared.end(meeting: id)
            }
        }
        guard speakerSessions[id]?.hasVoiceprints == true else { return }
        // What is known of the voices, asked for again after every wait: turns may have been taken
        // out of it meanwhile, for somebody in Ghost Mode. While that is being found out, nothing is
        // settled. `nil` once the meeting is deleted: its speakers went with it, and nothing is
        // written for it.
        let current: @MainActor () async -> YapMeetingSpeakerSession? = { [weak self] in
            await self?.speechService.ambientWindow.settled()
            guard let self, self.meetings.contains(where: { $0.id == id }) else { return nil }
            return self.speakerSessions[id]
        }
        // Arithmetic on a few hundred short lists of numbers; still not the main thread's.
        // Only which turn sounded like which voice comes back from it. What the speakers
        // are called is not looked at yet: it can change while this is away.
        guard let assignments = await YapMeetingSpeakerSession.settledAssignments(of: current),
              let engine = speakerSessions[id]?.engine else { return }
        // Named meanwhile: the names are read from the store here, in the step that
        // writes them, so "Raj" given a moment ago is Raj and not "Speaker 2" again.
        let changed = store.settleSpeakers(assignments, inSession: id)
        if changed > 0 {
            turns = store.loadTurns()
            recapEngine.clearCache()
            YapWidgetReloader.shared.note(.turnPersisted)
        }
        if let index = meetings.firstIndex(where: { $0.id == id }), meetings[index].speakerEngine != engine {
            meetings[index].speakerEngine = engine
            store.saveMeetings(meetings)
        }
        // What each of them sounded like is kept only for somebody who asked Yap to remember
        // voices, and those it is sure of get their name. Not while Privacy Lock is on: then no
        // voice is worked out, compared or written down.
        if !settings.privacyLockEnabled {
            guard let voices = await YapMeetingSpeakerSession.settledVoices(assignments, heardAt: Date(), of: current)
            else { return }
            // It may have come on meanwhile.
            if !settings.privacyLockEnabled, people.remember(voices) { turns = store.loadTurns() }
        }
        // How many, and how they were told apart. Never who, and never what they said.
        yapLog(.app, "meeting.speakers", [
            "engine": engine.rawValue,
            "speakers": Set(turns.filter { $0.sessionId == id }.map { YapSpeakerPalette.normalized($0.speaker) }).count,
            "relabeled": changed
        ])
    }

    /// Calls one speaker of a meeting recorded here something else: "Speaker 1" becomes
    /// "Raj" in every turn of theirs, at once and for good. In a meeting still being
    /// recorded, what they say from here on is under the new name too.
    func renameSpeaker(inMeetingID id: String, from old: String, to new: String) {
        guard let name = YapSpeakerLabel.cleaned(new),
              let uuid = YapMeetingLibrary.sessionID(fromLocalID: id) else { return }
        speakerSessions[uuid]?.rename(from: old, to: name)
        let changed = store.renameSpeaker(inMeetingID: id, from: old, to: name)
        yapLog(.app, "meeting.speaker_renamed", ["turns": changed])
        guard changed > 0 else { return }
        if activeMeeting?.id != uuid { people.noteNamed(meeting: uuid, from: old, to: name) }
        turns = store.loadTurns()
        recapEngine.clearCache()
        refreshCatchUp()
        YapWidgetReloader.shared.note(.turnPersisted)
        YapHaptics.light()
        sync.requestAutoSync(after: 6)
    }

    // MARK: - A Meeting's Cover

    /// "New Cover": the next of the covers Yap composes for this meeting. Not for one the
    /// Mac painted a cover for: that one comes first, and nothing would change.
    func regenerateMeetingCover(id: String) {
        guard library.entry(id)?.canComposeCover != false else { return }
        let current = library.entry(id)?.cover
        let next = current?.source == .generated ? (current?.variant ?? 0) + 1 : (meetingAnnotations.covers[id]?.variant ?? -1) + 1
        meetingAnnotations = store.setMeetingCover(id: id, YapMeetingCoverChoice(variant: next))
        yapLog(.app, "cover.regenerated", ["variant": next])
        YapHaptics.light()
    }

    /// Cover number `variant`, which has just been kept.
    func useMeetingCover(id: String, variant: Int) {
        meetingAnnotations = store.setMeetingCover(id: id, YapMeetingCoverChoice(variant: variant))
        YapHaptics.light()
    }

    /// "Use Photo as Cover": a whiteboard or a slide taken during the meeting.
    func useMeetingPhotoAsCover(id: String, photoID: UUID) {
        var choice = meetingAnnotations.covers[id] ?? YapMeetingCoverChoice()
        choice.photoID = photoID
        meetingAnnotations = store.setMeetingCover(id: id, choice)
        YapHaptics.light()
    }

    /// "Reset Cover": back to the cover the meeting would have by itself, the Mac's
    /// painted one or the first one composed here.
    func resetMeetingCover(id: String) {
        meetingAnnotations = store.setMeetingCover(id: id, nil)
        YapHaptics.light()
    }

    /// "Pause" and "Resume" on a meeting recording, from its Live Activity or the Ambient
    /// tab. While it is paused nothing that is said is taken in, by the meeting or by
    /// Ambient Listening underneath it, and the meeting's clock stands still.
    func setMeetingPaused(_ paused: Bool) {
        guard activeMeeting != nil, isMeetingPaused != paused else { return }
        isMeetingPaused = paused
        isMeetingMicMuted = paused && isAnsweringStem
        let now = Date()
        if paused {
            meetingClock?.pause(at: now, reason: .user)
            meetingWaveform.hold()
        } else {
            // The clock only runs again if nothing else holds it: a dictation that has
            // the microphone, a call, or somebody's Ghost Mode.
            if !isGhostPaused { meetingClock?.resume(at: now, reason: .user) }
        }
        noteTimelineGap(at: now)
        // Before the microphone is up this is remembered, and the capture begins paused.
        speechService.setAmbientCaptureHeld(paused)
        // And AirPods say the same as the Pause button.
        meetingStem.setPaused(paused)
        // Still being recorded, paused or not: the control is told again. So is Yap
        // Ambient: Ambient Listening underneath is held with the meeting, and still on.
        publishMeetingActivity(true)
        renewAmbientActivity(force: true)
        yapLog(.app, paused ? "meeting.paused" : "meeting.resumed", [
            "recorded_ms": meetingClock.map { Int($0.elapsed(at: now) * 1000) }
        ])
        YapHaptics.light()
        refreshLiveActivity()
        YapWidgetReloader.shared.note(.sessionChanged)
    }

    /// A dictation took the microphone, or gave it back. A meeting that is being
    /// recorded is paused for as long as the dictation lasts: what is said belongs to
    /// the dictation, and the meeting's clock does not count time it is not recording.
    private func dictationOwnershipChanged() {
        setMeetingClockPaused(isDictating, reason: .dictation)
        noteTimelineGap()
    }

    /// Flip to Pause asks for itself how things stand, at every reading: Privacy Lock counts
    /// from the moment it is on. It is only told here when to ask. That is a turn later, when
    /// whatever changed is done changing.
    private func setupFlipToPause() {
        flipToPause.onChange = { [weak self] paused in
            guard let self else { return }
            self.speechService.setAmbientFlipPaused(paused)
            self.isAmbientFlipPaused = paused
            self.noteTimelineGap()
            if self.isAmbientListening, self.activeMeeting == nil { YapHaptics.light() }
            self.refreshLiveActivity()
        }
        flipObservation = Publishers.CombineLatest4(
            $settings.map(\.flipToPauseAmbient).removeDuplicates(),
            $settings.map(\.privacyLockEnabled).removeDuplicates(),
            $isAmbientListening.removeDuplicates(),
            $activeMeeting.map { $0 != nil }.removeDuplicates()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.flipToPause.refresh() }
    }

    // MARK: - Ghost Mode Nearby

    /// Beacons are only looked for while something is being recorded.
    private func setupGhostMode() {
        // Nothing waits for somebody who can never be noticed.
        ghostWatching = ghost.$isWatching.removeDuplicates().sink { [weak self] isWatching in
            YapMeetingAudioRecorder.shared.setWriteDelay(isWatching ? YapMeetingAudioDelay.standard : 0)
            self?.sync.settleTime = isWatching ? YapGhostQuarantine.settleTime : 0
            self?.speechService.keepsAmbientAudioForGhost = isWatching
        }
        ghostObservation = Publishers.CombineLatest3(
            $isAmbientListening.removeDuplicates(), $activeMeeting.map { $0 != nil }.removeDuplicates(), $isAtTable.removeDuplicates()
        )
        .map { $0 || $1 || $2 }
        .removeDuplicates()
        // A turn later, when whatever changed is done changing.
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.ghost.setCapturing($0) }
    }

    /// The meeting's clock stands still for Ghost Mode as for the Pause button. Without a line in
    /// the log, which `setMeetingClockPaused` writes.
    private func holdMeetingClockForGhost(_ isHeld: Bool, at now: Date) {
        guard activeMeeting != nil, meetingClock != nil else { return }
        if isHeld {
            meetingClock?.pause(at: now, reason: .user)
            meetingWaveform.hold()
        } else if !isMeetingPaused {
            meetingClock?.resume(at: now, reason: .user)
        }
    }

    /// Something that decides whether audio is taken in has changed. When that ends a
    /// stretch in which none was, the timeline is told how long it was and why.
    private func noteTimelineGap(at now: Date = Date()) {
        var reasons: Set<YapRecordingPauseReason> = []
        if isMeetingPaused { reasons.insert(.user) }
        if isDictating { reasons.insert(.dictation) }
        if speechService.isAmbientCapturePaused { reasons.insert(.interruption) }
        // "Paused", like the Pause button's: a paired Mac knows no other word for it.
        if isAmbientFlipPaused, activeMeeting == nil { reasons.insert(.user) }
        if isGhostPaused { reasons.insert(.user) }
        let ended = gapRecorder.update(
            isCapturing: activeMeeting != nil || isAmbientListening,
            sessionId: activeMeeting?.id,
            reasons: reasons,
            at: now
        )
        guard let ended else { return }
        let gaps = store.appendTimelineGap(ended)
        if gaps != timelineGaps {
            timelineGaps = gaps
        }
    }

    /// Every gap goes, and so does what has gone by of one that still holds: it would
    /// otherwise be written down whole once it is over.
    private func forgetTimelineGaps() {
        store.clearTimelineGaps()
        timelineGaps = []
        gapRecorder.restart(at: Date())
    }

    /// Pauses the meeting's clock for something other than its Pause button, or lifts
    /// that pause: a dictation (`.dictation`), or iOS taking the microphone for a call
    /// (`.interruption`). The capture itself is paused by whoever took the microphone.
    private func setMeetingClockPaused(_ paused: Bool, reason: YapRecordingPauseReason) {
        guard activeMeeting != nil, meetingClock != nil else { return }
        let now = Date()
        let changed = paused
            ? meetingClock?.pause(at: now, reason: reason)
            : meetingClock?.resume(at: now, reason: reason)
        guard changed == true else { return }
        if meetingClock?.isPaused == true {
            meetingWaveform.hold()
        }
        yapLog(.app, paused ? "meeting.held" : "meeting.released", [
            "reason": reason.rawValue,
            "recorded_ms": meetingClock.map { Int($0.elapsed(at: now) * 1000) }
        ])
        refreshLiveActivity()
    }

    /// Called by the Yap Meeting control, which says whether it wants a meeting recorded.
    ///
    /// Starting from the background has the same order as a Dynamic Island dictation: the
    /// Live Activity first, all the way into ActivityKit, and only then the microphone.
    /// Returns once both are up, or once the meeting has been stopped and saved.
    ///
    /// The meeting exists from before the first wait, so a second On changes nothing,
    /// and an Off that arrives while the microphone is coming up stops it there: the
    /// start is called off and reports `.unchanged`.
    func setMeetingRecording(active: Bool) async -> YapDictationIntentOutcome {
        let isRunning = activeMeeting != nil
        guard active != isRunning else {
            // Already there. Make sure the control shows it.
            publishMeetingActivity(isRunning)
            return .unchanged
        }
        if !active {
            // Not back until the last words are in and the meeting is saved: iOS keeps
            // Yap awake for as long as the intent that called this runs.
            let saving = stopMeetingRecording()
            await saving?.value
            await liveActivity.settle()
            return .finished
        }
        // Turned down while a dictation has the microphone.
        guard beginMeetingRecording(), let meetingID = activeMeeting?.id else { return .unchanged }
        refreshLiveActivity()
        await liveActivity.settle()
        guard activeMeeting?.id == meetingID else { return .unchanged }
        #if targetEnvironment(simulator)
        startConversationCapture()
        return .started
        #else
        if let failure = await beginConversationCapture() {
            conversationCaptureFailed(failure)
            refreshLiveActivity()
            await liveActivity.settle()
            return .microphoneUnavailable
        }
        // Stopped again while the microphone was coming up. That is not a microphone
        // that failed: nothing is recording, and Yap is not brought forward for it.
        guard activeMeeting?.id == meetingID else { return .unchanged }
        return .started
        #endif
    }

    /// Gives the meeting being recorded the title somebody typed, here and on its Live
    /// Activity. The one it already has counts too: from then on it is theirs.
    func renameActiveMeeting(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var meeting = activeMeeting else { return }
        meeting.rename(to: trimmed)
        stopNamingMeeting(meeting.id)
        activeMeeting = meeting
        if let index = meetings.firstIndex(where: { $0.id == meeting.id }) {
            meetings[index] = meeting
            store.saveMeetings(meetings)
        }
        refreshLiveActivity()
    }

    /// Called by the Meeting Notes shortcut, which says whether it wants a meeting
    /// started, stopped or toggled.
    ///
    /// Started while Ambient Listening is on, the meeting is recorded on the microphone
    /// Ambient already has: the same step as "Meeting" on the Ambient Live Activity
    /// (`startMeetingFromAmbient`), with nothing to wait for but the activity. Otherwise
    /// it is `setMeetingRecording`, which brings the Live Activity and the microphone up
    /// in that order, or stops the meeting and returns once it is saved. Ambient
    /// Listening is never turned off from here (`YapSessionControlPolicy.meeting`).
    func runMeetingRecording(_ action: YapSessionToggleAction) async -> YapDictationIntentOutcome {
        let state = sessionControlState
        switch YapSessionControlPolicy.meeting(action, in: state) {
        case .none:
            // Already there. Make sure the control shows it.
            publishMeetingActivity(state.isMeetingRecording)
            return .unchanged
        case .promoteAmbientToMeeting:
            startMeetingFromAmbient()
            // Turned down while a dictation has the microphone, or while the meeting
            // before this one is still being saved.
            guard activeMeeting != nil else { return .unchanged }
            refreshLiveActivity()
            await liveActivity.settle()
            return .started
        case .startMeeting:
            return await setMeetingRecording(active: true)
        case .stopMeeting:
            return await setMeetingRecording(active: false)
        case .startAmbient, .stopAmbient:
            // Never what a meeting is asked to do.
            return .unchanged
        }
    }

    /// The microphone could not be had in the background and iOS has brought Yap forward
    /// instead: the meeting is started from here, on the Meetings tab.
    func startMeetingInForeground() {
        yapLog(.app, "meeting.foreground_fallback")
        showMeetingsTab(.meetings)
        guard activeMeeting == nil else { return }
        toggleMeetingRecording()
    }

    /// "Record" on the Meetings tab: starts a meeting, under `title` when one was typed.
    /// Returns whether a meeting is being recorded afterwards. It is not when a dictation
    /// has the microphone, or the meeting before is still being saved; the reason is in
    /// `ambientStatusMessage`.
    @discardableResult
    func startMeeting(titled title: String) -> Bool {
        guard activeMeeting == nil else { return true }
        toggleMeetingRecording()
        guard activeMeeting != nil else { return false }
        renameActiveMeeting(title)
        return true
    }

    // MARK: - A Meeting After It Was Recorded

    /// Gives a meeting another title: the one being recorded, one recorded earlier, or one
    /// from the Mac (which keeps its own title on the Mac).
    func renameMeeting(id: String, to title: String) {
        if let active = activeMeeting, YapMeetingLibrary.localID(active.id) == id {
            renameActiveMeeting(title)
            return
        }
        meetingAnnotations = store.renameMeeting(id: id, to: title)
        meetings = store.loadMeetings()
        if let uuid = YapMeetingLibrary.sessionID(fromLocalID: id),
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stopNamingMeeting(uuid)
        }
    }

    // MARK: - Naming a Meeting

    /// Somebody typed a title: the one being worked out is not wanted any more. Should it be
    /// ready all the same, the rename has made it one for an older version of the meeting.
    private func stopNamingMeeting(_ id: UUID) {
        namingTasks[id]?.cancel()
        macTitleRequests[id]?.cancel()
    }

    /// Whether a meeting still has the title Yap gave it when it started, and enough was said
    /// in it for a better one. Never one that is being recorded.
    func canNameMeeting(id: String) -> Bool {
        YapMeetingLibrary.sessionID(fromLocalID: id).flatMap { turnsToName($0, isAsked: true) } != nil
    }

    func isNamingMeeting(id: String) -> Bool {
        YapMeetingLibrary.sessionID(fromLocalID: id).map(namingMeetingIDs.contains) ?? false
    }

    /// "Generate Title" on a meeting's page. Returns whether the meeting has one now.
    func generateMeetingTitle(id: String) async -> Bool {
        guard let uuid = YapMeetingLibrary.sessionID(fromLocalID: id) else { return false }
        return await nameMeeting(uuid, isAsked: true)?.value ?? false
    }

    /// A meeting's page was opened: if it was never named, it is now. Not while Privacy Lock
    /// is on, when there is no Mac to ask and nothing of the meeting on the page.
    func nameMeetingIfNeeded(id: String) {
        guard !settings.privacyLockEnabled, let uuid = YapMeetingLibrary.sessionID(fromLocalID: id) else { return }
        nameMeeting(uuid)
    }

    /// How far back, and how many at once, the Meetings tab names meetings that were not.
    private static let recentMeetingAge: TimeInterval = 14 * 24 * 60 * 60
    private static let recentMeetingCount = 10

    /// The Meetings tab was opened: names the recent meetings that were recorded before Yap
    /// named them, or while it could not, one after another.
    func nameRecentMeetings() async {
        guard !settings.privacyLockEnabled, activeMeeting == nil else { return }
        let since = Date().addingTimeInterval(-Self.recentMeetingAge)
        let waiting = meetings
            .filter { $0.startedAt > since && !nameAttempts.contains($0.id) && turnsToName($0.id) != nil }
            .prefix(Self.recentMeetingCount)
            .map(\.id)
        for id in waiting {
            guard !settings.privacyLockEnabled, activeMeeting == nil, !isDictating, !Task.isCancelled else { return }
            _ = await nameMeeting(id)?.value
        }
    }

    /// What was said in a meeting that is waiting for a title, or `nil` when it is not.
    private func turnsToName(_ id: UUID, isAsked: Bool = false) -> [YapTranscriptTurn]? {
        guard activeMeeting?.id != id, finishingMeeting?.id != id, let meeting = meetings.first(where: { $0.id == id }),
              YapMeetingTitle.awaitsTitle(meeting, isAsked: isAsked) else { return nil }
        let said = turns.filter { $0.sessionId == id }.sorted { $0.timestamp < $1.timestamp }
        return YapMeetingTitle.hasEnoughToName(said) ? said : nil
    }

    /// Works out a title for a meeting and gives it to it, if it still has none by then. The
    /// work is done under a background task: a meeting is often stopped by locking the iPhone.
    ///
    /// - Parameter isAsked: somebody asked for it. Otherwise it is tried once.
    @discardableResult
    private func nameMeeting(_ id: UUID, isAsked: Bool = false) -> Task<Bool, Never>? {
        guard !namingMeetingIDs.contains(id), isAsked || !nameAttempts.contains(id),
              let said = turnsToName(id, isAsked: isAsked),
              let version = meetings.first(where: { $0.id == id })?.titleVersion else { return nil }
        nameAttempts.insert(id)
        namingMeetingIDs.insert(id)
        let background = YapBackgroundHold(name: "Yap meeting title")
        let task = Task { @MainActor [weak self] in
            defer {
                self?.namingMeetingIDs.remove(id)
                self?.namingTasks[id] = nil
                background.end()
            }
            guard let self else { return false }
            let found = await self.title(for: said, meeting: id)
            // Renamed or deleted meanwhile: it stays as it is now. One that was renamed has a
            // title, so nobody is told that none was found.
            var all = self.meetings
            if let now = all.first(where: { $0.id == id }), now.titleVersion != version { return true }
            guard let (title, source) = found, self.activeMeeting?.id != id,
                  YapMeetingTitle.apply(title, to: id, in: &all, replacing: version, isAsked: isAsked) else { return false }
            self.meetings = all
            self.store.saveMeetings(all)
            YapWidgetReloader.shared.note(.sessionChanged)
            // Where it came from and how long it is. Never the title: it says what was said.
            yapLog(.app, "meeting.auto_title", ["source": source.rawValue, "chars": title.count])
            return true
        }
        namingTasks[id] = task
        return task
    }

    /// A paired Mac's title, then Apple Intelligence's, then one made of the meeting's own
    /// words. With Privacy Lock on no Mac is asked: nothing that was said leaves this iPhone.
    private func title(for said: [YapTranscriptTurn], meeting id: UUID) async -> (String, YapMeetingTitleSource)? {
        let ticket = privacyShutter.beginRequest()
        // A long meeting is a lot of words, and not the main thread's to go through.
        let excerpt = await Task.detached(priority: .utility) { YapMeetingTitle.excerpt(said) }.value
        guard !Task.isCancelled else { return nil }
        if let answer = await macTitle(for: excerpt, meeting: id),
           let answer = privacyShutter.acceptResponse(ticket: ticket, value: answer), let title = await Self.accepted(answer, for: said) {
            return (title, .mac)
        }
        guard !Task.isCancelled else { return nil }
        if settings.smartRewriteEnabled,
           let answer = await YapOnDeviceRewriter.title(for: YapMeetingTitle.modelRequest(excerpt: excerpt)),
           let title = await Self.accepted(answer, for: said) {
            return (title, .onDevice)
        }
        guard !Task.isCancelled else { return nil }
        let own = await Task.detached(priority: .utility) { YapMeetingTitle.extractive(from: said) }.value
        return own.map { ($0, .extractive) }
    }

    private static func accepted(_ answer: String, for said: [YapTranscriptTurn]) async -> String? {
        await Task.detached(priority: .utility) { YapMeetingTitle.accepted(answer, for: said) }.value
    }

    private func macTitle(for excerpt: String, meeting id: UUID) async -> String? {
        let route = sync.route(for: .meetingTitle)
        guard mayAskForTitles, route.usesMac else { return nil }
        let compute = sync.compute
        let request = Task { [weak self] in
            await compute.meetingTitle(transcript: excerpt, route: route) { [weak self] in
                await self?.mayAskForTitles ?? false
            }
        }
        macTitleRequests[id] = request
        defer { macTitleRequests[id] = nil }
        return await request.value
    }

    /// Privacy Lock is off here and in what is saved, which another process may have changed.
    private var mayAskForTitles: Bool {
        !settings.privacyLockEnabled && !store.loadPrivacyLockEnabled() && !store.isPrivacyLockOnOrUnknown
    }

    /// Saves a meeting's notes. The meeting being recorded keeps them as it goes.
    func setMeetingNotes(id: String, _ notes: String) {
        if var active = activeMeeting, YapMeetingLibrary.localID(active.id) == id {
            guard active.notes != notes else { return }
            active.notes = notes
            activeMeeting = active
            if let index = meetings.firstIndex(where: { $0.id == active.id }) {
                meetings[index] = active
                store.saveMeetings(meetings)
            }
            return
        }
        meetingAnnotations = store.setMeetingNotes(id: id, notes)
        meetings = store.loadMeetings()
    }

    /// Saves the notes of a meeting recorded here, by the meeting's own id: the live
    /// workspace's editor, which knows which meeting it was opened for.
    ///
    /// The meeting does not have to be the one being recorded still. Stop ends the
    /// recording at once, and notes typed a moment before it, or while the Live Activity
    /// stopped the meeting from outside, are written to the meeting in the list
    /// (`YapMeetingNotesSave`). `setMeetingNotes(id:_:)` is for a meeting's own page.
    func saveMeetingNotes(_ notes: String, forSessionID id: UUID) {
        var active = activeMeeting
        var all = meetings
        let isListChanged = YapMeetingNotesSave.apply(notes, toSessionID: id, active: &active, meetings: &all)
        if active != activeMeeting {
            activeMeeting = active
        }
        guard isListChanged else { return }
        meetings = all
        store.saveMeetings(all)
    }

    /// "+ 12:34" in the live workspace: a line in the notes that starts with where the
    /// recording is now. Returns the notes with it.
    @discardableResult
    func stampActiveMeetingNotes() -> String? {
        guard let active = activeMeeting else { return nil }
        let stamp = "[\(YapEditorialFormat.clock(meetingElapsed() ?? 0))] "
        let notes = active.notes
        let next = notes.isEmpty || notes.hasSuffix("\n") ? notes + stamp : notes + "\n" + stamp
        setMeetingNotes(id: YapMeetingLibrary.localID(active.id), next)
        YapHaptics.light()
        return next
    }

    func isActionCompleted(_ key: String) -> Bool {
        meetingAnnotations.completedActions.contains(key)
    }

    /// Ticks an action item off, or back on.
    func toggleActionCompleted(_ key: String) {
        meetingAnnotations = store.setActionCompleted(key, !isActionCompleted(key))
        YapHaptics.light()
    }

    /// Removes a meeting recorded on this iPhone, with its transcript and its marks. A
    /// meeting from the Mac is the Mac's to delete.
    func deleteMeeting(id: String) {
        guard let uuid = YapMeetingLibrary.sessionID(fromLocalID: id), activeMeeting?.id != uuid else { return }
        search.forget(YapSearchForgotten(sessions: [id]))
        meetings.removeAll { $0.id == uuid }
        store.saveMeetings(meetings)
        // What its voices sounded like, if it was only just stopped: with this gone,
        // the speakers still being worked out for it are never written down.
        speakerSessions[uuid] = nil
        people.forget(meeting: uuid)
        if identifyingSpeakersMeetingID == uuid {
            identifyingSpeakersMeetingID = nil
        }
        // The cover the user picked for it.
        meetingAnnotations = store.setMeetingCover(id: id, nil)
        Task.detached(priority: .utility) {
            await YapMobileDiarizer.shared.end(meeting: uuid)
        }
        for bookmark in bookmarks where bookmark.sessionId == uuid {
            store.deleteBookmark(id: bookmark.id)
        }
        bookmarks = store.loadBookmarks()
        YapWidgetReloader.shared.note(.bookmarksChanged)
        timelineGaps = store.deleteTimelineGaps(sessionId: uuid)
        // Its audio, out of any player that has it open and then off the disk.
        YapMeetingPlaybackGate.shared.unloadAll()
        deleteTurns(turns.filter { $0.sessionId == uuid })
        YapEditorialLibraryModel.keptMeetings.remove(uuid)
        YapMeetingAudioRecorder.shared.remove(meeting: uuid)
        store.forgetPlaybackPlace(of: uuid)
        // And the cover composed for it, last and at once: by now nothing lists the
        // meeting, so no cover is asked for after this, and one asked for before it
        // (while the lines above were taking the meeting apart, or still being drawn)
        // is not written when it is done. This is the main thread: what it can wait
        // for here is another cover being put in place, never the covers being
        // gone through.
        YapMeetingArtworkGenerator.shared.remove(meetingID: id)
    }

    /// Marks a moment that has already passed: "Bookmark" on an Ambient moment's drawer.
    /// A second tap takes the mark away again.
    func toggleBookmark(on episode: YapAmbientEpisode) {
        if episode.bookmarks.isEmpty {
            store.appendBookmark(YapMomentBookmark(timestamp: episode.start, source: .ambient, offsetSeconds: 0))
        } else {
            for bookmark in episode.bookmarks {
                store.deleteBookmark(id: bookmark.id)
            }
        }
        bookmarks = store.loadBookmarks()
        YapWidgetReloader.shared.note(.bookmarksChanged)
        YapHaptics.light()
    }

    /// Reads the microphone's level a few times a second while a meeting is recorded,
    /// for its waveform. A finished bar goes to the Live Activity.
    private func startMeetingLevelTimer() {
        stopMeetingLevelTimer()
        meetingLevelTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.meterMeetingLevel()
            }
        }
    }

    private func stopMeetingLevelTimer() {
        meetingLevelTimer?.invalidate()
        meetingLevelTimer = nil
    }

    private func meterMeetingLevel() {
        guard activeMeeting != nil else { return }
        // Once a minute the Yap Meeting control is told again that this is still going
        // on, paused or not: a flag that is never renewed is taken for one a dead
        // process left.
        if meetingControl.isRenewalDue() {
            publishMeetingActivity(true)
        }
        // Nothing is being taken in: Pause, a dictation that has the microphone, a call.
        guard meetingClock?.isPaused != true else { return }
        let level: Double
        #if targetEnvironment(simulator)
        // No microphone here: a level that moves like the scripted conversation.
        simulatedMeetingTicks += 1
        let phase = Double(simulatedMeetingTicks)
        level = 0.12 + 0.6 * abs(sin(phase * 0.55) * cos(phase * 0.21))
        #else
        level = speechService.takeAmbientLevel()
        #endif
        // The hardware decks draw the same reading.
        YapDeckMeter.shared.noteMeetingLevel(level, elapsed: meetingElapsed() ?? 0)
        #if targetEnvironment(simulator)
        simulateMeetingAudio(level: level)
        #endif
        if meetingWaveform.ingest(level: level, at: ProcessInfo.processInfo.systemUptime) {
            refreshLiveActivity()
        }
    }

    #if targetEnvironment(simulator)
    /// The Simulator has no microphone, so a meeting there has no audio to keep. It is
    /// given a hum that rises and falls with the scripted level, through the same
    /// recorder a microphone's audio goes through, so that keeping a meeting's audio and
    /// playing it back can be tried here.
    private func simulateMeetingAudio(level: Double) {
        guard let meeting = activeMeeting?.id else { return }
        let rate = YapMeetingAudioFiles.sampleRate
        let count = Int(rate * YapDeckMeter.interval)
        let start = simulatedMeetingTicks * count
        let samples = (0..<count).map { index -> Float in
            let time = Double(start + index) / rate
            return Float(sin(2 * .pi * 196 * time) * 0.18 * level)
        }
        samples.withUnsafeBufferPointer { buffer in
            YapMeetingAudioRecorder.shared.append(buffer, meeting: meeting)
        }
    }
    #endif

    /// Starts taking in the conversation for Ambient Listening or a meeting. On an iPhone
    /// that is the microphone, cut into utterances and transcribed on-device; the
    /// Simulator has no usable microphone and replays a short scripted conversation.
    private func startConversationCapture() {
        #if targetEnvironment(simulator)
        startSimulatorAmbientFeed()
        #else
        guard !speechService.isAmbientCapturing else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let failure = await self.beginConversationCapture() {
                self.conversationCaptureFailed(failure)
            }
        }
        #endif
    }

    #if !targetEnvironment(simulator)
    /// Brings the microphone up for Ambient Listening or a meeting. Returns why it could
    /// not, or `nil` once audio is being taken in.
    private func beginConversationCapture() async -> YapAmbientCaptureFailure? {
        guard !speechService.isAmbientCapturing else { return nil }
        let failure = await speechService.startAmbientCapture(
            preferredEngine: { [weak self] in
                self?.settings.speechEngine ?? .appleOnDevice
            },
            onTurn: { [weak self] text, saidAt, acoustics, meetingId in
                self?.appendCapturedTurn(text: text, saidAt: saidAt, acoustics: acoustics, meetingId: meetingId) ?? nil
            },
            onSound: { [weak self] sounds, heardAt in
                // Heard with nobody talking: nothing for the timeline, but maybe an alert.
                guard let self, !self.speechService.isQuarantined(heardAt) else { return }
                self.fireAmbientAlerts(text: "", soundTags: sounds.map(\.tag))
            }
        )
        if failure == nil, !isAmbientListening, activeMeeting == nil {
            // Turned off again while the microphone was coming up. The stop that did it
            // has already called the start off; this makes sure of it.
            speechService.stopAmbientCapture()
        }
        if failure == nil, activeMeeting != nil, !meetingStartWasHeard {
            meetingStartWasHeard = playSound(.press)
        }
        return failure
    }
    #endif

    private func stopConversationCaptureIfIdle() {
        guard !isAmbientListening, activeMeeting == nil else { return }
        #if targetEnvironment(simulator)
        ambientDemoTask?.cancel()
        ambientDemoTask = nil
        #else
        speechService.stopAmbientCapture()
        #endif
    }

    #if !targetEnvironment(simulator)
    /// Nothing can be captured: switch the session off again and say why.
    private func conversationCaptureFailed(_ failure: YapAmbientCaptureFailure) {
        if isAmbientListening {
            toggleAmbientListening()
        }
        if activeMeeting != nil {
            // Nothing was recorded, so there is nothing to announce as saved.
            stopMeetingRecording(announces: false)
        }
        ambientStatusMessage = failure.message
        YapHaptics.warning()
    }

    /// One utterance from the microphone, already transcribed, with the sounds heard in it
    /// and how it was said. The Live Activity, Quick Catch-Up and the Mac follow from there.
    ///
    /// - Parameter meetingId: the meeting that was being recorded when it was said,
    ///   stamped on the audio as it was cut. Which meeting is being recorded *now*, by
    ///   the time the words have been transcribed, has nothing to do with it: a meeting
    ///   stopped and another started in between used to hand the first one's last
    ///   sentence to the second.
    ///
    /// - Returns: the turn it was written down as.
    private func appendCapturedTurn(text: String, saidAt: Date, acoustics: YapTurnAcoustics, meetingId: UUID?) -> UUID? {
        // The last words of an Ambient session arrive just after it was stopped.
        let isAmbient = isAmbientListening || (ambientEndedAt.map { saidAt <= $0 } ?? false)
        guard meetingId != nil || isAmbient else { return nil }
        // Said while somebody in Ghost Mode was near, however late the words are made out. Nobody
        // is asked who said them.
        guard !speechService.isQuarantined(saidAt) else { return nil }
        // Words of a meeting that was deleted while they were being transcribed go with
        // it: they are not written down under a meeting that is no longer there.
        if let meetingId, !meetings.contains(where: { $0.id == meetingId }) { return nil }

        // The speakers are told apart by their voices. In Ambient Listening that is done once
        // and for all as they speak: it has no end to go over them at.
        let turnID = UUID()
        let speaker = meetingId.map { speakerName(for: acoustics.voiceprint, meeting: $0, turnID: turnID) }
            ?? ambientSpeakerName(for: acoustics.voiceprint, turnID: turnID, saidAt: saidAt)
            ?? YapSpeakerLabel.unknown
        guard recordTurn(
            id: turnID,
            speaker: speaker,
            rawText: text,
            saidAt: saidAt,
            source: meetingId != nil ? .meeting : .ambient,
            sessionId: meetingId,
            acoustics: acoustics
        ) != nil else {
            // Nothing was left of the words: its voice is not counted either.
            if let meetingId { speakerSessions[meetingId]?.remove(turnID: turnID) } else { ambientSpeakers.remove(turnID: turnID) }
            return nil
        }
        if isShowingCatchUpSheet {
            // Somebody is reading it. It is written again now and then, not for every sentence:
            // people who go on talking would never let a summary be finished.
            refreshCatchUpWhileReading()
        } else {
            // The quick summary only; the on-device model runs when Catch-Up is opened. A
            // summary still on its way was made without this turn.
            summaryTickets.invalidate()
            catchUpSummary = recapEngine.summarize(
                turns: turns,
                window: selectedCatchUpWindow,
                privacyLockEnabled: settings.privacyLockEnabled
            )
        }
        sync.requestAutoSync(after: 6)
        return turnID
    }

    private func ambientSpeakerName(for voiceprint: YapVoiceprint?, turnID: UUID, saidAt: Date) -> String? {
        guard !settings.privacyLockEnabled else { return nil }
        return ambientSpeakers.speaker(for: voiceprint, turnID: turnID, at: saidAt, recognize: people.recognize)
    }
    #endif

    /// Cleans up one turn, tags the sounds heard with it, reads its mood, adds it to the
    /// timeline, and posts any Ambient Alert it sets off. Returns `nil` when nothing is left
    /// of the text.
    ///
    /// A turn gets the rule-based stages only. The formatting models are for dictations: a
    /// record of a conversation should not have somebody's sentence dropped from it.
    @discardableResult
    private func recordTurn(
        id: UUID = UUID(),
        speaker: String,
        rawText: String,
        saidAt: Date,
        source: YapTurnSource,
        sessionId: UUID?,
        acoustics: YapTurnAcoustics,
        tags extraTags: [YapSoundTag] = []
    ) -> YapTranscriptTurn? {
        let formatted = formatter.format(
            rawText,
            config: settings.formatting,
            vocabulary: settings.activeVocabulary,
            snippets: settings.activeSnippets,
            learned: store.loadLearnedCorrections()
        )
        guard !formatted.isEmpty else { return nil }

        var tags = extraTags
        if formatted.hasSuffix("?"), !tags.contains(.question) {
            tags.append(.question)
        }
        // Everything that was heard, for Ambient Alerts: a sound alert is its own switch.
        var heard = tags
        for tag in acoustics.soundTags where !heard.contains(tag) {
            heard.append(tag)
        }
        // "Sound Tagging" off: the sounds are not kept with the turn.
        if settings.soundTaggingEnabled {
            tags = heard
        }
        // "Mood Analysis" off: no mood is read off the turn.
        let mood = settings.moodAnalysisEnabled
            ? moodAnalyzer.analyze(text: formatted, soundTags: tags, prosody: acoustics.prosody)
            : nil

        let turn = YapTranscriptTurn(
            id: id,
            speaker: speaker,
            text: formatted,
            timestamp: saidAt,
            source: source,
            sessionId: sessionId,
            soundTags: tags,
            moodTag: mood?.mood,
            moodConfidence: mood?.confidence
        )
        // The store keeps a rolling window of the most recent turns.
        store.appendTurn(turn)
        turns = store.loadTurns()
        YapWidgetReloader.shared.note(.turnPersisted)
        // What was detected, never what was said.
        yapLog(.app, "turn.recorded", [
            "source": source.rawValue,
            "sounds": acoustics.sounds.count,
            "mood": mood?.mood.rawValue,
            "mood_conf": mood.map { Int(($0.confidence * 100).rounded()) }
        ])
        fireAmbientAlerts(text: formatted, soundTags: heard)
        return turn
    }

    /// Posts a notification for each alert rule the turn (or a sound on its own) sets off.
    private func fireAmbientAlerts(text: String, soundTags: [YapSoundTag]) {
        guard settings.ambientAlerts.needsNotifications else { return }
        let alerts = alertEngine.alerts(
            text: text,
            soundTags: soundTags,
            settings: settings.ambientAlerts,
            privacyLockEnabled: settings.privacyLockEnabled
        )
        for alert in alerts {
            notifier.post(alert)
        }
    }

    /// Saves the Ambient Alerts settings. iOS is asked for permission the first time an
    /// alert is switched on, and not before.
    func setAmbientAlerts(_ alerts: YapAmbientAlertSettings) {
        let previous = settings.ambientAlerts
        let wasNeeded = previous.needsNotifications
        guard previous != alerts else { return }
        settings.ambientAlerts = alerts
        adoptStoredSettingsIfWaiting()
        retrySettingsSave(unless: store.saveSettings(settings, explicitUnlock: unlockWaitsToBeSaved))
        // Logged when a switch or a category changes, not for every letter typed. Counts
        // only: the watch words themselves are never written down.
        var withoutWords = previous
        withoutWords.watchWords = alerts.watchWords
        if withoutWords != alerts {
            yapLog(.app, "alerts.settings", [
                "mentions": alerts.mentionAlertsEnabled,
                "words": alerts.parsedWatchWords.count,
                "sounds": alerts.soundAlertsEnabled,
                "categories": alerts.soundCategories.count
            ])
        }
        if alerts.needsNotifications, !wasNeeded {
            alertEngine.reset()
            Task { @MainActor [weak self] in
                await self?.notifier.requestPermission()
            }
        }
    }

    #if DEBUG
    /// Replaces the timeline with three scripted days: Ambient moments with quiet between
    /// them, meetings with decisions, action items and marks, and two meetings as a paired
    /// Mac would have sent them. Debug builds only: it overwrites whatever was captured,
    /// so it must never ship.
    func seedSampleConversation() {
        let sample = YapSampleLibrary.make(now: Date())
        store.saveTurns(sample.turns)
        turns = store.loadTurns()
        // The meetings recorded for real stay; the sample's go in front of them.
        let kept = meetings.filter { meeting in !sample.sessions.contains { $0.title == meeting.title } }
        meetings = (sample.sessions + kept).sorted { $0.startedAt > $1.startedAt }
        store.saveMeetings(meetings)
        store.clearBookmarks()
        sample.bookmarks.forEach(store.appendBookmark)
        bookmarks = store.loadBookmarks()
        forgetTimelineGaps()
        sampleMacMeetings = sample.macMeetings
        YapWidgetReloader.shared.note(.bookmarksChanged)
        recapEngine.clearCache()
        refreshCatchUp()
        YapWidgetReloader.shared.note(.turnPersisted)
        YapHaptics.success()
    }
    #endif

    func clearAmbientTurns() {
        store.clearTurns()
        // The photos, notes and dictations that stay are handed to it again.
        search.forgetEverything()
        forgetAmbientVoices()
        people.timelineCleared()
        store.clearBookmarks()
        forgetTimelineGaps()
        YapOfflineTranslationService.shared.forgetEverything(turns: turns.map(\.id))
        // What was said goes, and so does the sound of it, from any player that has it open
        // as well.
        YapMeetingPlaybackGate.shared.unloadAll()
        YapMeetingAudioRecorder.shared.removeAll()
        store.forgetPlaybackPlaces()
        // And everything shared into Yap, which sits between the turns as the photos do.
        YapShareInboxCoordinator.shared.eraseAll()
        turns = []
        bookmarks = []
        sampleMacMeetings = []
        recapEngine.clearCache()
        refreshCatchUp()
        YapWidgetReloader.shared.note(.turnPersisted)
        YapWidgetReloader.shared.note(.bookmarksChanged)
    }

    func deleteTurn(_ turn: YapTranscriptTurn) {
        let gone = store.deleteTurn(id: turn.id)
        gone.forEach { ambientSpeakers.remove(turnID: $0) }
        YapOfflineTranslationService.shared.forget(turns: gone)
        YapShareInboxCoordinator.shared.forget(turns: gone)
        search.forget(YapSearchForgotten(items: Set(gone.map(\.uuidString))))
        turns = store.loadTurns()
        recapEngine.clearCache()
        refreshCatchUp()
        YapWidgetReloader.shared.note(.turnPersisted)
    }

    /// Removes several turns at once: a whole Ambient moment.
    func deleteTurns(_ removing: [YapTranscriptTurn]) {
        let gone = store.deleteTurns(ids: removing.map(\.id))
        gone.forEach { ambientSpeakers.remove(turnID: $0) }
        YapOfflineTranslationService.shared.forget(turns: gone)
        YapShareInboxCoordinator.shared.forget(turns: gone)
        search.forget(YapSearchForgotten(items: Set(gone.map(\.uuidString))))
        turns = store.loadTurns()
        // Ambient Listening keeps no audio. Any that is filed under what is forgotten, and
        // is no meeting's here, goes with it all the same.
        for session in Set(removing.compactMap(\.sessionId)) where !meetings.contains(where: { $0.id == session }) {
            YapMeetingAudioRecorder.shared.remove(meeting: session)
        }
        recapEngine.clearCache()
        refreshCatchUp()
        YapWidgetReloader.shared.note(.turnPersisted)
    }

    func deleteBookmark(_ bookmark: YapMomentBookmark) {
        store.deleteBookmark(id: bookmark.id)
        search.forget(YapSearchForgotten(uids: [YapSearchIndexer.uid(bookmark: bookmark.id)]))
        bookmarks = store.loadBookmarks()
        YapWidgetReloader.shared.note(.bookmarksChanged)
    }

    // MARK: - Marked Moments

    /// Bookmarks this moment in the running Ambient or Meeting session. Called from the
    /// Ambient tab and from the Live Activity's Mark button.
    ///
    /// The mark goes to the start of what is being said, or was a moment ago
    /// (`YapMarkSnapper`), so that playing from it begins with the thought and not with its
    /// last word. Its time and its offset move together: a meeting's page finds the turn,
    /// and the platter its pin, by the time.
    @discardableResult
    func markMoment() -> YapMomentBookmark? {
        let now = Date()
        let bookmark: YapMomentBookmark
        if let meeting = activeMeeting {
            // Where in the recording this is: the meeting's clock, which stands
            // still while it is paused. Counted from the start on the wall, a mark
            // made after a five-minute pause pointed five minutes past its place.
            let tap = meetingClock?.elapsed(at: now) ?? now.timeIntervalSince(meeting.startedAt)
            let mark = YapMarkSnapper.snap(
                tapOffsetSeconds: tap,
                utteranceWindows: YapMarkSnapper.windows(
                    YapAmbientCaptureBox.recentUtterances(at: now), inMeeting: meeting.id, tapOffsetSeconds: tap
                )
            )
            bookmark = YapMomentBookmark(
                timestamp: max(meeting.startedAt, mark.startedAt ?? now),
                source: .meeting,
                sessionId: meeting.id,
                offsetSeconds: mark.offsetSeconds,
                rawTapOffsetSeconds: mark.rawTapOffsetSeconds
            )
        } else if isAmbientListening {
            let start = ambientStartedAt ?? now
            let mark = YapMarkSnapper.snap(
                tapOffsetSeconds: now.timeIntervalSince(start),
                utteranceWindows: YapMarkSnapper.windows(
                    YapAmbientCaptureBox.recentUtterances(at: now), inAmbientSince: start
                )
            )
            bookmark = YapMomentBookmark(
                timestamp: mark.startedAt ?? now,
                source: .ambient,
                offsetSeconds: mark.offsetSeconds,
                rawTapOffsetSeconds: mark.rawTapOffsetSeconds
            )
        } else {
            return nil
        }
        store.appendBookmark(bookmark)
        bookmarks = store.loadBookmarks()
        YapWidgetReloader.shared.note(.bookmarksChanged)
        YapHaptics.light()
        return bookmark
    }

    /// Marks something to do that was said a moment ago: the nod of "Nod to Keep". Returns whether it
    /// did. Not under Privacy Lock, and not once the session it was said in is over.
    @discardableResult
    func keep(_ offer: YapNodToKeep.Offer) -> Bool {
        guard !settings.privacyLockEnabled, store.isPrivacyLockConfirmedOff(), canMarkMoment, activeMeeting?.id == offer.meetingID,
              turns.contains(where: { $0.id == offer.id }) else { return false }
        let now = Date()
        store.appendBookmark(YapNodToKeep.bookmark(
            for: offer,
            elapsed: offer.meetingID == nil ? ambientStartedAt.map { now.timeIntervalSince($0) } : meetingElapsed(at: now),
            now: now
        ))
        bookmarks = store.loadBookmarks()
        YapWidgetReloader.shared.note(.bookmarksChanged)
        YapHaptics.success()
        return true
    }

    var canMarkMoment: Bool {
        activeMeeting != nil || isAmbientListening
    }

    /// Marks a place in a saved meeting, from its scrub platter: `offset` seconds into
    /// it. The meeting being recorded is marked as it goes, not here.
    @discardableResult
    func markMeeting(id: String, atOffset offset: TimeInterval) -> YapMomentBookmark? {
        guard let uuid = YapMeetingLibrary.sessionID(fromLocalID: id), activeMeeting?.id != uuid,
              let meeting = meetings.first(where: { $0.id == uuid }), offset.isFinite else { return nil }
        let offset = max(0, offset)
        // A mark already at this place is the mark: pressing twice does not make two.
        if let existing = bookmarks.first(where: { $0.sessionId == uuid && abs($0.offsetSeconds - offset) < 1 }) {
            return existing
        }
        let bookmark = YapMomentBookmark(
            timestamp: meeting.startedAt.addingTimeInterval(offset),
            source: .meeting,
            sessionId: uuid,
            offsetSeconds: offset
        )
        store.appendBookmark(bookmark)
        bookmarks = store.loadBookmarks()
        YapWidgetReloader.shared.note(.bookmarksChanged)
        YapHaptics.light()
        return bookmark
    }

    // MARK: - Hardware Deck Style

    /// Which hardware the decks are drawn as. Saved at once, and every deck on screen
    /// follows: they read it off `settings`.
    func setHardwareDeckStyle(_ style: YapHardwareDeckStyle) {
        guard settings.hardwareDeckStyle != style else { return }
        settings.hardwareDeckStyle = style
        saveSettings()
        yapLog(.app, "deck.style", ["style": style.rawValue])
    }

    /// What the camera's controls are drawn as. The camera follows at once, open or not.
    func setCameraTheme(_ theme: YapCameraThemeID) {
        guard settings.cameraTheme != theme else { return }
        // Something else could not be saved, and it may be Privacy Lock: that is not put off.
        let isUrgent = settingsSaveRetry != nil && !isThemeSavePutOff
        settings.cameraTheme = theme
        if isUrgent {
            saveSettings()
        } else {
            // Themes are swiped through. Saving has the whole store read again on the main thread, and
            // nothing else in Yap goes by the theme: it is done once, when the swiping is over.
            retrySettingsSave(unless: false, putOffFor: Self.themeSaveWait)
            isThemeSavePutOff = true
        }
        yapLog(.app, "camera.theme", ["theme": theme.rawValue])
    }

    // MARK: - Sound Effects

    /// Chooses the sounds Yap makes, and auditions its crisp Press → Release signature cadence
    /// (cancelling any prior preview sequence immediately on rapid taps).
    func setSoundPack(
        _ pack: YapSoundPack,
        onCue: (@MainActor (YapSoundCue) -> Void)? = nil,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        if settings.soundPack != pack {
            settings.soundPack = pack
            saveSettings()
            yapLog(.app, "sound.pack", ["pack": pack.rawValue])
        }
        previewSoundSequence(
            [(.press, .zero), (.release, pack.previewGap(after: .press, usually: 185))],
            in: pack,
            onCue: onCue,
            onComplete: onComplete
        )
    }

    /// Plays a single cue of the chosen pack, from Sound Pack Settings, with synced haptic feedback.
    func previewSound(_ cue: YapSoundCue, in pack: YapSoundPack? = nil) {
        let targetPack = pack ?? settings.soundPack
        let route = soundRoute(isPreview: true)
        _ = YapSoundEffects.shared.play(cue, in: targetPack, through: route, playHaptic: true)
    }

    /// Plays a multi-cue audition sequence (e.g. Press → Latch → Release), cancelling any in-flight
    /// preview sequence cleanly so rapid taps never overlap.
    func previewSoundSequence(
        _ steps: [(cue: YapSoundCue, delayAfterPrevious: Duration)],
        in pack: YapSoundPack? = nil,
        onCue: (@MainActor (YapSoundCue) -> Void)? = nil,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        let targetPack = pack ?? settings.soundPack
        YapSoundEffects.shared.playPreviewSequence(
            steps,
            in: targetPack,
            routeProvider: { [weak self] in
                self?.soundRoute(isPreview: true) ?? .none
            },
            onCue: onCue,
            onComplete: onComplete
        )
    }

    /// Pre-warms the Settings preview session when Sound Pack Studio appears.
    func warmSoundPreview() {
        YapSoundEffects.shared.warmPreviewSession(
            for: settings.soundPack,
            route: soundRoute(isPreview: true)
        )
    }

    /// Releases the Settings preview session cleanly when Sound Pack Studio disappears.
    func endSoundPreview() {
        YapSoundEffects.shared.endPreviewSession()
    }

    /// Resolves how a sound may be played without interrupting recording, camera capture, or playback.
    private func soundRoute(isPreview: Bool) -> YapSoundRoute {
        let hasOtherAudioOwner = speechService.isEngineWanted
            || YapVisualCaptureService.shared.isMicrophoneInUse
            || YapVisualCaptureService.shared.isCameraPresented
            || YapAudioSessionClaims.shared.hasActiveExclusiveOwner
        return YapSoundRoute.resolve(
            isEnabled: settings.soundEffectsEnabled,
            isSessionRunning: isMicrophoneRunning || speechService.isSpeakingCatchUp
                || YapMeetingPlayback.isUsingAudioSession,
            isMicrophoneWanted: hasOtherAudioOwner,
            isPreview: isPreview
        )
    }

    /// Plays a sound if they are on and it would not get in the way of a recording. Returns
    /// whether it was played.
    @discardableResult
    private func playSound(_ cue: YapSoundCue, isPreview: Bool = false) -> Bool {
        let route = soundRoute(isPreview: isPreview)
        return YapSoundEffects.shared.play(cue, in: settings.soundPack, through: route, playHaptic: isPreview)
    }

    /// The Simulator has no microphone, and takes a meeting or a dictation as recorded without.
    private var isMicrophoneRunning: Bool {
        #if targetEnvironment(simulator)
        return isDictating || activeMeeting != nil || speechService.isEngineHot
        #else
        return speechService.isEngineHot
        #endif
    }

    /// The sound a dictation ends with. Only for one that was heard to start.
    private func playDictationStopSound() {
        guard dictationStartWasHeard else { return }
        dictationStartWasHeard = false
        playSound(.release)
    }

    /// The housing every deck is drawn as right now.
    var deck: YapDeck {
        YapDeck(settings.hardwareDeckStyle)
    }

    /// When Ambient Listening was turned on; `nil` while it is off.
    var ambientListeningSince: Date? {
        isAmbientListening ? ambientStartedAt : nil
    }

    /// Seconds recorded in the meeting that is running, standing still while it is paused.
    /// `nil` when no meeting is being recorded.
    func meetingElapsed(at now: Date = Date()) -> TimeInterval? {
        guard let meeting = activeMeeting else { return nil }
        return meetingClock?.elapsed(at: now) ?? max(0, now.timeIntervalSince(meeting.startedAt))
    }

    // MARK: - A Paired Mac's Live Session

    /// Gives `remoteMac` what it needs of this model and takes what it finds: the card in
    /// the Ambient tab, and the buttons of the Mac's Live Activity.
    private func setupRemoteMacSessions() {
        remoteMac.pairedMacs = { [weak self] in self?.sync.pairedMacs ?? [] }
        remoteMac.priority = { [weak self] in self?.sync.computePreference.macPriorityOrder ?? [] }
        remoteMac.catchUpWindow = { [weak self] in self?.selectedCatchUpWindow ?? .fiveMinutes }
        remoteMac.onChange = { [weak self] in
            self?.remoteMacSessionsChanged()
        }
        // A Mac just answered, so it is in reach: what it can do is kept fresh as well
        // (at most one check every 45 s), so that a dictation started minutes after Yap
        // was opened still knows whether that Mac takes a stream.
        remoteMac.onRoundAnswered = { [weak self] in
            self?.sync.refreshThinClientReadiness()
        }
        // A button on the Mac's Live Activity, pressed with Yap closed. It runs here, in
        // the app's process, and returns once the activity shows what came of it.
        YapLiveActivityActionCenter.shared.remoteHandler = { [weak self] button, computerID, sessionID in
            guard let self, let macID = UUID(uuidString: computerID) else { return }
            await self.remoteMac.perform(button, macID: macID, sessionID: sessionID)
        }
        syncRemoteMacMirrorSwitch()
        // Pairing or unpairing changes who there is to ask. `@Published` announces a
        // change before it is stored, so whether a Mac is paired is read from the value
        // that is handed over, not from `sync`, which still has the one before it.
        sync.$state
            .map { $0.macs.map(\.id) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] ids in
                self?.followRemoteMacSessions(isPaired: !ids.isEmpty)
            }
            .store(in: &widgetObservations)
        // Another symbol was chosen for a paired Mac, or it took another name: its card and
        // its Live Activity follow at once. Handed on a turn later, when `sync` has the
        // new value for the service to read.
        sync.$state
            .map { $0.macs.map { [$0.id.uuidString, $0.macName, $0.resolvedIconSymbolName] } }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.remoteMac.pairedMacsChanged()
            }
            .store(in: &widgetObservations)
        followRemoteMacSessions()
    }

    /// Asks the paired Macs now and keeps asking, or stops when none is paired. Called when
    /// Yap opens, each time it comes forward, and when a Mac is paired or removed.
    ///
    /// - Parameter isPaired: whether a Mac is paired, where the caller knows better than
    ///   `sync` does at that moment.
    private func followRemoteMacSessions(isPaired: Bool? = nil) {
        if isPaired ?? sync.isPaired {
            remoteMac.start()
        } else {
            remoteMac.stop()
            Task { @MainActor [weak self] in
                // Nobody left to ask: the card and the activity of a Mac that is gone go too.
                await self?.remoteMac.refresh()
            }
        }
    }

    /// "Mac Remote Live Activity Mirroring" in Settings is the one switch. It is written
    /// through to where the Live Activity's own intents read it (the App Group's
    /// defaults), so the two never disagree.
    private func syncRemoteMacMirrorSwitch() {
        guard store.isRemoteMacLiveActivityEnabled != settings.mirrorMacLiveActivity else { return }
        store.setRemoteMacLiveActivityEnabled(settings.mirrorMacLiveActivity)
        yapLog(.app, "remote_activity.switch", ["on": settings.mirrorMacLiveActivity])
        remoteMac.settingsChanged()
    }

    private func remoteMacSessionsChanged() {
        let statuses = remoteMac.macStatuses
        if statuses != pairedMacStatuses {
            pairedMacStatuses = statuses
            // A Mac that was unpaired takes the deck back to this iPhone.
            showOnAmbientDeck(ambientDeckDevice)
        }
        #if DEBUG
        guard !isShowingSampleMacSession else { return }
        #endif
        let featured = remoteMac.featured
        let looksTheSame: Bool
        switch (featured, remoteMacSession) {
        case (nil, nil): looksTheSame = true
        case (let new?, let old?): looksTheSame = new.showsSame(as: old)
        default: looksTheSame = false
        }
        if !looksTheSame {
            remoteMacSession = featured
        }
        let mirror = remoteMac.mirrorState
        if mirror != remoteMacMirrorState {
            remoteMacMirrorState = mirror
        }
        // With nothing of its own to sum up, Quick Catch-Up is the Mac's: a session that
        // began or ended there changes whose summary the sheet shows. A session that
        // merely went on (another line, another second) does not: the Mac is not asked
        // to write Catch-Up again every time it says something.
        if isShowingCatchUpSheet, catchUpSource != shownCatchUpSource {
            refreshCatchUp()
        }
    }

    #if DEBUG
    /// "Show Sample Mac Session" in the Ambient tab's menu: a card to look at, with no Mac
    /// behind it. Debug builds only.
    func setSampleRemoteMacSession(_ session: YapRemoteMacSession?) {
        isShowingSampleMacSession = session != nil
        if let session {
            remoteMacSession = session
            remoteMacMirrorState = .mirrored
        } else {
            remoteMacSessionsChanged()
        }
    }
    #endif

    /// Whether the Mac's card has controls: there is a real Mac behind it.
    var canControlRemoteMac: Bool {
        #if DEBUG
        return !isShowingSampleMacSession
        #else
        return true
        #endif
    }

    /// How this iPhone is reaching the Mac of `remoteMacSession`.
    var remoteMacTransport: YapComputeTransport? {
        remoteMacSession.flatMap { remoteMac.transport(for: $0.macID) }
    }

    /// Ambient Listening and meetings are going to `macName` as a live stream, or, for
    /// `nil`, are being processed on this iPhone again.
    func setAmbientStreamingMac(_ macName: String?) {
        guard macName != ambientStreamingMacName else { return }
        ambientStreamingMacName = macName
    }

    /// A button on the Mac's session card: Meeting, Pause or Resume, Mark, Catch-Up, Stop.
    /// Catch-Up opens the same sheet this iPhone's own Catch-Up uses, filled by the Mac.
    func sendRemoteMacButton(_ button: YapRemoteMacActivityButton) {
        guard canControlRemoteMac, let session = remoteMacSession, remoteMacPendingButton == nil else { return }
        YapHaptics.light()
        if button == .catchUp {
            showCatchUp(fromMac: session.macID)
            return
        }
        remoteMacPendingButton = button
        Task { @MainActor [weak self] in
            await self?.remoteMac.perform(button, macID: session.macID, sessionID: session.id)
            self?.remoteMacPendingButton = nil
        }
    }

    // MARK: - The Ambient Deck's Device

    /// The paired Mac the Ambient deck is showing. `nil` while it shows this iPhone.
    var ambientDeckMac: YapPairedMacLiveStatus? {
        ambientDeckDevice.macID.flatMap { id in pairedMacStatuses.first { $0.macID == id } }
    }

    /// Turns the Ambient deck to `device`, or to this iPhone when that Mac is not paired.
    func showOnAmbientDeck(_ device: YapAmbientDeckDevice) {
        let next = device.resolved(among: pairedMacStatuses.map(\.macID))
        guard next != ambientDeckDevice else { return }
        ambientDeckDevice = next
        if next.macID != nil {
            // Asked now, however long the Macs have been left alone for not answering.
            remoteMac.start()
        }
    }

    /// A key of the Ambient deck, while it shows a paired Mac. Catch-Up opens the sheet this
    /// iPhone's own Catch-Up uses, filled by that Mac, and is not asked for at all while its
    /// words are hidden.
    ///
    /// - Parameter onToast: what became of it, where the deck itself does not show it.
    func sendDeckAction(_ action: YapRemoteMacActionKind, onToast: @escaping (String) -> Void) {
        guard let mac = ambientDeckMac, pendingDeckAction == nil else { return }
        if action == .catchUp {
            guard mac.state.canCatchUp, !mac.hidesWords, !settings.privacyLockEnabled else { return }
            showCatchUp(fromMac: mac.macID)
            return
        }
        pendingDeckAction = action
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.remoteMac.control(action, macID: mac.macID, drawnFor: mac.state)
            self.pendingDeckAction = nil
            if let message = outcome.toast(for: action, macName: mac.shortName) {
                onToast(message)
            }
        }
    }

    /// "Show Live Activity" on the Mac's card, for a session whose activity was sent away.
    func showRemoteMacLiveActivity() {
        guard canControlRemoteMac, let session = remoteMacSession else { return }
        YapHaptics.light()
        remoteMac.showLiveActivity(for: session)
    }

    // MARK: - Finishing a Session

    /// A session this long is worth a continued background task when it ends, so the
    /// summary and the sync to the Mac finish even if the phone is locked straight away.
    private static let longSessionDuration: TimeInterval = 5 * 60
    private static let longSessionTurnCount = 25

    private func finalizeSession(named name: String, startedAt: Date?) {
        let start = startedAt ?? Date()
        let duration = Date().timeIntervalSince(start)
        let turnCount = turns.filter { $0.timestamp >= start }.count
        let isLong = duration >= Self.longSessionDuration || turnCount >= Self.longSessionTurnCount

        guard isLong else {
            refreshCatchUp()
            sync.requestAutoSync()
            return
        }

        Task { @MainActor [weak self] in
            _ = await YapBackgroundTaskManager.shared.run(
                .sessionFinalize,
                title: "Finishing \(name)",
                subtitle: "Summarizing on this iPhone"
            ) { progress in
                guard let self else { return false }
                progress.report(0.15, message: "Saving \(turnCount) turns")
                let window = self.selectedCatchUpWindow
                let locked = self.settings.privacyLockEnabled
                let ticket = self.summaryTickets.issue()
                let summary = await self.recapEngine.summarizeAsync(
                    turns: self.turns,
                    window: window,
                    privacyLockEnabled: locked
                )
                if Task.isCancelled { return false }
                if self.summaryTickets.isCurrent(ticket) {
                    self.catchUpSummary = summary
                }
                progress.report(0.7, message: "Syncing with your Mac")
                if self.settings.autoSyncEnabled {
                    await self.sync.syncNow(full: false)
                }
                progress.report(1, message: "Done")
                return !Task.isCancelled
            }
        }
    }

    // MARK: - Live Activity (Dynamic Island & Lock Screen)

    private func setupLiveActivity() {
        liveActivity.endLeftovers()
        YapLiveActivityActionCenter.shared.handler = { [weak self] action in
            await self?.handleLiveActivityAction(action)
        }
        YapLiveActivityActionCenter.shared.dictationToggle = { [weak self] in
            await self?.toggleIslandDictation() ?? .appNotReady
        }
        YapLiveActivityActionCenter.shared.dictationSetter = { [weak self] active in
            await self?.setIslandDictation(active: active) ?? .appNotReady
        }
        YapLiveActivityActionCenter.shared.foregroundDictation = { [weak self] in
            self?.continueDictationInForeground()
        }
        YapLiveActivityActionCenter.shared.meetingSetter = { [weak self] active in
            await self?.setMeetingRecording(active: active) ?? .appNotReady
        }
        YapLiveActivityActionCenter.shared.foregroundMeeting = { [weak self] in
            self?.startMeetingInForeground()
        }
        YapLiveActivityActionCenter.shared.meetingRunner = { [weak self] action in
            await self?.runMeetingRecording(action) ?? .appNotReady
        }
        YapLiveActivityActionCenter.shared.ambientRunner = { [weak self] action in
            await self?.runAmbientListening(action) ?? .appNotReady
        }
        YapLiveActivityActionCenter.shared.ghostSetter = { [weak self] isOn in
            await self?.ghost.setFromControl(isOn) ?? false
        }
        YapLiveActivityActionCenter.shared.foregroundGhost = { [weak self] in
            self?.ghost.set(true)
        }
        YapLiveActivityActionCenter.shared.foregroundAmbient = { [weak self] in
            self?.startAmbientInForeground()
        }
        // Anything that changes what the activity shows publishes through this object:
        // a session starting or stopping, a new turn, Privacy Lock, the engine going away.
        liveActivityObservation = objectWillChange
            .throttle(for: .milliseconds(350), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                self?.refreshLiveActivity()
            }
    }

    /// A button on the Live Activity. Runs in the background, with Yap closed. Returns once
    /// the activity shows the result.
    func handleLiveActivityAction(_ action: YapLiveActivityAction) async {
        switch action {
        case .catchUp:
            showCatchUpInLiveActivity(true)
        case .liveLine:
            showCatchUpInLiveActivity(false)
        case .startMeeting:
            startMeetingFromAmbient()
        case .markMoment:
            markMoment()
        case .stopSession:
            stopLiveSession()
            // A meeting is saved once its last words are in. Not back before that.
            await meetingStopTask?.value
        case .finishDictation:
            // Not back until the text is delivered: that is how long iOS keeps Yap awake.
            finishIslandDictation()
            await awaitIslandDelivery()
        case .cancelDictation:
            cancelIslandDictation()
        case .pauseDictation:
            setIslandDictationPaused(true)
        case .resumeDictation:
            setIslandDictationPaused(false)
        case .pauseSession:
            setMeetingPaused(true)
        case .resumeSession:
            setMeetingPaused(false)
        }
        refreshLiveActivity()
        await liveActivity.settle()
    }

    /// "Catch-Up" and "Live" on the Ambient or Meeting activity: Quick Catch-Up takes the
    /// place of the latest line, or gives it back. Nothing is opened.
    private func showCatchUpInLiveActivity(_ shows: Bool) {
        liveActivityPresentation.sessionChanged(to: currentLiveSession()?.0.mode)
        if liveActivityPresentation.setCatchUp(shows) {
            // Asked for just now: work it out afresh.
            liveActivityCatchUp = nil
        }
    }

    /// Quick Catch-Up for the window chosen in Settings, cut down to what the activity has
    /// room for. With Privacy Lock on it is the lock text and no summary is made at all.
    ///
    /// The extractive summary only. The button is answered from the background and has to
    /// show something at once, and the bullets are kept up to date as people go on talking:
    /// the same turns must read the same every time.
    private func catchUpForLiveActivity(now: Date = Date()) -> YapLiveActivityCatchUp {
        let key = LiveCatchUpKey(
            turnCount: turns.count,
            latestTurn: turns.last?.id,
            window: settings.defaultCatchUpWindow,
            privacyLockEnabled: settings.privacyLockEnabled,
            minute: Int(now.timeIntervalSince1970 / 60),
            visualRevision: YapVisualCaptureService.shared.revision
        )
        if let current = liveActivityCatchUp, current.key == key {
            return current.value
        }
        let value: YapLiveActivityCatchUp
        if key.privacyLockEnabled {
            value = YapLiveActivityCatchUp(bullets: [], window: key.window, privacyLockEnabled: true)
        } else {
            let summary = recapEngine.summarizeExtractive(turns: turns, window: key.window, now: now)
            value = YapLiveActivityCatchUp(summary, privacyLockEnabled: false)
        }
        liveActivityCatchUp = (key, value)
        return value
    }

    /// "Meeting" on the Ambient activity: starts recording a meeting. Ambient Listening
    /// already has the microphone and carries on underneath, so nothing is interrupted;
    /// the activity shows the meeting from here, and goes back to Ambient when it is stopped.
    func startMeetingFromAmbient() {
        guard isAmbientListening, activeMeeting == nil else { return }
        toggleMeetingRecording()
    }

    /// Stops the session the Live Activity is showing: the meeting if one is being recorded,
    /// otherwise Ambient Listening, otherwise the keyboard voice bridge.
    func stopLiveSession() {
        if activeMeeting != nil {
            toggleMeetingRecording()
        } else if finishingMeeting != nil {
            // Stopped already and being saved. A second Stop is not for whatever is
            // running underneath it.
        } else if isAmbientListening {
            toggleAmbientListening()
        } else if bridgeWarmUntil != nil {
            stopVoiceBridge()
        }
    }

    private func currentLiveSession() -> (YapLiveSessionSnapshot, bookmarks: Int)? {
        guard let mode = YapLiveActivityFormat.activeMode(
            isDictating: islandDictation.map { !$0.isCompleted } ?? false,
            hasDictationResult: islandDictation?.isCompleted ?? false,
            isMeetingActive: activeMeeting != nil || finishingMeeting != nil,
            isAmbientListening: isAmbientListening,
            isVoiceBridgeOn: bridgeWarmUntil != nil
        ) else { return nil }

        let locked = settings.privacyLockEnabled
        switch mode {
        case .dictating, .completed:
            guard let islandDictation else { return nil }
            return (islandSnapshot(islandDictation), 0)

        case .meeting where activeMeeting == nil:
            // Stopped, and being saved: its last words are still on their way. Neither
            // listening nor paused, which the activity shows as "Saving Meeting…" with
            // the clock standing where the recording ended.
            guard let finishing = finishingMeeting else { return nil }
            let meeting = finishing.meeting
            let sessionTurns = turns.filter { $0.sessionId == meeting.id }
            let snapshot = YapLiveSessionSnapshot(
                mode: .meeting,
                startedAt: meeting.startedAt,
                isPaused: false,
                isListening: false,
                turnCount: sessionTurns.count,
                latestSpeaker: sessionTurns.last?.speaker,
                latestText: sessionTurns.last?.text,
                privacyLockEnabled: locked,
                waveform: finishing.waveform,
                clock: finishing.clock
            )
            return (snapshot, bookmarks.filter { $0.sessionId == meeting.id }.count)

        case .meeting, .ambient:
            let start: Date
            let sessionTurns: [YapTranscriptTurn]
            if mode == .meeting, let meeting = activeMeeting {
                start = meeting.startedAt
                sessionTurns = turns.filter { $0.sessionId == meeting.id }
            } else {
                start = ambientStartedAt ?? Date()
                sessionTurns = turns.filter { $0.timestamp >= start }
            }
            let latest = sessionTurns.last
            // Pause on the meeting's own activity, or iOS taking the microphone away
            // mid-session (a call, another app recording).
            let pausedByUser = mode == .meeting && isMeetingPaused
            // A meeting is also paused while a dictation has the microphone: its clock
            // knows every reason it is standing still.
            let isHeld = mode == .meeting && meetingClock?.isPaused == true
            let isPaused = pausedByUser || isHeld || isAmbientPaused
            let snapshot = YapLiveSessionSnapshot(
                mode: mode,
                startedAt: start,
                isPaused: isPaused,
                isListening: !isPaused,
                turnCount: sessionTurns.count,
                latestSpeaker: latest?.speaker,
                latestText: latest?.text,
                privacyLockEnabled: locked,
                pausedByUser: pausedByUser,
                isMicMuted: pausedByUser && isMeetingMicMuted,
                waveform: mode == .meeting ? meetingWaveform.bars : nil,
                clock: mode == .meeting ? meetingClock : nil
            )
            return (snapshot, bookmarks.filter { $0.timestamp >= start }.count)

        case .voiceBridge:
            let start = bridgeStartedAt ?? Date()
            let dictations = history.filter { $0.source == .keyboard && $0.createdAt >= start }.count
            // What was dictated is never shown here, only that Yap Keyboard is ready. There
            // is nothing for Privacy Lock to hide, so this activity is never marked locked.
            let snapshot = YapLiveSessionSnapshot(
                mode: .voiceBridge,
                startedAt: start,
                // Still coming up is not paused.
                isPaused: !speechService.isEngineHot && !isVoiceBridgeStarting,
                isListening: isDictating && activeDictationSource == .keyboard,
                turnCount: dictations,
                privacyLockEnabled: false
            )
            return (snapshot, 0)
        }
    }

    func refreshLiveActivity() {
        guard let (snapshot, bookmarkCount) = currentLiveSession() else {
            liveActivityPresentation.sessionChanged(to: nil)
            liveActivityCatchUp = nil
            liveActivity.show(nil)
            return
        }
        // Catch-Up goes away with the session it was asked for in: a meeting started from
        // Ambient opens on its own first line.
        liveActivityPresentation.sessionChanged(to: snapshot.mode)
        liveActivity.show(
            snapshot,
            bookmarkCount: bookmarkCount,
            catchUp: liveActivityPresentation.showsCatchUp ? catchUpForLiveActivity() : nil,
            // Sent along with a result. The manager uses it once, the moment the activity
            // turns into that result.
            alert: snapshot.completion.map {
                YapLiveActivityAlert(completion: $0, privacyLockEnabled: snapshot.privacyLockEnabled)
            }
        )
    }

    #if targetEnvironment(simulator)
    /// The Simulator has no usable microphone, so a short scripted conversation stands in for
    /// one. Each line comes with the sounds and delivery a real utterance would have had, and
    /// goes through the same tagging, mood reading and alerts.
    private func startSimulatorAmbientFeed() {
        ambientDemoTask?.cancel()
        ambientDemoTask = Task { @MainActor [weak self] in
            let demoLines: [(speaker: String, line: String, tags: [YapSoundTag], acoustics: YapTurnAcoustics)] = [
                (
                    "Maya",
                    "Quick check-in: we need to make sure all transcription stays on-device with zero cloud uploads.",
                    [.decision],
                    YapTurnAcoustics(prosody: YapProsody(loudness: 0.07, variability: 0.32, wordsPerSecond: 2.6))
                ),
                (
                    "Alex",
                    "Ha, that's awesome, the keyboard Quick Catch-Up tray pulls the latest summary straight from App Group storage.",
                    [.focus],
                    YapTurnAcoustics(
                        sounds: [YapDetectedSound(tag: .laughter, confidence: 0.71)],
                        prosody: YapProsody(loudness: 0.11, variability: 0.62, wordsPerSecond: 3.0)
                    )
                ),
                (
                    "You",
                    "Hold on, someone's at the door. Let's test inserting the Catch-Up bullets from the keyboard after.",
                    [.actionItem],
                    YapTurnAcoustics(
                        sounds: [YapDetectedSound(tag: .doorbell, confidence: 0.58)],
                        prosody: YapProsody(loudness: 0.08, variability: 0.35, wordsPerSecond: 2.7)
                    )
                )
            ]
            for entry in demoLines {
                try? await Task.sleep(for: .seconds(4))
                if Task.isCancelled { return }
                guard let self, self.isAmbientListening || self.activeMeeting != nil else { return }
                // A paused meeting takes nothing in, whatever paused it.
                while self.meetingClock?.isPaused == true || self.isGhostPaused, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                }
                if Task.isCancelled { return }
                guard self.isAmbientListening || self.activeMeeting != nil else { return }
                // In a meeting the scripted people go through the same telling-apart a
                // real microphone's do, each with a voice of their own, so the page shows
                // "Speaker 1" and "Speaker 2" as an iPhone would.
                let turnID = UUID()
                let voice = ["Maya", "Alex", "You"].firstIndex(of: entry.speaker) ?? 0
                let speaker = self.activeMeeting.map { meeting in
                    self.speakerName(
                        for: YapVoiceFingerprint.scripted(voice: voice, take: Int.random(in: 0..<1000)),
                        meeting: meeting.id,
                        turnID: turnID
                    )
                } ?? entry.speaker
                guard self.recordTurn(
                    id: turnID,
                    speaker: speaker,
                    rawText: entry.line,
                    saidAt: Date(),
                    source: self.activeMeeting != nil ? .meeting : .ambient,
                    sessionId: self.activeMeeting?.id,
                    acoustics: entry.acoustics,
                    tags: entry.tags
                ) != nil else { continue }
                self.refreshCatchUp()
                self.sync.requestAutoSync(after: 6)
            }
        }
    }
    #endif

    // MARK: - Quick Catch-Up (5m / 10m / 15m)

    /// Switches the Catch-Up window, wherever it was switched: the Ambient sheet, Yap
    /// Keyboard's drawer or a link. The choice is remembered and used everywhere.
    func setCatchUpWindow(_ window: YapCatchUpWindow) {
        setDefaultCatchUpWindow(window)
    }

    func refreshCatchUp(keepsShown: Bool = false) {
        // This iPhone is not listening and a paired Mac is: what there is to catch up on
        // is what that Mac heard, so it is asked instead. Only while the sheet is up:
        // writing Catch-Up is work for the Mac's language model, and this runs for every
        // turn and every saved setting.
        let source = isShowingCatchUpSheet ? catchUpSource : .thisDevice
        shownCatchUpSource = source
        if case .pairedComputer(let macID) = source {
            refreshCatchUpFromMac(macID)
            return
        }
        macCatchUpRequest = nil
        macCatchUpShown = nil
        // The very same is being written already: a saved setting or a link asked once more.
        if isShowingCatchUpSheet, isImprovingCatchUp, !settings.privacyLockEnabled, let writing = catchUpWriting,
           writing.window == selectedCatchUpWindow, writing.turns == turns, summaryTickets.isCurrent(writing.ticket) {
            return
        }
        // A summary asked for earlier is out of date from here on, and its model is let go.
        let ticket = summaryTickets.issue()
        catchUpWriting?.task.cancel()
        catchUpWriting = nil

        // The quotes at once: something to read while a summary is written.
        let quick = recapEngine.summarize(
            turns: turns,
            window: selectedCatchUpWindow,
            privacyLockEnabled: settings.privacyLockEnabled
        )
        // Nothing to improve on while locked, and nobody to improve it for while the sheet is
        // closed: this runs for every turn, saved setting and photo.
        guard !settings.privacyLockEnabled, isShowingCatchUpSheet, !quick.isEmpty else {
            isImprovingCatchUp = false
            catchUpSummary = quick
            return
        }
        // A summary that is being read stays until the next one is there.
        if !(keepsShown && catchUpSummary.window == quick.window && !catchUpSummary.isPrivacyLocked && !catchUpSummary.isEmpty) {
            catchUpSummary = quick
        }
        lastCatchUpRefresh = Date()
        isImprovingCatchUp = true
        let snapshotTurns = turns
        let snapshotWindow = selectedCatchUpWindow
        let writing = Task {
            let upgraded = await recapEngine.summarizeAsync(
                turns: snapshotTurns,
                window: snapshotWindow,
                privacyLockEnabled: false
            )
            await MainActor.run {
                // Dropped if Privacy Lock went on, the window changed or a turn was deleted meanwhile.
                guard self.summaryTickets.isCurrent(ticket) else { return }
                self.isImprovingCatchUp = false
                self.catchUpWriting = nil
                guard !self.settings.privacyLockEnabled else { return }
                self.catchUpSummary = upgraded
            }
        }
        catchUpWriting = (snapshotWindow, snapshotTurns, ticket, writing)
    }

    /// Somebody said something while the sheet is open: written again, though not right after the
    /// last time. The last thing said is always followed by one more.
    private func refreshCatchUpWhileReading() {
        guard shownCatchUpSource == .thisDevice, catchUpReread == nil else { return }
        let wait = max(1, Self.catchUpRereadAfter - Date().timeIntervalSince(lastCatchUpRefresh))
        catchUpReread = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            self.catchUpReread = nil
            guard !Task.isCancelled, self.isShowingCatchUpSheet, self.shownCatchUpSource == .thisDevice else { return }
            self.refreshCatchUp(keepsShown: true)
        }
    }

    /// Whose conversation Quick Catch-Up sums up right now (`YapCatchUpSource`).
    var catchUpSource: YapCatchUpSource {
        guard canControlRemoteMac else { return .thisDevice }
        // Asked for on a Mac's card, and that Mac is still at it.
        if let asked = catchUpMacOverride, remoteMac.sessions.contains(where: { $0.macID == asked }) {
            return .pairedComputer(asked)
        }
        return YapCatchUpSource.resolve(
            isListeningHere: isAmbientListening,
            isRecordingMeetingHere: activeMeeting != nil,
            remoteSessions: remoteMac.sessions
        )
    }

    /// Quick Catch-Up from the paired Mac that is listening. The sheet says it is asking,
    /// then shows what the Mac wrote. A Mac that cannot be asked leaves this iPhone's own
    /// summary there, as if there were no Mac: the sheet is never left empty-handed.
    private func refreshCatchUpFromMac(_ macID: UUID) {
        let window = selectedCatchUpWindow
        let locked = settings.privacyLockEnabled
        // That Mac is already being asked for this window, and its answer is still wanted.
        if !locked, let asking = macCatchUpRequest, asking.macID == macID, asking.window == window,
           summaryTickets.isCurrent(asking.ticket) {
            return
        }
        // Or it answered a moment ago, and that answer is what the sheet shows.
        if !locked, let shown = macCatchUpShown, shown.macID == macID, shown.window == window,
           Date().timeIntervalSince(shown.at) < Self.macCatchUpFreshFor {
            return
        }
        macCatchUpShown = nil
        // A summary asked for earlier is out of date from here on.
        let ticket = summaryTickets.issue()
        let name = remoteMac.sessions.first { $0.macID == macID }?.macName ?? "your paired Mac"
        let local = recapEngine.summarize(turns: turns, window: window, privacyLockEnabled: locked)
        catchUpSummary = .waitingForPairedComputer(computerName: name, window: window, privacyLocked: locked)
        isImprovingCatchUp = !locked
        // Nothing may be read while locked, so nothing is asked for.
        guard !locked else {
            macCatchUpRequest = nil
            return
        }
        macCatchUpRequest = (macID, window, ticket)
        Task { @MainActor [weak self] in
            guard let self else { return }
            // What the Mac has in memory comes at once. Its summary takes it a while.
            if let quick = await self.remoteMac.catchUp(from: macID, window: window, isQuick: true), !quick.bullets.isEmpty,
               self.summaryTickets.isCurrent(ticket), !self.settings.privacyLockEnabled {
                self.catchUpSummary = quick
            }
            let fetched = await self.remoteMac.catchUp(from: macID, window: window)
            if self.macCatchUpRequest?.ticket == ticket {
                self.macCatchUpRequest = nil
            }
            // Dropped if the window changed, the sheet was closed or the lock went on meanwhile.
            guard self.summaryTickets.isCurrent(ticket), !self.settings.privacyLockEnabled else { return }
            self.isImprovingCatchUp = false
            self.catchUpSummary = fetched ?? local
            if fetched != nil {
                self.macCatchUpShown = (macID, window, Date())
            }
        }
    }

    func toggleReadAloudCatchUp() {
        if speechService.isSpeakingCatchUp {
            speechService.stopReadAloud()
            return
        }
        // A locked summary is not read out either.
        guard !settings.privacyLockEnabled, !catchUpSummary.isPrivacyLocked else { return }
        speechService.toggleReadAloud(text: catchUpSummary.spokenText)
    }

    // MARK: - Privacy Lock

    /// On here, on by what is saved, or no telling. For what comes from outside Yap, which may
    /// arrive before a lock that was saved elsewhere is taken over here.
    var isPrivacyLockOnOrUnknown: Bool {
        settings.privacyLockEnabled || store.loadPrivacyLockEnabled() || store.isPrivacyLockOnOrUnknown
    }

    /// The one way Privacy Lock is switched. Turning it on takes effect at once: a summary
    /// being read aloud stops, summaries still being worked out are dropped, and Live
    /// Activities are redrawn without what was said.
    ///
    /// The setting is saved through the gate the copies to Photos go through ("Save Snaps
    /// to Photos"). Saving it and calling those copies off is one step there, so that none
    /// of them can hand a photo to the Photos library with the lock already on.
    func setPrivacyLockEnabled(_ enabled: Bool) {
        adoptStoredSettingsIfWaiting()
        let effects = YapPrivacyLock.effects(wasEnabled: settings.privacyLockEnabled, isEnabled: enabled)
        guard effects.changed else {
            // Off here, and on in what is hidden all the same: the saved copies do not agree. Being
            // told that it is off is what settles it, and both are written again.
            if !enabled, YapVisualCaptureService.shared.isPrivacyLocked {
                unlockWaitsToBeSaved = true
                let isSaved = store.saveSettings(settings, explicitUnlock: true)
                if !isSaved { storedSettings.lockWaitsToBeSaved(false) }
                retrySettingsSave(unless: isSaved)
                YapVisualCaptureService.shared.refreshPrivacyLock()
            }
            return
        }
        var next = settings
        next.privacyLockEnabled = enabled
        unlockWaitsToBeSaved = !enabled
        var isSaved = false
        YapVisualCaptureService.shared.setPrivacyLock(enabled) {
            isSaved = store.saveSettings(next, explicitUnlock: !enabled)
        }
        settings.privacyLockEnabled = enabled
        if !isSaved { storedSettings.lockWaitsToBeSaved(enabled) }
        retrySettingsSave(unless: isSaved)
        applyPrivacyLockEffects(effects)
        yapLog(.app, "privacy_lock", ["on": enabled])
    }

    private func applyPrivacyLockEffects(_ effects: YapPrivacyLockEffects) {
        guard effects.changed else { return }
        // First, and without the wait other changes are gathered up in: the setting is
        // already saved, and no widget is left showing what the lock now hides.
        if effects.refreshesWidgets {
            YapWidgetReloader.shared.privacyLockChanged()
        }
        // In this same turn, so that no words come in between.
        if settings.privacyLockEnabled { discardRaisedDictations() }
        // The covers made from Ambient Listening leave this iPhone. The library lets go of the
        // ones composed here by itself (`YapEditorialLibraryModel`).
        sync.setPrivacyLocked(settings.privacyLockEnabled)
        privacyShutter.setPrivacyLocked(settings.privacyLockEnabled)
        // Every name, clip and sync detail, and the card being sorted.
        people.setPrivacyLocked(settings.privacyLockEnabled)
        // The moment of audio a warm microphone keeps in memory is wiped in this same turn.
        speechService.setPrivacyLocked(settings.privacyLockEnabled)
        ghost.refresh()
        // And every translation and subtitle, which are what was said in other words.
        YapOfflineTranslationService.shared.setPrivacyLocked(settings.privacyLockEnabled)
        // Nothing more is taken into a note, and none stays open. What was typed and said before
        // the lock is saved first.
        if settings.privacyLockEnabled {
            cancelNoteDictation()
            cancelKeyboardNoteDictation()
        }
        notes.setPrivacyLocked(settings.privacyLockEnabled)
        // Spotlight has a copy of its own, and shows it without asking Yap.
        YapSpotlightService.shared.setPrivacyLocked(settings.privacyLockEnabled)
        if settings.privacyLockEnabled {
            linkedPlace = nil
            linkedMoment = nil
        }
        // What the people around sounded like goes too.
        if settings.privacyLockEnabled {
            forgetAmbientVoices()
            tapeDestination = nil
            YapPhotoKeeperService.shared.forget()
        }
        // My Yapper ID, my contacts and whatever is being handed over.
        setYapperLocked(settings.privacyLockEnabled)
        // Nor does a transcript stay on its way to a Mac: this iPhone names the meeting.
        if settings.privacyLockEnabled {
            macTitleRequests.values.forEach { $0.cancel() }
        }
        // A meeting being played stops here, whichever page it is on, and none plays until
        // the lock is off.
        YapMeetingPlaybackGate.shared.setLocked(effects.stopsMeetingPlayback)
        if effects.stopsReadAloud {
            speechService.stopReadAloud()
        }
        if effects.discardsPendingSummaries {
            summaryTickets.invalidate()
            recapEngine.clearCache()
            liveActivityCatchUp = nil
        }
        refreshCatchUp()
        if effects.refreshesLiveActivities {
            refreshLiveActivity()
            // The Mac's activity too: its line and its Catch-Up are words as well.
            remoteMac.settingsChanged()
        }
    }

    // MARK: - Settings, Vocabulary & Snippets

    func saveSettings() {
        adoptStoredSettingsIfWaiting()
        if settings.useAppleIntelligence != catchUpUsesApple {
            // A summary by an engine that was switched off is not shown again.
            catchUpUsesApple = settings.useAppleIntelligence
            recapEngine.clearCache()
        }
        retrySettingsSave(unless: store.saveSettings(settings, explicitUnlock: unlockWaitsToBeSaved))
        refreshSpeechVocabulary()
        refreshCatchUp()
        syncRemoteMacMirrorSwitch()
    }

    /// The store saves nothing while Yap Keyboard is in the middle of saving. What the user
    /// chose here, Privacy Lock above all, is saved a moment later then, and is not replaced
    /// by the stored settings before that (`adoptStoredSettings`).
    ///
    /// - Parameter putOffFor: nothing has failed, and the first try is only made after this long.
    private func retrySettingsSave(unless isSaved: Bool, putOffFor wait: TimeInterval? = nil) {
        settingsSaveRetry?.cancel()
        settingsSaveRetry = nil
        isThemeSavePutOff = false
        guard !isSaved else {
            settingsWereSaved()
            return
        }
        if wait == nil { yapLog(.app, "settings.save_retry") }
        settingsSaveRetry = Task { @MainActor [weak self] in
            await YapSaveRetry.run(firstWait: wait ?? 0.5) {
                guard let self else { return true }
                return self.saveWaitingSettings()
            }
        }
    }

    /// How long a theme waits to be saved after the last one was chosen.
    private static let themeSaveWait: TimeInterval = 1.5
    /// All that waits to be saved is a theme.
    private var isThemeSavePutOff = false

    /// Saves what waits to be saved. True once nothing does.
    @discardableResult
    private func saveWaitingSettings() -> Bool {
        guard settingsSaveRetry != nil else { return true }
        // First what was saved meanwhile, or this would undo it.
        adoptStoredSettings()
        guard store.saveSettings(settings, explicitUnlock: self.unlockWaitsToBeSaved) else { return false }
        settingsSaveRetry?.cancel()
        settingsSaveRetry = nil
        isThemeSavePutOff = false
        settingsWereSaved()
        return true
    }

    private func settingsWereSaved() {
        storedSettings.saved(settings)
        let wasUnlocked = unlockWaitsToBeSaved
        unlockWaitsToBeSaved = false
        // The store saved Privacy Lock as on, although it is off here: the saved copies did not
        // agree, and nobody turned it off. Then it is on here as well.
        if !wasUnlocked, !settings.privacyLockEnabled, store.loadSettings().privacyLockEnabled { adoptStoredSettings() }
        // They go by what is saved, and may have been asked before this was.
        if wasUnlocked, !settings.privacyLockEnabled {
            setYapperLocked(false)
            people.reload()
            people.reloadSyncs(quietly: true)
        }
    }

    // MARK: - Yap Keyboard Preferences

    /// Changes Yap Keyboard's preferences, saves them to the shared store and tells the
    /// keyboard. "Auto-Listen on Keyboard Open" is also the setting the keyboard has always
    /// read from `YapSettings`, so the copy held here moves with it.
    func updateKeyboardPreferences(_ change: (inout YapKeyboardPreferences) -> Void) {
        var next = keyboardPreferences
        change(&next)
        adoptKeyboardPreferences(next)
    }

    /// "Reset Keyboard Dictionary": the keyboard forgets what it has learned.
    func resetKeyboardLearning() {
        adoptKeyboardPreferences(keyboardPreferences.resettingDictionary())
        yapLog(.app, "keyboard.dictionary_reset", ["generation": keyboardPreferences.dictionaryResetGeneration])
        // The sentences and the favourite and recent emoji are in files of the keyboard's, which may not come
        // up again for days. It may be writing to them just now, so this can wait a moment, and not
        // on the main thread. A keyboard that has not heard of the reset forgets them too when it
        // is next up.
        let store = store
        Task.detached(priority: .userInitiated) {
            let sentences = store.makeUnloadedSentencePredictionEngine(isLearningEnabled: false)
            let isComplete = sentences.resetAllLearnedData()
            yapLog(.app, "keyboard.sentences_reset", ["complete": isComplete])
            let isFollowUpComplete = store.makeFollowUpStore().resetAllLearnedData()
            yapLog(.app, "keyboard.followups_reset", ["complete": isFollowUpComplete])
            let isEmojiComplete = (try? YapEmojiFavouritesStore(store: store).clear()) != nil
            yapLog(.app, "keyboard.emoji_favourites_reset", ["complete": isEmojiComplete])
            let isRecentComplete = (try? YapEmojiRecentsStore(store: store).clear()) != nil
            yapLog(.app, "keyboard.emoji_recents_reset", ["complete": isRecentComplete])
        }
    }

    /// "Reset Keyboard Settings": every keyboard setting back to its default.
    func resetKeyboardPreferences() {
        adoptKeyboardPreferences(keyboardPreferences.resettingSettings())
        // Saved beside them, and no less one of the keyboard's settings.
        changeSettings { $0.resetHapticStrength() }
    }

    private func adoptKeyboardPreferences(_ next: YapKeyboardPreferences) {
        guard next != keyboardPreferences else { return }
        keyboardPreferences = next
        let changesAutoListen = settings.autoListenOnKeyboardAppear != next.autoListenOnKeyboardOpen
        if changesAutoListen {
            settings.autoListenOnKeyboardAppear = next.autoListenOnKeyboardOpen
        }
        // Writes the auto-listen setting through to the stored settings as well.
        store.saveKeyboardPreferences(next)
        guard changesAutoListen else { return }
        let stored = store.loadSettingsWithSource()
        if stored.source == .unreadable
            || stored.settings.autoListenOnKeyboardAppear != next.autoListenOnKeyboardOpen {
            retrySettingsSave(unless: false)
        }
    }

    /// Switches model tier, and with it the speech engine dictation uses.
    func selectModelTier(_ tier: YapModelTier) {
        guard settings.modelTier != tier else { return }
        settings.selectModelTier(tier)
        saveSettings()
    }

    /// Remembers the Catch-Up window for Yap, Yap Keyboard and the Live Activity.
    func setDefaultCatchUpWindow(_ window: YapCatchUpWindow) {
        guard settings.defaultCatchUpWindow != window || selectedCatchUpWindow != window else {
            refreshCatchUp()
            return
        }
        settings.defaultCatchUpWindow = window
        selectedCatchUpWindow = window
        liveActivityCatchUp = nil
        saveSettings()
    }

    /// The engine a dictation started now would really use: Parakeet only once its model is
    /// on this iPhone, Apple's on-device recognizer until then.
    var effectiveSpeechEngine: YapSpeechEngine {
        settings.speechEngine == .parakeetLocal && speechService.parakeetStatus.isReady
            ? .parakeetLocal
            : .appleOnDevice
    }

    /// The tier that is really in use, whatever was chosen: see `YapModelTier.active`.
    var activeModelTier: YapModelTier {
        YapModelTier.active(selected: settings.modelTier, installed: modelStorage.installedTier)
    }

    func setKeepWarmMinutes(_ minutes: Int) {
        settings.bridgeKeepWarmMinutes = minutes
        saveSettings()
        extendVoiceBridge()
    }

    func addVocabulary(spoken: String, replacement: String) {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !r.isEmpty else { return }
        settings.vocabulary.insert(YapVocabularyEntry(spokenForm: s, replacement: r), at: 0)
        saveSettings()
        sync.requestAutoSync()
    }

    /// Deleting leaves a tombstone so the removal reaches the Mac instead of being undone by it.
    func removeVocabulary(id: UUID) {
        guard let index = settings.vocabulary.firstIndex(where: { $0.id == id }) else { return }
        settings.vocabulary[index].isDeleted = true
        settings.vocabulary[index].updatedAt = YapSyncClock.now()
        saveSettings()
        sync.requestAutoSync()
    }

    func addSnippet(label: String, trigger: String, expansion: String) {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = expansion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !l.isEmpty, !t.isEmpty, !e.isEmpty else { return }
        settings.snippets.insert(YapSnippet(label: l, trigger: t, expansion: e), at: 0)
        saveSettings()
        sync.requestAutoSync()
    }

    func removeSnippet(id: UUID) {
        guard let index = settings.snippets.firstIndex(where: { $0.id == id }) else { return }
        settings.snippets[index].isDeleted = true
        settings.snippets[index].updatedAt = YapSyncClock.now()
        saveSettings()
        sync.requestAutoSync()
    }

    /// "Forget" in Settings → Learned Corrections. The correction stops being used here at
    /// once, and the next sync tells the Mac, which mutes it there for good.
    func forgetLearnedCorrection(_ correction: YapLearnedCorrection) {
        guard store.forgetLearnedCorrection(id: correction.id) else { return }
        learnedCorrections = store.loadActiveLearnedCorrections()
        // What is forgotten is a word, so the log says only that one was.
        yapLog(.app, "learned.forget", ["kind": correction.kind?.rawValue, "left": learnedCorrections.count])
        sync.requestAutoSync(after: 0.3)
    }

    // MARK: - Darwin Cross-Process Bridge

    private func observe(_ name: YapDarwinNotification, _ handler: @escaping @MainActor (YapAppModel) -> Void) {
        let token = YapDarwinNotifier.shared.observe(name) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                handler(self)
            }
        }
        observerTokens.append((token, name))
    }

    private func setupDarwinObservers() {
        observe(.commandPosted) { $0.processPendingKeyboardCommand() }
        // Every save posts this, Yap's own included: a Darwin notification comes back to
        // the process that posted it. A sync that merges dictations, turns and vocabulary
        // posts it three times in a row, and each used to be a reload of its own on the
        // main thread. A burst is one reload now (`YapBurstCoalescer`), made once the
        // main actor is free of whatever was saving.
        let notices = storeNotices
        let token = YapDarwinNotifier.shared.observe(.storeUpdated) { [weak self] in
            guard notices.note() else { return }
            Task { @MainActor [weak self] in
                // Before the first read: a save from here on gets a reload of its own.
                notices.begin()
                self?.adoptStoreUpdate()
            }
        }
        observerTokens.append((token, .storeUpdated))
        // Settings → Keyboard was saved, here or by another process: the sandbox follows
        // what the shared store says, exactly as the keyboard extension does.
        observe(.keyboardPreferencesChanged) { $0.adoptStoredKeyboardPreferences() }
        // Yap Keyboard wrote in the notes.
        observe(.notesChanged) { $0.notes.refresh() }
    }

    /// The shared container was written to, by this app or another process.
    private func adoptStoreUpdate() {
        adoptStoredSettings()
        adoptStoredTimeline()
        // The route button on the Compute & Sync widget saves where voice is processed.
        sync.adoptStoredComputePreference()
        refreshKeyboardSetup()
    }

    private func processPendingKeyboardCommand() {
        guard let command = store.consumePendingKeyboardCommand() else { return }
        yapLog(.app, "keyboard.command", [
            "action": command.action.rawValue,
            "request": command.requestId,
            "age_ms": Int(Date().timeIntervalSince(command.timestamp) * 1000)
        ])
        switch command.action {
        case .startDictation:
            forgetCancelledDictation()
            // A command that sat unread while Yap was suspended must not start the mic later.
            guard !YapBridgeLogic.isStale(command) else {
                yapLog(.app, "keyboard.command_stale", ["request": command.requestId])
                return
            }
            let speech = command.noteID.flatMap { notes.listen(for: $0, asDraft: command.isDraft == true) }
            // Asked of the store too: the lock may have come on without Yap having heard yet.
            guard command.noteID == nil
                    || (speech != nil && !settings.privacyLockEnabled && store.draftsUnlockedGeneration != nil) else {
                if let requestId = command.requestId {
                    publishSession(status: .error, requestId: requestId, error: "Notes are locked")
                }
                return
            }
            startDictation(
                source: .keyboard,
                requestId: command.requestId ?? UUID(),
                trigger: command.trigger ?? .tap,
                touchDownUptime: command.touchDownUptime,
                keyboardNote: speech
            )
        case .stopDictation:
            // Said again here: there is room for one command at a time, and this one may have taken
            // the place of the one that said it first.
            guard putWhereItGoes(command) else { return }
            if isDictating, command.requestId == nil || command.requestId == context?.requestId {
                stopDictation()
            } else if let requestId = command.requestId {
                // Nothing to finish (a hold released before listening began): tell the keyboard.
                publishSession(status: .idle, requestId: requestId)
            }
        case .cancelDictation:
            if isDictating, command.requestId == nil || command.requestId == context?.requestId {
                let kept = dictationToKeep(for: command)
                cancelDictation()
                keepCancelledDictation(kept)
            }
        case .restoreDictation:
            restoreCancelledDictation(command)
        case .retargetDictation:
            _ = putWhereItGoes(command)
        case .triggerCatchUp:
            if let minutes = command.windowMinutes, let window = YapCatchUpWindow(rawValue: minutes) {
                setCatchUpWindow(window)
            } else {
                refreshCatchUp()
            }
        case .insertText, .heartbeat:
            break
        }
    }
}

/// Background time for something that has to finish after the user has moved on: saving
/// a meeting once its last words are in, a sync or a photo that is on its way to the Mac.
///
/// It is handed back when the work is done (`end()`), and by itself when iOS says the time
/// is up. A background task that is still open then gets the app ended, and the next time
/// Yap is opened it starts from nothing.
@MainActor
final class YapBackgroundHold {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            // Ended before the handler returns: iOS suspends Yap the moment it does, and
            // ends an app whose background task is still open then.
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }

    /// Let go of without `end()`: the handler above has nobody left to ask then.
    deinit {
        guard identifier != .invalid else { return }
        let identifier = identifier
        Task { @MainActor in UIApplication.shared.endBackgroundTask(identifier) }
    }
}

// MARK: - Paired Mac Compute

extension YapAppModel {
    /// A dictation a paired Mac transcribed and cleaned up goes straight to delivery, with
    /// the Mac's name kept alongside it.
    private func deliverRemoteDictation(
        _ remote: YapRemoteComputeResult,
        usedEngine: YapSpeechEngine,
        context: DictationContext,
        recordedSeconds: TimeInterval
    ) {
        deliverDictation(
            Self.result(of: remote),
            rawText: remote.rawText,
            usedEngine: usedEngine,
            context: context,
            recordedSeconds: recordedSeconds,
            processedBy: remote.processedBy
        )
    }

    private static func result(of remote: YapRemoteComputeResult) -> YapDictationResult {
        let formatted = remote.formattedText.trimmingCharacters(in: .whitespacesAndNewlines)
        return YapDictationResult(text: formatted.isEmpty ? remote.rawText : formatted)
    }
}

// MARK: - Ghost Mode

/// What is recorded here, stopped while somebody nearby is in Ghost Mode. Only Ambient Listening
/// and meetings: a dictation, a note and the keyboard are the user's own and go on.
extension YapAppModel: YapGhostCapture {
    /// Whatever is about to be read, sent or settled waits (`YapGhostGate`).
    func holdWindow() {
        speechService.ambientWindow.set(true)
    }

    func releaseWindow() {
        speechService.ambientWindow.set(false)
    }

    /// Takes back what this iPhone recorded from `cutoff` on, whoever said it, and stops. By time
    /// and nothing else: what was said before stays as it is, and so does everybody the user knows.
    func dropWindow(from cutoff: Date) {
        let now = Date()
        // A table goes on for those who sit at it, and is only more careful whose words it takes.
        if isAtTable { spaces.somebodyNearbyIsOut(true, since: cutoff) }
        isGhostPaused = true
        // Nothing more comes in, nor out of what came in since.
        let heard = Set(speechService.dropAmbientWindow(from: cutoff))
        YapMeetingAudioRecorder.shared.dropWindow(from: cutoff)
        holdMeetingClockForGhost(true, at: now)
        noteTimelineGap(at: now)

        // What was made out already. What a Mac sent is that Mac's recording. A turn that goes on
        // past the cutoff is written down again without the rest.
        let saved = store.loadTurns()
        let gone = YapGhostQuarantine.taken(from: saved, since: cutoff)
            + saved.filter { heard.contains($0.id) && $0.timestamp < cutoff }
        for turn in gone {
            if let meeting = turn.sessionId { speakerSessions[meeting]?.remove(turnID: turn.id) }
        }
        // And what is being made of it right now.
        privacyShutter.reset()
        summaryTickets.invalidate()
        liveActivityCatchUp = nil
        notifier.withdraw(since: cutoff)
        if !gone.isEmpty { deleteTurns(gone) }
        refreshLiveActivity()
        YapWidgetReloader.shared.note(.sessionChanged)
    }

    func endWindow() {
        let now = Date()
        if isAtTable { spaces.somebodyNearbyIsOut(false, since: now) }
        speechService.endAmbientWindow()
        isGhostPaused = false
        holdMeetingClockForGhost(false, at: now)
        noteTimelineGap(at: now)
        refreshLiveActivity()
        YapWidgetReloader.shared.note(.sessionChanged)
    }
}
