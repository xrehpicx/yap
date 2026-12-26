import AVFoundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import EventKit
import SwiftUI
@preconcurrency import UserNotifications

/// Ties the pieces together: hotkey → record → transcribe → insert.
/// Everything here runs on the main thread, which is what makes the `Sendable` claim hold.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, @unchecked Sendable {
    private enum Phase {
        case idle
        /// Hands-free takes keep recording after the hotkey is released.
        case recording(since: Date, handsFree: Bool)
        case transcribing

        var isIdle: Bool {
            if case .idle = self { return true }
            return false
        }
    }

    private static let reopenNotification = Notification.Name("com.yap-dictate.app.reopen")
    /// Takes shorter than this are treated as an accidental tap of the hotkey.
    private static let minimumHold: TimeInterval = 0.25
    /// A modifier-only hotkey toggles when it is pressed and released within this window.
    private static let tapWindow: TimeInterval = 0.5
    /// Keep the microphone open at most this long after release so the last word is not clipped.
    private static let tail: TimeInterval = 0.15
    /// Minimum tail after release before adaptive VAD can finish early, guaranteeing in-flight
    /// hardware audio buffers (~20–45 ms) arrive before `stopRaw()`.
    private static let minimumTail: TimeInterval = 0.05
    /// Continuous silence required before adaptive VAD finishes early (between `minimumTail` and `tail`).
    private static let adaptiveSilenceThreshold: TimeInterval = 0.10
    /// Early held-silence trigger (sample-clock) for launching speculative ASR + decoupled LLM
    /// polish while the hotkey is still held. Starting at 40 ms lets both ASR (~15 ms) and warm
    /// prompt-lookup LLM (~35–50 ms) finish BEFORE the typical 100–130 ms key-up.
    static let speculateTriggerSilence: TimeInterval = 0.04
    /// Held silence (sample-clock) required before a speculative result can be accepted at key-up.
    static let speculateAfterSilence: TimeInterval = adaptiveSilenceThreshold
    /// Maximum audio duration (seconds) eligible for single-pass offline speculative pre-transcription.
    static let offlineSpeculateMaxSeconds: TimeInterval = 15.0
    /// Longer takes on an offline model are read once per real pause, so finished clauses are
    /// polished while the speaker goes on. Each pass decodes the whole take, hence the limits.
    static let offlineClauseMaxSeconds: TimeInterval = 45.0
    static let offlineClauseSilence: TimeInterval = 0.5
    /// Re-check ASR whenever this much additional quiet audio arrives after the last speculation;
    /// if the raw transcript is unchanged, advances `coveredEndSeconds` in O(1) without re-running the LLM.
    static let speculateRefreshInterval: TimeInterval = 0.06
    /// Maximum un-examined trailing silence allowed at key-up for `SpeculationBox.canAccept`.
    static let maxSpeculationUncoveredSeconds: TimeInterval = 0.10
    /// How much older than the capture latency the recorder's newest buffer may be and still
    /// stand for the present. Audio after that buffer is unseen: an instant hit would drop it,
    /// and the tail would end before it lands. About one 1024-frame buffer of scheduling
    /// slack, so capture that delivers on time is never held back.
    static let captureStalenessSlack: TimeInterval = 0.02
    /// Pressing a hotkey again this soon after a quick tap of it starts a hands-free take.
    private static let doubleTapWindow: TimeInterval = 0.4
    /// A forgotten hands-free take stops on its own after this long.
    private static let handsFreeLimit: TimeInterval = 10 * 60

    private var config = Config.load() {
        // Read off the main thread by `POST /v1/media`, at the moment a photo is written.
        didSet {
            ambientVaultSwitch.set(config.ambientEncryptWithSecureEnclave)
            vaultShutter.setVaultLocked(config.ambientEncryptWithSecureEnclave)
            VoiceLearningPolicy.shared.setVaultOn(config.ambientEncryptWithSecureEnclave)
            tellAgentContextOfAmbientVault()
            BilingualSubtitles.engine.setLocked(.vault, config.ambientEncryptWithSecureEnclave)
            store?.peopleVoices.gate.setVaultOn(config.ambientEncryptWithSecureEnclave)
            tellSearchOfAmbientVault()
            BilingualSubtitles.configure(config)
            // Held to the settings as they are the moment they change, however that came about.
            if config != oldValue { store?.trace.apply(config) }
            if config.ambientEncryptWithSecureEnclave, !oldValue.ambientEncryptWithSecureEnclave { dropPendingEdit() }
        }
    }
    /// The locks that come on without Ambient knowing: the vault and the Mac's own screen lock.
    private let learningLocks = DictationLockCounter()

    /// Something has just locked: an edit being watched is forgotten, also if it unlocks at once.
    private func dropPendingEdit() {
        learningLocks.noteLocked()
        editObserver.cancel()
        systemPrivacyClosed()
    }
    /// Every lock and every Forget, for what macOS asks of Yap (`MacSystemActions.privacyEpoch`).
    private let systemPrivacyEpoch = MacPrivacyEpoch()

    /// Something was locked or forgotten: nothing a system feature began before this is used, and
    /// what it still has under way ends. Any thread; on the main one it has ended on return.
    private func systemPrivacyClosed() {
        systemPrivacyEpoch.advance()
        let end = { [weak self] in
            guard let self else { return }
            self.systemPacks.privacyClosed()
            self.catchUpPrivacyClosed()
            self.store?.mesh.privacyChanged()
            self.fileTranscriber.cancel()
            self.hud.privacyClosed()
            self.store?.yapper.model.photoPrivacyChanged()
            MainActor.assumeIsolated {
                self.ghost?.refresh()
                DayCardDesk.shared.privacyClosed()
            }
        }
        if Thread.isMainThread { end() } else { DispatchQueue.main.async(execute: end) }
    }
    /// Something was locked or forgotten: no Catch-Up made before it is kept or shown, not in a
    /// panel that is pinned either, and no transcript, note or voice it was made of.
    private func catchUpPrivacyClosed() {
        quickRecapLiveTail?.clearCache()
        remoteRecapSummarizer.clearCache()
        quickRecapRecognizer.stop()
        quickRecapController.privacyClosed()
    }
    /// The Ambient Vault switch as it is right now, for threads that cannot ask the main one.
    /// On until the config has been read, so nothing Ambient is taken before then.
    private let ambientVaultSwitch = PhoneSyncLiveFlag(true)
    /// Keeps the search index up to date with what the store shows.
    private var searchFeed: YapGlobalSearchFeed?
    /// The same switch with a memory: what was gathered for an iPhone before the vault came on is
    /// not handed over after it went off again. Closed until the config has been read.
    private let vaultShutter = PrivacyShutter(isPrivacyLocked: false)

    /// `recent.md` is held to the vault switch as this app has it, the moment it changes: while
    /// the vault is on nothing is written for an agent to read, and what was written before it
    /// (turns, and photos' captions and text) is removed. The Ambient controller has its own
    /// copy of the settings and is not told of this switch at once.
    private func tellAgentContextOfAmbientVault() {
        AmbientAgentContextBridge.setAmbientVaultOn(config.ambientEncryptWithSecureEnclave)
    }
    private var state = DaemonState()
    private let recorder = Recorder()
    private let speaker = Speaker()
    private let meetingController = MeetingController()
    private let ambientController = AmbientRecordingController()
    private var makimaAssistant: MakimaAssistant?
    private var makimaControlEngine: MakimaControlEngine?
    private var ambientSearch: AmbientSearchStream?
    private lazy var meetingSearch = MeetingQuestionSearch { [weak self] in
        guard let self, self.config.meetingQuestionSearch != .off, !self.config.paused,
              self.meetingController.isRecording, !self.meetingController.isPaused,
              !self.meetingController.isInCollabRoom, !self.meetingController.isCollabMuted,
              self.phase.isIdle, !self.speaker.isSpeaking, self.voiceSampleRecorder == nil,
              self.ambientController.activeMutedPeers.isEmpty else { return false }
        return AmbientSearchStream.screenAllowed(excluded: self.config.ambientExcludedApps)
    }
    /// Ambient is muted because of where this Mac is.
    private var mutedByPlace = false
    private var meetingIPCServer: MeetingIPCServer?
    private var meetingStartedExternally = false
    private var meetingHUDMinimized = false
    private var meetingHUDExplicitlyShown = false
    private var voiceSampleRecorder: Recorder?
    /// The dot of unread chats in the menu bar.
    private var chatsObservation: AnyCancellable?
    private var voiceSampleTarget: VoiceSampleTarget?
    private var voiceSampleAutoStopWork: DispatchWorkItem?
    /// Nearby Macs: Voice ID sync now, multi-mic rooms later. Idle unless Nearby is on.
    private let collab = CollabService()
    /// iPhone Sync (`_yap-sync._tcp`); nothing listens until `phoneSyncEnabled` is on.
    private var phoneSync: PhoneSyncService?
    /// The one list of paired iPhones: read from the disk once, and told of every pairing.
    private let pairedPhones = PhoneSyncDeviceStore()
    /// Moments pinned since Always-On Ambient was last switched on, for iPhone Remote's count.
    private var ambientMarkCount = 0
    /// Local event hooks (`~/.config/yap/hooks.json`). Only this daemon emits hook events.
    private let hookEngine = HookEngine()
    private let makimaEngine = HookEngine(
        store: .makimaCommands,
        history: HookRunHistory(url: Paths.support.appendingPathComponent("lyla-runs.jsonl")))
    /// Watches the open meeting's `agent_panels.json` while the window shows it.
    private var panelWatcher: MeetingPanelWatcher?
    private var reminderSyncCancellable: AnyCancellable?
    private var panelWatchCancellable: AnyCancellable?
    private var pairedPhoneNamesCancellable: AnyCancellable?
    private var windowIsOpen = false
    private var lastSelectedMeetingIdForHooks: String?
    /// Open-loop ids already seen, so an ingest can tell which loops are new (`open_loop.changed`).
    private var knownOpenLoopIds: Set<String>?
    /// How long `meeting.finalized` waits for an auto-title before firing anyway.
    private static let hookTitleWaitSeconds: TimeInterval = 15

    /// Who a microphone sample is being recorded for.
    private enum VoiceSampleTarget {
        case profile(String)
        /// "Your Voice ID": the 10-second enrollment on Speaker Profiles.
        case selfVoiceID
    }
    private var pendingNotesSaveWork: DispatchWorkItem?
    private var pendingNotesSavePayload: (id: String, notes: String)?
    private let notesIOQueue = DispatchQueue(label: "yap.meeting.notes.io", qos: .utility)
    /// Timestamped moments of the live meeting (`meetingMomentsSessionId`), mirrored to `moments.json`.
    private var meetingMoments: [MeetingMoment] = []
    private var meetingMomentsSessionId: String?
    private let hud = HUD()
    private let meetingHUD = MeetingHUD()
    private let speakImageController = SpeakImageController()
    private let quickRecapController = QuickRecapController()
    /// The floating camera, screen-region and drop panel. Its camera runs only while it is open.
    private let quickCaptureController = QuickCaptureController()
    /// Puts the dictation pill beside the text caret while a take is recorded.
    private lazy var caretCapsule = CaretCapsule(hud: hud)
    private lazy var rewriteCapsule = SelectionRewriteCapsule()
    private lazy var scanToCursor = ScanToCursorController(trailing: { [weak self] in self?.config.trailingSpace == true ? " " : "" })
    /// The field that had the keyboard when Quick Capture opened and took it.
    private var fieldBeforeQuickCapture: RetainedCaretTarget?
    /// On-demand ASR of audio Ambient has not committed yet; idle until Quick Catch-Up opens.
    private var quickRecapLiveTail: QuickRecapLiveTailTranscriber?
    /// Reads that audio while the dictation model is one that cannot.
    private let quickRecapRecognizer = CatchUpBackupRecognizer()
    /// What an iPhone's Catch-Up is written by. What it was told is not what the panel on this Mac shows.
    private let remoteRecapSummarizer = QuickRecapSummarizer(localComplete: PhoneSyncRemoteRecapEngine.localComplete)
    /// `Use Apple Intelligence` for Catch-Up as it is now, for threads that cannot ask the main one.
    private let catchUpUsesApple = PhoneSyncLiveFlag(false)
    private let editObserver = EditObserver()
    /// Times each dictation from its start to its send. Nothing is recorded whenever no audio
    /// of a dictation is kept either: under Privacy Mute, with Ambient locked, with history off.
    /// Nor in a password field, or while any app has secure keyboard entry on.
    private lazy var sendTimer = DictationSendTimer(isPrivate: { [weak self] in
        self?.keepsDictationClips != true
    })
    private let updater = Updater()
    private var learnedStore = LearnedStore.load()
    /// Immutable snapshot of active learned rules, rebuilt only when `learned.json` changes.
    private var learnedRules = LearnedRules.empty {
        didSet { learnedRulesVersion &+= 1 }
    }
    private var learnedRulesVersion = 0
    private let learnedPersistence = LearnedPersistence()
    private var transcriber: Transcriber!
    private var dictationSpanStartUptime: TimeInterval?
    private var ttsSpanStartUptime: TimeInterval?
    /// Since when a system pack has been speaking for Yap (`MacSystemActions.setReadBackActive`).
    private var readBackSpanStartUptime: TimeInterval?
    private var narrationInterruption = NarrationInterruptionTracker()
    private var pendingDeliveryProbeTake: Int?
    private var loadTask: Task<Void, Error>?
    private var loadGeneration = 0
    private var hotkey: HotkeyMonitor!
    private var statusItem: NSStatusItem!
    private var permissionTimer: Timer?
    private var signalSources: [DispatchSourceSignal] = []
    private var store: AppStore!
    private var windowController: SettingsWindowController!
    /// A meeting handed over while Yap was still launching.
    private var handoffAtLaunch: PlaybackHandoff?
    private var changelogWindow: NSWindowController?
    private var hotkeySuspended = false

    private var dictationActivityToken: UUID?
    private var readAloudActivityToken: UUID?
    private var configError: String?
    private var returnDuringTake = false
    private var pendingTargetPID: pid_t?
    private var phase = Phase.idle {
        didSet {
            if !phase.isIdle && oldValue.isIdle {
                dictationActivityToken = ResourceUsageMonitor.shared.beginActivity(.dictation)
                // A paired iPhone borrowing the recognizer or the LLM gives them back at once.
                phoneSync?.engine.interactiveDictationBegan()
                Task(priority: .userInitiated) { await SpeechRewriter.shared.cancelPrewarm() }
            }
            if case .recording = phase, oldValue.isIdle {
                dictationSpanStartUptime = ProcessInfo.processInfo.systemUptime
                // In a room, private dictation is zeroed at the mic source (a lock + an enqueue).
                meetingController.setDictationActive(true)
            }
            // A staged update waits for this, so it never cuts off a take.
            if phase.isIdle && !oldValue.isIdle {
                if let token = dictationActivityToken {
                    dictationActivityToken = nil
                    ResourceUsageMonitor.shared.endActivity(token, capturePeak: true)
                }
                meetingController.setDictationActive(false)
                if let start = dictationSpanStartUptime {
                    dictationSpanStartUptime = nil
                    meetingController.recordExcludedSpan(
                        startUptime: start, endUptime: ProcessInfo.processInfo.systemUptime)
                }
                restoreNarrationAfterDictation()
                onUpdater { $0.notifyIdle() }
            }
            // No more words are looked for once the keys are up: the recognizer has the take to finish.
            if case .recording = phase {} else if case .recording = oldValue { caretCapsule.end() }
            if case .recording(_, handsFree: true) = phase { handsFreeTake.set(true) } else { handsFreeTake.set(false) }
            syncAmbientDictationFlag()
        }
    }
    /// Whether the take in progress is hands-free, for the live typing loop.
    private let handsFreeTake = PhoneSyncLiveFlag(false)
    /// Whether anything may be learned from dictation at this moment.
    private lazy var learningGate = DictationLearningGate(
        vaultOn: { [ambientVaultSwitch] in ambientVaultSwitch.isOn },
        privacyMuted: { [ambientController] in ambientController.isPrivacyMutedOrAboutToBe },
        // Each only goes up, so their sum moves whenever either does.
        lockCount: { [ambientController, learningLocks] in ambientController.privacyMuteCount + learningLocks.count })
    private lazy var pauseCadence = PauseCadence(isLocked: { [learningGate] in learningGate.isLocked })
    private lazy var benchVocabulary = BenchVocabularyEngine(isLocked: { [learningGate] in learningGate.isLocked })
    private lazy var editLearning = DictationEditLearning(gate: learningGate)
    private let codeWorkspaces = CodeWorkspaceCache()
    private var hotkeyDownAt = Date.distantPast
    private var isCleanTap = false
    /// Set when a modifier-only hotkey goes down during a hands-free/toggle take, so we only stop
    /// on a clean tap release instead of cutting off modifier shortcuts (e.g. fn+arrows, ⌥+key).
    private var pendingHandsFreeStop = false
    /// The last quick, clean tap of a hotkey: maybe the first half of a double tap.
    private var lastTap: (hotkey: String, at: Date)?
    private var handsFreeLimitWork: DispatchWorkItem?
    /// Idle-debounced Home `B. Horizon` daily cover evolution timer + active render handle (cancelled immediately on hotkey press).
    private var homeCoverEvolutionWork: DispatchWorkItem?
    private var homeCoverRenderTask: Task<Void, Never>?
    /// Counts takes, so a vocabulary prepared for an old take is not used for a new one.
    private var take = 0
    private var screenVocabulary: ScreenVocabulary? {
        didSet { screenVocabBox.set(screenVocabulary) }
    }
    private let screenVocabBox = ScreenVocabularyBox()
    /// Decoupled single-flight polisher shared by pre-key-up speculation and post-key-up fallback.
    private let polisher = SpeculativePolisher()
    /// Immutable settings snapshot captured once at `keyDown` for the streaming feed loop.
    private var activeTakeContext: TakePolishContext?
    /// Ordered live audio stream fed to streaming ASR engines while the hotkey is held.
    private var streamingContinuation: AsyncStream<([Float], Double)>.Continuation?
    private var streamingFeedTask: Task<Void, Never>?
    private var streamingTakeActive = false
    private var streamingTakeID: UInt64 = 0
    private var activeStreamingTakeID: UInt64?
    private var streamingTranscriber: Transcriber?
    /// R&D: speculative final transcript computed during held silence (YAP_LAB_SPECULATE=1).
    private let speculation = SpeculationBox()
    /// AX focus + clipboard snapshot captured at key-down (and maybe pre-armed with a speculative
    /// transcript) so key-up delivery skips the AX IPC and pasteboard snapshot.
    private var preparedDelivery: Inserter.PreparedDelivery?
    /// Live "Type as you speak" engine (content-anchored focus-safe live dictation).
    private let liveTyper = LiveDictationTyper()
    /// Last live-typing state observed for HUD & VoiceOver transition announcements.
    private var lastLiveTypingState: LiveTypingState = .idle
    /// Focus snapshot captured at key-down when live typing is active (without touching clipboard).
    private var liveTypingFocusSnapshot: Inserter.FocusSnapshot?
    /// Surrounding text before/after the caret captured asynchronously at key-down so inserted
    /// text fits naturally into an existing sentence without adding any key-up latency.
    private var capturedInsertionContext: (take: Int, pid: pid_t, context: InsertionContext)?
    private weak var statusMenuItem: NSMenuItem?
    private weak var hintMenuItem: NSMenuItem?
    private weak var pauseMeetingMenuItem: NSMenuItem?
    private weak var stopMeetingMenuItem: NSMenuItem?
    private weak var toggleMeetingHUDMenuItem: NSMenuItem?
    private let speakerCollapseMigrationRunner = MeetingSpeakerCollapseMigrationRunner()
    private let nearbyAmbientToast = NearbyAmbientToastController()
    /// Services, trackpad, hardware and widgets: whatever macOS itself offers Yap.
    private let systemPacks = MacSystemPacks()
    private let fileTranscriber = MacFileTranscriber()
    /// The take a system button is held for.
    private var systemTalkTake: Int?
    private var quickVoiceCheckRecorder: Recorder?
    private var quickVoiceCheckRequest: NearbyAmbientVoiceCheckRequest?
    private var quickVoiceCheckAutoStopWork: DispatchWorkItem?
    private var quickVoiceCheckLevelTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Speaker.configureMakimaLogging(environment: ProcessInfo.processInfo.environment, enabled: config.lylaEnabled)
        Log.info("Yap starting (pid \(state.pid))")
        ResourceUsageMonitor.shared.start()
        CallAudioGuard.startWatching()
        DictationAudioStore.startRetention()
        // Cards that were being shared when Yap crashed, whether or not a photo is looked at this time.
        Task.detached(priority: .utility) { DayCardStaging.removeLeftovers() }
        NSApp.mainMenu = Self.makeMainMenu(target: self)
        installSignalHandlers()
        // Writing to a hook that already exited must never take the daemon down.
        signal(SIGPIPE, SIG_IGN)
        let migratedEnhancements = Config.migrateDefaultEnhancementsIfNeeded()
        let polishUpgradeNotice = Config.migrateDefaultLocalPolishIfNeeded()
        if migratedEnhancements || polishUpgradeNotice != nil {
            config = Config.load()
        }
        if let polishUpgradeNotice {
            postDefaultUpgradeNotification(polishUpgradeNotice)
        }
        SpeechRewriter.setPreferredModel(config.localLLMModel)

        // A key set as the main one can still be listed in extraHotkeys; show it once.
        config.hotkeys = config.hotkeys
        let specs = parseHotkeys(config.hotkeys)
        setHotkeyState(specs)
        let meetingSpec = parseMeetingHotkey(config.meetingHotkey, against: specs)
        let readClipboardSpec = parseReadClipboardHotkey(
            config.readClipboardHotkey, against: specs, meetingSpec: meetingSpec)
        let speakImageSpec = parseOptionalHotkey(config.speakImageHotkey, name: "speakImageHotkey")
        let recapSpec = parseOptionalHotkey(config.recapHotkey, name: "recapHotkey")
        hotkey = makeHotkeyMonitor(
            specs: specs, meetingSpec: meetingSpec, readClipboardSpec: readClipboardSpec,
            meetingBookmarkSpec: parseOptionalHotkey(config.meetingBookmarkHotkey, name: "meetingBookmarkHotkey"),
            meetingNoteSpec: parseOptionalHotkey(config.meetingNoteHotkey, name: "meetingNoteHotkey"),
            speakImageSpec: speakImageSpec,
            recapSpec: recapSpec,
            rewriteSelectionSpec: parseOptionalHotkey(config.rewriteSelectionHotkey, name: "rewriteSelectionHotkey"),
            scanToCursorSpec: parseOptionalHotkey(config.scanToCursorHotkey, name: "scanToCursorHotkey"))
        if let display = speakImageSpec?.displayName {
            speakImageController.updateShortcutDisplay(display)
        }
        configureQuickRecap()

        let model = ModelID(rawValue: config.model) ?? .v2
        if model.rawValue != config.model {
            Log.info("config: unknown model \"\(config.model)\"; using \(model.rawValue)")
            config.model = model.rawValue
        }
        state.model = model.rawValue
        transcriber = Transcriber(model: model)
        speakImageController.transcribeSamples = { [weak self] samples in
            guard let self, let activeTranscriber = self.transcriber else { return nil }
            return try await activeTranscriber.transcribe(samples)
        }
        speakImageController.playStartSound = { [weak self] in
            self?.playSound(.press)
        }
        speakImageController.playStopSound = { [weak self] in
            self?.playSound(.release)
        }
        speakImageController.openModelsSettings = { [weak self] in
            guard let self else { return }
            self.store?.selectedSettingsCategory = .models
            self.store?.focusSettingsAnchor = "imggen"
            self.windowController?.show(tab: .settings)
        }
        LocalImageGenerator.isRecordingOrDictating = { [weak self] in
            guard let self else { return false }
            let isDictating: Bool
            if case .idle = self.phase { isDictating = false } else { isDictating = true }
            return isDictating || self.meetingController.isRecording
        }
        speaker.setPlaybackRate(Float(config.speechRate))
        speaker.narrationMusicEnabled = config.narrationMusic
        speaker.narrationMusicLevel = NarrationMusicLevel(configValue: config.narrationMusicLevel)
        hud.levelProvider = { [weak self] in
            guard let self else { return 0 }
            if !self.phase.isIdle { return self.recorder.level }
            return self.speaker.isSpeaking ? self.speaker.level : self.recorder.level
        }
        hud.waveformProvider = { [weak self] in
            guard let self else { return AudioWaveformBuffer.zero }
            if !self.phase.isIdle { return self.recorder.waveformLevels }
            return self.speaker.isSpeaking ? self.speaker.waveformLevels : self.recorder.waveformLevels
        }
        hud.resourcePressureStateProvider = { [weak self] in
            guard let self else { return .normal }
            let isMigrating = self.speakerCollapseMigrationRunner.isActivelyRefinalizing
            return SystemResourcePressureMonitor.currentState(isMigratingMeetings: isMigrating)
        }
        hud.speakerHasStartedAudioProvider = { [weak self] in
            self?.speaker.hasStartedAudio ?? false
        }
        speaker.onFirstAudio = { [weak self] in
            self?.hud.notifyReadAloudAudioStarted()
        }
        configureCaretTools()
        hud.onStop = { [weak self] in self?.stopButtonClicked() }
        hud.onToggleSpeakerPause = { [weak self] in self?.toggleSpeakerPause() }
        hud.onCycleSpeakerRate = { [weak self] in self?.cycleSpeakerRate() }
        hud.onReplaySpeaker = { [weak self] in self?.replayLastNarration() }
        hud.onToggleSpeakerMusicMute = { [weak self] in self?.toggleSpeakerMusicMute() }
        hud.onSwitchToMeeting = { [weak self] in self?.switchHandsFreeToMeeting() }
        hud.onCopyPromptText = { [weak self] text, pass in
            guard let self else { return }
            guard NSPasteboard.general.replace(with: text, ifAllowedBy: pass) else {
                self.flashTranscriptThrownAway()
                return
            }
            if self.config.hud {
                self.hud.flash(symbol: "checkmark.circle.fill", "Copied", detail: "⌘V to paste", for: 1.5)
            }
        }
        hud.onDismissCopyPrompt = { [weak self] in
            self?.hud.hide()
        }
        hud.onActivateParkedOrigin = { [weak self] in
            MainActor.assumeIsolated { self?.liveTyper.activateParkedOriginApp() }
        }
        hud.onCopyParkedAll = { [weak self] in
            guard let self else { return }
            let copied = MainActor.assumeIsolated { self.liveTyper.copyAndDismissParked() }
            if copied != nil, self.config.hud {
                self.hud.flash(symbol: "doc.on.clipboard.fill", "Copied", detail: "⌘V to paste", for: 1.5)
            }
        }
        hud.onDismissParked = { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.liveTyper.dismissParked() }
            self.hud.hide()
        }
        liveTyper.onStateChange = { [weak self] nextState, originAppName, originBundleID in
            guard let self else { return }
            if let announcement = HUD.accessibilityAnnouncement(for: nextState, previous: self.lastLiveTypingState) {
                HUD.announceAccessibility(announcement)
            }
            self.lastLiveTypingState = nextState
            let hudState: HUD.LiveTypingHUDState
            switch nextState {
            case .idle, .listening, .detached, .landed:
                hudState = .listening
            case .live:
                hudState = .live
            case .held(let count):
                hudState = .held(
                    bufferedWords: count,
                    originAppName: originAppName ?? "App",
                    originBundleID: originBundleID
                )
            case .draining(let count):
                hudState = .draining(
                    bufferedWords: count,
                    originAppName: originAppName ?? "App",
                    originBundleID: originBundleID
                )
            case .parked(let count):
                hudState = .held(
                    bufferedWords: count,
                    originAppName: originAppName ?? "App",
                    originBundleID: originBundleID
                )
            }
            self.hud.updateLiveTypingState(hudState)
        }
        liveTyper.onWordLanded = { [weak self] in
            self?.hud.pulseLiveTypedWord()
        }
        liveTyper.onPromotedToLive = { [weak self] in
            guard let self else { return }
            Inserter.disarm(self.preparedDelivery)
            self.preparedDelivery = nil
        }
        liveTyper.onParkedLanded = { [weak self] in
            guard let self, self.config.hud, self.phase.isIdle else { return }
            self.hud.showLanded()
        }
        liveTyper.onParkedExpiredOrCleared = { [weak self] in
            guard let self, self.phase.isIdle, self.hud.isShowingParked else { return }
            self.hud.hide()
        }
        liveTyper.onDetachedToast = { [weak self] payload in
            guard let self, self.config.hud, self.phase.isIdle else { return }
            self.hud.flash(
                symbol: "doc.on.clipboard.fill",
                payload.toastTitle,
                detail: payload.toastDetail,
                for: 2.2
            )
        }
        hud.idleFallback = { [weak self] in
            guard let self, self.config.hud, self.phase.isIdle, self.speaker.isSpeaking else { return nil }
            return .speaking(paused: self.speaker.isPaused, rate: self.speaker.playbackRate)
        }
        meetingHUD.levelProvider = { [weak self] in self?.meetingController.level ?? 0 }
        meetingController.isScreenContextEnabled = { [weak self] in self?.config.screenContext ?? false }
        meetingHUD.onOpen = { [weak self] in
            self?.openActiveMeetingFromMenu()
        }
        meetingHUD.onStop = { [weak self] in self?.stopMeetingRecording() }
        meetingHUD.onMinimize = { [weak self] in self?.minimizeMeetingHUD() }
        meetingHUD.onTogglePause = { [weak self] in self?.togglePauseMeetingRecording() }
        meetingHUD.onBookmark = { [weak self] in self?.addMeetingMoment(openComposer: false) }
        meetingHUD.onBookmarkWithNote = { [weak self] in self?.addMeetingMoment(openComposer: true) }
        meetingHUD.onComposerCommit = { [weak self] momentId, note in
            self?.commitMeetingMomentNote(momentId: momentId, note: note)
        }
        meetingHUD.clockProvider = { [weak self] in
            MeetingFormatting.clock(self?.meetingController.currentSessionSeconds ?? 0)
        }
        meetingHUD.onNotesChange = { [weak self] notes in
            guard let self, let activeId = self.meetingController.activeSessionID else { return }
            if self.store?.activeMeetingNotes != notes {
                self.store?.activeMeetingNotes = notes
            }
            self.saveMeetingNotes(id: activeId, notes: notes)
        }
        speaker.privateNarrationVoice = { [weak self] in
            guard let self, self.config.ttsEngine == TTSEngineID.caramel.rawValue else { return nil }
            return SpeakOptions.fromConfig(self.config)
        }
        speaker.onStateChange = { [weak self] speaking in
            guard let self else { return }
            self.quickRecapController.refreshSpeakingState(speaking)
            self.syncTTSSpan()
            self.makimaAssistant?.playbackChanged()
            self.syncAmbientDictationFlag()
            if speaking {
                self.systemPacks.stopSpeaking()
                if self.readAloudActivityToken == nil {
                    self.readAloudActivityToken = ResourceUsageMonitor.shared.beginActivity(.readAloud)
                }
                if self.config.hud && self.phase.isIdle {
                    self.hud.show(.speaking(paused: self.speaker.isPaused, rate: self.speaker.playbackRate))
                }
            } else {
                if let token = self.readAloudActivityToken {
                    self.readAloudActivityToken = nil
                    ResourceUsageMonitor.shared.endActivity(token, capturePeak: false)
                }
                self.narrationInterruption.reset()
                if self.phase.isIdle {
                    if self.config.hud && self.speaker.didFinishNaturally && self.speaker.canReplay {
                        self.hud.show(.speaking(paused: false, rate: self.speaker.playbackRate, finished: true))
                        self.hud.hide(after: 3.0)
                    } else {
                        self.hud.hide()
                    }
                }
            }
        }
        speaker.onMusicStateChange = { [weak self] state in
            self?.hud.updateSpeakerMusicState(state)
        }
        speaker.onStatusMessage = { [weak self] symbol, title, detail in
            guard let self, self.config.hud, self.phase.isIdle else { return }
            self.hud.flash(symbol: symbol, title, detail: detail, for: 2.2)
        }
        setupMeetingController()
        setupAmbientController()
        setupLearned()

        setupStoreAndWindow()
        setupGhostMode()
        setupTrace()
        setupHooksAndPanels()
        setupUpdater()
        tellAgentContextOfAmbientVault()
        VoiceLearningPolicy.shared.setVaultOn(config.ambientEncryptWithSecureEnclave)
        ambientController.applyConfig(config)
        ambientController.runLaunchMaintenance()
        store?.reloadSyncedMedia(ambientVaultOn: config.ambientEncryptWithSecureEnclave)
        // What an interrupted attach or capture left half-written is cleared, off the main thread.
        DispatchQueue.global(qos: .utility).async {
            AmbientLocalAttachmentStore.sweep()
            QuickCaptureScratch.sweep()
        }
        runBackgroundDataMigrationsIfNeeded()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.toolTip = "Yap"
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        state.paused = config.paused
        recorder.keepsPrepared = !config.paused
        loadModel()
        requestMicrophone(prompt: true)
        startHotkey(prompt: true)
        // Clean up tracked Electron PIDs when apps quit so PID reuse never skips AX setup,
        // while enabling AXManualAccessibility lazily only when the user actually dictates.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            ScreenContext.forgetTerminated(pid: pid)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.liveTyper.handleAppTerminated(pid: pid)
                }
            }
        }
        // Switching apps ends an edit watch: one last read of the field, then learn from it.
        // Also wakes Chromium/Electron AX trees on activation and drives Live Typing Held/Return transitions.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            self?.editObserver.flush(reason: .appSwitch, unlessPID: app.processIdentifier)
            let newPID = app.processIdentifier
            self?.sendTimer.appActivated(pid: newPID)
            if AXIsProcessTrusted(), ScreenContext.isElectronOrChromium(app) {
                DispatchQueue.global(qos: .userInitiated).async {
                    ScreenContext.enableElectronAccessibility(pid: newPID)
                }
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.makimaAssistant?.reset()
                    self?.ambientSearch?.reset()
                    self?.meetingSearch.reset()
                    self?.liveTyper.handleAppSwitch(toPID: newPID)
                    self?.caretCapsule.appActivated(pid: newPID)
                    if self?.rewriteCapsule.isActive == true { self?.rewriteCapsule.dismiss() }
                }
            }
        }
        // A locked screen, or another user's session in front, ends an edit watch without learning.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            BilingualSubtitles.engine.setLocked(.screen, true)
            self?.dropPendingEdit()
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { _ in BilingualSubtitles.engine.setLocked(.screen, false) }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            BilingualSubtitles.engine.setLocked(.userSession, true)
            self?.dropPendingEdit()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { _ in BilingualSubtitles.engine.setLocked(.userSession, false) }
        // System sleep: rooms hand off & finalize a local snapshot; solo meetings flush/seal chunks
        // cleanly and log `.systemSleep` without preventing macOS from sleeping.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.makimaAssistant?.reset()
            self.ambientSearch?.reset()
            self.meetingSearch.reset()
            self.ambientController.handleSystemSleep()
            if self.meetingController.isRecording {
                if self.meetingController.isInCollabRoom {
                    Log.info("collab room: Mac going to sleep; leaving the room cleanly")
                    self.meetingController.prepareForSleep()
                    self.stopMeetingRecording()
                } else {
                    Log.info("meeting: Mac going to sleep; flushing & sealing active solo chunks")
                    self.meetingController.prepareForSleep()
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.ambientController.handleSystemWake()
            if self.meetingController.isRecording && !self.meetingController.isInCollabRoom {
                self.meetingController.handleSystemWake()
            }
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleReopenNotification), name: Self.reopenNotification, object: nil)
        startMeetingIPCServer()
        meetingController.scanRecoverableSessions(autoQueueConfig: config)
        systemPacks.install(makeSystemActions(), config: config)
        refresh()

        let launchedAsLoginItem =
            NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
        let launchedInBackground = CommandLine.arguments.contains("--background")
        let needsSetup = !state.accessibility || state.microphone != "granted"
        if (!launchedAsLoginItem && !launchedInBackground) || needsSetup {
            DispatchQueue.main.async { [weak self] in
                self?.openSettings(tab: .home)
            }
        }
        // After the window's own opening, which goes to Home.
        if let handoff = handoffAtLaunch {
            handoffAtLaunch = nil
            continueHandoff(handoff)
        }
        if !linksAtLaunch.isEmpty {
            let links = linksAtLaunch
            linksAtLaunch = []
            application(NSApp, open: links)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        ResourceUsageMonitor.shared.stop()
        store?.spaces.stop()
        store?.mesh.stop()
        systemPacks.shutdown()
        fileTranscriber.cancel()
        BilingualSubtitles.engine.setTarget(nil)
        liveTyper.cancel()
        flushPendingNotesSave()
        hookEngine.flushNotes()
        // Give just-flushed hooks a moment to spawn (they lead their own process group and outlive us).
        hookEngine.waitUntilIdle(timeout: 0.5)
        learnedPersistence.flush()
        collab.shutdown()
        phoneSync?.shutdown()
        meetingIPCServer?.stop()
        makimaAssistant?.reset()
        ambientSearch?.stop()
        ambientController.stop()
        meetingController.stopForShutdown(
            pendingExcludedSpanStart: dictationSpanStartUptime ?? ttsSpanStartUptime ?? readBackSpanStartUptime)
        speaker.shutdown()
        store?.trace.engine?.stop()
        store?.trace.places?.willSleep()
        AmbientTraceStore.shared.flush()
        onUpdater { $0.installOnQuitIfReady() }
    }

    // MARK: Ambient Trace

    /// Starts Trace, which does nothing until it is switched on but let go of what has had its time.
    private func setupTrace() {
        guard let trace = store?.trace else { return }
        let identity = AmbientTraceEngine.Identity(
            id: PhoneSyncNetwork.macID, name: PhoneSyncNetwork.macName, deviceClass: MacBattery.level == nil ? .mac : .macPortable)
        let engine = AmbientTraceEngine(
            environment: .live(ambientMuted: { [ambientController] in ambientController.isPrivacyMutedOrAboutToBe }),
            store: .shared, identity: identity)
        let places = AmbientTracePlaces(environment: .live(), store: .shared, identity: identity)
        places.onPolicy = { [weak self, weak engine] policy in
            engine?.setPausedByPlace(policy != .record)
            let pausing = policy == .pause
            guard let self else { return }
            // Ambient is only let listen again by leaving if arriving is what muted it.
            if pausing, !self.ambientController.isPrivacyMutedOrAboutToBe {
                self.mutedByPlace = true
                self.ambientController.setPrivacyMuted(true, durationSeconds: nil)
            } else if !pausing, self.mutedByPlace {
                self.mutedByPlace = false
                self.ambientController.setPrivacyMuted(false, durationSeconds: nil)
            }
        }
        trace.update = { [weak store] change in store?.updateConfig(change) }
        trace.start(engine: engine, places: places, identity: identity, config: config)

        func on(_ center: NotificationCenter, _ names: [Notification.Name], _ body: @escaping () -> Void) {
            for name in names { center.addObserver(forName: name, object: nil, queue: .main) { _ in body() } }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        on(workspace, [NSWorkspace.didActivateApplicationNotification]) { [weak engine] in engine?.appActivated() }
        on(workspace, [NSWorkspace.willSleepNotification]) { [weak places] in places?.willSleep() }
        on(workspace, [NSWorkspace.didWakeNotification]) { [weak places] in places?.didWake() }
        let away = [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
        on(workspace, away) { [weak engine] in engine?.suspend() }
        let back = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]
        on(workspace, back) { [weak engine] in engine?.resume() }
        on(DistributedNotificationCenter.default(), [Notification.Name("com.apple.screenIsLocked")]) { [weak engine, weak trace] in
            engine?.suspend()
            trace?.relock()
        }
        on(DistributedNotificationCenter.default(), [Notification.Name("com.apple.screenIsUnlocked")]) { [weak engine] in engine?.resume() }
        on(.default, [.NSCalendarDayChanged]) { AmbientTraceStore.shared.prune() }
    }

    /// Trace for a paired iPhone.
    private func phoneSyncTraceHost() -> PhoneSyncTraceHost {
        PhoneSyncTraceHost(
            store: .shared,
            state: { [weak self] in
                await MainActor.run {
                    guard let self else { return PhoneSyncTraceHost.State() }
                    return PhoneSyncTraceHost.State(
                        enabled: self.config.traceEnabled, keepsDeviceEvents: self.config.tracePhoneEvents,
                        vaultLocked: self.config.ambientEncryptWithSecureEnclave)
                }
            },
            received: { [weak self] request, isNearby in
                await MainActor.run {
                    self?.store?.trace.somethingWasForgotten()
                    if isNearby { self?.store?.trace.places?.adopt(from: request.events) }
                }
            })
    }

    // MARK: Yapper IDs (`yap://id/…` and `.yapper` files)

    private var linksAtLaunch: [URL] = []

    /// macOS hands over the links and files Yap says it opens (`InfoPlist.d`). A Yapper ID is all there
    /// is: any app can open a `yap://` link, and none of them starts anything here.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let store, windowController != nil else {
            linksAtLaunch += urls
            return
        }
        // One at a time: each asks a question of its own.
        guard let url = urls.first else { return }
        guard store.yapper.open(url) else {
            Log.info("links: one that Yap does not know was ignored")
            return
        }
        openSettings(tab: .people)
    }

    // MARK: Same Place (Handoff from the iPhone)

    /// A meeting that was open on the iPhone is picked up here (`PlaybackHandoff`).
    func application(
        _ application: NSApplication, continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == PlaybackHandoff.activityType else { return false }
        guard let handoff = PlaybackHandoff(
            activityType: userActivity.activityType, userInfo: userActivity.userInfo)
        else {
            Log.info("handoff: unreadable meeting place ignored")
            return false
        }
        // Handoff can launch Yap, and may then arrive before there is a window to open.
        if windowController == nil {
            handoffAtLaunch = handoff
        } else {
            continueHandoff(handoff)
        }
        return true
    }

    func application(
        _ application: NSApplication, didFailToContinueUserActivityWithType userActivityType: String, error: Error
    ) {
        guard userActivityType == PlaybackHandoff.activityType else { return }
        Log.info("handoff: failed (\((error as NSError).domain) \((error as NSError).code))")
    }

    private func continueHandoff(_ handoff: PlaybackHandoff) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let session = handoff.findSession()
            DispatchQueue.main.async {
                guard let self else { return }
                // The vault is asked last, as it is when something opens.
                let vaultLocked = self.config.ambientEncryptWithSecureEnclave && AmbientVault.isHardwareAvailable
                self.openHandoff(handoff.destination(for: session, ambientVaultLocked: vaultLocked))
            }
        }
    }

    @MainActor
    private func openHandoff(_ destination: PlaybackHandoff.Destination) {
        store?.openHandoff(destination)
        switch destination {
        case .meeting:
            openSettings(tab: .home)
        case .ambient:
            openSettings(tab: .ambient)
        case .lockedAmbient:
            openSettings(tab: .ambient)
            flashHandoffNotice(symbol: "lock.fill", "Locked on this Mac", detail: "Unlock it in Ambient to open it.")
        case .unavailable:
            openSettings()
            flashHandoffNotice(
                symbol: "iphone", "Not on this Mac", detail: "That meeting isn’t saved here.")
        }
    }

    /// Never over a dictation: its own HUD stays up.
    private func flashHandoffNotice(symbol: String, _ title: String, detail: String) {
        guard case .idle = phase else { return }
        hud.flash(symbol: symbol, title, detail: detail, for: 3)
    }

    @objc private func handleReopenNotification() {
        DispatchQueue.main.async { [weak self] in
            self?.openSettings()
        }
    }

    /// One-time macOS notification informing existing users that Yap auto-switched them to the
    /// faster speculative MLX AI Polish default flow (paired with the dismissible Home banner).
    private func postDefaultUpgradeNotification(_ body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "Yap upgraded your dictation"
            content.body = body
            let request = UNNotificationRequest(
                identifier: "yap.default-polish-upgrade-v1",
                content: content,
                trigger: nil
            )
            center.add(request)
        }
    }

    private var tracesTimer: Timer?

    /// Receipts older than thirty days, and whatever of a sealed conversation could not be cleared
    /// away when it was sealed. Yap runs for weeks, so not only when it starts.
    private func forgetOldTraces() {
        let isVaultOn = config.ambientEncryptWithSecureEnclave
        DispatchQueue.global(qos: .utility).async {
            SyncProvenanceLedger().removeExpiredContent()
            AmbientVoiceTraces.sweep(includingDeleted: isVaultOn)
        }
    }

    private func setUpPeopleVoices(_ store: AppStore) {
        let people = store.peopleVoices
        people.gate.setVaultOn(config.ambientEncryptWithSecureEnclave)
        // Before the page or a sheet has drawn itself again, nothing more is shared with another Mac.
        let gate = people.gate
        collab.voiceSharing.isShut = { gate.isShut }
        gate.watch { [weak self] isShut in if isShut { self?.collab.cancelVoiceprintSync() } }
        forgetOldTraces()
        tracesTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.forgetOldTraces() }
        people.isBusyRecording = { [weak self] in
            guard let self else { return false }
            return self.meetingController.isRecording || !self.phase.isIdle
        }
        people.onChanged = { [weak self] in
            guard let self else { return }
            self.store?.reloadMeetings()
            self.collab.refreshSelfVoiceCard()
            self.refreshEnrolledSpeakerNamesIfStale(force: true)
        }
        people.onLearned = { [weak self] in
            guard let self else { return }
            let sensitivity = self.config.speakerMatchSensitivity
            Task.detached(priority: .utility) { [weak self] in
                guard MeetingStore.retroactivelyMatchSavedSessions(sensitivity: sensitivity).updatedSessions > 0 else { return }
                await MainActor.run { [weak self] in
                    self?.store?.meetingsRevision &+= 1
                    self?.store?.reloadMeetings()
                }
            }
        }
        store.syncHistory.onChanged = { [weak self] in self?.reloadDataChangedOnDisk() }
        store.yapper.isBusy = { [weak self] in
            guard let self else { return true }
            return self.meetingController.isRecording || !self.phase.isIdle
        }
        store.yapper.onQuestion = { [weak self] in self?.openSettings(tab: .people) }
        store.yapper.onPresenceChanged = { [weak self] in self?.collab.presenceChanged() }
        store.yapper.onBookChanged = { [weak store] in store?.reconcileYapperVoices() }
        store.yapper.isPrivacyMuted = { [weak ambientController] in ambientController?.isPrivacyMutedOrAboutToBe ?? true }
        store.yapper.start()
        setUpChats(store)
    }

    /// Chats: what shuts them, and the microphone and the recognizer for voice notes.
    private func setUpChats(_ store: AppStore) {
        store.mesh.follow(mute: { [ambientController] in ambientController.isPrivacyMutedOrAboutToBe })
        store.mesh.onSetUpIdentity = { [weak store] in
            store?.selectedTab = .people
            store?.yapper.wantsSetup = true
        }
        store.mesh.onOpenIdentity = { [weak store] in
            store?.selectedTab = .people
            store?.yapper.wantsPage = true
        }
        chatsObservation = store.mesh.$unreadChats.removeDuplicates().dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }
        let writers = MakimaChatWriters.live(
            keepsModelWarm: { [weak self] in self?.config.localPolish ?? false }, isOpen: { [weak desk = store.mesh] in desk?.isLockedNow == false })
        let actions = MakimaChatActions(
            commands: { [weak store] in store?.makimaCommands.activeMakimaCommands ?? [] },
            run: { [weak self] in self?.makimaEngine.emitMakima($0, matching: $1, permit: MakimaRunPermit()) }, engine: { [weak self] in self?.makimaControlEngine })
        var means = YapMakimaMeans(
            known: { [weak store] in
                guard let store, !store.mesh.isLockedNow else { return [] }
                return Array(Set(store.meetingSessions.lazy.flatMap(\.speakerNames)).union(store.yapper.model.snapshot.book.contacts.map(\.name)))
            },
            gather: { await YapGlobalSearchIndex.shared.sources(for: $0).map { ($0, [:]) } }, writers: writers,
            // On the main actor, where the lock comes on. It may have since somebody asked.
            act: { [weak self, weak store] text in
                guard let self, store?.mesh.isLockedNow == false else { return nil }
                self.tellMakimaWhereYapIs()
                return actions.act(text)
            },
            confirm: { [weak store] isYes in
                guard store?.mesh.isLockedNow == false else { return .init("Nothing was done.") }
                return actions.confirm(isYes)
            })
        means.isCommand = { actions.command($0) != nil }
        means.priority = { YapMakimaPriority.saved() }
        means.mac = { [weak self] in self?.makimaControlEngine == nil ? nil : "this Mac" }
        means.journalEngine = { [weak desk = store.mesh] in
            YapJournalEngine(
                isLocked: { desk?.isLockedNow != false || JournalCLI.isPrivacyLocked() },
                snapshot: { JournalCLI.loadSnapshot() }
            )
        }
        means.agentStep = { [weak self, weak desk = store.mesh] backend in
            MakimaChatWriters.agentStep(
                for: backend,
                keepsModelWarm: { self?.config.localPolish ?? false },
                isOpen: { desk?.isLockedNow == false }
            )
        }
        store.mesh.makima.means = means
        let voice = store.chats.voice
        voice.obstacle = { [weak self] in
            guard let self else { return "Yap isn’t ready to record yet." }
            if self.state.microphone != "granted" { return "Microphone access is off. Turn it on in System Settings." }
            if self.meetingController.isRecording { return "A meeting is being recorded. Voice notes are back when it ends." }
            if !self.phase.isIdle || self.voiceSampleRecorder != nil { return "Yap is recording something else. Try again in a moment." }
            return nil
        }
        voice.transcribe = { [weak self] samples in
            guard let transcriber = await MainActor.run(body: { [weak self] in self?.transcriber }),
                  let text = try? await transcriber.transcribe(samples), !text.isEmpty else { return nil }
            return (text, "Parakeet")
        }
        // As during a dictation: what is said into a note is not a moment of Ambient.
        voice.holdsMicrophone = { [weak self] _ in self?.syncAmbientDictationFlag() }
        let table = store.spaces.voice
        table.obstacle = { [weak self, weak voice] in
            if voice?.isRecording == true { return "A voice note is being recorded." }
            return voice?.obstacle() ?? (self == nil ? "Yap isn’t ready to record yet." : nil)
        }
        table.holdsMicrophone = { [weak self] _ in self?.syncAmbientDictationFlag() }
        store.spaces.isRecordingAlone = { [weak self] in self?.meetingController.isRecording ?? false }
        store.spaces.follow { [weak voice] samples in await voice?.transcribe(samples)?.text }
        // Opens nothing by itself: only a Mac that hosts has something to do before somebody looks.
        store.spaces.settle()
    }

    /// `yap speakers`, `yap sync` and Sync History change files this app also keeps in memory.
    private func reloadDataChangedOnDisk() {
        applyConfig(Config.load(), persist: false)
        learnedStore = LearnedStore.load()
        learnedDidChange()
        store?.reloadMeetings()
    }

    private func tellSearchOfAmbientVault() {
        YapGlobalSearchIndex.shared.setVaultLocked(config.ambientEncryptWithSecureEnclave)
    }

    private func setupStoreAndWindow() {
        let store = AppStore(config: config, state: state)
        YapGlobalSearchIndex.shared.writesInBackground = true
        tellSearchOfAmbientVault()
        searchFeed = YapGlobalSearchFeed(store: store)
        setUpPeopleVoices(store)
        store.onTogglePaused = { [weak self] paused in
            guard let self else { return }
            let previous = self.config.paused
            guard previous != paused else { return }
            self.store?.undoManager.registerUndo(withTarget: self) { target in
                target.store?.onTogglePaused?(previous)
            }
            self.store?.undoManager.setActionName(paused ? "Turn Yap Off" : "Turn Yap On")
            self.setPaused(paused)
        }
        store.onApplyConfig = { [weak self] next in self?.applyConfig(next) }
        store.onTestTTSVoice = { [weak self] in
            guard let self else { return }
            let sample = self.config.ttsEngine == TTSEngineID.caramel.rawValue
                ? "Your meeting starts in five minutes. Want me to read the notes?"
                : "Hey, Yap is running completely locally on your Mac. Everything sounds clear and natural."
            let voice = SpeakOptions.fromConfig(self.config)
            self.speaker.speak(sample, mode: .verbatim, voice: voice)
        }
        store.learned = learnedStore.visibleEntries
        store.onEditLearned = { [weak self] id, heard, intended in
            guard let self else { throw LearnedStore.EditError.missing }
            try self.learnedStore.edit(id: id, heard: heard, intended: intended)
            self.learnedDidChange()
        }
        store.onPromoteLearned = { [weak self] id in self?.promoteLearned(id: id) }
        store.onForgetLearned = { [weak self] id in self?.forgetLearned(id: id) }
        store.onForgetAllLearned = { [weak self] in self?.forgetAllLearned() }
        store.onSelectModel = { [weak self] model in self?.switchModel(to: model) }
        store.onSuspendHotkey = { [weak self] suspended in self?.setHotkeySuspended(suspended) }
        store.onRequestAccessibility = { [weak self] in self?.startHotkey(prompt: true) }
        store.onRequestMicrophone = { [weak self] in self?.requestMicrophone(prompt: true) }
        store.onOpenSystemSettings = { [weak self] pane in self?.openSettingsPane(pane) }
        store.onOpenKeyboardSettings = { [weak self] in self?.openKeyboardSettings() }
        store.onCopyText = { [weak self] text in self?.copyTextToClipboard(text) }
        store.onCheckForUpdates = { [weak self] in self?.onUpdater { $0.checkNow(userInitiated: true) } }
        store.onUpdateNow = { [weak self] in self?.onUpdater { $0.checkAndInstall() } }
        store.onInstallUpdate = { [weak self] in self?.onUpdater { $0.installAvailableUpdate() } }
        store.onShowChangelog = { [weak self] in self?.showChangelog() }
        store.onOpenReleaseNotes = { [weak self] in self?.onUpdater { $0.openReleaseNotes() } }
        store.levelProvider = { [weak self] in self?.recorder.level ?? 0 }
        store.meetingMicLevelProvider = { [weak self] in self?.meetingController.micLevel ?? 0 }
        store.meetingSystemLevelProvider = { [weak self] in self?.meetingController.systemLevel ?? 0 }
        store.onStartMeeting = { [weak self] title in self?.startMeetingRecording(title: title) }
        store.onResumeMeeting = { [weak self] id in self?.resumeMeetingRecording(id: id) }
        store.onStopMeeting = { [weak self] in self?.stopMeetingRecording() }
        store.onEndRoomForAll = { [weak self] in self?.stopMeetingRecording(endRoomForAll: true) }
        store.onTogglePauseMeeting = { [weak self] in self?.togglePauseMeetingRecording() }
        store.onDeleteMeeting = { [weak self] id in self?.deleteMeetingSession(id: id) }
        store.onCombineMeetings = { [weak self] ids, title, trashOriginals, completion in
            self?.combineMeetingSessions(ids: ids, title: title, trashOriginals: trashOriginals, completion: completion)
        }
        store.onRefinalizeMeeting = { [weak self] id in self?.refinalizeMeetingSession(id: id) }
        store.onRenameMeetingSpeaker = { [weak self] id, spk, name in
            self?.renameMeetingSpeaker(id: id, speakerId: spk, displayName: name)
        }
        store.onTagMeetingSpeakerAsMe = { [weak self] id, spk in
            self?.tagMeetingSpeakerAsMe(id: id, speakerId: spk)
        }
        store.onRenameMeetingTitle = { [weak self] id, title in
            guard let self else { return }
            let previous = self.store?.meetingSessions.first(where: { $0.id == id })?.title
                ?? self.store?.selectedMeetingDocument?.title
            if let previous, previous != title {
                self.store?.undoManager.registerUndo(withTarget: self) { target in
                    target.store?.onRenameMeetingTitle?(id, previous)
                }
                self.store?.undoManager.setActionName("Rename Meeting")
            }
            self.renameMeetingTitle(id: id, title: title)
        }
        store.onGenerateMeetingTitle = { [weak self] id in
            self?.regenerateMeetingTitle(id: id)
        }
        store.onRenameActiveMeetingTitle = { [weak self] title in
            self?.meetingController.renameActiveTitle(title)
        }
        store.onSaveMeetingNotes = { [weak self] id, notes in
            self?.saveMeetingNotes(id: id, notes: notes)
        }
        store.onAddMeetingMoment = { [weak self] withNote in
            self?.addMeetingMoment(openComposer: withNote)
        }
        store.onSetupMeetingModels = { [weak self] in
            self?.meetingController.ensureModelsReadyInBackground()
        }
        store.onSelfProfileChanged = { [weak self] in
            self?.collab.refreshSelfVoiceCard()
            self?.refreshEnrolledSpeakerNamesIfStale(force: true)
        }
        store.onSaveSpeakerProfile = { [weak self] oldName, newName, role, notes, colorHex in
            guard let self else { return }
            let existing = oldName.flatMap { targetName in
                self.store?.speakerProfiles.first(where: {
                    $0.name.caseInsensitiveCompare(targetName) == .orderedSame
                })
            }
            if let existing {
                let prevName = existing.name
                let prevRole = existing.role
                let prevNotes = existing.notes
                let prevColor = existing.colorHex
                self.store?.undoManager.registerUndo(withTarget: self) { target in
                    target.store?.onSaveSpeakerProfile?(newName, prevName, prevRole, prevNotes, prevColor)
                }
                self.store?.undoManager.setActionName("Edit Speaker")
            }
            self.saveSpeakerProfile(oldName: oldName, newName: newName, role: role, notes: notes, colorHex: colorHex)
        }
        store.onClearSpeakerVoiceprint = { [weak self] name in
            self?.clearSpeakerVoiceprint(name: name)
        }
        store.onDeleteSpeakerProfile = { [weak self] name in
            self?.deleteSpeakerProfile(name: name)
        }
        store.onRemoveSpeakerVoiceSample = { [weak self] speakerName, sampleId in
            self?.removeSpeakerVoiceSample(speakerName: speakerName, sampleId: sampleId)
        }
        store.onAttachMeetingSpeakerSample = { [weak self] speakerName, candidate, renameInMeeting in
            self?.attachMeetingSpeakerSample(speakerName: speakerName, candidate: candidate, renameInMeeting: renameInMeeting)
        }
        store.onToggleRecordVoiceSample = { [weak self] speakerName in
            self?.toggleRecordVoiceSample(for: speakerName)
        }
        store.onDeleteHistoryEntry = { [weak self] entry in
            History.delete(entry)
            self?.store?.reloadHistory()
        }
        store.onRegenerateHomeCover = { [weak self] in
            self?.regenerateHomeDayCover(manual: true)
        }
        store.onStepHomeCoverAesthetic = { [weak self] delta in
            self?.stepHomeCoverAesthetic(delta: delta)
        }
        store.onSelectHomeCoverVersion = { [weak self] version in
            self?.selectHomeCoverVersion(version)
        }
        store.onEnrollSelfVoiceID = { [weak self] in self?.enrollSelfVoiceID() }
        store.onFinishSelfVoiceID = { [weak self] in
            guard let self, case .selfVoiceID? = self.voiceSampleTarget, let rec = self.voiceSampleRecorder else { return }
            self.finishVoiceSampleRecording(recorder: rec)
        }
        store.onCancelSelfVoiceID = { [weak self] in
            guard let self, case .selfVoiceID? = self.voiceSampleTarget else { return }
            self.cancelVoiceSampleRecording(message: nil)
        }
        store.onSyncVoiceprintsWithPeer = { [weak self] peerId in self?.collab.startVoiceprintSync(peerId: peerId) }
        store.onSubmitHostPairingCode = { [weak self] id, code in self?.collab.submitHostPairingCode(id: id, code: code) }
        store.onReplayRoomChime = { [weak self] in self?.collab.replayRoomChime() }
        store.onApplyVoiceprintSync = { [weak self] pull, push in
            self?.collab.applyVoiceprintSync(pullIds: pull, pushIds: push)
        }
        store.onCancelVoiceprintSync = { [weak self] in self?.collab.cancelVoiceprintSync() }
        store.onRemoveTrustedPeer = { [weak self] deviceId in self?.collab.removeTrustedPeer(deviceId: deviceId) }
        store.onRespondToPairingRequest = { [weak self] id, allow, trust in
            self?.collab.respondToPairingRequest(id: id, allow: allow, trust: trust)
        }
        store.onSetNearbyDemand = { [weak self] reason, active in
            self?.collab.setPeerToPeerDemand(reason, active: active)
        }
        store.onNearbyIntroSeen = { [weak self] in self?.applyCollabConfig() }
        store.onJoinNearbyRoom = { [weak self] peerId in self?.collab.joinRoom(peerId: peerId) }
        store.onCancelRoomJoin = { [weak self] in self?.collab.cancelRoomJoin() }
        store.onMuteSelfFromAmbient = { [weak self] peerId, scope, eraseLastSeconds in
            self?.collab.muteSelfFromAmbient(peerId: peerId, scope: scope, eraseLastSeconds: eraseLastSeconds)
        }
        store.onMuteSelfFromAllAmbient = { [weak self] scope, eraseLastSeconds in
            self?.collab.muteSelfFromAllAmbient(scope: scope, eraseLastSeconds: eraseLastSeconds)
        }
        store.onUnmuteSelfFromAmbient = { [weak self] peerId in
            self?.collab.unmuteSelfFromAmbient(peerId: peerId)
        }
        store.onUnmuteSelfFromAllAmbient = { [weak self] in
            self?.collab.unmuteSelfFromAllAmbient()
        }
        store.onEraseLastAmbientMinutes = { [weak self] peerId, minutes in
            self?.collab.eraseLastAmbientMinutes(peerId: peerId, minutes: minutes)
        }
        store.onSetAmbientTalkMute = { [weak self] peerIds, active, scope in
            self?.collab.setAmbientTalkMute(peerIds: peerIds, active: active, scope: scope)
        }
        store.onStartQuickVoiceCheck = { [weak self] request in
            self?.startQuickVoiceCheck(request: request)
        }
        store.onCancelQuickVoiceCheck = { [weak self] in
            self?.cancelQuickVoiceCheck()
        }
        collab.onNearbyAmbientListenersChanged = { [weak self] listeners in
            guard let self else { return }
            self.refresh()
            self.nearbyAmbientToast.consider(
                listeners: listeners,
                isMainWindowVisible: self.windowController?.isVisible == true,
                isDictating: !self.phase.isIdle
            )
        }
        collab.onAmbientMuteAck = { [weak self] peerId, listenerName, scope, erasedCount in
            self?.nearbyAmbientToast.handleMuteAck(
                peerId: peerId,
                displayName: listenerName,
                scope: scope,
                erasedCount: erasedCount
            )
        }
        nearbyAmbientToast.onMute = { [weak self] peerId in
            guard let self, let store = self.store else { return }
            if store.selfVoiceProfile?.hasVoiceprint != true {
                self.nearbyAmbientToast.dismiss()
                self.openSettings(tab: .home)
            }
            store.requestMuteSelfFromAmbient(peerIds: [peerId])
        }
        nearbyAmbientToast.onErase5m = { [weak self] peerId in
            self?.collab.eraseLastAmbientMinutes(peerId: peerId, minutes: 5)
        }
        store.onToggleCollabMute = { [weak self] in
            guard let self else { return }
            self.meetingController.setCollabMuted(!self.meetingController.isCollabMuted)
            self.playSound(self.meetingController.isCollabMuted ? .release : .press)
        }
        store.onRespondToRoomMerge = { [weak self] accept in self?.collab.roomManager?.respondToMerge(accept: accept) }
        store.onSaveRoomVoiceIDs = { [weak self] meetingId in self?.saveRoomVoiceIDs(meetingId: meetingId) }
        store.onDismissRoomVoiceIDs = { [weak self] meetingId in self?.dismissRoomVoiceIDs(meetingId: meetingId) }
        store.onTogglePinMeeting = { [weak self] id, pinned in
            // Routed through the ambient controller so an open episode keeps the choice.
            self?.ambientController.setPinned(sessionId: id, pinned: pinned) { [weak self] _ in
                self?.ambientUserEditApplied(sessionId: id)
            }
        }
        store.onToggleAmbientSaved = { [weak self] id, saved in
            self?.ambientController.setPinned(sessionId: id, pinned: saved) { [weak self] _ in
                self?.ambientUserEditApplied(sessionId: id)
            }
        }
        store.onRenameAmbientSpeaker = { [weak self] id, speakerId, name, markAsSelf, _ in
            self?.ambientController.applySpeakerEdit(
                sessionId: id, speakerId: speakerId, name: name, markAsSelf: markAsSelf,
                enrollVoiceprint: true
            ) { [weak self] _ in
                if markAsSelf { self?.collab.refreshSelfVoiceCard() }
                self?.ambientUserEditApplied(sessionId: id)
                self?.harvestAndRetroactivelyMatchSpeaker(sessionId: id, speakerName: name, markAsSelf: markAsSelf)
            }
        }
        store.onConfirmAmbientSpeaker = { [weak self] id, speakerId, name, _ in
            guard let self else { return }
            // Confirming your own Voice ID is the same as "That's me".
            let isSelf = SpeakerVoiceprintStore.load().contains {
                $0.isSelfProfile && $0.name.caseInsensitiveCompare(name) == .orderedSame
            }
            self.ambientController.applySpeakerEdit(
                sessionId: id, speakerId: speakerId, name: name, markAsSelf: isSelf,
                enrollVoiceprint: true
            ) { [weak self] _ in
                if isSelf { self?.collab.refreshSelfVoiceCard() }
                self?.ambientUserEditApplied(sessionId: id)
                self?.harvestAndRetroactivelyMatchSpeaker(sessionId: id, speakerName: name, markAsSelf: isSelf)
            }
        }
        store.onMarkAmbientSpeakerUnknown = { [weak self] id, speakerId in
            self?.ambientController.markSpeakerUnknown(sessionId: id, speakerId: speakerId) { [weak self] _ in
                self?.ambientUserEditApplied(sessionId: id)
            }
        }
        store.onReviewSpeakerTurns = { [weak self] id, speakerID, review in
            self?.ambientController.reviewSpeakerTurns(sessionId: id, speakerID: speakerID, review: review) { [weak self] doc in
                guard let self else { return }
                self.ambientUserEditApplied(sessionId: id)
                guard doc != nil else {
                    self.hud.flash(symbol: "exclamationmark.triangle", "Couldn’t update voice clips", detail: "Reopen the transcript and try again.", for: 4)
                    return
                }
                if let name = review.name {
                    self.harvestAndRetroactivelyMatchSpeaker(sessionId: id, speakerName: name,
                                                            markAsSelf: review.isMe, reviewedIDs: review.kept)
                }
            }
        }
        store.onToggleAmbientTurnBookmark = { [weak self] id, segmentId, start, end, quote, speakers in
            self?.ambientController.toggleTurnBookmark(
                sessionId: id, segmentId: segmentId, start: start, end: end, quote: quote, speakerNames: speakers
            ) { [weak self] moments, _ in
                guard let self else { return }
                if self.store?.selectedMeetingId == id { self.store?.selectedMeetingMoments = moments }
                self.ambientUserEditApplied(sessionId: id)
            }
        }
        store.onSetAmbientPrivacyMute = { [weak self] muted, duration in
            self?.ambientController.setPrivacyMuted(muted, durationSeconds: duration)
        }
        store.onForgetAmbient = { [weak self] window in
            self?.forgetAmbient(window)
        }
        store.onPinAmbientNow = { [weak self] in self?.pinAmbientNow() }
        store.ambientMicLevelProvider = { [weak self] in self?.ambientController.micLevel ?? 0 }
        setupMicPickers(store)
        store.onToggleQuickRecap = { [weak self] in self?.toggleQuickRecapFromHotkey() }
        store.onToggleQuickCapture = { [weak self] in
            guard let self, let store = self.store else { return }
            self.quickCaptureController.toggle(store: store)
        }
        store.onForgetAmbientMoment = { [weak self] id in
            self?.ambientSearch?.reset()
            self?.catchUpPrivacyClosed()
            self?.store?.withholdRelated([id])
            self?.ambientController.forgetSession(id: id) { [weak self] _ in
                // One made while it was still being erased may have it in it.
                self?.catchUpPrivacyClosed()
                self?.store?.releaseRelated([id])
                self?.store?.reloadMeetings()
                self?.store?.reloadSyncedMedia()
            }
        }
        store.onEnforceStoragePolicy = { [weak self] in
            self?.enforceMeetingStoragePolicy()
        }
        collab.onRoomManagerReady = { [weak self, weak store] manager in
            self?.meetingController.collabManager = manager
            store?.collabLevelsProvider = { [weak manager] in manager?.levels() ?? [:] }
        }
        collab.onRoomSnapshot = { [weak self] snapshot in
            guard let self else { return }
            self.meetingController.collabSnapshotChanged(snapshot)
            if self.store?.collabRoom != snapshot { self.store?.collabRoom = snapshot }
            self.refresh()
        }
        collab.onRoomLiveSegment = { [weak self] segment in self?.meetingController.appendRoomCaption(segment) }
        collab.onRoomLiveTranscriptCatchUp = { [weak self] segments in
            guard let self else { return }
            self.meetingController.mergeRoomCatchUpSegments(segments)
            if let activeId = self.meetingController.activeSessionID,
               self.store?.selectedMeetingId == activeId
            {
                self.store?.appendFinalizingLiveSegments(segments, for: activeId)
            }
        }
        collab.onRoomSpeakersSynced = { [weak self] _ in self?.store?.reloadMeetings() }
        collab.onRoomEnded = { [weak self] _ in
            guard let self, self.meetingController.isRecording else { return }
            Log.info("collab room: the host ended the room; stopping this Mac's recording")
            self.stopMeetingRecording()
        }
        collab.onRoomPackageImported = { [weak self] id, _ in
            guard let self else { return }
            self.store?.reloadMeetings()
            self.emitMeetingFinalized(id: id, reason: .roomUpgrade)
            if self.config.hud && self.phase.isIdle {
                self.hud.flash(symbol: "checkmark.circle.fill", "Room transcript ready", detail: "Updated with every Yapper's mic", for: 2.4)
            }
            Log.info("collab room: session \(id.prefix(8)) upgraded to the full room transcript")
        }
        // Room check: the host's chime decoder and spoken-word matcher reuse the recorder's own
        // 16 kHz batches and live transcript; both return at once while no Mac is waiting to join.
        let collabService = collab
        meetingController.pairingAudioTap = { channel, samples, sessionSeconds in
            collabService.ingestPairingAudio(channel: channel, samples: samples, sessionSeconds: sessionSeconds)
        }
        meetingController.pairingSpeechFilter = { segment in
            collabService.consumePairingSpeech(
                text: segment.text, startSessionSeconds: segment.start, endSessionSeconds: segment.end)
        }
        collab.pairingAudioTapAttached = true
        let recorderSpans = meetingController
        collab.onExcludeSessionSpan = { start, end in
            recorderSpans.recordExcludedSessionSpan(startSessionSeconds: start, endSessionSeconds: end)
        }
        collab.onExcludeUptimeSpan = { [weak self] start, end in
            self?.meetingController.recordExcludedSpan(startUptime: start, endUptime: end)
        }
        collab.ensureRecordingForRoom = { [weak self] in
            guard let self else { return false }
            if self.meetingController.isRecording { return true }
            if case .success = self.startMeetingRecording(title: nil, modeOverride: .singleMic) { return true }
            return false
        }
        collab.onInboundAmbientMuteRequest = { [weak self] request, sessionToken in
            guard let self else {
                return AmbientMuteAck(listenerPeerId: "", sessionToken: sessionToken ?? "", active: false)
            }
            return await self.ambientController.handleAmbientMuteRequest(request, sessionToken: sessionToken)
        }
        collab.onInboundAmbientVadSpan = { [weak self] span, offset in
            self?.ambientController.handleAmbientVadSpan(span, clockOffsetSeconds: offset)
        }
        collab.onAmbientListeningSessionEnded = { [weak self] previousToken in
            self?.ambientController.clearSessionScopedMutes(forSessionToken: previousToken)
        }
        self.store = store
        store.onReloadAmbientSearch = { [weak self] in self?.configureAmbientSearch() }
        configureAmbientSearch()
        collab.attach(store: store)
        applyCollabConfig()
        configurePhoneSync(store: store)

        windowController = SettingsWindowController(store: store) { [weak self] isOpen in
            // Show Yap in Cmd+Tab and the Dock while its window is open; return to a background
            // accessory app as soon as the window closes.
            NSApp.setActivationPolicy(isOpen ? .regular : .accessory)
            if isOpen { self?.nearbyAmbientToast.dismiss() }
            self?.windowIsOpen = isOpen
            self?.updatePanelWatcher()
        }
    }

    /// The updater is main-actor isolated; everything in this class already runs on the main
    /// thread, which `assumeIsolated` checks rather than takes on trust.
    private func onUpdater<T>(_ body: @MainActor (Updater) -> T) -> T {
        MainActor.assumeIsolated { body(updater) }
    }

    private func setupUpdater() {
        let (checks, auto) = (config.checkForUpdates, config.autoUpdate)
        onUpdater { updater in
            updater.onStatusChange = { [weak self] status in
                guard let store = self?.store, store.updateStatus != status else { return }
                store.updateStatus = status
            }
            updater.onOpenUpdateUI = { [weak self] in self?.revealUpdates() }
            updater.canAutoInstallNow = { [weak self] in
                guard let self else { return true }
                return self.phase.isIdle
                    && !self.meetingController.isRecording
                    && !self.meetingController.isFinalizing
                    && self.ambientController.allowsAutoUpdateNow
            }
            updater.canManualInstallNow = { [weak self] in
                guard let self else { return true }
                return self.phase.isIdle
                    && !self.meetingController.isRecording
            }
            updater.onManualInstallBlocked = { [weak self] notice in
                guard let self else { return }
                self.hud.flash(
                    symbol: "record.circle", notice,
                    detail: "Yap will restart as soon as you finish.", for: 2.5)
            }
            updater.start(checkForUpdates: checks, autoUpdate: auto)
        }
    }

    /// Opens the window at Settings ▸ Updates.
    private func revealUpdates() {
        store?.revealUpdates()
        openSettings(tab: .settings)
    }

    @objc private func showChangelog() {
        if changelogWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ChangelogView()))
            window.title = "Yap Changelog"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 540, height: 560))
            window.center()
            changelogWindow = NSWindowController(window: window)
        }
        changelogWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func checkForUpdates() {
        revealUpdates()
        onUpdater { $0.checkNow(userInitiated: true) }
    }

    @objc private func showAvailableUpdate() {
        revealUpdates()
    }

    @objc private func restartToUpdate() {
        onUpdater { $0.installAvailableUpdate() }
    }

    /// The menu bar's update line, when there is a release on offer or on its way in.
    private func updateMenuItem() -> NSMenuItem? {
        switch onUpdater({ $0.status }) {
        case .available(let release), .failed(_, .some(let release)):
            return menuItem("Update to \(release.displayVersion)…", symbol: "arrow.down.circle", action: #selector(showAvailableUpdate))
        case .downloading(let release, let progress):
            let item = menuItem(
                "Downloading \(release.displayVersion)… \(Int((progress * 100).rounded()))%", symbol: "arrow.down.circle",
                action: #selector(showAvailableUpdate))
            return item
        case .installing(let release):
            let item = menuItem("Installing \(release.displayVersion)…", symbol: "arrow.down.circle")
            item.isEnabled = false
            return item
        case .waitingForIdle(let release):
            return menuItem("Restart to Update to \(release.displayVersion)", symbol: "arrow.clockwise.circle", action: #selector(restartToUpdate))
        case .idle, .checking, .upToDate, .failed(_, nil):
            return nil
        }
    }

    /// An accessory app shows no menu bar, but its shortcuts still come from this menu: without it
    /// ⌘C, ⌘V, ⌘W and ⌘Q would do nothing in Yap's window.
    static func makeMainMenu(target: AppDelegate?) -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Yap", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        let updatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updatesItem.target = target
        let changelogItem = NSMenuItem(title: "Changelog…", action: #selector(showChangelog), keyEquivalent: "")
        changelogItem.target = target
        appMenu.addItem(changelogItem)
        appMenu.addItem(updatesItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsTab), keyEquivalent: ",")
        settingsItem.target = target
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Yap", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Yap", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = target
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let searchItem = NSMenuItem(title: "Search Everything…", action: #selector(searchEverything), keyEquivalent: "k")
        searchItem.target = target
        editMenu.addItem(searchItem)
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let homeNav = NSMenuItem(title: "Home", action: #selector(openHomeTab), keyEquivalent: "1")
        homeNav.target = target
        let historyNav = NSMenuItem(title: "History", action: #selector(openHistoryTab), keyEquivalent: "2")
        historyNav.target = target
        let settingsNav = NSMenuItem(title: "Settings", action: #selector(openSettingsTab), keyEquivalent: "3")
        settingsNav.target = target
        viewMenu.addItem(homeNav)
        viewMenu.addItem(historyNav)
        viewMenu.addItem(settingsNav)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        return mainMenu
    }

    /// Parses every configured hotkey, skipping ones that do not parse; with none left, fn.
    private func parseHotkeys(_ raw: [String]) -> [HotkeySpec] {
        var (specs, errors) = HotkeySpec.parseAll(raw, limit: Config.maxHotkeys)
        if specs.isEmpty {
            specs = [try! HotkeySpec.parse("fn")]
            errors.append("falling back to fn")
        }
        for error in errors { Log.info("config: \(error)") }
        configError = errors.isEmpty ? nil : errors.joined(separator: "; ")
        if let configError { state.error = configError }
        return specs
    }

    private func setHotkeyState(_ specs: [HotkeySpec]) {
        state.hotkey = specs[0].description
        state.hotkeys = specs.map(\.description)
    }

    private func parseMeetingHotkey(_ raw: String?, against dictationSpecs: [HotkeySpec]) -> HotkeySpec? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        do {
            let spec = try HotkeySpec.parse(raw)
            if dictationSpecs.contains(where: { $0.sameKeys(as: spec) }) {
                Log.info("config: meetingHotkey \"\(raw)\" duplicates a dictation hotkey; ignoring")
                return nil
            }
            return spec
        } catch {
            Log.info("config: invalid meetingHotkey \"\(raw)\": \(error)")
            return nil
        }
    }

    private func parseReadClipboardHotkey(
        _ raw: String?, against dictationSpecs: [HotkeySpec], meetingSpec: HotkeySpec?
    ) -> HotkeySpec? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        do {
            let spec = try HotkeySpec.parse(raw)
            if dictationSpecs.contains(where: { $0.sameKeys(as: spec) }) {
                Log.info("config: readClipboardHotkey \"\(raw)\" duplicates a dictation hotkey; ignoring")
                return nil
            }
            if let meetingSpec, meetingSpec.sameKeys(as: spec) {
                Log.info("config: readClipboardHotkey \"\(raw)\" duplicates meetingHotkey; ignoring")
                return nil
            }
            return spec
        } catch {
            Log.info("config: invalid readClipboardHotkey \"\(raw)\": \(error)")
            return nil
        }
    }

    /// Parses an optional single-action shortcut; invalid ones are logged and ignored. Duplicates of
    /// other hotkeys are dropped by `HotkeyMonitor`.
    private func parseOptionalHotkey(_ raw: String?, name: String) -> HotkeySpec? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        do {
            return try HotkeySpec.parse(raw)
        } catch {
            Log.info("config: invalid \(name) \"\(raw)\": \(error)")
            return nil
        }
    }

    private func makeHotkeyMonitor(
        specs: [HotkeySpec], meetingSpec: HotkeySpec? = nil, readClipboardSpec: HotkeySpec? = nil,
        meetingBookmarkSpec: HotkeySpec? = nil, meetingNoteSpec: HotkeySpec? = nil,
        speakImageSpec: HotkeySpec? = nil, recapSpec: HotkeySpec? = nil,
        rewriteSelectionSpec: HotkeySpec? = nil, scanToCursorSpec: HotkeySpec? = nil
    ) -> HotkeyMonitor {
        let monitor = HotkeyMonitor(
            specs: specs, meetingSpec: meetingSpec, readClipboardSpec: readClipboardSpec,
            meetingBookmarkSpec: meetingBookmarkSpec, meetingNoteSpec: meetingNoteSpec,
            speakImageSpec: speakImageSpec, recapSpec: recapSpec,
            rewriteSelectionSpec: rewriteSelectionSpec, scanToCursorSpec: scanToCursorSpec)
        // Read inside the event tap (main run loop): a plain Bool, so it costs nothing.
        monitor.isMeetingActive = { [weak self] in self?.meetingController.isRecording ?? false }
        monitor.onMeetingBookmark = { [weak self] in
            DispatchQueue.main.async { self?.addMeetingMoment(openComposer: false) }
        }
        monitor.onMeetingNote = { [weak self] in
            DispatchQueue.main.async { self?.addMeetingMoment(openComposer: true) }
        }
        monitor.onSpeakImageToggle = { [weak self] in
            DispatchQueue.main.async { self?.toggleSpeakImageFromHotkey() }
        }
        monitor.onRecapToggle = { [weak self] in
            DispatchQueue.main.async { self?.toggleQuickRecapFromHotkey() }
        }
        monitor.onRewriteSelection = { [weak self] in
            DispatchQueue.main.async { self?.rewriteSelection() }
        }
        monitor.onScanToCursor = { [weak self] in
            DispatchQueue.main.async { self?.toggleScanToCursor() }
        }
        monitor.onReturn = { [weak self] in
            guard let self, self.rewriteCapsule.isReady else { return false }
            DispatchQueue.main.async { self.rewriteCapsule.accept() }
            return true
        }
        // These fire inside the event tap, which macOS disables if it is slow to return,
        // so the real work is deferred. Escape has to answer synchronously to be swallowed.
        monitor.onDown = { [weak self] spec in DispatchQueue.main.async { self?.hotkeyDown(spec) } }
        monitor.onUp = { [weak self] spec in DispatchQueue.main.async { self?.hotkeyUp(spec) } }
        monitor.onMeetingToggle = { [weak self] in DispatchQueue.main.async { self?.toggleMeetingRecording() } }
        monitor.onReadClipboardToggle = { [weak self] in
            DispatchQueue.main.async { self?.toggleReadClipboardFromHotkey() }
        }
        monitor.onReturnPassedThrough = { [weak self] in
            guard let self, !self.phase.isIdle, !self.returnDuringTake else { return }
            if case .recording = self.phase, !self.liveTyper.isListeningOrActive { return }
            if let pid = self.liveTyper.originPID ?? self.pendingTargetPID,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { return }
            self.returnDuringTake = true
            if self.liveTyper.isListeningOrActive { self.liveTyper.cancel() }
        }
        monitor.onKeyPassedThrough = { [weak self] key in
            self?.sendTimer.keyPressed(key)
            // Typing on is an answer too: the text the rewrite was for is being changed.
            if !key.isSynthetic, self?.rewriteCapsule.isActive == true {
                DispatchQueue.main.async { self?.rewriteCapsule.dismiss() }
            }
        }
        monitor.onOtherKey = { [weak self] in DispatchQueue.main.async { self?.otherKeyPressed() } }
        monitor.onEscape = { [weak self] in self?.escapePressed() ?? false }
        monitor.onSpaceWhileHeld = { [weak self] in self?.spaceWhileHeld() ?? false }
        return monitor
    }

    /// Nearby discovery waits until the walkthrough (or Settings) has explained it, so the macOS
    /// Local Network prompt never shows up out of context.
    private func applyCollabConfig() {
        let introduced = UserDefaults.standard.bool(forKey: "yap.completedOnboarding") || store?.nearbyIntroSeen == true
        collab.apply(config: config, discoveryAllowed: introduced)
    }

    /// Whether a dictation made now leaves its audio on disk (`DictationAudioStore`).
    private var keepsDictationClips: Bool {
        DictationAudioStore.keepsClips(
            history: config.history, privacyMuted: ambientController.snapshot.isPrivacyMuted,
            vaultEncrypts: config.ambientEncryptWithSecureEnclave)
    }

    private func applyConfig(_ next: Config, persist: Bool = true) {
        let previous = config
        let keptDictationClips = keepsDictationClips
        var normalized = next
        normalized.hotkeys = normalized.hotkeys
        config = normalized
        // Turning history off, or the vault on, also drops a clip that is still being encoded.
        DictationAudioStore.retentionChanged(from: keptDictationClips, to: keepsDictationClips)
        if previous.paused != normalized.paused || previous.ambientEnabled != normalized.ambientEnabled
            || previous.hooksEnabled != normalized.hooksEnabled
            || previous.screenContext != normalized.screenContext || previous.ambientExcludedApps != normalized.ambientExcludedApps {
            makimaAssistant?.reset()
        }
        if previous.meetingQuestionSearch != normalized.meetingQuestionSearch ||
            previous.ambientLocalAnswers != normalized.ambientLocalAnswers ||
            previous.ambientWebEngine != normalized.ambientWebEngine ||
            previous.ambientExcludedApps != normalized.ambientExcludedApps || previous.paused != normalized.paused {
            meetingSearch.reset()
        }
        if previous.ambientSearchTopics != normalized.ambientSearchTopics ||
            previous.ambientLiveSearch != normalized.ambientLiveSearch ||
            previous.ambientSearchOwnerID != normalized.ambientSearchOwnerID ||
            previous.ambientLocalAnswers != normalized.ambientLocalAnswers ||
            previous.ambientWebSearch != normalized.ambientWebSearch ||
            previous.ambientWebAnswers != normalized.ambientWebAnswers ||
            previous.ambientWebEngine != normalized.ambientWebEngine ||
            previous.ambientEnabled != normalized.ambientEnabled ||
            previous.ambientExcludedApps != normalized.ambientExcludedApps {
            configureAmbientSearch()
        }
        if previous.lylaEnabled != normalized.lylaEnabled
            || previous.lylaAllowSend != normalized.lylaAllowSend
            || previous.lylaComputerControlEnabled != normalized.lylaComputerControlEnabled
            || previous.lylaComputerControlMode != normalized.lylaComputerControlMode
            || previous.ambientExcludedApps != normalized.ambientExcludedApps
        {
            configureMakima()
        }
        if persist { config.save() }
        systemPacks.configChanged(from: previous, to: normalized)
        meetingController.setStemPinchMode(normalized.activeStemPinchMode)
        if previous.meetingReminderSync != normalized.meetingReminderSync { configureReminderSync() }
        if previous.hooksEnabled != normalized.hooksEnabled || previous.history != normalized.history {
            hookEngine.updateSettings(hooksEnabled: normalized.hooksEnabled, historyEnabled: normalized.history)
            makimaEngine.updateSettings(hooksEnabled: normalized.hooksEnabled, historyEnabled: normalized.history)
            makimaEngine.reload()
        }

        if previous.collabEnabled != normalized.collabEnabled
            || previous.collabVisible != normalized.collabVisible
            || previous.collabDisplayName != normalized.collabDisplayName
            || previous.collabAutoAcceptTrusted != normalized.collabAutoAcceptTrusted
            || previous.collabShareSystemAudio != normalized.collabShareSystemAudio
            || previous.collabRequireSameRoom != normalized.collabRequireSameRoom
            || previous.broadcastAmbientPresence != normalized.broadcastAmbientPresence
        {
            applyCollabConfig()
        }

        syncCatchUpSettings()

        if previous.phoneSyncEnabled != normalized.phoneSyncEnabled {
            phoneSync?.apply(enabled: normalized.phoneSyncEnabled)
        }

        if previous.paused != normalized.paused {
            // Re-apply pause side effects cleanly without re-persisting.
            config.paused = previous.paused
            setPaused(normalized.paused)
        }

        if previous.ambientEnabled != normalized.ambientEnabled
            || previous.ambientDeferOnBatteryThermal != normalized.ambientDeferOnBatteryThermal
            || previous.ambientRoomAlerts != normalized.ambientRoomAlerts
            || previous.ambientAlertNames != normalized.ambientAlertNames
            || previous.ambientExtractOpenLoops != normalized.ambientExtractOpenLoops
            || previous.ambientAgentContext != normalized.ambientAgentContext
            || previous.ambientExcludedApps != normalized.ambientExcludedApps
            || previous.speakerMatchSensitivity != normalized.speakerMatchSensitivity
            || previous.meetingStorageBudgetGB != normalized.meetingStorageBudgetGB
            || previous.meetingAudioRetentionDays != normalized.meetingAudioRetentionDays
            || previous.paused != normalized.paused
        {
            ambientController.applyConfig(normalized)
        }
        if previous.ambientEncryptWithSecureEnclave != normalized.ambientEncryptWithSecureEnclave {
            // The Ambient Vault was switched: its photos leave the timeline, or come back, and
            // so does a Home or History day cover that is a photo from an Ambient moment. The
            // cover on screen is cleared before this returns, not when a read from disk ends.
            store?.recheckHomeCoverAgainstVault(ambientVaultOn: normalized.ambientEncryptWithSecureEnclave)
            store?.reloadSyncedMedia(ambientVaultOn: normalized.ambientEncryptWithSecureEnclave)
        }

        if previous.hotkeys != normalized.hotkeys
            || previous.meetingHotkey != normalized.meetingHotkey
            || previous.readClipboardHotkey != normalized.readClipboardHotkey
            || previous.meetingBookmarkHotkey != normalized.meetingBookmarkHotkey
            || previous.meetingNoteHotkey != normalized.meetingNoteHotkey
            || previous.speakImageHotkey != normalized.speakImageHotkey
            || previous.recapHotkey != normalized.recapHotkey
            || previous.rewriteSelectionHotkey != normalized.rewriteSelectionHotkey
            || previous.scanToCursorHotkey != normalized.scanToCursorHotkey
        {
            let specs = parseHotkeys(normalized.hotkeys)
            setHotkeyState(specs)
            let meetingSpec = parseMeetingHotkey(normalized.meetingHotkey, against: specs)
            let readClipboardSpec = parseReadClipboardHotkey(
                normalized.readClipboardHotkey, against: specs, meetingSpec: meetingSpec)
            let speakImageSpec = parseOptionalHotkey(normalized.speakImageHotkey, name: "speakImageHotkey")
            let recapSpec = parseOptionalHotkey(normalized.recapHotkey, name: "recapHotkey")
            let wasRunning = hotkey.isRunning
            hotkey.stop()
            hotkey = makeHotkeyMonitor(
                specs: specs, meetingSpec: meetingSpec, readClipboardSpec: readClipboardSpec,
                meetingBookmarkSpec: parseOptionalHotkey(normalized.meetingBookmarkHotkey, name: "meetingBookmarkHotkey"),
                meetingNoteSpec: parseOptionalHotkey(normalized.meetingNoteHotkey, name: "meetingNoteHotkey"),
                speakImageSpec: speakImageSpec,
                recapSpec: recapSpec,
                rewriteSelectionSpec: parseOptionalHotkey(normalized.rewriteSelectionHotkey, name: "rewriteSelectionHotkey"),
                scanToCursorSpec: parseOptionalHotkey(normalized.scanToCursorHotkey, name: "scanToCursorHotkey"))
            if let display = speakImageSpec?.displayName {
                speakImageController.updateShortcutDisplay(display)
            }
            if wasRunning && !config.paused && !hotkeySuspended {
                state.accessibility = AXIsProcessTrusted()
                state.hotkeyActive = state.accessibility && hotkey.start()
            }
            Log.info(
                "hotkeys changed to \(state.hotkeys.joined(separator: ", ")) (meeting: \(meetingSpec?.description ?? "none"), readClipboard: \(readClipboardSpec?.description ?? "none"), recap: \(recapSpec?.description ?? "none"))"
            )
        }

        if abs(previous.speechRate - normalized.speechRate) > 0.001 {
            speaker.setPlaybackRate(Float(normalized.speechRate))
        }
        if previous.narrationMusic != normalized.narrationMusic {
            speaker.narrationMusicEnabled = normalized.narrationMusic
        }
        if previous.narrationMusicLevel != normalized.narrationMusicLevel {
            speaker.narrationMusicLevel = NarrationMusicLevel(configValue: normalized.narrationMusicLevel)
        }

        if previous.model != normalized.model, let model = ModelID(rawValue: normalized.model) {
            switchModel(to: model, persist: false)
        }

        if !previous.usesVocabulary && wantsVocabulary {
            loadVocabularySupport()
        }
        if previous.localLLMModel != normalized.localLLMModel {
            SpeechRewriter.setPreferredModel(normalized.localLLMModel)
        }
        if !previous.localPolish && normalized.localPolish {
            warmLocalPolish()
        } else if previous.localPolish && !normalized.localPolish {
            Task { await SpeechRewriter.shared.cancelPrewarm() }
        }
        if !normalized.learnFromEdits {
            editObserver.cancel()
        }
        if previous.checkForUpdates != normalized.checkForUpdates || previous.autoUpdate != normalized.autoUpdate {
            onUpdater { $0.updatePreferences(checkForUpdates: normalized.checkForUpdates, autoUpdate: normalized.autoUpdate) }
        }

        store?.hotkeyError = configError
        store?.refreshSystemChecks()
        refresh()
    }

    private func switchModel(to model: ModelID, persist: Bool = true) {
        if persist {
            config.model = model.rawValue
            config.save()
        }
        loadTask?.cancel()
        loadTask = nil
        state.model = model.rawValue
        transcriber = Transcriber(model: model)
        loadModel()
        refresh()
    }

    private func setHotkeySuspended(_ suspended: Bool) {
        hotkeySuspended = suspended
        if suspended {
            sendTimer.cancel()
            if case .recording = phase { cancelRecording() }
            hotkey.stop()
            state.hotkeyActive = false
        } else if !config.paused {
            state.accessibility = AXIsProcessTrusted()
            state.hotkeyActive = state.accessibility && hotkey.start()
        }
        refresh()
    }

    // MARK: - Setup

    private func loadModel() {
        loadGeneration += 1
        let thisLoad = loadGeneration
        state.phase = "loading model"
        state.modelReady = false
        let transcriber = self.transcriber!
        let modelID = transcriber.model.rawValue
        let task = Task {
            try await transcriber.load { message in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == thisLoad, self.state.model == modelID, !self.state.modelReady else { return }
                    self.state.phase = message
                    self.refresh()
                }
            }
        }
        loadTask = task
        Task { @MainActor in
            let started = Date()
            do {
                try await task.value
                guard self.loadGeneration == thisLoad, self.state.model == modelID else { return }
                Log.info("model \(self.state.model) ready in \(Self.milliseconds(since: started)) ms")
                self.state.modelReady = true
                self.state.phase = "ready"
                self.state.error = self.configError
                self.store?.refreshSystemChecks()
                // Serialize Core ML warm-up before loading the CTC vocabulary model to avoid
                // concurrent compilation memory spikes at startup.
                if self.config.format && self.config.enableITN {
                    Task.detached(priority: .utility) { InverseTextNormalization.warmUp() }
                }
                self.personalVocabulary.refreshIfNeeded(force: true)
                self.refreshEnrolledSpeakerNamesIfStale(force: true)
                if self.config.format && DisfluencyCleaner.shared.isAvailable {
                    Task.detached(priority: .userInitiated) {
                        DisfluencyCleaner.shared.warmUp()
                        await MainActor.run { self.loadVocabularySupport() }
                    }
                } else {
                    self.loadVocabularySupport()
                }
                if self.config.localPolish {
                    self.warmLocalPolish()
                }
                self.prefetchMeetingEnhancementModels()
            } catch is CancellationError {
                return
            } catch {
                guard self.loadGeneration == thisLoad, self.state.model == modelID else { return }
                Log.info("model load failed: \(error.localizedDescription)")
                self.state.phase = "model failed to load"
                self.state.error = error.localizedDescription
                self.loadTask = nil
            }
            self.refresh()
        }
    }

    /// Pre-warms the shared local LLM server in the background when Local AI Polish is enabled,
    /// so the very first dictation does not wait on server startup or model download.
    private func warmLocalPolish() {
        guard config.localPolish else { return }
        // Not .utility: macOS throttles the engine's Metal shader compiler at .utility priority.
        Task.detached(priority: .userInitiated) {
            _ = await DictationRewriter.warmUp()
        }
    }

    /// Pre-downloads meeting enhancement models (SenseVoice mood, LocalVQE denoise, CAM++ speaker
    /// stitching) and the recommended on-device MLX language model sequentially in the background
    /// so every local feature works out of the box without manual clicks in Settings.
    private func prefetchMeetingEnhancementModels() {
        if config.selectedModelTier == .core {
            Log.info("setup: skipping Tier 2 prefetch (selectedModelTier == core)")
            return
        }
        let missing = MeetingEnhancementModel.allCases.filter { !$0.isCached }
        if !missing.isEmpty {
            if let store = self.store {
                store.downloadAllEnhancementModelsIfNeeded()
            } else {
                Task.detached(priority: .utility) {
                    for model in missing {
                        guard !model.isCached else { continue }
                        do {
                            try await model.download()
                            Log.info("setup: downloaded \(model.displayName) meeting model")
                        } catch {
                            Log.info("setup: \(model.displayName) prefetch failed: \(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        let llm = config.localLLMModel.resolved()
        if llm.engine == .mlx, SpeechRewriter.isMLXHelperAvailable, !LocalLLMPaths.isCached(llm) {
            Task.detached(priority: .utility) {
                let ok = await MLXModelDownloads.shared.download(llm) { _ in }
                Log.info("setup: \(llm.shortName) MLX prefetch \(ok ? "ready" : "deferred")")
            }
        }
    }

    /// The small model that checks screen words against the audio. Loaded after the main model,
    /// so it never delays being ready to dictate.
    private func loadVocabularySupport() {
        guard wantsVocabulary else { return }
        let transcriber = self.transcriber!
        // Parakeet Unified (offline and streaming) does not use CTC acoustic rescoring; skip 106 MB CTC.
        guard transcriber.model != .unified && transcriber.model != .unifiedStreaming else { return }
        // Not .utility: macOS throttles Core ML's model compiler at that priority (31 s instead of ~0.5 s).
        Task.detached(priority: .userInitiated) {
            Vocabulary.warmUp()
            let started = Date()
            do {
                try await transcriber.loadVocabularySupport()
                Log.info("vocabulary model ready in \(Self.milliseconds(since: started)) ms")
            } catch {
                Log.info("vocabulary model failed to load: \(error.localizedDescription)")
            }
        }
    }

    /// Reads the screen and prepares its words while the user talks, off the main thread.
    /// Screen words, the user's vocabulary, or learned terms to listen for.
    private var wantsVocabulary: Bool {
        config.usesVocabulary || !learnedRules.vocabSpecs.isEmpty
    }

    /// Enrolled voiceprint name tokens biased into dictation (`Bishal` never becomes `Bashal`).
    /// Refreshed off the main thread at most once a minute; a take always uses the cached list.
    private var enrolledSpeakerNameTerms: [String] = []
    private var enrolledSpeakerNamesRefreshedAt: TimeInterval = -.greatestFiniteMagnitude
    private var enrolledSpeakerNamesRefreshID: UUID?
    /// Cached permission-free personal vocabulary (`LocalDictionary`, macOS Text Replacements,
    /// recurring `history.jsonl` terms), refreshed asynchronously off the dictation hot path.
    private let personalVocabulary = PersonalVocabularyCache.shared

    private func refreshEnrolledSpeakerNamesIfStale(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || (enrolledSpeakerNamesRefreshID == nil && now - enrolledSpeakerNamesRefreshedAt >= 60) else { return }
        let refreshID = UUID()
        enrolledSpeakerNamesRefreshID = refreshID
        Task.detached(priority: .utility) { [weak self] in
            let names = Vocabulary.speakerNameTerms(from: SpeakerVoiceprintStore.load().map(\.name))
            await MainActor.run { [weak self] in
                guard let self, self.enrolledSpeakerNamesRefreshID == refreshID else { return }
                self.enrolledSpeakerNameTerms = names
                self.enrolledSpeakerNamesRefreshedAt = ProcessInfo.processInfo.systemUptime
                self.enrolledSpeakerNamesRefreshID = nil
            }
        }
    }

    private func prepareVocabulary() {
        take += 1
        screenVocabulary = nil
        guard wantsVocabulary else { return }
        let thisTake = take
        let learned = learnedRules
        let always = ScreenVocabulary.alwaysTerms(
            configured: config.vocabulary, speakers: enrolledSpeakerNameTerms, learned: learned)
        refreshEnrolledSpeakerNamesIfStale()
        let personalTerms = personalVocabulary.cachedTerms()
        personalVocabulary.refreshIfNeeded()
        let bench = benchVocabulary
        // While learning is locked the bench is not even looked at.
        let benchLocked = bench.isLearningLocked
        let recentMeetings = benchLocked ? [] : store.meetingSessions.filter { !$0.isEncrypted && !$0.isAmbient }.prefix(5)
        let meetingTitles = (!benchLocked && meetingController.isRecording ? [meetingController.activeTitle] : []) + recentMeetings.map(\.title)
        let participantNames = recentMeetings.flatMap(\.speakerNames)
        let frontApp = benchLocked ? nil : NSWorkspace.shared.frontmostApplication
        let (readScreen, debug) = (config.screenContext, config.debug)
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let inlineCode = ScreenContext.supportsInlineCode(bundleIdentifier: bundleID)
        let transcriber = self.transcriber!
        let (learnsFromEdits, editLearning, learningGate) = (config.learnFromEdits, self.editLearning, self.learningGate)
        let workspaces = codeWorkspaces
        Task.detached(priority: .userInitiated) {
            let started = Date()
            async let benchTerms = bench.prime {
                // Reading the screen is switched off: only words already kept.
                guard readScreen else { return BenchContext() }
                // nil: a password manager or a private field is in front, so nothing is read at all.
                guard var context = BenchContextReader.read(frontApp, isLocked: { bench.isLearningLocked }) else { return nil }
                context.meetingTitles = meetingTitles
                context.participantNames = participantNames
                return context
            }
            // Reading another app's document is reading the screen: the same switch.
            async let workspace = readScreen && inlineCode
                ? workspaces.grounding(for: frontApp, gate: learningGate) : nil
            let texts = readScreen ? ScreenContext.visibleText() : []
            let editWords = learnsFromEdits ? editLearning.vocabulary(bundleID: bundleID) : []
            let benchWords = await benchTerms + editWords
            let readMs = Self.milliseconds(since: started)
            var vocabulary = ScreenVocabulary(
                texts: texts, always: always, personal: benchWords + personalTerms,
                supportsInlineCode: inlineCode, bundleIdentifier: bundleID)
            vocabulary.workspace = await workspace
            if await transcriber.supportsVocabulary {
                vocabulary.plan = await transcriber.prepareVocabulary(
                    specs: vocabulary.acousticSpecs(learned: learned), classBTriggers: learned.classBTriggers)
            }
            let totalMs = Self.milliseconds(since: started)
            let prepared = vocabulary
            await MainActor.run {
                guard self.take == thisTake else { return }
                // Privacy came on since the bench was read: the take does without those words, and
                // without the plan made from them.
                let ready = benchWords.isEmpty || !bench.isLearningLocked ? prepared : ScreenVocabulary(
                    texts: texts, always: always, personal: personalTerms,
                    supportsInlineCode: inlineCode, bundleIdentifier: bundleID)
                self.screenVocabulary = ready
                let characters = texts.reduce(0) { $0 + $1.count }
                Log.info(
                    "vocabulary: \(ready.terms.count) terms, \(ready.identifiers.count) identifiers, "
                        + "\(ready.phrases.count) phrases from "
                        + "\(characters) characters (screen read in \(readMs) ms, ready in \(totalMs) ms)")
                if debug {
                    // Bench words can come from a selection or a branch name, so even debug logs omit them.
                    let fromBench = Set(benchWords.map { $0.lowercased() })
                    let loggable = ready.terms.filter { !fromBench.contains($0.lowercased()) }
                    Log.info("vocabulary terms: \(loggable.joined(separator: ", "))")
                    Log.info("vocabulary identifiers: \(ready.identifiers.joined(separator: ", "))")
                }
            }
        }
    }

    private func requestMicrophone(prompt: Bool = true) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            state.microphone = "granted"
            recorder.prepare()
        case .notDetermined:
            state.microphone = "not requested"
            guard prompt else { return }
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.state.microphone = granted ? "granted" : "denied"
                    if granted { self?.recorder.prepare() }
                    self?.refresh()
                }
            }
        default:
            state.microphone = "denied"
        }
        refresh()
    }

    private func startHotkey(prompt: Bool = true) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        state.accessibility = AXIsProcessTrustedWithOptions(options)
        // Switched off, Yap installs no event tap at all; switching on starts it.
        if state.accessibility, config.paused || hotkeySuspended || hotkey.start() {
            state.hotkeyActive = !config.paused && !hotkeySuspended
            permissionTimer?.invalidate()
            permissionTimer = nil
            return
        }

        guard permissionTimer == nil else { return }
        Log.info("waiting for the Accessibility permission")
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] timer in
            guard let self, AXIsProcessTrusted(), self.config.paused || self.hotkeySuspended || self.hotkey.start() else {
                return
            }
            timer.invalidate()
            self.permissionTimer = nil
            Log.info("Accessibility granted; " + (self.config.paused ? "Yap is off" : "hotkey \(self.state.hotkey) is active"))
            self.state.accessibility = true
            self.state.hotkeyActive = !self.config.paused && !self.hotkeySuspended
            self.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    private func installSignalHandlers() {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                self?.meetingController.stopForShutdown()
                self?.recorder.discard()
                self?.speaker.shutdown()
                try? FileManager.default.removeItem(at: Paths.state)
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
        // `yap off` and `yap on`.
        for (number, paused) in [(SIGUSR1, true), (SIGUSR2, false)] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in self?.setPaused(paused) }
            source.resume()
            signalSources.append(source)
        }
        // `yap config set` / `yap send` / `yap hotkey`: hot-reload config without dropping an active take.
        signal(SIGHUP, SIG_IGN)
        let reload = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        reload.setEventHandler { [weak self] in
            guard let self else { return }
            let next = Config.load()
            self.applyConfig(next, persist: false)
            self.hookEngine.reload()
            self.makimaEngine.reload()
            Log.info("config reloaded from disk (SIGHUP)")
        }
        reload.resume()
        signalSources.append(reload)
    }

    // MARK: - On/off

    /// The menu's switch, `yap off` and `yap on`. Off removes the event tap, so the hotkey goes
    /// back to macOS, and stops reading the screen and holding the microphone engine. The model
    /// stays loaded, so switching back on is instant.
    private func setPaused(_ paused: Bool) {
        guard paused != config.paused else { return }
        config.paused = paused
        Config.persist("paused", paused)
        meetingSearch.reset()
        state.paused = paused
        configureAmbientSearch()
        if paused {
            makimaAssistant?.reset()
            systemPacks.stopSpeaking()
            take += 1
            pendingHandsFreeStop = false
            editObserver.cancel()
            sendTimer.cancel()
            if case .recording = phase { cancelRecording() }
            rewriteCapsule.dismiss()
            scanToCursor.hide()
            hotkey.stop()
            state.hotkeyActive = false
            recorder.keepsPrepared = false
        } else {
            recorder.keepsPrepared = true
            if state.microphone == "granted" { recorder.prepare() }
            state.accessibility = AXIsProcessTrusted()
            state.hotkeyActive = state.accessibility && hotkey.start()
        }
        Log.info("switched \(paused ? "off" : "on")")
        refresh()
        updateStatusItems()
    }

    // MARK: - Hotkey

    private func hotkeyDown(_ spec: HotkeySpec) {
        // Dictation wins over a voice sample in progress: drop the sample, never save half of it.
        if voiceSampleRecorder != nil {
            cancelVoiceSampleRecording(message: "Voice sample cancelled — you started dictating.")
        }
        hotkeyDownAt = Date()
        yieldCoverRenderToDictation()
        isCleanTap = true
        // Tapping the hotkey again ends a hands-free or toggle take.
        if case .recording(_, handsFree: true) = phase {
            if spec.isModifierOnly {
                // Wait for a clean tap release so modifier shortcuts (fn+arrows, ⌥+key) do not cut off the take.
                pendingHandsFreeStop = true
            } else {
                pendingHandsFreeStop = false
                finishRecording()
            }
            return
        }
        pendingHandsFreeStop = false
        switch config.mode {
        case .hold:
            guard case .idle = phase else { return }
            // Any hotkey, but the same one twice: fn then F18 is not a double tap.
            let isDoubleTap =
                lastTap.map { $0.hotkey == spec.description && Date().timeIntervalSince($0.at) < Self.doubleTapWindow }
                == true
            lastTap = nil
            // The first tap already clicked; the second answers with the latch, so a double tap
            // sounds different from an ordinary take.
            beginRecording(click: !isDoubleTap)
            if isDoubleTap {
                lockHandsFree()
                playSound(.latch)
            }
        case .toggle:
            if !spec.isModifierOnly { toggleRecording() }
        }
    }

    /// Zero-latency dictation guarantee: pressing the hotkey cancels any pending or in-flight
    /// background Home cover render immediately so live typing never loses a millisecond.
    private func yieldCoverRenderToDictation() {
        LocalImageGenerator.recordDictationHotkeyActivity(held: true)
        homeCoverEvolutionWork?.cancel()
        homeCoverEvolutionWork = nil
        homeCoverRenderTask?.cancel()
        homeCoverRenderTask = nil
        Task { await LocalImageGenerator.shared.cancelActiveBackgroundCoverRender() }
    }

    private func hotkeyUp(_ spec: HotkeySpec) {
        LocalImageGenerator.recordDictationHotkeyActivity(held: false)
        if case .recording(_, handsFree: true) = phase {
            let shouldStop = pendingHandsFreeStop
            pendingHandsFreeStop = false
            let held = Date().timeIntervalSince(hotkeyDownAt)
            if shouldStop, spec.isModifierOnly, isCleanTap, held < Self.tapWindow {
                finishRecording()
            }
            return
        }
        switch config.mode {
        case .hold:
            guard case .recording(let since, handsFree: false) = phase else { return }
            if Date().timeIntervalSince(since) < Self.minimumHold {
                cancelRecording()
                if isCleanTap { lastTap = (spec.description, Date()) }
            } else {
                finishRecording()
            }
        case .toggle:
            // A modifier on its own toggles on a clean tap, so fn+arrow and ⌥-shortcuts still work.
            let held = Date().timeIntervalSince(hotkeyDownAt)
            if spec.isModifierOnly, isCleanTap, held < Self.tapWindow { toggleRecording() }
        }
    }

    private func otherKeyPressed() {
        isCleanTap = false
        pendingHandsFreeStop = false
        // The modifier was the start of an ordinary shortcut, not a dictation.
        if config.mode == .hold, case .recording(_, handsFree: false) = phase { cancelRecording() }
    }

    /// Space while holding the hotkey locks the take into hands-free mode.
    private func spaceWhileHeld() -> Bool {
        guard config.mode == .hold, case .recording(_, let handsFree) = phase else { return false }
        if !handsFree { lockHandsFree() }  // else key repeat
        return true
    }

    private func scheduleHandsFreeLimit() {
        handsFreeLimitWork?.cancel()
        let limit = DispatchWorkItem { [weak self] in
            guard let self, case .recording(_, handsFree: true) = self.phase else { return }
            Log.info("hands-free take hit the \(Int(Self.handsFreeLimit / 60)) minute limit")
            self.finishRecording()
        }
        handsFreeLimitWork = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handsFreeLimit, execute: limit)
    }

    /// Keeps the take going after the hotkey is let go: Space while holding it, or a double tap.
    /// Silent: the take already clicked when it started, and the pill shows the stop button.
    private func lockHandsFree() {
        guard case .recording(let since, handsFree: false) = phase else { return }
        phase = .recording(since: since, handsFree: true)
        Log.info("hands-free on")
        if config.hud {
            hud.show(.listening(handsFree: true, canSwitchToMeeting: !meetingController.isRecording))
        }
        scheduleHandsFreeLimit()
    }

    private func stopButtonClicked() {
        if case .recording = phase {
            finishRecording()
            return
        }
        if speaker.isSpeaking {
            speaker.stop()
            return
        }
        if hud.isShowingSpeakerReplay {
            hud.hide()
        }
    }

    /// Promotes an in-progress hands-free dictation take into a live meeting recording without
    /// losing the audio already captured since the take started.
    private func switchHandsFreeToMeeting() {
        guard case .recording(_, handsFree: true) = phase, !meetingController.isRecording else { return }
        guard state.microphone == "granted" else {
            hud.flash(symbol: "mic.slash.fill", "Microphone access needed")
            return
        }
        handsFreeLimitWork?.cancel()
        handsFreeLimitWork = nil
        pendingHandsFreeStop = false
        Inserter.disarm(preparedDelivery)
        preparedDelivery = nil
        screenVocabulary = nil
        stopLiveStreaming(cancel: true)
        take += 1

        let rawSegments = recorder.stopRaw()
        let initialSamples = Recorder.resample(rawSegments)

        // Clear dictationSpanStartUptime before returning to .idle so the promoted audio is
        // never recorded as an excluded dictation span. Keep any interrupted narration paused so
        // it doesn't auto-play into the new meeting recording.
        dictationSpanStartUptime = nil
        narrationInterruption.keepPausedAfterDictation()
        phase = .idle
        hud.hide()

        let result = startMeetingRecording(title: nil, initialMicSamples: initialSamples)
        if case .success = result {
            playSound(.latch)
            let preRollSec = Double(initialSamples.count) / MeetingRecorder.targetSampleRate
            Log.info(String(format: "meeting: continued hands-free take as meeting (%.1f s pre-roll)", preRollSec))
        }
        refresh()
        DispatchQueue.main.async { [weak self] in
            self?.recorder.prepare()
        }
    }

    private func toggleSpeakImageFromHotkey() {
        guard !config.paused else { return }
        if case .recording = phase { return }
        speakImageController.trigger()
    }

    /// Builds iPhone Sync and starts its server when the user has it on.
    private func configurePhoneSync(store: AppStore) {
        let host = PhoneSyncEngine.Host(
            readConfig: { [weak self] in self?.config ?? Config() },
            applyConfig: { [weak self] next in self?.applyConfig(next) },
            historyChanged: { [weak self] in self?.store?.reloadHistory() },
            recentTurns: { [weak self] now in
                guard let self else { return [] }
                let liveMeeting = await MainActor.run { self.meetingController.liveRecapInput() }
                let vaultEnabled = await MainActor.run { self.config.ambientEncryptWithSecureEnclave }
                let ambientCtrl = self.ambientController
                return await Task.detached(priority: .utility) {
                    PhoneSyncTurns.recent(
                        now: now, activeMeeting: liveMeeting, liveAmbient: ambientCtrl.liveRecapInput(),
                        ambientVaultEnabled: vaultEnabled)
                }.value
            },
            pasteEnvironment: .live(),
            insertPaste: { text, config in PhoneSyncPasteTarget.insert(text, config: config) },
            readLearned: { [weak self] in self?.learnedStore ?? LearnedStore() },
            applyLearned: { [weak self] next in
                guard let self else { return }
                self.learnedStore = next
                self.learnedDidChange()
            },
            vibesEnvironment: { [weak self] in
                // Until the app says otherwise, everything Ambient is withheld.
                var environment = PhoneSyncVibesEnvironment()
                guard let self else { return environment }
                let config = await MainActor.run { self.config }
                let liveLocked = self.ambientController.liveRecapInput().isVaultLocked
                environment.ambientVaultLocked = config.ambientEncryptWithSecureEnclave || liveLocked
                environment.includesDictations = config.history
                environment.meetingArtwork = config.meetingAlbumArtEnabled
                environment.ambientArtwork = config.ambientAlbumArtEnabled
                environment.vibeArtwork = config.vibeAlbumArtEnabled
                return environment
            },
            compute: phoneSyncComputeHost(),
            parity: phoneSyncParityHost(),
            makima: phoneSyncMakimaHost(),
            remote: phoneSyncRemoteHost(),
            meetingAudio: phoneSyncMeetingAudioHost(),
            selectionEnvironment: .live(),
            trace: phoneSyncTraceHost(),
            yapperID: store.yapper.host,
            // Settings → Models shows an iPhone's samples as they come in.
            phoneTelemetryReceived: { _ in PhoneResourceTelemetryMonitor.shared.telemetryArrived() },
            versionGate: .strict,
            updates: PhoneSyncUpdateHost(
                report: { [updater] in updater.report(peer: $0) }, checkAndInstall: { [updater] in updater.checkAndInstall(remotely: true) })
        )
        let service = PhoneSyncService(host: host, model: store.phoneSync, devices: pairedPhones)
        // Settings → Models names an iPhone from the paired iPhones there are right now,
        // so a rename or an unpairing shows at once and no name is kept with its samples.
        pairedPhoneNamesCancellable = store.phoneSync.$snapshot
            .map { PhoneResourceTelemetryMonitor.names(of: $0.devices) }
            .removeDuplicates()
            .sink { PhoneResourceTelemetryMonitor.shared.setPairedNames($0) }
        // Photos from `POST /v1/media`: where they belong, and what the Ambient Vault keeps out.
        ambientVaultSwitch.set(config.ambientEncryptWithSecureEnclave)
        vaultShutter.setVaultLocked(config.ambientEncryptWithSecureEnclave)
        let vaultSwitch = ambientVaultSwitch
        let ambient = ambientController
        // The meeting being recorded, as the meeting controller writes it the moment one starts,
        // is resumed or stops. Not asked of the main thread when a request arrives: that answer
        // would be the meeting of then, and a photo is filed later, on the store's own queue.
        let meeting = meetingController.liveMeeting
        // The meeting, the open Ambient episode and the vault are read together by the store on
        // its own queue, immediately before a photo is looked up and again before it is recorded
        // as kept: what was true when the request arrived may not be by then.
        let live: @Sendable () -> PhoneSyncMediaEnvironment.Live = {
            PhoneSyncMediaEnvironment.Live.read(meeting: meeting, vaultSwitch: vaultSwitch, episode: {
                let liveAmbient = ambient.liveRecapInput()
                var episode: PhoneSyncMediaEnvironment.Session?
                if let document = liveAmbient.activeDocument,
                   let started = QuickRecapCollector.parseISO8601(document.createdAt)
                {
                    episode = .init(id: document.id, startedAt: started)
                }
                // An episode still on its first slice has no identifier, only a start.
                // Ambient that is on still has a claim to a meeting's photo, moment open or not.
                return PhoneSyncMediaEnvironment.Live.Episode(
                    vaultLocked: liveAmbient.isVaultLocked, session: episode,
                    draftStartedAt: liveAmbient.activeDraftStartedAt,
                    listening: liveAmbient.isEnabled && !liveAmbient.isPrivacyMuted && !liveAmbient.isVaultLocked)
            })
        }
        service.engine.media.environment = { [weak self] in
            var environment = PhoneSyncMediaEnvironment()
            // What these three say now is only where the store starts from. It asks `live` again.
            let now = live()
            environment.ambientVaultLocked = now.ambientVaultLocked
            environment.activeMeeting = now.activeMeeting
            environment.liveAmbient = now.liveAmbient
            environment.liveAmbientDraftStartedAt = now.liveAmbientDraftStartedAt
            environment.ambientListening = now.ambientListening
            environment.live = live
            // A cover was added to a day or taken out of one, the day's own or another version.
            environment.dayCoverChanged = { [weak self] _ in
                DispatchQueue.main.async { self?.store?.homeDayCoversChanged() }
            }
            // A photo was kept, or the iPhone took one back: the meeting being recorded, a saved
            // meeting and Ambient show the change at once, and an agent reading `recent.md` sees
            // it beside what is being said. Only its kind and where it belongs are read here.
            environment.mediaChanged = { [weak self] record in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.store?.reloadSyncedMedia()
                    // Ambient's, whether it is kept with Ambient or with a meeting as well.
                    // Asked whatever the settings say now: a photo that was taken back must leave
                    // `recent.md` even if Agent Context or the vault was switched since it was
                    // written. The controller writes the file again from the folder as it is
                    // (only while it may), removes it when nothing is left to tell, and removes
                    // one it can no longer write again (the photo's episode has closed) rather
                    // than leave a photo that is gone in it.
                    guard PhoneSyncMediaFiles.isAmbientCapture(record) else { return }
                    self.ambientController.refreshAgentContextForSyncedMedia(record)
                }
            }
            return environment
        }
        phoneSync = service
        service.apply(enabled: config.phoneSyncEnabled)
        // Linux servers. The lock is read anew for every request, and what is allowed under it from the
        // file, which says no when it cannot be read.
        ComputeServers.shared.open(folder: Paths.support) { [ambientVaultSwitch, ambientController] in
            let now = MacSystemPrivacy(
                privacyLocked: ambientController.isPrivacyMutedOrAboutToBe, vaultLocked: ambientVaultSwitch.isOn,
                macLocked: MacSystemPrivacy.isMacLocked)
            return ComputeServers.maySend(isLocked: now.isClosed)
        }
    }

    /// Voice isolation and cover art for a paired iPhone. The gate is read afresh for every
    /// request and again before its answer. The Ambient Vault and Privacy Mute hold back what reads
    /// this Mac's own (`worksOnlyOnWhatWasSent`), never work on what the iPhone itself sent. No
    /// hook may be fired: there is no switch for that.
    private func phoneSyncParityHost() -> PhoneSyncParityHost {
        let ambient = ambientController
        return .live(
            gate: { [weak self] in
                guard let self else { return .closed }
                let config = await MainActor.run { self.config }
                return PhoneSyncParityGate(
                    computeEnabled: config.phoneSyncComputeEnabled && !config.paused,
                    vaultLocked: config.ambientEncryptWithSecureEnclave || ambient.liveRecapInput().isVaultLocked,
                    privacyLocked: ambient.isPrivacyMutedOrAboutToBe, hooksPaused: true)
            },
            compute: phoneSyncComputeHost(), hookEngine: hookEngine, allowedHookEvents: { [] })
    }

    /// Saved meetings, for a paired iPhone to listen to. Not while the Ambient Vault or Privacy Mute is
    /// on, or something is still being forgotten. A Mac whose screen is locked goes on: listening away
    /// from it is what this is for.
    private func phoneSyncMeetingAudioHost() -> PhoneSyncMeetingAudioHost {
        let ambient = ambientController
        return PhoneSyncMeetingAudioHost(gate: { [weak self] in
            guard let self else { return PhoneSyncMeetingAudioGate() }
            let config = await MainActor.run { self.config }
            return PhoneSyncMeetingAudioGate(
                vaultLocked: config.ambientEncryptWithSecureEnclave || ambient.liveRecapInput().isVaultLocked,
                privacyLocked: ambient.isPrivacyMutedOrAboutToBe || ambient.isForgetting)
        })
    }

    /// What an iPhone may have Makima do here: what she may do when she is asked on this Mac, and only with
    /// computer control on, the screen unlocked, and Privacy Mute and the Vault off. Her safety rules decide each
    /// step, and what they want confirmed is confirmed on the iPhone.
    private func phoneSyncMakimaHost() -> PhoneSyncMakimaHost {
        let ambient = ambientController
        var host = PhoneSyncMakimaHost.live(
            state: { [weak self] in
                guard let self else { return PhoneSyncParityState() }
                return await MainActor.run {
                    PhoneSyncParityState.make(
                        config: self.config, liveVaultLocked: ambient.liveRecapInput().isVaultLocked,
                        privacyMuted: ambient.isPrivacyMutedOrAboutToBe,
                        session: CGSessionCopyCurrentDictionary() as? [String: Any], dictating: !self.phase.isIdle)
                }
            },
            engine: { [weak self] in self?.makimaControlEngine },
            mode: { [weak self] in self?.config.lylaComputerControlMode ?? .assist },
            snapshot: { [weak self] in
                self?.tellMakimaWhereYapIs()
                return MakimaAXLiveCache.shared.snapshotFrontmost(excludedBundleIDs: self?.config.ambientExcludedApps ?? [])
            })
        host.search = { await PhoneSyncMakimaSearch.live($0) }
        return host
    }

    /// Yap's own windows, which nothing of hers may click through.
    private func tellMakimaWhereYapIs() {
        let height = NSScreen.screens.first?.frame.height ?? 900
        makimaControlEngine?.safetyGate.updateOverlayFrames(NSApp.windows.filter(\.isVisible).map { window in
            let frame = window.frame
            return MakimaScreenRect(x: frame.origin.x, y: height - frame.origin.y - frame.height, width: frame.width, height: frame.height)
        })
    }

    /// This Mac's speech model and local LLM, as a paired iPhone may borrow them.
    private func phoneSyncComputeHost() -> PhoneSyncComputeHost {
        PhoneSyncComputeHost(
            isReady: { [weak self] in self?.state.modelReady ?? false },
            status: { [weak self] in
                guard let self else { return PhoneSyncComputeStatus() }
                let now = await MainActor.run {
                    (model: ModelID(rawValue: self.state.model), ready: self.state.modelReady,
                     localPolish: self.config.localPolish)
                }
                return await PhoneSyncComputePipeline.status(
                    model: now.model, asrReady: now.ready, localPolish: now.localPolish)
            },
            isInteractiveDictationActive: { [weak self] in
                guard let self else { return false }
                return !self.phase.isIdle
            },
            transcribe: { [weak self] job in
                guard let self else { throw PhoneSyncComputeFailure.unavailable }
                // Dictation owns the recognizer: an iPhone only gets it while this Mac is idle.
                let context: PhoneSyncComputePipeline.Context? = try await MainActor.run {
                    guard self.state.modelReady else { return nil }
                    guard self.phase.isIdle else { throw PhoneSyncComputeFailure.busy }
                    self.refreshEnrolledSpeakerNamesIfStale()
                    self.personalVocabulary.refreshIfNeeded()
                    return PhoneSyncComputePipeline.Context(
                        transcriber: self.transcriber, config: self.config, learned: self.learnedRules,
                        speakerTerms: self.enrolledSpeakerNameTerms,
                        personalTerms: self.personalVocabulary.cachedTerms())
                }
                guard let context else { throw PhoneSyncComputeFailure.unavailable }
                return try await PhoneSyncComputePipeline.transcribe(job, context: context)
            },
            polish: { [weak self] job in
                guard let self else { return PhoneSyncPolishOutput(text: job.text) }
                let localPolish = await MainActor.run { self.config.localPolish }
                return await PhoneSyncComputePipeline.polish(job, localPolish: localPolish)
            },
            meetingTitle: { [weak self] job in
                guard let self else { throw PhoneSyncComputeFailure.unavailable }
                // As for this Mac's own meetings, a title does not need Local AI Polish to be on.
                // Without it the LLM is let go of again once the title is made.
                let keepWarm = await MainActor.run { self.config.localPolish || self.speaker.isSpeaking }
                return try await PhoneSyncComputePipeline.meetingTitle(job, keepServerWarm: keepWarm)
            },
            chat: { [weak self] job, onText in
                guard let self else { throw PhoneSyncComputeFailure.unavailable }
                let keepWarm = await MainActor.run { self.config.localPolish || self.speaker.isSpeaking }
                return try await PhoneSyncComputePipeline.chat(job, keepServerWarm: keepWarm, onText: onText)
            },
            prewarmPolish: { [weak self] in
                // A dictation begun here since the iPhone's first piece has this Mac to itself.
                await PhoneSyncComputePipeline.prewarmEngine { [weak self] in
                    guard let self else { return false }
                    return self.config.localPolish && self.phase.isIdle
                }
            }
        )
    }

    private func configureQuickRecap() {
        let backup = quickRecapRecognizer
        let liveTail = QuickRecapLiveTailTranscriber(asr: { [weak self] samples in
            // Dictation owns the recognizer: a take in progress ends the live pass early.
            guard let self else { return nil }
            let isFree: @Sendable () async -> Bool = { await MainActor.run { self.phase.isIdle } }
            let transcriber: Transcriber? = await MainActor.run {
                self.state.modelReady && self.phase.isIdle ? self.transcriber : nil
            }
            guard let transcriber else { return nil }
            // A model that only takes dictation as it is spoken cannot read this, whatever it is
            // doing. The one live meetings are previewed with can, in a process of its own.
            if await transcriber.isStreamingOnly { return await backup.transcribe(samples, while: isFree) }
            return try await transcriber.transcribeWithWordTimes(samples)
        }, voices: { clips in
            await CatchUpBackupRecognizer.voices(of: clips)
        }, enrolled: {
            (SpeakerVoiceprintStore.load(), Config.load().speakerMatchSensitivity)
        })
        quickRecapLiveTail = liveTail
        let summarizer = quickRecapController.summarizer
        for summarizer in [summarizer, remoteRecapSummarizer] {
            summarizer.use(apple: YapCatchUpAppleEngine(isWanted: { [catchUpUsesApple] in catchUpUsesApple.isOn }, pass: catchUpModelPass))
        }
        syncCatchUpSettings()
        quickRecapController.collectSnapshot = { [weak self] window, onTranscribingLiveAudio, onCommitted in
            guard let self else {
                return QuickRecapCollector.collect(
                    window: window, meetingsRoot: MeetingStore.rootDirectory,
                    syncedMediaRoot: PhoneSyncMedia.rootDirectory)
            }
            return await self.quickRecapSnapshot(
                window: window, liveTail: liveTail, onTranscribing: onTranscribingLiveAudio, onCommitted: onCommitted)
        }
        quickRecapController.onOpenTurn = { [weak self] turn in
            guard let self, !turn.sessionId.isEmpty else { return }
            if turn.isAmbient {
                self.store?.openAmbientMoment(id: turn.sessionId, at: turn.sessionOffsetSeconds, focused: true)
                self.windowController?.show(tab: .ambient)
            } else if turn.isLiveMeeting {
                self.store?.viewingLiveMeeting = true
                self.windowController?.show(tab: .home)
            } else {
                self.store?.prepareMeetingJump(id: turn.sessionId, at: turn.sessionOffsetSeconds)
                self.store?.openMeetingDetail(id: turn.sessionId)
                self.windowController?.show(tab: .home)
            }
        }
        quickRecapController.onSpeak = { [weak self] text in
            guard let self else { return }
            self.speaker.speak(text, mode: .verbatim, voice: SpeakOptions.fromConfig(self.config))
        }
        quickRecapController.onStopSpeaking = { [weak self] in
            self?.speaker.stop()
        }
        quickRecapController.isSpeaking = { [weak self] in
            self?.speaker.isSpeaking ?? false
        }
        quickRecapController.onOpenInYap = { [weak self] target in
            guard let self else { return }
            switch target {
            case .lockedAmbient:
                self.windowController?.show(tab: .ambient)
            case .activeMeeting:
                self.store?.viewingLiveMeeting = true
                self.windowController?.show(tab: .home)
            case .meeting(let id, let seconds):
                if let seconds {
                    self.store?.prepareMeetingJump(id: id, at: seconds)
                }
                self.store?.openMeetingDetail(id: id)
                self.windowController?.show(tab: .home)
            case .ambient(let id, let seconds):
                if let id {
                    self.store?.openAmbientMoment(id: id, at: seconds, focused: true)
                }
                self.windowController?.show(tab: .ambient)
            }
        }
    }

    /// Leave to show Apple's model what was said: none while Privacy Mute, the Ambient Vault or the
    /// screen lock is on, and the first of them, or a Forget, takes it back.
    private var catchUpModelPass: YapCatchUpAppleEngine.Pass {
        let privacy: @Sendable () -> MacSystemPrivacy = { [ambientVaultSwitch, ambientController] in
            MacSystemPrivacy(
                privacyLocked: ambientController.isPrivacyMutedOrAboutToBe, vaultLocked: ambientVaultSwitch.isOn,
                macLocked: MacSystemPrivacy.isMacLocked)
        }
        let epoch: @Sendable () -> UInt64 = { [systemPrivacyEpoch] in systemPrivacyEpoch.count }
        return { MacPrivacyPass(privacy: privacy, epoch: epoch).map { pass in { pass.isValid } } }
    }

    /// Main thread. A card by an engine that was switched off is not shown again.
    private func syncCatchUpSettings() {
        let isOn = config.system.craft.appleIntelligenceForSummaries
        guard catchUpUsesApple.isOn != isOn else { return }
        catchUpUsesApple.set(isOn)
        quickRecapController.summarizer.clearCache()
        remoteRecapSummarizer.clearCache()
    }

    /// Everything said in the last `window`, with whatever Ambient has heard and not committed
    /// yet recognized on the way. What Quick Catch-Up shows on this Mac and what iPhone Remote
    /// asks for are this one snapshot.
    ///
    /// `withheldWhile` is for iPhone Remote, which is told nothing at all while the Ambient
    /// Vault is on (the panel on this Mac still shows a meeting). It is asked before the audio
    /// tail is read or recognized, before the live session and the disk are read, and once more
    /// when all of it is done. True at any of those, and the snapshot is empty: what was
    /// gathered until then is dropped here.
    private func quickRecapSnapshot(
        window: QuickRecapWindow, liveTail: QuickRecapLiveTailTranscriber,
        onTranscribing: (@Sendable () -> Void)? = nil,
        onCommitted: (@Sendable (QuickRecapActivitySnapshot) -> Void)? = nil,
        tailBudgetSeconds: Double? = nil,
        withheldWhile vaultLocked: (@Sendable () async -> Bool)? = nil
    ) async -> QuickRecapActivitySnapshot {
        let ambientCtrl = ambientController
        // What the others call the person at this Mac, so that a question put to them by name is seen.
        let configured: [String] = await MainActor.run {
            [self.config.resolvedCollabDisplayName] + self.config.ambientAlertNames.split(whereSeparator: { ",;\n".contains($0) }).map(String.init)
        }
        let listenerNames: @Sendable () -> [String] = {
            var names: [String] = []
            let enrolled = SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load())?.name
            for name in configured + (enrolled.map { [$0] } ?? []) {
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, clean.count <= 40, !names.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) { names.append(clean) }
            }
            return Array(names.prefix(4))
        }
        let locked: @Sendable () async -> Bool = { await vaultLocked?() ?? false }
        // Locked on the way: what the tail was recognized as is not kept in memory either.
        let withheld: @Sendable () -> QuickRecapActivitySnapshot = {
            liveTail.clearCache()
            return PhoneSyncRemoteRecapEngine.withheld(window)
        }
        let snapshot = await PhoneSyncRemoteRecapEngine.unlessLocked(locked, locked: withheld()) {
            // A manual meeting streams its own live segments every 1.5 s, so only Ambient has a
            // tail to catch up on.
            await liveTail.snapshot(
                window: window,
                liveTail: { ambientCtrl.liveAudioTailForCatchUp(maxTailSeconds: $0) },
                collectCommitted: {
                    // Recognizing the tail took seconds: asked again before anything else is read.
                    await PhoneSyncRemoteRecapEngine.unlessLocked(locked, locked: (withheld(), nil)) {
                        let liveMeeting = await MainActor.run { self.meetingController.liveRecapInput() }
                        let vaultEnabled = await MainActor.run { self.config.ambientEncryptWithSecureEnclave }
                        return await Task.detached(priority: .userInitiated) {
                            let liveAmbient = ambientCtrl.liveRecapInput()
                            var snapshot = QuickRecapCollector.collect(
                                window: window,
                                now: Date(),
                                activeMeeting: liveMeeting,
                                liveAmbient: liveAmbient,
                                meetingsRoot: MeetingStore.rootDirectory,
                                ambientVaultEnabled: vaultEnabled,
                                syncedMediaRoot: PhoneSyncMedia.rootDirectory
                            )
                            snapshot.listenerNames = listenerNames()
                            return (snapshot, liveAmbient)
                        }.value
                    }
                },
                onTranscribing: onTranscribing, onCommitted: onCommitted, budgetSeconds: tailBudgetSeconds)
        }
        return snapshot
    }

    // MARK: - iPhone Remote

    /// The meeting or Ambient session on this Mac, as a paired iPhone may watch and steer it.
    private func phoneSyncRemoteHost() -> PhoneSyncRemoteHost {
        let summarizer = remoteRecapSummarizer
        return PhoneSyncRemoteHost(
            session: { [weak self] in
                guard let self else { return PhoneSyncRemoteSession() }
                // Asked on Ambient's own queue, so a pause or a pin asked for a moment ago has
                // taken effect by the time the session is read.
                let liveLocked = self.ambientController.liveRecapInput().isVaultLocked
                return await MainActor.run { self.phoneSyncRemoteSession(liveLocked: liveLocked) }
            },
            perform: { [weak self] action in
                guard let self else {
                    return PhoneSyncRemoteOutcome(ok: false, message: "Yap is shutting down.")
                }
                return await self.performPhoneSyncRemote(action)
            },
            recap: { [weak self] window, depth in
                guard let self else { return .locked }
                return await self.phoneSyncRemoteRecap(window: window, depth: depth, summarizer: summarizer)
            })
    }

    /// Main thread. What is being recorded, without a word of it.
    private func phoneSyncRemoteSession(liveLocked: Bool) -> PhoneSyncRemoteSession {
        var session = PhoneSyncRemoteSession()
        session.vaultLocked = config.ambientEncryptWithSecureEnclave || liveLocked
        if meetingController.isRecording {
            session.mode = .meeting
            session.isPaused = meetingController.isPaused
            session.startedAt = meetingController.liveSessionStartedAt
            session.markCount = meetingMomentsSessionId == meetingController.activeSessionID ? meetingMoments.count : 0
            return session
        }
        let ambient = ambientController.snapshot
        guard ambient.isEnabled else {
            ambientMarkCount = 0
            return session
        }
        session.mode = .ambient
        session.isPaused = ambient.isPrivacyMuted
        session.startedAt = ambient.activeEpisodeStartedAt
        session.markCount = ambientMarkCount
        return session
    }

    /// Carries out what an iPhone asked, the way the menu bar and the hotkeys on this Mac do.
    @MainActor
    private func performPhoneSyncRemote(_ action: PhoneSyncRemoteAction) async -> PhoneSyncRemoteOutcome {
        func done(_ message: String) -> PhoneSyncRemoteOutcome { PhoneSyncRemoteOutcome(ok: true, message: message) }
        func declined(_ message: String) -> PhoneSyncRemoteOutcome { PhoneSyncRemoteOutcome(ok: false, message: message) }
        let nothing = "Nothing is being recorded on this Mac."
        switch action {
        case .startMeeting:
            if meetingController.isRecording { return done("Already recording a meeting.") }
            // Starting a meeting pauses Ambient for it and resumes it afterwards, as it always
            // does. The same sound as the hotkey: this Mac's microphone was just opened.
            switch startMeetingRecording(title: nil) {
            case .success:
                playSound(.press)
                return done("Meeting started.")
            case .failure(let error):
                return declined(error.localizedDescription)
            }
        case .startAmbient:
            return await startAmbientFromRemote()
        case .stopSession:
            if meetingController.isRecording {
                playSound(.release)
                stopMeetingRecording()
                return done("Meeting stopped.")
            }
            guard config.ambientEnabled else { return done(nothing) }
            var next = config
            next.ambientEnabled = false
            applyConfig(next, persist: true)
            ambientMarkCount = 0
            return done("Ambient stopped.")
        case .togglePause:
            if meetingController.isRecording {
                togglePauseMeetingRecording()
                return done(meetingController.isPaused ? "Meeting paused." : "Meeting resumed.")
            }
            let ambient = ambientController.snapshot
            guard ambient.isEnabled else { return declined(nothing) }
            ambientController.setPrivacyMuted(!ambient.isPrivacyMuted, durationSeconds: nil)
            return done(ambient.isPrivacyMuted ? "Ambient resumed." : "Ambient paused.")
        case .markMoment:
            if meetingController.isRecording {
                let before = meetingMoments.count
                addMeetingMoment(openComposer: false)
                return done(meetingMoments.count > before ? "Moment marked." : "Last moment extended.")
            }
            guard ambientController.snapshot.isEnabled else { return declined(nothing) }
            let pinned: Bool = await withCheckedContinuation { continuation in
                pinAmbientNow { continuation.resume(returning: $0) }
            }
            return pinned ? done("Moment pinned.") : declined("Ambient has heard nothing to pin yet.")
        case .catchUp:
            // Answered by iPhone Sync itself, through `phoneSyncRemoteRecap`.
            return declined("Not an action.")
        }
    }

    /// Turns Always-On Ambient on, or unmutes it, through the same switch and the same Privacy
    /// Mute as the window and the menu bar. Never asks for microphone access: whoever could
    /// answer may not be at this Mac.
    @MainActor
    private func startAmbientFromRemote() async -> PhoneSyncRemoteOutcome {
        let ambient = ambientController
        let wasEnabled = ambient.snapshot.isEnabled
        let outcome = await PhoneSyncRemoteAmbientStart(
            isMeetingRecording: { self.meetingController.isRecording },
            isYapOff: { self.config.paused },
            hasMicrophoneAccess: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
            listening: { await Task.detached(priority: .userInitiated) { ambient.listeningNow() }.value },
            setEnabled: { enabled in
                var next = self.config
                next.ambientEnabled = enabled
                self.applyConfig(next, persist: true)
                self.ambientMarkCount = 0
            },
            liftMute: { ambient.liftPrivacyMute() },
            restoreMute: { ambient.restoreLiftedPrivacyMute() }
        ).run()
        // The same sound as a meeting an iPhone starts: this Mac's microphone was just opened.
        if outcome.ok, !wasEnabled { playSound(.press) }
        return outcome
    }

    /// Pins what Ambient just heard, for the button on this Mac and for iPhone Remote alike.
    /// `completion` hears, on the main thread, whether there was anything to pin.
    private func pinAmbientNow(completion: ((Bool) -> Void)? = nil) {
        ambientController.pinNow { [weak self] sessionId in
            guard let self else {
                completion?(false)
                return
            }
            if sessionId != nil {
                self.ambientMarkCount += 1
                self.store?.reloadMeetings()
            }
            if self.config.hud && self.phase.isIdle && !self.speaker.isSpeaking {
                self.hud.flash(symbol: "bookmark.fill", "Saved", detail: "Last clip kept on your Ambient Timeline", for: 1.8)
            }
            completion?(sessionId != nil)
        }
    }

    /// What was said in the last `window`, for an iPhone. The vault is asked first and nothing
    /// is read while it is on: not the live meeting, not Ambient, not a saved session. It is
    /// asked again when the work is done, and a vault switched on in between means `locked`
    /// and none of what was gathered. The same goes for Privacy Mute and for a Forget, which
    /// leave the iPhone with nothing: what was read before them is not told after them.
    private func phoneSyncRemoteRecap(
        window: QuickRecapWindow, depth: PhoneSyncRemoteDepth, summarizer: QuickRecapSummarizer
    ) async -> PhoneSyncRemoteRecap {
        let ambientCtrl = ambientController
        let vaultLocked: @Sendable () async -> Bool = { [weak self] in
            guard let self else { return true }
            if await MainActor.run(body: { self.config.ambientEncryptWithSecureEnclave }) { return true }
            return ambientCtrl.liveRecapInput().isVaultLocked
        }
        let shutter = vaultShutter, ticket = shutter.beginRequest()
        let started = Date()
        let told = await PhoneSyncRemoteRecapEngine.unlessWithdrawn(
            PhoneSyncRemoteRecapEngine.pass(ambient: ambientCtrl, epoch: systemPrivacyEpoch)
        ) { pass in
            // Between the steps: nothing more is read or shown to a model once it is closed.
            let isClosed: @Sendable () async -> Bool = {
                guard pass.isValid else { return true }
                return await vaultLocked()
            }
            return await PhoneSyncRemoteRecapEngine.unlessLocked(isClosed, locked: .locked) {
                switch depth {
                case .live:
                    let liveMeeting = await MainActor.run { self.meetingController.liveRecapInput() }
                    let vaultEnabled = await MainActor.run { self.config.ambientEncryptWithSecureEnclave }
                    return await Task.detached(priority: .utility) {
                        PhoneSyncRemoteRecapEngine.live(
                            window: window, activeMeeting: liveMeeting, liveAmbient: ambientCtrl.liveRecapInput(),
                            ambientVaultEnabled: vaultEnabled)
                    }.value
                case .full:
                    guard let liveTail = await MainActor.run(body: { self.quickRecapLiveTail }) else { return .locked }
                    let snapshot = await self.quickRecapSnapshot(
                        window: window, liveTail: liveTail, tailBudgetSeconds: PhoneSyncRemoteRecapEngine.tailSeconds,
                        withheldWhile: isClosed)
                    let left = PhoneSyncRemoteRecapEngine.answerSeconds - Date().timeIntervalSince(started)
                    return await PhoneSyncRemoteRecapEngine.full(
                        snapshot, summarizer: summarizer, timeout: max(3, left), vaultLocked: isClosed)
                }
            }
        }
        return shutter.acceptResponse(ticket: ticket, value: told) ?? .locked
    }

    private func toggleQuickRecapFromHotkey() {
        guard !config.paused else { return }
        if case .recording = phase { return }
        let defaultWindow = QuickRecapWindow(clampedMinutes: config.recapWindowMinutes)
        quickRecapController.toggle(defaultWindow: defaultWindow)
    }

    /// Called synchronously inside the HID event tap so Escape can be swallowed without blocking
    /// the tap on AVAudioEngine teardown or preparation.
    private func escapePressed() -> Bool {
        if quickRecapController.isVisible {
            DispatchQueue.main.async { [weak self] in
                self?.quickRecapController.hide()
            }
            return true
        }
        if rewriteCapsule.isActive {
            DispatchQueue.main.async { [weak self] in self?.rewriteCapsule.dismiss() }
            return true
        }
        if speakImageController.isActive {
            DispatchQueue.main.async { [weak self] in
                _ = self?.speakImageController.dismissIfActive()
            }
            return true
        }
        if case .recording = phase {
            handsFreeLimitWork?.cancel()
            handsFreeLimitWork = nil
            pendingHandsFreeStop = false
            take += 1
            phase = .idle
            DispatchQueue.main.async { [weak self] in
                self?.finishCancellingRecording()
            }
            return true
        }
        if speaker.isSpeaking {
            DispatchQueue.main.async { [weak self] in self?.speaker.stop() }
            return true
        }
        if readBackSpanStartUptime != nil {
            DispatchQueue.main.async { [weak self] in self?.systemPacks.stopSpeaking() }
            return true
        }
        if hud.isShowingSpeakerReplay {
            DispatchQueue.main.async { [weak self] in self?.hud.hide() }
            return true
        }
        // Last: the scan panel stays open while its lines are inserted, also through a dictation.
        if scanToCursor.isActive {
            DispatchQueue.main.async { [weak self] in self?.scanToCursor.hide() }
            return true
        }
        return false
    }

    private func toggleRecording() {
        switch phase {
        case .idle: beginRecording()
        case .recording: finishRecording()
        case .transcribing: break
        }
    }

    // MARK: - Dictation

    private var dictationNames = IsolatedName(vocabulary: [], commands: [])

    private func beginRecording(click: Bool = true) {
        // Dictation wins over a voice note in progress, and over a table, which goes on when it is over.
        store?.chats.voice.giveWay()
        store?.spaces.voice.giveWay()
        let sendStart = DictationSendClock.now()
        // The previous paste's watch ends here: one last read, then learn from whatever was fixed.
        editObserver.flush(reason: .nextTake)
        guard state.microphone == "granted" else {
            Log.info("hotkey pressed but microphone access is \(state.microphone)")
            hud.flash(symbol: "mic.slash.fill", "Microphone access needed")
            return
        }
        systemPacks.stopSpeaking()
        systemPacks.dictationWillBegin(config: config)
        if narrationInterruption.beginDictation(isSpeaking: speaker.isSpeaking, isPaused: speaker.isPaused) {
            speaker.setPaused(true, notify: false)
            syncTTSSpan()
        }
        // Install live streaming chunk tap before starting the microphone so the very first
        // audio buffer is never dropped before the stream is attached.
        dictationNames = IsolatedName(vocabulary: config.vocabulary,
            commands: config.lylaEnabled ? store?.makimaCommands.activeMakimaCommands ?? [] : [])
        startLiveStreamingIfSupported()
        let started = Date()
        do {
            try recorder.start()
        } catch {
            stopLiveStreaming(cancel: true)
            Log.info("recorder: \(error.localizedDescription)")
            hud.flash(symbol: "mic.slash.fill", "No microphone found")
            restoreNarrationAfterDictation()
            return
        }
        Log.info("recording (microphone opened in \(Self.milliseconds(since: started)) ms)")
        // Toggle mode is hands-free by nature, so it gets the stop button and safety limit too.
        returnDuringTake = false
        pendingTargetPID = nil
        let handsFree = config.mode == .toggle
        pendingHandsFreeStop = false
        phase = .recording(since: Date(), handsFree: handsFree)
        sendTimer.started(at: sendStart)
        if handsFree { scheduleHandsFreeLimit() }
        if click { playSound(.press) }
        rewriteCapsule.dismiss()
        if config.hud {
            hud.updateLiveTypingState(.listening)
            if config.anchorPillAtCaret {
                let app = NSWorkspace.shared.frontmostApplication
                caretCapsule.begin(pid: app?.processIdentifier, bundleID: app?.bundleIdentifier, words: capsuleWords())
            } else {
                hud.releaseCaret()
            }
            hud.show(.listening(handsFree: handsFree, canSwitchToMeeting: handsFree && !meetingController.isRecording))
        }
        refresh()
        prepareVocabulary()
        lastLiveTypingState = .idle
        liveTypingFocusSnapshot = nil
        // Words typed as they are spoken are in the language spoken, so not in a take that is
        // to be translated.
        if config.liveTypeAsYouSpeak && config.paste != .clipboard && dictationTranslationPlan() == nil {
            startLiveTypingSessionIfEligible()
            if liveTyper.isSessionActive {
                Inserter.disarm(preparedDelivery)
                preparedDelivery = nil
            }
        } else if liveTyper.isParked || liveTyper.isListeningOrActive {
            // Starting a new dictation anywhere clears any earlier Parked tail.
            liveTyper.cancel()
        }
        if !liveTyper.isSessionActive, Transcriber.labSpeculate {
            Inserter.disarm(preparedDelivery)
            preparedDelivery = Inserter.prepare(config: config)
        }
        captureInsertionContextForCurrentTake()
        if let plan = dictationTranslationPlan() { DictationTranslator.warmUp(plan) }
    }

    /// The last words heard, for the pill at the caret. Nothing here is ever pasted. The recognizer
    /// is asked only while the user is speaking: in a pause it belongs to the pass that is.
    private func capsuleWords() -> (@Sendable () async -> String?)? {
        guard let transcriber, state.modelReady, let takeID = activeStreamingTakeID else { return nil }
        // Words typed as they are spoken are already in the field.
        let liveTyper = liveTyper
        let typesLive: @Sendable () async -> Bool = { await MainActor.run { liveTyper.isSessionActive } }
        if transcriber.model.isStreaming {
            return { await typesLive() ? nil : await transcriber.committedStreamingText(generation: takeID) }
        }
        let recorder = recorder, speculation = speculation, screenBox = screenVocabBox
        return {
            guard await !typesLive() else { return nil }
            let timeline = recorder.captureTimeline
            guard timeline.heard, timeline.totalSeconds >= 0.4 else { return nil }
            if let known = speculation.livePartial(
                take: takeID, timeline: timeline, screenVersion: screenBox.snapshot().version)
            {
                return known.isEmpty ? nil : known
            }
            guard timeline.totalSeconds - timeline.loudEndSeconds < 0.12, !Task.isCancelled else { return nil }
            let samples = SpeechOnset.trimmingLead(Recorder.resample(CapsuleWords.tail(of: recorder.snapshotRaw().segments)))
            guard samples.count >= Int(Recorder.targetSampleRate * 0.3), !Task.isCancelled else { return nil }
            let heard = try? await transcriber.transcribe(samples)
            return heard?.isEmpty == false ? heard : nil
        }
    }

    private func startLiveTypingSessionIfEligible() {
        guard config.liveTypeAsYouSpeak, config.paste != .clipboard, let activeTranscriber = self.transcriber, state.modelReady else {
            liveTyper.cancel()
            return
        }
        let snapshot = Inserter.captureFocusSnapshot()
        guard let snapshot else {
            liveTyper.cancel()
            return
        }
        liveTypingFocusSnapshot = snapshot

        let useStreaming = streamingTakeActive && streamingTranscriber != nil && activeStreamingTakeID != nil
        let streamTranscriber = streamingTranscriber
        let streamTakeID = activeStreamingTakeID
        let screenBox = self.screenVocabBox
        let speculation = self.speculation
        let rec = self.recorder
        let pollTracker = LivePollWatermark()
        let (cadence, handsFree) = (pauseCadence, handsFreeTake)

        MainActor.assumeIsolated {
            liveTyper.startSession(
                targetSnapshot: snapshot,
                config: config,
                shimmer: config.typingShimmerAnimation,
                trailingSilenceProvider: {
                    let timeline = rec.captureTimeline
                    guard timeline.heard else { return 0 }
                    if timeline.noiseFloorReady {
                        return max(0, timeline.totalSeconds - timeline.loudEndSeconds)
                    }
                    return rec.silenceDuration ?? 0
                },
                settleSilenceProvider: {
                    // Holding the key says "I am still talking". Hands-free has only the silence to go by.
                    guard handsFree.isOn else { return PauseSnapEngine.silenceThresholdSeconds }
                    return cadence.threshold(spokenSeconds: rec.captureTimeline.loudEndSeconds)
                }
            ) {
                let timeline = rec.captureTimeline
                guard !Task.isCancelled, timeline.heard, timeline.totalSeconds >= 0.25 else { return nil }

                // During a pause the audio feed already decodes the same samples for final
                // polish. Publish that raw result without queueing a duplicate model pass.
                if let streamTakeID,
                   let partial = speculation.livePartial(take: streamTakeID, timeline: timeline,
                                                          screenVersion: screenBox.snapshot().version) {
                    return partial
                }

                let speechEnd = !useStreaming && timeline.noiseFloorReady ? timeline.loudEndSeconds : nil
                guard await pollTracker.shouldTranscribe(endSeconds: timeline.totalSeconds,
                    minDelta: 0.09, speechEnd: speechEnd), !Task.isCancelled else { return nil }
                if useStreaming, let streamTranscriber, let streamTakeID {
                    if let spec = await streamTranscriber.speculate(generation: streamTakeID), !spec.isEmpty {
                        return spec
                    }
                    return await streamTranscriber.committedStreamingText(generation: streamTakeID)
                }

                // Offline fast models return a cumulative hypothesis for the current buffer.
                guard !activeTranscriber.model.isStreaming else { return nil }
                let samples16k = Recorder.resample(rec.snapshotRaw().segments)
                guard !Task.isCancelled, samples16k.count >= Int(Recorder.targetSampleRate * 0.25) else { return nil }
                // Keep vocabulary rescoring on the final pass, off the preview path.
                return try? await activeTranscriber.transcribe(SpeechOnset.trimmingLead(samples16k))
            }
        }
    }

    private func captureInsertionContextForCurrentTake() {
        capturedInsertionContext = nil
        guard config.format, config.paste != .clipboard else { return }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let takeNum = self.take
        let pid = frontApp.processIdentifier
        let focusedElement = preparedDelivery?.targetSnapshot?.pid == pid
            ? preparedDelivery?.targetSnapshot?.element
            : nil
        if pid == getpid() {
            if let ctx = ScreenContext.insertionContext(of: frontApp), !ctx.isEmpty {
                capturedInsertionContext = (take: takeNum, pid: pid, context: ctx)
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let ctx = ScreenContext.insertionContext(of: frontApp, focusedElement: focusedElement),
                  !ctx.isEmpty
            else { return }
            DispatchQueue.main.async {
                guard let self, self.take == takeNum else { return }
                self.capturedInsertionContext = (take: takeNum, pid: pid, context: ctx)
            }
        }
    }

    /// Streams audio chunks in strict serial FIFO order into `Transcriber` off the main actor
    /// while the hotkey is held so key-up only flushes the trailing audio.
    private func startLiveStreamingIfSupported() {
        recorder.setChunkHandler(nil)
        streamingContinuation?.finish()
        streamingContinuation = nil
        let previousTask = streamingFeedTask
        let previousTranscriber = streamingTranscriber
        let previousTakeID = activeStreamingTakeID

        streamingTakeActive = false
        activeStreamingTakeID = nil
        streamingTranscriber = nil

        guard let transcriber, state.modelReady else {
            if let previousTranscriber, let previousTakeID {
                streamingFeedTask = Task.detached(priority: .userInitiated) {
                    await previousTask?.value
                    await previousTranscriber.cancelStreaming(generation: previousTakeID)
                }
            } else {
                streamingFeedTask = previousTask
            }
            return
        }

        let isStreamingModel = transcriber.model.isStreaming
        let supportsOfflineSpeculation = transcriber.model == .fluidPro || transcriber.model == .fluidMini
        // For evaluated fast offline models (`fluid-speech-pro` / `fluid-speech-mini`), attach a chunk tap when
        // speculative pre-transcription is enabled so short/medium takes (<=15s) finish during held silence.
        guard isStreamingModel || (Transcriber.labSpeculate && supportsOfflineSpeculation) else {
            if let previousTranscriber, let previousTakeID {
                streamingFeedTask = Task.detached(priority: .userInitiated) {
                    await previousTask?.value
                    await previousTranscriber.cancelStreaming(generation: previousTakeID)
                }
            } else {
                streamingFeedTask = previousTask
            }
            return
        }

        streamingTakeID &+= 1
        let takeID = streamingTakeID
        var continuation: AsyncStream<([Float], Double)>.Continuation!
        let stream = AsyncStream<([Float], Double)> { continuation = $0 }
        streamingContinuation = continuation
        streamingTakeActive = isStreamingModel
        activeStreamingTakeID = takeID
        streamingTranscriber = isStreamingModel ? transcriber : nil

        // Capture immutable take settings ONCE on the main thread so the audio feed loop never
        // stalls on `MainActor.run` hops while feeding chunks to Parakeet or launching speculation.
        let frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let takeContext = TakePolishContext(
            take: self.take,
            format: self.config.format,
            localPolish: self.config.localPolish,
            enableITN: self.config.enableITN,
            bundleIdentifier: frontBundleID,
            inlineCode: ScreenContext.supportsInlineCode(bundleIdentifier: frontBundleID),
            learned: self.learnedRules,
            learnedVersion: self.learnedRulesVersion,
            voiceCommands: self.config.voiceCommandsEnabled ? self.config.voiceCommands : [])
        self.activeTakeContext = takeContext
        let polisher = self.polisher
        let screenBox = self.screenVocabBox
        let speculation = self.speculation
        let names = dictationNames
        let cadence = pauseCadence

        // Chain strictly onto `previousTask` so any prior take's cancel/feed finishes before
        // `beginStreaming(generation:)` resets the engine — eliminating cancel/begin races.
        streamingFeedTask = Task.detached(priority: .userInitiated) {
            await previousTask?.value
            await polisher.beginTake(takeID)
            if let previousTranscriber, previousTranscriber !== transcriber, let previousTakeID {
                await previousTranscriber.cancelStreaming(generation: previousTakeID)
            }
            if isStreamingModel {
                guard await transcriber.beginStreaming(generation: takeID) else { return }
            }
            var fedEndSeconds: Double = 0
            var lastSpecLoudEnd: Double = -1
            var preRoll = StreamingPreRoll()
            var pauses = MidThoughtPauseTracker()
            for await (mono, rate) in stream {
                let seconds = Double(mono.count) / max(1, rate)
                fedEndSeconds += seconds
                let level = mono.withUnsafeBufferPointer { $0.baseAddress.map { SpeechOnset.rms($0, mono.count) } ?? 0 }
                if let pause = pauses.feed(rms: level, seconds: seconds) { cadence.record(pause) }
                if isStreamingModel {
                    for chunk in preRoll.feed(mono, sampleRate: rate) {
                        await transcriber.feedStreamingAudio(chunk.samples, sampleRate: chunk.sampleRate, generation: takeID)
                    }
                    guard preRoll.isOpen else { continue }
                }
                guard Transcriber.labSpeculate else { continue }
                let timeline = self.recorder.captureTimeline
                guard timeline.heard, timeline.noiseFloorReady else { continue }
                let covered = isStreamingModel ? fedEndSeconds : timeline.totalSeconds
                let captureLatency = self.recorder.isLowLatencyActive ? 0 : self.recorder.captureLatencySeconds
                let triggerSilence = Self.speculateTriggerSilence + captureLatency
                let stopSilence = Self.speculateAfterSilence + captureLatency

                // Speech resumed: the take as it stood is stale, but clauses already finished in it
                // go on being polished, so key-up has only the last one left to do.
                if lastSpecLoudEnd >= 0, timeline.loudEndSeconds > lastSpecLoudEnd + 1e-6 {
                    lastSpecLoudEnd = -1
                    await polisher.speechResumed()
                }

                // Mid-speech warming: while the user is actively talking in a longer take with local
                // LLM polish enabled, periodically warm the LLM on committed streaming text so GPU
                // clocks stay hot and `draftHint` is already seeded when speech ends.
                if isStreamingModel, takeContext.localPolish, covered - timeline.loudEndSeconds < triggerSilence {
                    if let committed = await transcriber.committedStreamingText(generation: takeID), !committed.isEmpty {
                        let screenSnap = screenBox.snapshot()
                        await polisher.warmMidSpeech(
                            takeID: takeID, committedText: committed, context: takeContext,
                            screen: screenSnap.vocab, screenVersion: screenSnap.version)
                    }
                    continue
                }

                // Sample-clock speculative pre-flush: starts early at `triggerSilence` (~40 ms) so
                // ASR (~15 ms) + decoupled warm MLX LLM (~35–50 ms) finish BEFORE key-up (~130 ms).
                guard covered - timeline.loudEndSeconds >= triggerSilence else { continue }
                let isLongOfflineTake = !isStreamingModel && covered > Self.offlineSpeculateMaxSeconds
                if isLongOfflineTake {
                    guard takeContext.localPolish, covered <= Self.offlineClauseMaxSeconds,
                          covered - timeline.loudEndSeconds >= Self.offlineClauseSilence else { continue }
                }
                guard speculation.shouldAttempt(
                    take: takeID, loudEnd: timeline.loudEndSeconds, coveredEnd: covered,
                    refreshInterval: isLongOfflineTake ? .infinity : Self.speculateRefreshInterval)
                else { continue }
                lastSpecLoudEnd = timeline.loudEndSeconds

                let t0 = Date()
                let screenSnap = screenBox.snapshot()
                let raw: String
                let actualCoveredEnd: Double
                var acoustic: [String: Float] = [:]
                if isStreamingModel {
                    guard let specRaw = await transcriber.speculate(generation: takeID) else {
                        speculation.fail(take: takeID)
                        continue
                    }
                    raw = specRaw
                    actualCoveredEnd = covered
                } else {
                    let snap = self.recorder.snapshotRaw()
                    guard snap.endSeconds <= Self.offlineClauseMaxSeconds else {
                        speculation.fail(take: takeID)
                        continue
                    }
                    let samples16k = SpeechOnset.trimmingLead(Recorder.resample(snap.segments))
                    guard !samples16k.isEmpty,
                        let transcript = try? await transcriber.transcribe(samples16k, plan: screenSnap.vocab?.plan, names: names)
                    else {
                        speculation.fail(take: takeID)
                        continue
                    }
                    raw = transcript.text
                    acoustic = transcript.acoustic
                    actualCoveredEnd = snap.endSeconds
                }

                let asrElapsedMs = Self.milliseconds(since: t0)
                let loudEndAtSpec = timeline.loudEndSeconds

                // Coverage extension by ASR equality: if silence continued and ASR confirmed the
                // exact same `raw` text (under the same screen vocabulary), advance `coveredEnd`
                // without re-running the LLM so long LLM calls NEVER invalidate valid coverage!
                if speculation.extendCoverageIfUnchanged(
                    take: takeID, loudEnd: loudEndAtSpec, coveredEnd: actualCoveredEnd,
                    raw: raw, screenVersion: screenSnap.version, acoustic: acoustic)
                {
                    if let latest = speculation.result(take: takeID),
                        SpeculationBox.canAccept(
                            spec: latest, take: takeID, timeline: self.recorder.captureTimeline,
                            stopSilenceSeconds: stopSilence,
                            maxUncoveredSeconds: Self.maxSpeculationUncoveredSeconds)
                    {
                        self.preArmSpeculativeText(
                            latest.text, takeID: takeID, screen: screenSnap.vocab)
                    }
                    continue
                }

                // Decoupled polish: hand `raw` to `SpeculativePolisher` without awaiting it inside
                // the audio feed loop so `fedEndSeconds` keeps advancing smoothly!
                speculation.recordPendingASR(
                    take: takeID, loudEnd: loudEndAtSpec, coveredEnd: actualCoveredEnd,
                    raw: raw, screenVersion: screenSnap.version, acoustic: acoustic)
                let polishKey = PolishRequestKey(
                    takeID: takeID, raw: raw, context: takeContext, screenVersion: screenSnap.version, acoustic: acoustic)
                await polisher.submitSpeculative(
                    key: polishKey, context: takeContext, screen: screenSnap.vocab
                ) { [weak self] completedKey, entry in
                    guard let self else { return }
                    self.speculation.storePolish(
                        take: takeID, loudEnd: loudEndAtSpec, coveredEnd: actualCoveredEnd,
                        raw: completedKey.raw, text: entry.output.text,
                        ms: asrElapsedMs + entry.elapsedMs, asrMs: asrElapsedMs, trace: entry.output.trace,
                        screenVersion: completedKey.screenVersion, acoustic: completedKey.acoustic)
                    let postTimeline = self.recorder.captureTimeline
                    // Pre-arm clipboard as soon as polish finishes and speech hasn't resumed (even
                    // if `Q` evidence is still completing), so key-up is a bare 0.06 ms Cmd+V!
                    if let latest = self.speculation.result(take: takeID),
                        latest.raw == completedKey.raw,
                        postTimeline.loudEndSeconds <= latest.loudEndAtSpec + 1e-6
                    {
                        self.preArmSpeculativeText(
                            entry.output.text, takeID: takeID, screen: screenSnap.vocab)
                    }
                }
            }
            // The take ended before speech was found: the recognizer hears all of it and decides.
            if isStreamingModel {
                for chunk in preRoll.finish() {
                    await transcriber.feedStreamingAudio(chunk.samples, sampleRate: chunk.sampleRate, generation: takeID)
                }
            }
            cadence.save()
        }
        recorder.setChunkHandler { mono, rate in
            continuation.yield((mono, rate))
        }
    }

    private func preArmSpeculativeText(_ text: String, takeID: UInt64, screen: ScreenVocabulary?) {
        guard FirstWordGate.containsWord(text) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // What is ready before key-up is what was said, not yet its translation.
            guard !self.liveTyper.isSessionActive, self.dictationTranslationPlan() == nil else { return }
            guard case .recording(_, handsFree: false) = self.phase,
                self.activeStreamingTakeID == takeID, let prepared = self.preparedDelivery
            else { return }
            let resolved = self.resolveDeliveryPayload(
                formatted: text, targetFocus: prepared.targetSnapshot, screen: screen)
            guard !resolved.text.isEmpty else { return }
            Inserter.preArm(
                resolved.text,
                prepared: prepared,
                config: self.config,
                pressReturn: resolved.postAction?.action.suppressesTrailingSpace ?? false,
                preformattedPasteText: resolved.pasteText)
        }
    }

    private func stopLiveStreaming(cancel: Bool) {
        if let id = activeStreamingTakeID { speculation.seal(take: id) }
        recorder.setChunkHandler(nil)
        streamingContinuation?.finish()
        streamingContinuation = nil
        if cancel {
            let previousTask = streamingFeedTask
            let capturedTranscriber = streamingTranscriber
            let capturedTakeID = activeStreamingTakeID
            streamingTakeActive = false
            activeStreamingTakeID = nil
            streamingTranscriber = nil
            if let capturedTranscriber, let capturedTakeID {
                streamingFeedTask = Task.detached(priority: .userInitiated) {
                    await previousTask?.value
                    await capturedTranscriber.cancelStreaming(generation: capturedTakeID)
                }
            } else {
                streamingFeedTask = previousTask
            }
        }
    }

    /// Adaptive VAD tail: always waits at least `minimumTail` (50 ms) so in-flight hardware
    /// audio buffers flush into `Recorder`, then polls in 5 ms steps until `adaptiveSilenceThreshold`
    /// (100 ms) of continuous silence has been observed, capped at `tail` (150 ms).
    private func waitForAdaptiveTail(
        earliest: Date, deadline: Date, liveTranscript: @escaping () -> Transcriber.Transcript?,
        completion: @escaping (Transcriber.Transcript?) -> Void
    ) {
        // A pass already running at release may finish during this wait.
        if let ready = liveTranscript() {
            completion(ready)
            return
        }
        let now = Date()
        if now >= earliest,
           Self.tailMayEndEarly(
               silence: recorder.silenceDuration, timeline: recorder.captureTimeline,
               now: ProcessInfo.processInfo.systemUptime, maxCaptureAge: maxCaptureAge)
        {
            completion(nil)
            return
        }
        let remaining = deadline.timeIntervalSince(now)
        guard remaining > 0.003 else {
            completion(nil)
            return
        }
        let untilEarliest = earliest.timeIntervalSince(now)
        let step = untilEarliest > 0.003 && !liveTyper.isSessionActive
            ? min(untilEarliest, remaining) : min(0.005, remaining)
        DispatchQueue.main.asyncAfter(deadline: .now() + step) { [weak self] in
            guard let self else { return }
            self.waitForAdaptiveTail(earliest: earliest, deadline: deadline, liveTranscript: liveTranscript, completion: completion)
        }
    }

    /// The oldest the recorder's newest buffer may be for its timeline to stand for the present.
    private var maxCaptureAge: TimeInterval { recorder.captureLatencySeconds + Self.captureStalenessSlack }

    /// Whether the tail after release may end before its deadline. `silence` counts from the
    /// last loud buffer to arrive, so a buffer that has not arrived looks the same as a speaker
    /// who stopped; only current capture can tell them apart.
    static func tailMayEndEarly(
        silence: TimeInterval?, timeline: Recorder.CaptureTimeline, now: TimeInterval, maxCaptureAge: TimeInterval
    ) -> Bool {
        guard let silence, silence >= adaptiveSilenceThreshold else { return false }
        return timeline.isCurrent(at: now, maxAge: maxCaptureAge)
    }

    private func cancelRecording() {
        handsFreeLimitWork?.cancel()
        handsFreeLimitWork = nil
        pendingHandsFreeStop = false
        take += 1
        phase = .idle
        finishCancellingRecording()
    }

    private func finishCancellingRecording() {
        sendTimer.cancel()
        liveTyper.cancel()
        liveTypingFocusSnapshot = nil
        Inserter.disarm(preparedDelivery)
        preparedDelivery = nil
        stopLiveStreaming(cancel: true)
        recorder.discard()
        hud.hide()
        refresh()
        DispatchQueue.main.async { [weak self] in
            self?.recorder.prepare()
        }
    }

    private func finishRecording() {
        let keyUpAt = Date()
        let wasHandsFree: Bool = {
            if case .recording(_, let hf) = phase { return hf }
            return false
        }()
        let silenceAtKeyUpMs = recorder.silenceDuration.map { $0 * 1000.0 }
        let captureLagMs = recorder.captureTimeline.lastBufferUptime.map {
            max(0, ProcessInfo.processInfo.systemUptime - $0) * 1000.0
        }
        let lowLatencyAudio = recorder.isLowLatencyActive
        handsFreeLimitWork?.cancel()
        handsFreeLimitWork = nil
        pendingHandsFreeStop = false
        let fallbackTranscriber = self.transcriber!
        let thisTake = self.take
        let usedStreaming = streamingTakeActive && streamingTranscriber != nil && activeStreamingTakeID != nil
        let capturedStreamTranscriber = streamingTranscriber
        let capturedStreamTakeID = activeStreamingTakeID
        let activeModelID = (usedStreaming ? capturedStreamTranscriber?.model : fallbackTranscriber.model)?.rawValue ?? state.model
        let liveSessionActive = liveTyper.isSessionActive
        // Switched on in the middle of a take that is typed as it is spoken, it waits for the next.
        let translationPlan = liveSessionActive ? nil : dictationTranslationPlan(model: fallbackTranscriber.model)
        if liveTyper.isListeningOrActive {
            // Immediately stop incremental ASR polling & cold focus re-probes so final key-up ASR gets instant actor access.
            MainActor.assumeIsolated { liveTyper.stopPolling() }
        }

        // Reuse keyDown focus snapshot when the frontmost app hasn't changed, avoiding an AX IPC
        // round-trip on the key-up critical path (especially on 0 ms speculative hits).
        let resolveTargetFocus = { [self] () -> Inserter.FocusSnapshot? in
            if let prepared = self.preparedDelivery, let snap = prepared.targetSnapshot,
                NSWorkspace.shared.frontmostApplication?.processIdentifier == snap.pid
            {
                return snap
            }
            if let liveSnap = self.liveTypingFocusSnapshot,
                NSWorkspace.shared.frontmostApplication?.processIdentifier == liveSnap.pid
            {
                return liveSnap
            }
            return Inserter.captureFocusSnapshot()
        }

        let captureLatency = lowLatencyAudio ? 0 : recorder.captureLatencySeconds
        let requiredStopSilence = Self.adaptiveSilenceThreshold + captureLatency
        let currentScreenSnap = screenVocabBox.snapshot()
        let currentFrontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let contextMatchesKeyDown = activeTakeContext == nil || activeTakeContext?.bundleIdentifier == currentFrontBundleID

        // Fast Path 1: 0 ms Instant Speculative Hit!
        // Accepts BEFORE flashing `.transcribing` HUD, logging, or tearing down audio ONLY when:
        // - sample-indexed invariant proves ASR saw every loud sample + full stop silence,
        // - screen vocabulary & frontmost app match what the polish was computed against,
        // - live "Type as you speak" is not active (which reconciles against already-typed text).
        if !liveSessionActive, translationPlan == nil, Transcriber.labSpeculate, contextMatchesKeyDown, let takeID = capturedStreamTakeID {
            let timeline = recorder.captureTimeline
            // A recorder that is behind falls through to the join below, which waits for it.
            if let spec = speculation.result(take: takeID),
                spec.screenVersion == currentScreenSnap.version,
                SpeculationBox.canDeliver(
                    spec: spec, take: takeID, timeline: timeline,
                    stopSilenceSeconds: requiredStopSilence,
                    maxUncoveredSeconds: Self.maxSpeculationUncoveredSeconds,
                    now: ProcessInfo.processInfo.systemUptime, maxCaptureAge: maxCaptureAge)
            {
                speculation.seal(take: takeID)
                deliverSpeculation(
                    spec, takeID: takeID, keyUpAt: keyUpAt, targetFocus: resolveTargetFocus(),
                    streamTranscriber: capturedStreamTranscriber, joined: false,
                    modelID: activeModelID, silenceAtKeyUpMs: silenceAtKeyUpMs,
                    captureLagMs: captureLagMs, timeline: timeline,
                    handsFree: wasHandsFree, lowLatencyAudio: lowLatencyAudio)
                return
            }
        }

        phase = .transcribing
        if config.hud { hud.show(.transcribing) }
        refresh()
        // Capture intended target app and focused element right when dictation ends so auto-send
        // never submits into a different app/chat if the user switches windows mid-transcription.
        let targetFocus = resolveTargetFocus()
        pendingTargetPID = targetFocus?.pid

        // R&D normal path (tail + flush + format) used on miss or failed join.
        let normalPath = { [self] in
            if !usedStreaming && !liveSessionActive {
                Task(priority: .userInitiated) { await fallbackTranscriber.prewarm() }
            }

            // With low-latency capture, in-flight audio is ~captureLatency, not a 1024-frame tap.
            let minimumTail = recorder.isLowLatencyActive
                ? max(0.01, recorder.captureLatencySeconds + 0.005) : Self.minimumTail
            let tailEarliest = keyUpAt.addingTimeInterval(minimumTail)
            let tailDeadline = keyUpAt.addingTimeInterval(Self.tail)
            // Reuse a complete ASR pass even if polish is still running. The existing
            // finalizer joins that exact polish key (or takes its cached result) and
            // computes the same focus-safe live suffix patch as a full decode.
            let liveTranscript = { [self] () -> Transcriber.Transcript? in
                let timeline = recorder.captureTimeline
                guard liveSessionActive, contextMatchesKeyDown, let id = capturedStreamTakeID,
                      timeline.isCurrent(at: ProcessInfo.processInfo.systemUptime, maxAge: maxCaptureAge),
                      let transcript = speculation.coveredTranscript(
                        take: id, timeline: timeline, screenVersion: screenVocabBox.snapshot().version,
                        stopSilenceSeconds: requiredStopSilence, maxUncoveredSeconds: Self.maxSpeculationUncoveredSeconds),
                      currentFrontBundleID == NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                else { return nil }
                return transcript
            }
            if let id = capturedStreamTakeID, liveSessionActive || translationPlan != nil { speculation.seal(take: id) }
            waitForAdaptiveTail(earliest: tailEarliest, deadline: tailDeadline, liveTranscript: liveTranscript) { [self] reusable in
                if self.config.paused || self.take != thisTake {
                    self.liveTyper.cancel()
                    self.liveTypingFocusSnapshot = nil
                    Inserter.disarm(self.preparedDelivery)
                    self.preparedDelivery = nil
                    self.stopLiveStreaming(cancel: true)
                    self.recorder.discard()
                    self.phase = .idle
                    self.hud.hide()
                    self.refresh()
                    return
                }
                let tailMs = max(0, Date().timeIntervalSince(keyUpAt) * 1000.0)

                let feedTask = self.streamingFeedTask
                self.streamingFeedTask = nil
                self.streamingTakeActive = false
                self.activeStreamingTakeID = nil
                self.streamingTranscriber = nil
                self.stopLiveStreaming(cancel: false)

                let rawSegments = recorder.stopRaw()
                playSound(.release)
                if !usedStreaming, loadTask == nil { loadModel() }
                let loadTask = usedStreaming ? nil : self.loadTask
                // Whatever vocabulary is ready now; a take never waits for the screen to be read.
                let screen = screenVocabulary
                // Taken before the line below bumps the version, or the key could never match the
                // polish made during the take and every one of them would be done again.
                let finalScreenSnap = screenVocabBox.snapshot()
                screenVocabulary = nil

                let shouldFormat = self.config.format
                let shouldPolish = self.config.localPolish
                let shouldITN = self.config.enableITN
                let learned = self.learnedRules
                Task { @MainActor in
                    do {
                        let transcript: Transcriber.Transcript
                        let audioSeconds: Double
                        let started: Date
                        let asrMs: Double
                        var moodAudioSamples: [Float]? = nil
                        var clipAudio = DictationAudioStore.Audio.segments(rawSegments)
                        if let reusable {
                            started = Date()
                            transcript = reusable
                            audioSeconds = rawSegments.reduce(0.0) { $0 + Double($1.samples.count) / $1.sampleRate }
                            asrMs = 0
                            if let stream = capturedStreamTranscriber, let id = capturedStreamTakeID {
                                self.streamingFeedTask = Task.detached(priority: .utility) {
                                    await feedTask?.value
                                    await stream.cancelStreaming(generation: id)
                                }
                            }
                        } else if usedStreaming, let streamTranscriber = capturedStreamTranscriber,
                            let streamTakeID = capturedStreamTakeID
                        {
                            // Drain final in-flight live audio chunk, then flush only the trailing audio.
                            await feedTask?.value
                            started = Date()
                            audioSeconds = rawSegments.reduce(0.0) { $0 + Double($1.samples.count) / $1.sampleRate }
                            transcript = try await streamTranscriber.finishStreaming(generation: streamTakeID)
                            asrMs = max(0, Date().timeIntervalSince(started) * 1000.0)
                        } else {
                            let samples = await Task.detached(priority: .userInitiated) {
                                Recorder.resample(rawSegments)
                            }.value
                            audioSeconds = Double(samples.count) / Recorder.targetSampleRate
                            if MeetingEmotionAnalyzer.isModelCached && audioSeconds >= 0.8 {
                                moodAudioSamples = samples
                            }
                            clipAudio = .samples16k(samples)
                            try await loadTask?.value
                            started = Date()
                            transcript = try await fallbackTranscriber.transcribe(
                                SpeechOnset.trimmingLead(samples), plan: screen?.plan, names: self.dictationNames,
                                takeOptions: translationPlan?.recognition)
                            asrMs = max(0, Date().timeIntervalSince(started) * 1000.0)
                        }
                        // Abort delivery if the user paused Yap or started a newer take while transcribing.
                        guard !self.config.paused, self.take == thisTake else {
                            self.liveTyper.cancel()
                            self.liveTypingFocusSnapshot = nil
                            Inserter.disarm(self.preparedDelivery)
                            self.preparedDelivery = nil
                            self.phase = .idle
                            self.hud.hide()
                            self.refresh()
                            return
                        }
                        let raw = transcript.text
                        // Decide Markdown inline-code eligibility against the actual delivery app, not a stale start app.
                        let frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                        let wantsInlineCode = ScreenContext.supportsInlineCode(bundleIdentifier: frontBundleID)
                        // Run formatting, neural inference, and optional local AI polish through the
                        // shared single-flight `SpeculativePolisher`: if speculation already computed
                        // or is computing this exact `(raw, context)` key, reuses it in 0 ms!
                        let formatStart = Date()
                        let acoustic = transcript.acoustic
                        // A voice command is something the user said. What a model translated is not.
                        let activeVoiceCommands = self.config.voiceCommandsEnabled && !transcript.isTranslated
                            ? self.config.voiceCommands : []
                        let finalTakeID = capturedStreamTakeID ?? (self.streamingTakeID &+ 1)
                        let finalContext = TakePolishContext(
                            take: thisTake,
                            format: shouldFormat,
                            localPolish: shouldPolish,
                            enableITN: shouldITN,
                            bundleIdentifier: frontBundleID,
                            inlineCode: wantsInlineCode,
                            learned: learned,
                            learnedVersion: self.learnedRulesVersion,
                            voiceCommands: activeVoiceCommands)
                        let finalKey = PolishRequestKey(
                            takeID: finalTakeID, raw: raw, context: finalContext,
                            screenVersion: finalScreenSnap.version, acoustic: acoustic)
                        let polisher = self.polisher
                        let sendBundleID = targetFocus?.bundleID ?? frontBundleID
                        let suppressLivePostActions = liveSessionActive && self.liveTyper.isSessionActive
                            && (self.liveTyper.everLeftLive || self.liveTyper.state != .live)
                        let willPressReturn = SpeculativePolisher.willPressReturnBeforePolish(
                            raw: raw,
                            format: shouldFormat,
                            voiceCommands: activeVoiceCommands,
                            autoSendsReturn: self.config.sendsReturn(in: sendBundleID),
                            suppressPostActions: suppressLivePostActions)
                        let polishDeadlineMs = SpeculativePolisher.polishKeyUpDeadlineMs(willPressReturn: willPressReturn)
                        let resolution = await polisher.resolveFinalWithDeadline(
                            key: finalKey, context: finalContext, screen: screen,
                            deadlineMs: polishDeadlineMs)
                        let entry = resolution.deliveredEntry
                        if case .deadlineFallback = resolution {
                            Log.info("polish: missed \(polishDeadlineMs) ms deadline → delivering formatted text once")
                        }
                        let output = entry.output
                        var translation: DictationTranslation?
                        if let translationPlan {
                            translation = await DictationTranslator.finish(
                                output.text, plan: translationPlan.after(isTranslated: transcript.isTranslated),
                                voiceCommands: activeVoiceCommands)
                        }
                        if transcript.isTranslated && (!DictationTranslator.isMacOpen() || translation?.isTranslated != true) {
                            self.liveTyper.cancel()
                            self.liveTypingFocusSnapshot = nil
                            Inserter.disarm(self.preparedDelivery)
                            self.preparedDelivery = nil
                            self.phase = .idle
                            self.hud.hide()
                            self.refresh()
                            return
                        }
                        if !DictationTranslator.isMacOpen(), translation?.isTranslated == true {
                            translation = nil
                        }
                        let text = translation?.text ?? output.text
                        let formatMs = max(0, Date().timeIntervalSince(formatStart) * 1000.0)
                        guard !self.config.paused, self.take == thisTake else {
                            self.liveTyper.cancel()
                            self.liveTypingFocusSnapshot = nil
                            Inserter.disarm(self.preparedDelivery)
                            self.preparedDelivery = nil
                            self.phase = .idle
                            self.hud.hide()
                            self.refresh()
                            return
                        }
                        let elapsed = Self.milliseconds(since: started)
                        if transcript.checkedVocabulary {
                            Log.info("vocabulary: checked the audio, fixed \(transcript.fixes) word(s)")
                        }
                        var telemetry = HistoryTelemetry(
                            model: activeModelID,
                            path: reusable != nil ? "live_speculative" :
                                (liveSessionActive ? "live_typing" : (usedStreaming ? "streaming" : "offline")),
                            tailMs: tailMs,
                            asrMs: asrMs,
                            formatMs: formatMs,
                            silenceAtKeyUpMs: silenceAtKeyUpMs,
                            captureLagMs: captureLagMs,
                            handsFree: wasHandsFree,
                            lowLatencyAudio: lowLatencyAudio)
                        telemetry.translation = translation?.historyTag

                        var preDeliveredLive: PreDeliveredLive? = nil
                        if liveSessionActive && self.liveTyper.isSessionActive {
                            let suppressBeforeFinalize = self.liveTyper.everLeftLive || self.liveTyper.state != .live
                            let resolvedLive = self.resolveDeliveryPayload(
                                formatted: text,
                                targetFocus: targetFocus,
                                screen: screen ?? self.screenVocabulary,
                                suppressPostActions: suppressBeforeFinalize
                            )
                            if resolvedLive.text.isEmpty {
                                // A misrecognized early partial must never be submitted as
                                // the body of a standalone voice command.
                                if self.liveTyper.didEmitText, resolvedLive.matchedRule != nil {
                                    self.liveTyper.cancel()
                                    self.liveTypingFocusSnapshot = nil
                                    self.hud.flash(symbol: "exclamationmark.triangle", "Check the typed text before running the command")
                                    self.phase = .idle
                                    self.refresh()
                                    self.recorder.prepare()
                                    return
                                }
                                self.liveTyper.cancel()
                            } else {
                                let outcome = await self.liveTyper.finalizeOnKeyUp(
                                    finalText: resolvedLive.text,
                                    finalPasteText: resolvedLive.pasteText,
                                    autoCopyWhenNoField: self.config.autoCopyWhenNoField
                                )
                                switch outcome {
                                case .fallthroughToInserter:
                                    preDeliveredLive = nil
                                case .liveFinalized(let allowPostActions):
                                    var didRunAction = false
                                    if !self.returnDuringTake, allowPostActions, !suppressBeforeFinalize, let action = resolvedLive.postAction {
                                        didRunAction = Inserter.performAction(action, expectedFocus: targetFocus)
                                    }
                                    preDeliveredLive = PreDeliveredLive(
                                        delivery: .liveTyped,
                                        sent: didRunAction,
                                        suppressPostActions: !allowPostActions || suppressBeforeFinalize,
                                        parked: nil,
                                        detachedToast: nil
                                    )
                                case .parked(let originAppName, let originBundleID, let bufferedWordCount, let fullText, let autoCopiedFullText):
                                    preDeliveredLive = PreDeliveredLive(
                                        delivery: .parked,
                                        sent: false,
                                        suppressPostActions: true,
                                        parked: PreDeliveredLive.ParkedPayload(
                                            originAppName: originAppName,
                                            originBundleID: originBundleID,
                                            bufferedWordCount: bufferedWordCount,
                                            fullText: fullText,
                                            autoCopiedFullText: autoCopiedFullText
                                        ),
                                        detachedToast: nil
                                    )
                                case .detachedCopied(let payload):
                                    preDeliveredLive = PreDeliveredLive(
                                        delivery: .copied,
                                        sent: false,
                                        suppressPostActions: true,
                                        parked: nil,
                                        detachedToast: payload
                                    )
                                }
                            }
                        } else if self.liveTyper.isListeningOrActive {
                            // Unproven focus stayed in `.listening` (0 keys sent) -> clear and fall through to Inserter.
                            self.liveTyper.cancel()
                        }
                        self.liveTypingFocusSnapshot = nil

                        self.deliver(
                            text, raw: raw, audioSeconds: audioSeconds, transcribeMs: elapsed,
                            keyUpAt: keyUpAt, targetFocus: targetFocus, telemetry: telemetry, trace: output.trace,
                            screen: screen, audioForMood: moodAudioSamples,
                            rawSegmentsForMood: moodAudioSamples == nil && audioSeconds >= 0.8 &&
                                MeetingEmotionAnalyzer.isModelCached ? rawSegments : nil,
                            clipAudio: { [clipAudio] in clipAudio },
                            preDelivered: preDeliveredLive, translation: translation)
                    } catch is CancellationError {
                        self.liveTyper.cancel()
                        self.liveTypingFocusSnapshot = nil
                        Log.info("transcription cancelled")
                    } catch {
                        self.liveTyper.cancel()
                        self.liveTypingFocusSnapshot = nil
                        Log.info("transcription failed: \(error.localizedDescription)")
                        self.hud.flash(symbol: "exclamationmark.triangle.fill", "Couldn’t transcribe")
                    }
                    self.phase = .idle
                    self.refresh()
                    // Only now, with the text delivered, spend main-thread time on the next take.
                    self.recorder.prepare()
                }
            }
        }
        if !liveSessionActive, translationPlan == nil, Transcriber.labSpeculate, contextMatchesKeyDown, let takeID = capturedStreamTakeID {
            let timeline = recorder.captureTimeline
            // Fast Path 2: Fine-grained join / evidence wait.
            // If an ASR+polish pass is already in flight OR already finished waiting only for the
            // remaining `Q - S` ms of quiet evidence (e.g. user released at 60 ms silence while
            // speculation started at 40 ms), wait finely (2 ms steps) instead of falling through
            // to `normalPath`'s full tail + re-flush! Abort immediately if `loudEnd` advances.
            // A long offline take is read once per pause, so its result is never fresh enough to join.
            if timeline.heard, timeline.noiseFloorReady,
                usedStreaming || timeline.totalSeconds <= Self.offlineSpeculateMaxSeconds,
                let anchorLoudEnd = speculation.joinableLoudEnd(take: takeID, timeline: timeline)
            {
                let joinTimeout: TimeInterval = config.localPolish ? 0.22 : 0.12
                Task { @MainActor [self] in
                    let deadline = ProcessInfo.processInfo.systemUptime + joinTimeout
                    while ProcessInfo.processInfo.systemUptime < deadline {
                        guard !self.config.paused, self.take == thisTake else {
                            self.speculation.seal(take: takeID)
                            return
                        }
                        let curTimeline = self.recorder.captureTimeline
                        // Speech resumed after key-up -> abort join immediately and run full normalPath.
                        if curTimeline.loudEndSeconds > anchorLoudEnd + 1e-6 {
                            self.speculation.seal(take: takeID)
                            normalPath()
                            return
                        }
                        let screenVer = self.screenVocabBox.snapshot().version
                        if let spec = self.speculation.result(take: takeID),
                            spec.screenVersion == screenVer,
                            SpeculationBox.canDeliver(
                                spec: spec, take: takeID, timeline: curTimeline,
                                stopSilenceSeconds: requiredStopSilence,
                                maxUncoveredSeconds: Self.maxSpeculationUncoveredSeconds,
                                now: ProcessInfo.processInfo.systemUptime, maxCaptureAge: self.maxCaptureAge)
                        {
                            self.speculation.seal(take: takeID)
                            self.deliverSpeculation(
                                spec, takeID: takeID, keyUpAt: keyUpAt, targetFocus: targetFocus,
                                streamTranscriber: capturedStreamTranscriber, joined: true,
                                modelID: activeModelID, silenceAtKeyUpMs: silenceAtKeyUpMs,
                                captureLagMs: captureLagMs, timeline: curTimeline,
                                handsFree: wasHandsFree, lowLatencyAudio: lowLatencyAudio)
                            return
                        }
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                    self.speculation.seal(take: takeID)
                    normalPath()
                }
                return
            }
            speculation.seal(take: takeID)
        }
        normalPath()
    }

    /// R&D: paste a speculative result at key-up FIRST, then tear down audio, log, & retire the stream
    /// so synchronous `AVAudioEngine.stop()`, `Log.info`, and mood snapshots NEVER delay `Cmd+V`.
    private func deliverSpeculation(
        _ spec: SpeculationBox.Result, takeID: UInt64, keyUpAt: Date, targetFocus: Inserter.FocusSnapshot?,
        streamTranscriber: Transcriber?, joined: Bool, modelID: String,
        silenceAtKeyUpMs: Double?, captureLagMs: Double?, timeline: Recorder.CaptureTimeline,
        handsFree: Bool, lowLatencyAudio: Bool
    ) {
        if liveTyper.isListeningOrActive {
            liveTyper.cancel()
        }
        liveTypingFocusSnapshot = nil
        let audioSeconds = recorder.recordedSeconds
        let capturedScreen = screenVocabulary
        screenVocabulary = nil
        let telemetry = SpeculationBox.telemetry(
            for: spec, timeline: timeline, joined: joined, model: modelID,
            silenceAtKeyUpMs: silenceAtKeyUpMs, captureLagMs: captureLagMs,
            handsFree: handsFree, lowLatencyAudio: lowLatencyAudio)
        let shouldTagMood = MeetingEmotionAnalyzer.isModelCached && audioSeconds >= 0.8
        deliver(
            spec.text, raw: spec.raw, audioSeconds: audioSeconds, transcribeMs: 0,
            keyUpAt: keyUpAt, targetFocus: targetFocus, telemetry: telemetry, trace: spec.trace,
            screen: capturedScreen,
            lazyRawSegmentsForMood: shouldTagMood ? { [weak self] in self?.recorder.snapshotRaw().segments } : nil,
            // Read before `discard()` below; the snapshot shares the recorder's buffers, no copy.
            clipAudio: { [weak self] in (self?.recorder.snapshotRaw().segments).map { .segments($0) } })

        // Log, tear down capture, and retire the live stream strictly AFTER Cmd+V has been posted!
        let readyMs = Self.milliseconds(since: keyUpAt)
        Log.info("speculative \(joined ? "join" : "hit"): text ready \(readyMs) ms after key-up (speculated in \(spec.ms) ms)")
        let feedTask = streamingFeedTask
        streamingTakeActive = false
        activeStreamingTakeID = nil
        streamingTranscriber = nil
        stopLiveStreaming(cancel: false)
        recorder.discard()
        streamingFeedTask = Task.detached(priority: .utility) {
            await feedTask?.value
            await streamTranscriber?.cancelStreaming(generation: takeID)
        }
        playSound(.release)
        phase = .idle
        refresh()
        DispatchQueue.main.async { [weak self] in self?.recorder.prepare() }
    }

    private struct PreDeliveredLive {
        struct ParkedPayload {
            let originAppName: String
            let originBundleID: String?
            let bufferedWordCount: Int
            let fullText: String
            let autoCopiedFullText: Bool
        }

        let delivery: Inserter.Delivery
        let sent: Bool
        let suppressPostActions: Bool
        let parked: ParkedPayload?
        let detachedToast: SmartClipboardPayload?
    }

    private func resolveDeliveryPayload(
        formatted: String,
        targetFocus: Inserter.FocusSnapshot?,
        screen: ScreenVocabulary?,
        suppressPostActions: Bool = false,
        voiceCommand: TakeVoiceCommand = .inText
    ) -> (text: String, pasteText: String, postAction: PostPasteAction?, matchedRule: VoiceCommandRule?) {
        let app = NSWorkspace.shared.frontmostApplication
        let sendBundleID = targetFocus?.bundleID ?? app?.bundleIdentifier

        // 1) Check configurable trailing voice commands (e.g. "send message" → Return).
        //    NEVER fire voice commands or auto-send after Live Typing entered Held, Parked, or Detached.
        let (body, matchedRule) = voiceCommand.split(
            formatted, rules: config.voiceCommandsEnabled ? config.voiceCommands : [], isSuppressed: suppressPostActions)
        let replaced = body.isEmpty ? "" : applyReplacements(to: body)

        // A `.hook` rule presses no keys: it fires `voice.command` after delivery instead.
        let voiceAction = matchedRule.flatMap {
            $0.action == .hook ? nil : PostPasteAction(action: $0.action, shortcut: $0.shortcut, phrase: $0.phrase)
        }
        let effectiveAction: PostPasteAction? = suppressPostActions
            ? nil
            : (voiceAction ?? (config.sendsReturn(in: sendBundleID) ? .pressReturn : nil))
        let suppressesTrailing = effectiveAction?.action.suppressesTrailingSpace ?? false

        guard !replaced.isEmpty else {
            return ("", "", effectiveAction, matchedRule)
        }

        // 2) Fit dictated text into the surrounding sentence when cursor context was captured for
        //    this take and focus is still in the same app.
        let activeContext: InsertionContext? = {
            guard config.format,
                  let captured = capturedInsertionContext,
                  captured.take == self.take,
                  let frontPID = app?.processIdentifier,
                  captured.pid == frontPID
            else { return nil }
            return captured.context
        }()

        if config.format {
            let plan = Formatter.fitIntoContext(
                replaced,
                context: activeContext,
                screen: screen,
                trailingSpace: config.trailingSpace,
                pressReturn: suppressesTrailing)
            return (plan.text, plan.pasteText, effectiveAction, matchedRule)
        }
        let paste = (config.trailingSpace && !suppressesTrailing) ? replaced + " " : replaced
        return (replaced, paste, effectiveAction, matchedRule)
    }

    private func deliver(
        _ formatted: String, raw: String, audioSeconds: Double, transcribeMs: Int, keyUpAt: Date,
        targetFocus: Inserter.FocusSnapshot?, telemetry: HistoryTelemetry, trace: DictationTrace = .none,
        screen: ScreenVocabulary? = nil, audioForMood: [Float]? = nil,
        rawSegmentsForMood: [(samples: [Float], sampleRate: Double)]? = nil,
        lazyRawSegmentsForMood: (() -> [(samples: [Float], sampleRate: Double)]?)? = nil,
        clipAudio: (() -> DictationAudioStore.Audio?)? = nil,
        preDelivered: PreDeliveredLive? = nil, translation: DictationTranslation? = nil
    ) {
        // Return commits whatever was on screen. Never target a fresh composer, even
        // if its PID, AX element, and caret all still match the old one.
        let preDelivered = returnDuringTake
            ? PreDeliveredLive(delivery: .notInserted, sent: false, suppressPostActions: true,
                               parked: nil, detachedToast: nil)
            : preDelivered
        let resolved = resolveDeliveryPayload(
            formatted: formatted,
            targetFocus: targetFocus,
            screen: screen ?? screenVocabulary,
            suppressPostActions: preDelivered?.suppressPostActions ?? false,
            voiceCommand: translation.map { .decided($0.voiceCommand) } ?? .inText
        )
        let text = resolved.text
        let pasteText = resolved.pasteText
        let postAction = resolved.postAction
        let matchedRule = resolved.matchedRule
        let prepared = preparedDelivery
        preparedDelivery = nil
        capturedInsertionContext = nil

        // A hook phrase said on its own: nothing to paste, just hand it to the hook.
        if text.isEmpty, let matchedRule, matchedRule.action == .hook {
            Inserter.disarm(prepared)
            emitVoiceCommand(
                rule: matchedRule, remainingText: "",
                appBundleID: targetFocus?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                delivered: false)
            if config.hud {
                hud.flash(symbol: matchedRule.action.hudSymbol, matchedRule.action.hudTitle, detail: matchedRule.phrase, for: 1.5)
            }
            return
        }

        // Standalone voice command (e.g. user only said "send message" or "undo that"):
        // execute the action directly without pasting empty text.
        if text.isEmpty, let matchedRule, let postAction {
            Inserter.disarm(prepared)
            let ran = Inserter.performAction(postAction, expectedFocus: targetFocus)
            Log.info("voice command \"\(matchedRule.phrase)\" → \(matchedRule.action.rawValue) (\(ran ? "ok" : "suppressed"))")
            if config.hud {
                hud.flash(
                    symbol: matchedRule.action.hudSymbol,
                    ran ? matchedRule.action.hudTitle : "Couldn’t run command",
                    detail: matchedRule.phrase,
                    for: 1.5)
            }
            return
        }

        guard !text.isEmpty else {
            Inserter.disarm(prepared)
            let keyUpMs = Self.milliseconds(since: keyUpAt)
            Log.info(String(format: "no speech in %.1f s of audio (%d ms, %d ms from key-up)", audioSeconds, transcribeMs, keyUpMs))
            hud.flash(symbol: "waveform.slash", "Didn’t catch that")
            return
        }

        let app = NSWorkspace.shared.frontmostApplication
        let sendBundleID = targetFocus?.bundleID ?? app?.bundleIdentifier
        let deliveryTake = self.take
        let insertStart = CFAbsoluteTimeGetCurrent()
        let result: (delivery: Inserter.Delivery, sent: Bool)
        if let preDelivered {
            Inserter.disarm(prepared)
            result = (preDelivered.delivery, preDelivered.sent)
        } else {
            result = Inserter.deliver(
                text,
                config: config,
                postPasteAction: postAction,
                preformattedPasteText: pasteText,
                targetSnapshot: targetFocus,
                prepared: prepared
            ) { [weak self] resolvedDelivery in
                guard let self else { return }
                if self.pendingDeliveryProbeTake == deliveryTake {
                    self.pendingDeliveryProbeTake = nil
                }
                Log.info("delivery probe resolved → \(resolvedDelivery.rawValue)")
                if self.take == deliveryTake {
                    self.sendTimer.deliveryResolved(landed: resolvedDelivery != .copied && resolvedDelivery != .notInserted)
                }
                guard self.take == deliveryTake, self.phase.isIdle else { return }
                switch resolvedDelivery {
                case .copied:
                    if self.config.hud {
                        self.hud.flash(symbol: "doc.on.clipboard.fill", "Copied", detail: "⌘V to paste", for: 2.2)
                    }
                case .notInserted:
                    if self.config.hud {
                        self.hud.showCopyPrompt(text: text)
                    }
                case .pasted, .pastedAndCopied, .probing, .liveTyped, .parked:
                    self.hideHUD(noting: translation)
                    if postAction == nil, translation?.isTranslated != true {
                        self.startEditWatch(text: text, trace: trace, targetFocus: targetFocus)
                    }
                }
            }
        }
        let insertMs = max(0, (CFAbsoluteTimeGetCurrent() - insertStart) * 1000.0)
        let keyUpTotalMs = max(0, Date().timeIntervalSince(keyUpAt) * 1000.0)
        let delivery = result.delivery
        let sent = result.sent
        let landing: DictationSendTimer.Landing
        switch delivery {
        case .pasted, .pastedAndCopied, .liveTyped: landing = .landed
        case .probing: landing = .unconfirmed
        case .copied, .notInserted, .parked: landing = .notInserted
        }
        sendTimer.delivered(
            text, landing: landing, pid: targetFocus?.pid ?? app?.processIdentifier, bundleID: sendBundleID,
            action: sent ? postAction : nil)
        Log.info(
            String(
                format: "%d chars from %.1f s of audio in %d ms (%.1f ms from key-up, insert %.1f ms, %@) → %@%@",
                text.count, audioSeconds, transcribeMs, keyUpTotalMs, insertMs,
                telemetry.path ?? "unknown", delivery.rawValue, sent ? ", sent" : ""))
        var enriched = telemetry
        enriched.keyUpMs = keyUpTotalMs
        enriched.insertMs = insertMs
        enriched.appBundleID = sendBundleID
        enriched.sent = sent
        // Without the edit watch nobody would notice a word that came out wrong.
        if config.learnFromEdits, translation?.isTranslated != true { benchVocabulary.noteDelivered(text) }
        // The text is already pasted; the clip is only named here and encoded in the background.
        // Under Ambient's Privacy Mute, or with Ambient encrypted, no plain audio is kept.
        let historyTimestamp = History.record(
            keepsHistory: config.history,
            text: text, raw: raw, audioSeconds: audioSeconds, transcribeMs: Double(transcribeMs),
            delivery: delivery.rawValue, telemetry: enriched, rawBeforePolish: trace.polishedFrom,
            audio: keepsDictationClips ? clipAudio : nil)
        // Tag dictation mood & optional Voice ID speaker verification asynchronously off the hot path.
        // `dictation.analyzed` fires from the same detached task, after the tags land.
        let analyzedHook = hookEngine.wantsEvent(.dictationAnalyzed, historyEnabled: config.history)
        let resolvedRawSegmentsForMood = (historyTimestamp != nil || analyzedHook)
            ? (rawSegmentsForMood ?? lazyRawSegmentsForMood?())
            : nil
        if historyTimestamp != nil || analyzedHook,
           audioForMood != nil || resolvedRawSegmentsForMood != nil
        {
            let entryAt = historyTimestamp
            let preResampled = audioForMood
            let rawSegs = resolvedRawSegmentsForMood
            let entryText = text
            let hasSenseVoice = MeetingEmotionAnalyzer.isModelCached
            let engine = hookEngine
            let analyzedApp = sendBundleID
            Task.detached(priority: .utility) { [weak self] in
                let samples = preResampled ?? rawSegs.map { Recorder.resample($0) } ?? []
                guard !samples.isEmpty else { return }
                let moodTag = hasSenseVoice ? await MeetingEmotionAnalyzer.shared.classifyClip(samples) : nil
                let speakerCheck = await DictationSpeakerVerifier.shared.verify(samples16k: samples)
                if let entryAt, moodTag != nil || speakerCheck != nil {
                    History.updateTags(
                        at: entryAt,
                        text: entryText,
                        emotion: moodTag?.emotion.rawValue,
                        score: moodTag.map { Double($0.score) },
                        speaker: speakerCheck?.speakerName,
                        isYou: speakerCheck?.isYou
                    )
                    await MainActor.run { [weak self] in
                        if self?.windowController?.isVisible == true {
                            self?.store?.reloadHistory()
                        }
                    }
                }
                if analyzedHook {
                    engine.emit(
                        .dictationAnalyzed(
                            historyAt: entryAt, text: entryText, appBundleID: analyzedApp,
                            emotion: moodTag?.emotion.rawValue, emotionScore: moodTag.map { Double($0.score) },
                            isYou: speakerCheck?.isYou,
                            otherSpeaker: speakerCheck?.isYou == false ? speakerCheck?.speakerName : nil, sent: sent))
                }
            }
        }
        // A closed window re-reads the history when it opens, so a take never pays for it.
        if windowController?.isVisible == true {
            store?.lastDictation = LastDictation(text: text, at: Date())
            if config.history { store?.reloadHistory() }
        }
        // Check Home B. Horizon daily cover evolution after dictation lands (strictly when idle).
        scheduleHomeDayCoverCheck()
        switch delivery {
        case .copied:
            pendingDeliveryProbeTake = nil
            if config.hud {
                let toastTitle = preDelivered?.detachedToast?.toastTitle ?? "Copied"
                let toastDetail = preDelivered?.detachedToast?.toastDetail ?? "⌘V to paste"
                hud.flash(symbol: "doc.on.clipboard.fill", toastTitle, detail: toastDetail, for: 2.2)
            }
        case .notInserted:
            pendingDeliveryProbeTake = nil
            if config.hud {
                hud.showCopyPrompt(text: text)
            }
        case .probing:
            pendingDeliveryProbeTake = deliveryTake
        case .parked:
            pendingDeliveryProbeTake = nil
            if config.hud, let parked = preDelivered?.parked {
                hud.showParked(
                    originAppName: parked.originAppName,
                    originBundleID: parked.originBundleID,
                    bufferedWords: parked.bufferedWordCount,
                    fullText: parked.fullText,
                    showCopyAllButton: !parked.autoCopiedFullText
                )
            }
        case .liveTyped:
            pendingDeliveryProbeTake = nil
            if config.hud {
                hud.showLanded()
            } else {
                hud.hide()
            }
            if !sent { startEditWatch(text: text, trace: trace, targetFocus: targetFocus) }
        case .pasted, .pastedAndCopied:
            pendingDeliveryProbeTake = nil
            hideHUD(noting: translation)
            // A word changed in a translation is a better translation, not one that was misheard.
            if !sent, translation?.isTranslated != true { startEditWatch(text: text, trace: trace, targetFocus: targetFocus) }
        }
        noteLearnedRulesApplied(trace.learned.appliedRuleIDs)
        if let matchedRule, matchedRule.action == .hook {
            emitVoiceCommand(
                rule: matchedRule, remainingText: text, appBundleID: sendBundleID,
                delivered: delivery == .pasted || delivery == .pastedAndCopied || delivery == .probing || delivery == .liveTyped)
        }
        // One cached Bool on the hot path; the payload is built off-main after the paste.
        if hookEngine.hasApprovedDictationHooks {
            let engine = hookEngine
            let deliveryName = delivery.rawValue
            DispatchQueue.global(qos: .utility).async {
                engine.emit(
                    .dictationCompleted(
                        text: text, appBundleID: sendBundleID, delivery: deliveryName, audioSeconds: audioSeconds,
                        sent: sent))
            }
        }
    }

    /// The take is in. The pill goes, or says for a moment what was done to the words.
    private func hideHUD(noting translation: DictationTranslation?) {
        guard config.hud, let notice = translation?.notice else {
            hud.hide()
            return
        }
        hud.flash(symbol: notice.symbol, notice.title, detail: notice.detail, for: notice.detail == nil ? 1.2 : 2.6)
    }

    /// How a take is to be translated, as the settings are now. Nil when it is not, or when the Mac is locked.
    private func dictationTranslationPlan(model: ModelID? = nil) -> DictationTranslationPlan? {
        guard DictationTranslator.isMacOpen() else { return nil }
        return DictationTranslationPlan.make(
            enabled: config.dictationTranslateEnabled, source: config.dictationTranslateSource,
            target: config.dictationTranslateTarget, model: model ?? transcriber?.model ?? .fluidPro)
    }

    /// `voice.command`: built and emitted off the main thread, after the paste.
    private func emitVoiceCommand(rule: VoiceCommandRule, remainingText: String, appBundleID: String?, delivered: Bool) {
        guard hookEngine.wantsEvent(.voiceCommand, historyEnabled: config.history) else {
            Log.info("voice command \"\(rule.phrase)\" → hook (no approved hook listens)")
            return
        }
        let engine = hookEngine
        DispatchQueue.global(qos: .utility).async {
            engine.emit(.voiceCommand(rule: rule, remainingText: remainingText, appBundleID: appBundleID, delivered: delivered))
        }
    }

    // MARK: - Edit learning

    private func setupLearned() {
        let before = learnedStore
        learnedStore.prune()
        if learnedStore != before { learnedPersistence.schedule(learnedStore) }
        learnedRules = LearnedRules(entries: learnedStore.entries)
    }

    /// Saves `learned.json` off the main thread, rebuilds the rule snapshot used by the next take, and updates
    /// Settings. Vocabulary is prepared fresh at every take, so the next take listens for new terms.
    private func learnedDidChange() {
        learnedPersistence.schedule(learnedStore)
        let hadVocabulary = wantsVocabulary
        learnedRules = LearnedRules(entries: learnedStore.entries)
        if !hadVocabulary && wantsVocabulary { loadVocabularySupport() }
        store?.learned = learnedStore.visibleEntries
    }

    private func startEditWatch(text: String, trace: DictationTrace, targetFocus: Inserter.FocusSnapshot?) {
        guard config.learnFromEdits else { return }
        let front = NSWorkspace.shared.frontmostApplication
        guard let pid = targetFocus?.pid ?? front?.processIdentifier,
            let bundleID = targetFocus?.bundleID ?? front?.bundleIdentifier,
            bundleID != Bundle.main.bundleIdentifier,
            !MakimaControlPrivacy.isPasswordManager(bundleID: bundleID),
            // Void from the first lock on, so an edit watched before it is never learned after it.
            let permit = learningGate.permit()
        else { return }
        // The element captured at key-up, when its app is still the one in front.
        let element = front?.processIdentifier == targetFocus?.pid ? targetFocus?.element : nil
        let request = EditWatchRequest(
            pastedText: text, rawBeforePolish: trace.rawBeforePolish, applied: trace.learned.applied,
            watched: trace.learned.observed, pid: pid, bundleID: bundleID, element: element, mayLearn: { permit.isValid },
            onCommitted: { [editLearning] dictated, committed in
                editLearning.learn(dictated: dictated, committed: committed, bundleID: bundleID, permit: permit)
            })
        editObserver.beginWatching(request) { [weak self] result in
            self?.handleEditResult(result, permit: permit)
        }
    }

    private func noteLearnedRulesApplied(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        learnedStore.recordApplied(ids: ids)
        learnedPersistence.schedule(learnedStore)
    }

    private func handleEditResult(_ result: EditWatchResult, permit: DictationLearningPermit) {
        guard config.learnFromEdits else { return }
        let outcome = result.outcome
        let userVocabulary = Set(config.vocabulary.map { $0.lowercased() })
        guard let record = LearnedEditRecord.apply(
            result, to: &learnedStore, userVocabulary: userVocabulary, permit: permit)
        else {
            Log.info("edit-learn: dropped (locked)")
            return
        }
        for correction in outcome.corrections {
            benchVocabulary.noteCorrection(wrong: correction.wrong, right: correction.right)
        }
        let (promoted, pendingEntries) = (record.promoted, record.pending)
        learnedDidChange()
        Log.info(
            "edit-learn: promoted=\(promoted.count) pending=\(pendingEntries.count) demoted=\(record.demoted) "
                + "keeps=\(outcome.keeps.count) reverts=\(outcome.reverts.count)")
        if let first = promoted.first {
            store?.hasUnseenLearned = true
            // Only once the watch has finished, and never over a take in progress.
            if config.hud, phase.isIdle, !speaker.isSpeaking {
                let detail = promoted.count == 1
                    ? "\(first.heard) → \(first.intended)"
                    : "\(first.heard) → \(first.intended) (+\(promoted.count - 1))"
                hud.flash(symbol: HUD.caretSymbol, "Remembered", detail: detail, for: 1.5)
            }
        } else if let first = pendingEntries.first {
            store?.hasUnseenLearned = true
            if config.hud, phase.isIdle, !speaker.isSpeaking {
                let progress = "\(first.count)/\(first.sightingsNeeded)"
                let detail = pendingEntries.count == 1
                    ? "\(first.heard) → \(first.intended) (\(progress))"
                    : "\(first.heard) → \(first.intended) (+\(pendingEntries.count - 1))"
                hud.flash(symbol: HUD.caretSymbol, "Noted", detail: detail, for: 1.4)
            }
        }
    }

    private func promoteLearned(id: String) {
        learnedStore.promote(id: id)
        learnedDidChange()
    }

    private func forgetLearned(id: String) {
        systemPrivacyClosed()
        if let entry = learnedStore.entries.first(where: { $0.id == id }) {
            let learning = editLearning
            DispatchQueue.global(qos: .utility).async { learning.forget(heard: entry.heard, meant: entry.intended) }
        }
        learnedStore.forget(id: id)
        learnedDidChange()
    }

    private func forgetAllLearned() {
        systemPrivacyClosed()
        learnedStore.forgetAll()
        benchVocabulary.reset { done in
            if !done { Log.info("bench vocabulary: the file is in use, forgetting it will be tried again") }
        }
        pauseCadence.reset()
        let learning = editLearning
        DispatchQueue.global(qos: .utility).async { learning.forgetAll() }
        learnedDidChange()
    }

    private var cachedReplacements = DictationReplacements([:])

    private func applyReplacements(to text: String) -> String {
        let wanted = config.effectiveReplacements
        if cachedReplacements.source != wanted {
            cachedReplacements = DictationReplacements(wanted)
        }
        return cachedReplacements.apply(to: text)
    }

    private func playSound(_ cue: SoundCue) {
        // Not through the speakers into a call that has the microphone (`CallAudioGuard`).
        guard config.sounds, CallAudioGuard.allowsSoundNow() else { return }
        SoundPlayer.shared.play(cue, in: SoundPack.named(config.soundPack))
    }

    private static func milliseconds(since date: Date) -> Int {
        Int((Date().timeIntervalSince(date) * 1000).rounded())
    }

    // MARK: - Status

    private var isReady: Bool {
        state.hotkeyActive && state.modelReady && state.microphone != "denied"
    }

    /// Publishes the current state to the menu bar icon, the Settings UI, and `state.json`.
    /// The menu itself is built when it opens.
    private func refresh() {
        state.meetingRecording = meetingController.isRecording
        state.meetingId = meetingController.activeSessionID
        state.meetingTitle = meetingController.isRecording ? meetingController.activeTitle : nil
        state.meetingElapsedSeconds = meetingController.isRecording ? meetingController.elapsedSeconds : nil
        state.meetingPhase = meetingController.isRecording
            ? (meetingController.isPaused ? "paused" : "recording")
            : (meetingController.isFinalizing ? "finalizing" : "idle")
        let ambSnap = ambientController.snapshot
        state.ambientEnabled = ambSnap.isEnabled
        state.ambientPhase = ambSnap.isEnabled ? ambSnap.phase.savedLabel : nil
        state.ambientRoute = ambSnap.isEnabled && !ambSnap.routeReason.isEmpty ? ambSnap.routeReason : nil
        state.write()
        let icon: MenuBarIcon.State
        switch phase {
        case .recording: icon = .recording
        case .transcribing: icon = .transcribing
        case .idle:
            if meetingController.isRecording { icon = meetingController.isPaused ? .attention : .recording }
            else if meetingController.isFinalizing { icon = .transcribing }
            else { icon = config.paused ? .off : isReady ? .idle : .attention }
        }
        let nearbyBadge: MenuBarIcon.NearbyAmbientBadge = {
            let listeners = store?.nearbyAmbientListeners ?? []
            guard !listeners.isEmpty else { return .none }
            return listeners.allSatisfy(\.isConfirmedMuted) ? .muted : .listening
        }()
        statusItem?.button?.image = MenuBarIcon.image(for: icon, nearbyAmbient: nearbyBadge, hasUnread: (store?.mesh.unreadChats ?? 0) > 0)
        updateMeetingStatusBarButton()
        if phase.isIdle {
            nearbyAmbientToast.flushDeferredIfEligible(
                listeners: store?.nearbyAmbientListeners ?? [],
                isMainWindowVisible: windowController?.isVisible == true,
                isDictating: false
            )
        }

        if let store {
            // Only what changed is published, so an open window redraws no more than it must.
            func publish<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppStore, Value>, _ value: Value) {
                if store[keyPath: keyPath] != value { store[keyPath: keyPath] = value }
            }
            let (label, nsColor) = statusLine()
            var recording = false
            var transcribing = false
            switch phase {
            case .recording: recording = true
            case .transcribing: transcribing = true
            case .idle: break
            }
            publish(\.config, config)
            publish(\.state, state)
            publish(\.phaseLabel, label)
            publish(\.statusColor, Color(nsColor: nsColor))
            publish(\.hotkeyDisplay, hotkey.primary.displayName)
            publish(\.hotkeyIsModifierOnly, hotkey.primary.isModifierOnly)
            publish(\.isRecordingDictation, recording)
            publish(\.isTranscribing, transcribing)
            publish(\.isRecordingMeeting, meetingController.isRecording)
            publish(\.isMeetingPaused, meetingController.isPaused)
            publish(\.isMeetingMicMuted, meetingController.isCollabMuted)
            publish(\.isFinalizingMeeting, meetingController.isFinalizing)
            publish(\.activeMeetingId, meetingController.activeSessionID)
            publish(\.finalizingMeetingIds, meetingController.pendingFinalizingSessionIds)
            publish(\.meetingActiveTitle, meetingController.activeTitle)
            publish(\.meetingActiveCaptureMode, meetingController.activeCaptureMode)
            publish(\.meetingElapsedSeconds, meetingController.elapsedSeconds)
            publish(\.meetingStatusMessage, meetingController.statusMessage)
            publish(\.meetingSystemAudioWarning, meetingController.systemAudioWarning)
            publish(\.ambientSnapshot, ambSnap)
            publish(\.meetingLiveSegments, meetingController.liveSegments)
            publish(\.meetingModelsReady, MeetingModelsSetup.isReady)
            publish(\.isSettingUpMeetingModels, meetingController.isSettingUpModels)
            publish(\.meetingSetupMessage, meetingController.setupStatusMessage)
        }
    }

    private func statusLine() -> (String, NSColor) {
        switch phase {
        case .recording: return ("Listening…", .systemRed)
        case .transcribing: return ("Transcribing…", .systemBlue)
        case .idle: break
        }
        if meetingController.isRecording {
            if meetingController.isPaused {
                return ("Meeting Paused · \(MeetingFormatting.clock(meetingController.elapsedSeconds))", .systemOrange)
            }
            if meetingController.isCollabMuted {
                return ("Meeting · Mic Muted · \(MeetingFormatting.clock(meetingController.elapsedSeconds))", .systemOrange)
            }
            return ("Meeting · \(MeetingFormatting.clock(meetingController.elapsedSeconds))", .systemRed)
        }
        if meetingController.isFinalizing {
            return ("Finalizing Meeting…", .systemBlue)
        }
        if config.paused { return ("Off", .systemGray) }
        if state.error != nil && !state.modelReady { return ("Model failed to load", .systemRed) }
        if !state.modelReady { return (state.phase.prefix(1).uppercased() + state.phase.dropFirst(), .systemOrange) }
        if !state.accessibility { return ("Needs Accessibility access", .systemOrange) }
        if state.microphone == "denied" { return ("Needs microphone access", .systemOrange) }
        return ("Ready", .systemGreen)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let toggle = NSMenuItem()
        toggle.view = MenuSwitchRow(title: "Yap", isOn: !config.paused) { [weak self] isOn in
            self?.setPaused(!isOn)
        }
        menu.addItem(toggle)

        let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        menu.addItem(status)
        statusMenuItem = status
        if #available(macOS 14.4, *) {
            hintMenuItem = nil
        } else {
            let hint = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            menu.addItem(hint)
            hintMenuItem = hint
        }
        updateStatusItems()
        menu.addItem(.separator())
        addGhostMenuItems(to: menu)

        // Nearby Ambient self-mute block (directly under the status row, visually separate from
        // this Mac's own "Privacy Mute Ambient" control further down).
        if let listeners = store?.nearbyAmbientListeners, !listeners.isEmpty {
            let blockItem = NSMenuItem()
            let view = NearbyAmbientMenuBlockView(
                listeners: listeners,
                onMute: { [weak self] peerId in
                    self?.statusItem?.menu?.cancelTracking()
                    guard let self, let store = self.store else { return }
                    if store.selfVoiceProfile?.hasVoiceprint != true {
                        self.openSettings(tab: .home)
                    }
                    store.requestMuteSelfFromAmbient(peerIds: [peerId])
                },
                onUnmute: { [weak self] peerId in
                    self?.statusItem?.menu?.cancelTracking()
                    self?.collab.unmuteSelfFromAmbient(peerId: peerId)
                },
                onErase5m: { [weak self] peerId in
                    self?.statusItem?.menu?.cancelTracking()
                    self?.collab.eraseLastAmbientMinutes(peerId: peerId, minutes: 5)
                }
            )
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 280, height: NearbyAmbientMenuBlockView.preferredHeight(for: listeners.count))
            blockItem.view = host
            menu.addItem(blockItem)

            let durationRoot = menuItem("Mute myself for…", symbol: "shield", action: nil)
            let durationMenu = NSMenu()
            let scopes: [(String, AmbientMuteScope)] = [
                ("This session", .session),
                ("1 hour", .oneHour),
                ("Rest of today", .today),
                ("Always", .always),
            ]
            for (title, scope) in scopes {
                let item = menuItem(title, symbol: nil, action: #selector(muteSelfFromNearbyAmbientMenu(_:)))
                item.representedObject = scope.rawValue
                durationMenu.addItem(item)
            }
            durationMenu.addItem(.separator())
            let eraseAndMute = menuItem(
                "This session + erase last 5 min",
                symbol: "eraser",
                action: #selector(muteAndEraseRecentNearbyAmbientMenu)
            )
            durationMenu.addItem(eraseAndMute)
            durationRoot.submenu = durationMenu
            menu.addItem(durationRoot)
            menu.addItem(.separator())
        }

        if let update = updateMenuItem() {
            menu.addItem(update)
            menu.addItem(.separator())
        }

        // Streamlined Meeting Notetaker controls in the status menu.
        pauseMeetingMenuItem = nil
        stopMeetingMenuItem = nil
        toggleMeetingHUDMenuItem = nil
        if meetingController.isRecording {
            let openMeeting = menuItem(
                "Open Meeting Note",
                symbol: "note.text",
                action: #selector(openActiveMeetingFromMenu))
            if #available(macOS 14.4, *) {
                let modeLabel = meetingController.activeCaptureMode == .dualChannel ? "Online Call" : "Room Mic"
                let title = meetingController.activeTitle.isEmpty ? "Active Recording" : meetingController.activeTitle
                openMeeting.subtitle = "\(Self.truncated(title, to: 30)) · \(modeLabel)"
            }
            menu.addItem(openMeeting)

            let showingChip = shouldShowMeetingHUD
            let hudToggle = menuItem(
                showingChip ? "Minimize Indicator to Menu Bar" : "Show Floating Indicator",
                symbol: showingChip ? "menubar.arrow.up.rectangle" : "menubar.arrow.down.rectangle",
                action: #selector(toggleMeetingHUDMinimized))
            menu.addItem(hudToggle)
            toggleMeetingHUDMenuItem = hudToggle

            menu.addItem(.separator())

            let isPaused = meetingController.isPaused
            let pauseTitle: String
            if meetingController.isInCollabRoom {
                pauseTitle = isPaused ? "Resume Meeting for Everyone" : "Pause Meeting for Everyone"
            } else {
                pauseTitle = isPaused ? "Resume Meeting" : "Pause Meeting"
            }
            let pauseMeeting = menuItem(
                pauseTitle,
                symbol: isPaused ? "play.circle" : "pause.circle",
                action: #selector(togglePauseMeetingFromMenu))
            menu.addItem(pauseMeeting)
            pauseMeetingMenuItem = pauseMeeting

            let clockText = MeetingFormatting.clock(meetingController.elapsedSeconds)
            let isHostingMulti = meetingController.collabSnapshot.phase == .hosting
                && meetingController.collabSnapshot.participants.count >= 2
            let stopTitle: String
            if isHostingMulti || (meetingController.isInCollabRoom && !meetingController.collabSnapshot.isHost) {
                stopTitle = "Leave Room (\(clockText))"
            } else if meetingController.isInCollabRoom {
                stopTitle = "End Room (\(clockText))"
            } else {
                stopTitle = "Stop Meeting (\(clockText))"
            }
            let stopMeeting = menuItem(
                stopTitle,
                symbol: isHostingMulti ? "rectangle.portrait.and.arrow.right" : "stop.circle.fill",
                action: #selector(stopMeetingFromMenu))
            menu.addItem(stopMeeting)
            stopMeetingMenuItem = stopMeeting

            if isHostingMulti {
                let endAll = menuItem(
                    "End Room for Everyone",
                    symbol: "stop.circle.fill",
                    action: #selector(endRoomForAllFromMenu))
                menu.addItem(endAll)
            }
        } else {
            let hotkeySuffix = store?.meetingHotkeyDisplay.map { " (\($0))" } ?? ""
            let startMeeting = menuItem(
                "Record Meeting\(hotkeySuffix)",
                symbol: config.meetingCaptureMode == .dualChannel ? "person.2.wave.2" : "mic.circle",
                action: #selector(startMeetingFromMenu))
            if #available(macOS 14.4, *) {
                startMeeting.subtitle =
                    config.meetingCaptureMode == .dualChannel
                    ? "Online Call · Mic + Call Audio"
                    : "Room Mic · Single Microphone"
            }
            startMeeting.toolTip = "Start a meeting note with speaker diarization (change mode in Yap Home)"
            menu.addItem(startMeeting)

            if meetingController.isFinalizing {
                let fin = menuItem(meetingController.statusMessage ?? "Finalizing previous meeting…", symbol: "sparkles")
                fin.isEnabled = false
                menu.addItem(fin)
            }
        }

        // Camera, screen region and dropped files, into the meeting being recorded or into Ambient.
        if meetingController.isRecording || config.ambientEnabled {
            let capture = menuItem(
                quickCaptureController.isVisible ? "Close Quick Capture" : "Quick Capture…",
                symbol: "camera.viewfinder", action: #selector(toggleQuickCaptureFromMenu))
            capture.toolTip = "Snap the camera, grab part of the screen or drop files into what is being recorded"
            menu.addItem(capture)
        }
        if !config.paused {
            let scanKeys = store?.scanToCursorHotkeyDisplay.map { " (\($0))" } ?? ""
            let scan = menuItem(
                scanToCursor.isVisible ? "Close Scan to Cursor" : "Scan to Cursor…\(scanKeys)",
                symbol: "text.viewfinder", action: #selector(toggleScanToCursor))
            scan.toolTip = "Read text with your Mac’s or iPhone’s camera and insert it where you are typing"
            menu.addItem(scan)
            let rewriteKeys = store?.rewriteSelectionHotkeyDisplay.map { " (\($0))" } ?? ""
            let rewrite = menuItem(
                "Rewrite Selection\(rewriteKeys)", symbol: "wand.and.stars", action: #selector(rewriteSelection))
            rewrite.isEnabled = phase.isIdle
            rewrite.toolTip = "Polish the selected text with local AI and preview it before it is replaced"
            menu.addItem(rewrite)
        }

        if config.traceEnabled, let trace = store?.trace {
            menu.addItem(.separator())
            let root = menuItem(trace.statusLine, symbol: AmbientLedgerKind.activity.symbol)
            let sub = NSMenu()
            if trace.isPaused {
                sub.addItem(menuItem("Resume Activity", symbol: "play.circle", action: #selector(resumeTraceFromMenu)))
            } else {
                sub.addItem(menuItem("Pause for 15 Minutes", symbol: "clock", action: #selector(pauseTrace15mFromMenu)))
                sub.addItem(menuItem("Pause for 1 Hour", symbol: "clock", action: #selector(pauseTrace1hFromMenu)))
                sub.addItem(menuItem("Pause Until Tomorrow", symbol: "moon", action: #selector(pauseTraceTomorrowFromMenu)))
            }
            // The app in front stays in front while Yap's menu is open.
            if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier, let name = app.localizedName,
               id != Bundle.main.bundleIdentifier, !config.traceExcludedApps.contains(id)
            {
                sub.addItem(.separator())
                let exclude = menuItem("Exclude \(Self.truncated(name, to: 30))", symbol: "eye.slash", action: #selector(excludeFromTraceFromMenu(_:)))
                exclude.representedObject = id
                sub.addItem(exclude)
            }
            root.submenu = sub
            menu.addItem(root)
        }

        if config.ambientEnabled {
            menu.addItem(.separator())
            let ambSnap = ambientController.snapshot
            let isMuted: Bool = {
                if case .privacyMuted = ambSnap.phase { return true }
                return false
            }()
            let muteItem = menuItem(
                isMuted ? "Resume Ambient Listening" : "Privacy Mute Ambient",
                symbol: isMuted ? "ear.badge.checkmark" : "mic.slash",
                action: #selector(toggleAmbientPrivacyMuteFromMenu))
            if #available(macOS 14.4, *) {
                muteItem.subtitle = ambSnap.routeReason.isEmpty ? ambSnap.phase.label : "\(ambSnap.phase.label) · \(ambSnap.routeReason)"
            }
            menu.addItem(muteItem)

            let snoozeSub = NSMenu()
            snoozeSub.addItem(menuItem("15 minutes", symbol: "clock", action: #selector(snoozeAmbient15mFromMenu)))
            snoozeSub.addItem(menuItem("1 hour", symbol: "clock", action: #selector(snoozeAmbient1hFromMenu)))
            snoozeSub.addItem(menuItem("Until tomorrow 8 AM", symbol: "moon", action: #selector(snoozeAmbientTomorrowFromMenu)))
            let snoozeRoot = menuItem("Snooze Ambient", symbol: "moon.zzz")
            snoozeRoot.submenu = snoozeSub
            menu.addItem(snoozeRoot)

            let forgetSub = NSMenu()
            forgetSub.addItem(menuItem("Last 15 minutes", symbol: "trash", action: #selector(forgetAmbient15mFromMenu)))
            forgetSub.addItem(menuItem("Last hour", symbol: "trash", action: #selector(forgetAmbient1hFromMenu)))
            forgetSub.addItem(menuItem("Current episode", symbol: "trash", action: #selector(forgetAmbientEpisodeFromMenu)))
            let forgetRoot = menuItem("Forget Recent Audio", symbol: "eraser")
            forgetRoot.submenu = forgetSub
            menu.addItem(forgetRoot)
        }

        let recentMeetings = (store?.meetingSessions ?? []).formalMeetings.filter { $0.status == .completed }.prefix(5)
        if !recentMeetings.isEmpty {
            let mSub = NSMenu()
            for session in recentMeetings {
                let item = menuItem(
                    Self.truncated(session.title, to: 42),
                    symbol: session.captureMode == .dualChannel ? "person.2.wave.2" : "mic",
                    action: #selector(openMeetingFromMenu(_:)))
                item.representedObject = session.id
                if #available(macOS 14.4, *) {
                    let stamp = MeetingFormatting.shortDateTime(session.createdAt)
                    item.subtitle = "\(stamp) · \(MeetingFormatting.clock(session.durationSeconds))"
                }
                mSub.addItem(item)
            }
            let recentItem = menuItem("Recent Meetings", symbol: "note.text")
            recentItem.submenu = mSub
            menu.addItem(recentItem)
        }
        menu.addItem(.separator())

        let readHotkeySuffix = store?.readClipboardHotkeyDisplay.map { " (\($0))" } ?? ""
        if speaker.isSpeaking {
            let isPaused = speaker.isPaused
            menu.addItem(
                menuItem(
                    isPaused ? "Resume Reading" : "Pause Reading",
                    symbol: isPaused ? "play.circle" : "pause.circle",
                    action: #selector(toggleReadingPauseFromMenu)))
            menu.addItem(
                menuItem(
                    "Playback Speed (\(Speaker.formatRate(speaker.playbackRate)))",
                    symbol: "gauge.with.needle",
                    action: #selector(cycleReadingSpeedFromMenu)))
            menu.addItem(
                menuItem(
                    "Stop Reading\(readHotkeySuffix)",
                    symbol: "stop.circle.fill",
                    action: #selector(stopReading)))
        } else if readBackSpanStartUptime != nil {
            menu.addItem(
                menuItem("Stop Reading\(readHotkeySuffix)", symbol: "stop.circle.fill", action: #selector(stopReading)))
        } else {
            let selectedText = ScreenContext.selectedText(timeout: 0.04) ?? ""
            let clipboardText = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let readingSelection = !selectedText.isEmpty
            let sourceText = readingSelection ? selectedText : clipboardText
            let hasText = !sourceText.isEmpty
            let speak = menuItem(
                "\(readingSelection ? "Read Selection" : "Read Clipboard")\(readHotkeySuffix)",
                symbol: "waveform",
                action: #selector(readClipboard))
            speak.isEnabled = hasText
            if #available(macOS 14.4, *) {
                speak.subtitle = hasText ? Self.truncated(sourceText, to: 44) : "Nothing selected or copied"
            }
            speak.toolTip =
                hasText
                ? "Read aloud with the selected voice"
                : "Select or copy some text first, then press to read it aloud"
            menu.addItem(speak)

            if hasText {
                let verbatim = menuItem(
                    readingSelection ? "Read Selection (Verbatim)" : "Read Clipboard (Verbatim)",
                    symbol: "text.quote",
                    action: #selector(readClipboardVerbatim))
                verbatim.toolTip = "Read cleaned text verbatim with the selected voice"
                menu.addItem(verbatim)
            }
        }
        menu.addItem(.separator())

        let recent = History.recent(5)
        if !recent.isEmpty {
            let submenu = NSMenu()
            for text in recent {
                let item = menuItem(Self.truncated(text, to: 52), action: #selector(copyDictation(_:)))
                item.representedObject = text
                item.toolTip = text
                submenu.addItem(item)
            }
            let item = menuItem("Recent Dictations", symbol: "clock.arrow.circlepath")
            item.submenu = submenu
            menu.addItem(item)
            menu.addItem(.separator())
        }

        let format = menuItem("Format Text", symbol: "text.badge.checkmark", action: #selector(toggleFormat))
        format.state = config.format ? .on : .off
        format.toolTip = "Remove filler words, handle “new line” and “scratch that”, and turn spoken lists into numbered lists"
        menu.addItem(format)
        let polish = menuItem("Polish with Local AI", symbol: "sparkles", action: #selector(toggleLocalPolish))
        polish.state = config.localPolish ? .on : .off
        polish.toolTip = "Use a local language model (LFM2.5) to polish grammar, formatting, and app-aware tone"
        menu.addItem(polish)
        menu.addItem(autoSendItem())
        let context = menuItem("Use Screen Context", symbol: "text.viewfinder", action: #selector(toggleScreenContext))
        context.state = config.screenContext ? .on : .off
        context.toolTip = "Listen for names and terms visible on screen, so they come out spelled right"
        menu.addItem(context)
        let sounds = menuItem("Sounds", symbol: "speaker.wave.2", action: #selector(toggleSounds))
        sounds.state = config.sounds ? .on : .off
        menu.addItem(sounds)
        menu.addItem(.separator())

        if !state.accessibility {
            menu.addItem(menuItem("Allow Accessibility Access…", symbol: "hand.raised", action: #selector(openAccessibilitySettings)))
        }
        if state.microphone == "denied" {
            menu.addItem(menuItem("Allow Microphone Access…", symbol: "mic.slash", action: #selector(openMicrophoneSettings)))
        }
        let loginItem = menuItem("Start at Login", symbol: "sunrise", action: #selector(toggleLoginItem))
        loginItem.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(loginItem)

        let openWindow = menuItem("Open Yap", symbol: "macwindow", action: #selector(openHomeTab))
        menu.addItem(openWindow)
        let settings = menuItem("Settings…", symbol: "slider.horizontal.3", action: #selector(openSettingsTab))
        settings.keyEquivalent = ","
        menu.addItem(settings)
        menu.addItem(menuItem("Changelog…", symbol: "list.bullet.rectangle", action: #selector(showChangelog)))
        menu.addItem(menuItem("Check for Updates…", symbol: "arrow.triangle.2.circlepath", action: #selector(checkForUpdates)))
        let quit = menuItem("Quit Yap", symbol: "power", action: #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    /// Fills in the status line, also while the menu is open (the switch changes it in place).
    private func updateStatusItems() {
        guard let status = statusMenuItem else { return }
        let (title, color) = statusLine()
        status.title = title
        // The dot goes where checkmarks go, so the status lines up with the items below it.
        status.state = .on
        status.onStateImage = StatusDot.image(color)
        let key = hotkey.primary.displayName
        let model = ModelID(rawValue: state.model)?.displayName ?? state.model
        // One line, so the dot stays level with the status.
        let hint =
            config.paused
            ? "\(key) works as usual until Yap is back on"
            : config.mode == .hold
                ? "Hold \(key) to dictate · Double-tap for hands-free"
                : "\(config.mode == .hold ? "Hold" : "Press") \(key) to dictate"
        status.toolTip = "Model: \(model)"
        if #available(macOS 14.4, *) {
            status.subtitle = hint
        } else {
            hintMenuItem?.title = hint
        }
        if meetingController.isRecording {
            let isPaused = meetingController.isPaused
            pauseMeetingMenuItem?.title = isPaused ? "Resume Meeting" : "Pause Meeting"
            pauseMeetingMenuItem?.image = NSImage(
                systemSymbolName: isPaused ? "play.circle" : "pause.circle",
                accessibilityDescription: nil)
            stopMeetingMenuItem?.title = "Stop Meeting (\(MeetingFormatting.clock(meetingController.elapsedSeconds)))"
            let showingChip = shouldShowMeetingHUD
            toggleMeetingHUDMenuItem?.title = showingChip
                ? "Minimize Indicator to Menu Bar"
                : "Show Floating Indicator"
            toggleMeetingHUDMenuItem?.image = NSImage(
                systemSymbolName: showingChip ? "menubar.arrow.up.rectangle" : "menubar.arrow.down.rectangle",
                accessibilityDescription: nil)
        }
    }

    private func menuItem(_ title: String, symbol: String? = nil, action: Selector? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    private static func truncated(_ text: String, to length: Int) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count <= length ? line : line.prefix(length - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    private func textToNarrate() -> String {
        if let selected = ScreenContext.selectedText(), !selected.isEmpty {
            return selected
        }
        return NSPasteboard.general.string(forType: .string) ?? ""
    }

    @objc private func readClipboard() {
        readAloud(textToNarrate(), mode: .smart)
    }

    @objc private func readClipboardVerbatim() {
        readAloud(textToNarrate(), mode: .verbatim)
    }

    /// Text the user asked to hear, from the hotkey, the menu or a Service. Everything else that
    /// speaks (MAKIMA, hooks, recaps, samples) goes to `speaker` itself.
    private func readAloud(_ text: String, mode: Speaker.Mode) {
        if systemPacks.readAloud(text) {
            if speaker.isSpeaking { speaker.stop() }
            return
        }
        speaker.speak(text, mode: mode, voice: SpeakOptions.fromConfig(config))
    }

    private func replayLastNarration() {
        guard phase.isIdle else { return }
        _ = speaker.replayLast()
    }

    @objc private func stopReading() {
        speaker.stop()
        systemPacks.stopSpeaking()
    }

    @objc private func toggleReadingPauseFromMenu() {
        toggleSpeakerPause()
    }

    @objc private func cycleReadingSpeedFromMenu() {
        cycleSpeakerRate()
    }

    private func toggleReadClipboardFromHotkey() {
        guard !config.paused, phase.isIdle, !systemPacks.stopSpeaking() else { return }
        if speaker.isSpeaking {
            speaker.stop()
        } else {
            readClipboard()
        }
    }

    private func toggleSpeakerPause() {
        guard speaker.isSpeaking else { return }
        speaker.togglePause()
    }

    private func toggleSpeakerMusicMute() {
        guard speaker.isSpeaking, speaker.isMusicActive else { return }
        speaker.toggleMusicMute()
    }

    private func cycleSpeakerRate() {
        let next = speaker.cyclePlaybackRate()
        config.speechRate = Double(next)
        config.save()
        if !speaker.isSpeaking && hud.isShowingSpeakerReplay && config.hud && phase.isIdle {
            hud.show(.speaking(paused: false, rate: next, finished: true))
            hud.hide(after: 3.0)
        }
        refresh()
    }

    private func syncTTSSpan() {
        if speaker.isActivelyPlaying {
            if ttsSpanStartUptime == nil {
                ttsSpanStartUptime = ProcessInfo.processInfo.systemUptime
            }
        } else if let start = ttsSpanStartUptime {
            ttsSpanStartUptime = nil
            meetingController.recordExcludedSpan(
                startUptime: start, endUptime: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// A pack speaks with a voice that is not `speaker`'s. As with Read Aloud, the time is left out
    /// of the meeting and of Ambient; and what their microphones hear is silence, so that no
    /// recording ever holds that voice.
    private func setReadBackActive(_ on: Bool) {
        guard on != (readBackSpanStartUptime != nil) else { return }
        meetingController.setReadBackActive(on)
        ambientController.readBackGate.setReadBack(on)
        if on {
            readBackSpanStartUptime = ProcessInfo.processInfo.systemUptime
        } else if let start = readBackSpanStartUptime {
            readBackSpanStartUptime = nil
            meetingController.recordExcludedSpan(
                startUptime: start, endUptime: ProcessInfo.processInfo.systemUptime + CollabSourceZeroGate.readBackHoldSeconds)
        }
        syncAmbientDictationFlag()
    }

    private func restoreNarrationAfterDictation() {
        let action = narrationInterruption.endDictation(isSpeaking: speaker.isSpeaking)
        let deferHUD = hud.isShowingOverlay || pendingDeliveryProbeTake == self.take
        switch action {
        case .none:
            break
        case .resumePlaying:
            speaker.setPaused(false, notify: false)
            syncTTSSpan()
            if config.hud && phase.isIdle && !deferHUD {
                hud.show(.speaking(paused: false, rate: speaker.playbackRate))
            }
        case .showPaused:
            if config.hud && phase.isIdle && !deferHUD {
                hud.show(.speaking(paused: true, rate: speaker.playbackRate))
            }
        }
    }

    @objc private func pauseTrace15mFromMenu() { store?.trace.pause(for: 15 * 60) }
    @objc private func pauseTrace1hFromMenu() { store?.trace.pause(for: 60 * 60) }
    @objc private func pauseTraceTomorrowFromMenu() { store?.trace.pauseUntilTomorrow() }
    @objc private func resumeTraceFromMenu() { store?.trace.resume() }
    @objc private func excludeFromTraceFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { store?.trace.excludeApp(id) }
    }

    @objc private func copyDictation(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        copyTextToClipboard(text)
    }

    private func copyTextToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        // Never overwrite an active dictation/hands-free pill or flash redundantly while Yap's window is active.
        if config.hud && phase.isIdle && !speaker.isSpeaking && !NSApp.isActive {
            hud.flash(symbol: "doc.on.clipboard.fill", "Copied")
        }
    }

    @objc private func toggleFormat() {
        config.format.toggle()
        Config.persist("format", config.format)
        refresh()
    }

    @objc private func toggleLocalPolish() {
        config.localPolish.toggle()
        Config.persist("localPolish", config.localPolish)
        if config.localPolish {
            warmLocalPolish()
        } else {
            Task { await SpeechRewriter.shared.cancelPrewarm() }
        }
        refresh()
    }

    /// "Auto-Send" ▸ "In <front app>" / "In Every App". Auto-send presses Return after pasting.
    /// Clicking the menu bar does not activate Yap, so the front app is the one being dictated into.
    private func autoSendItem() -> NSMenuItem {
        let everywhere = config.sendApps.contains("*")
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let front = NSWorkspace.shared.frontmostApplication
        if let front, let bundleID = front.bundleIdentifier, bundleID != Bundle.main.bundleIdentifier {
            let item = menuItem("In \(front.localizedName ?? bundleID)", action: #selector(toggleSendForApp(_:)))
            item.representedObject = bundleID
            item.image = front.icon.map { icon in
                let small = icon.copy() as! NSImage
                small.size = NSSize(width: 16, height: 16)
                return small
            }
            item.state = config.sendApps.contains(bundleID) || everywhere ? .on : .off
            item.isEnabled = !everywhere
            submenu.addItem(item)
        }
        let all = menuItem("In Every App", action: #selector(toggleSendEverywhere))
        all.state = everywhere ? .on : .off
        submenu.addItem(all)

        let item = menuItem("Auto-Send", symbol: "paperplane")
        item.toolTip = "Press Return after pasting, so what you say is sent"
        item.submenu = submenu
        item.state = config.sendsReturn(in: front?.bundleIdentifier) ? .on : .off
        return item
    }

    @objc private func toggleSendForApp(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        if let index = config.sendApps.firstIndex(of: bundleID) {
            config.sendApps.remove(at: index)
        } else {
            config.sendApps.append(bundleID)
        }
        Config.persist("sendApps", config.sendApps)
        Log.info("auto-send \(config.sendApps.contains(bundleID) ? "on" : "off") for \(bundleID)")
        refresh()
    }

    @objc private func toggleSendEverywhere() {
        if let index = config.sendApps.firstIndex(of: "*") {
            config.sendApps.remove(at: index)
        } else {
            config.sendApps.append("*")
        }
        Config.persist("sendApps", config.sendApps)
        Log.info("auto-send in every app \(config.sendApps.contains("*") ? "on" : "off")")
        refresh()
    }

    @objc private func toggleScreenContext() {
        config.screenContext.toggle()
        Config.persist("screenContext", config.screenContext)
        loadVocabularySupport()
        refresh()
    }

    @objc private func toggleSounds() {
        config.sounds.toggle()
        Config.persist("sounds", config.sounds)
        refresh()
    }

    @objc private func toggleLoginItem() {
        store?.setLoginItem(!LoginItem.isEnabled)
    }

    @objc private func openAccessibilitySettings() {
        openSettingsPane("Privacy_Accessibility")
    }

    @objc private func openMicrophoneSettings() {
        openSettingsPane("Privacy_Microphone")
    }

    private func openSettingsPane(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func openKeyboardSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Meeting Mode

    private func refreshMeetingSearch() {
        guard config.meetingQuestionSearch != .off else { return }
        guard let id = meetingController.activeSessionID, meetingController.isRecording else {
            meetingSearch.reset()
            return
        }
        meetingSearch.update(session: id, time: meetingController.currentSessionSeconds,
                             segments: meetingController.liveSegments, config: config)
    }

    /// Where Ambient's microphone is remembered, by its UID. Not in the config file: it is a
    /// device of this Mac, and nothing that is synced or shared.
    private static let ambientMicKey = "yap.ambient.pickedMicUID"

    /// The microphone buttons on the live decks. A meeting's choice holds for that recording,
    /// Ambient's until the user goes back to Automatic.
    private func setupMicPickers(_ store: AppStore) {
        let meetings = meetingController
        let ambient = ambientController
        ambient.pickMicrophone(uid: UserDefaults.standard.string(forKey: Self.ambientMicKey))
        store.meetingMicPicker = LiveMicPickerModel(
            note: "For this recording, which goes on while you switch.",
            read: { [weak meetings] in
                let snapshot = AmbientAudioRouter.readHardwareSnapshot()
                return .init(
                    inputs: LiveMicInput.list(snapshot),
                    currentID: meetings?.openMicID ?? snapshot.defaultInput?.deviceID, pickedID: meetings?.pickedMicID)
            },
            select: { [weak meetings] input in meetings?.selectMicrophone(input?.id) })
        store.ambientMicPicker = LiveMicPickerModel(
            note: "Ambient uses it whenever it is connected, until you choose Automatic.",
            read: { [weak ambient] in
                let snapshot = AmbientAudioRouter.readHardwareSnapshot()
                let inputs = LiveMicInput.list(snapshot)
                return .init(
                    inputs: inputs, currentID: ambient?.resolvedMicID(in: snapshot),
                    pickedID: ambient?.pickedMicUID.flatMap { uid in inputs.first { $0.uid == uid }?.id })
            },
            select: { [weak ambient] input in
                UserDefaults.standard.set(input?.uid, forKey: Self.ambientMicKey)
                ambient?.pickMicrophone(uid: input?.uid)
            })
        meetings.onMicOpened = { [weak store] in store?.meetingMicPicker?.refresh() }
    }

    private func setupMeetingController() {
        // Off unless it was switched on: without this macOS is never asked for a squeeze.
        meetingController.setStemPinchMode(config.activeStemPinchMode)
        meetingController.onStemMark = { [weak self] in self?.addMeetingMoment(openComposer: false) }
        meetingController.onStateChange = { [weak self] in
            guard let self else { return }
            // Not in the middle of what the meeting is doing.
            DispatchQueue.main.async { MainActor.assumeIsolated { self.ghostRecordingChanged() } }
            self.refreshMeetingSearch()
            self.refresh()
            self.updateStatusItems()
            self.restoreMeetingHUDIfNeeded()
            if self.config.hud, case .recording(_, handsFree: true) = self.phase {
                self.hud.show(.listening(handsFree: true, canSwitchToMeeting: !self.meetingController.isRecording))
            }
            if !self.meetingController.isRecording {
                self.onUpdater { $0.notifyIdle() }
            }
        }
        // Lightweight 1 Hz UI tick: updates elapsed clock, live preview segments, and HUD without
        // rewriting state.json on main every second.
        meetingController.onTick = { [weak self] in
            guard let self else { return }
            self.refreshMeetingSearch()
            if let store = self.store {
                if store.meetingElapsedSeconds != self.meetingController.elapsedSeconds {
                    store.meetingElapsedSeconds = self.meetingController.elapsedSeconds
                }
                if store.meetingStatusMessage != self.meetingController.statusMessage {
                    store.meetingStatusMessage = self.meetingController.statusMessage
                }
                if store.meetingLiveSegments != self.meetingController.liveSegments {
                    store.meetingLiveSegments = self.meetingController.liveSegments
                }
            }
            self.updateStatusItems()
            self.restoreMeetingHUDIfNeeded()
        }
        meetingController.onTranscriptReady = { [weak self] sessionId, doc in
            guard let self else { return }
            if self.store?.selectedMeetingId == sessionId {
                self.store?.applyEarlyFinalizedTranscript(doc)
            }
            self.store?.reloadMeetings()
        }
        meetingController.onFinalizationPartialSegments = { [weak self] sessionId, segments in
            guard let self else { return }
            self.store?.appendFinalizingLiveSegments(segments, for: sessionId)
        }
        meetingController.onSessionFinalized = { [weak self] doc, reason in
            guard let self else { return }
            let dir = MeetingStore.sessionDirectory(id: doc.id)
            let liveDraftNotes = self.store?.selectedMeetingId == doc.id ? (self.store?.selectedMeetingNotes ?? "") : ""
            // A room session stays even if this Mac heard nothing: the room's package upgrades it.
            if CollabSessionState.load(in: dir) == nil,
               MeetingStore.isEmptySession(doc, in: dir, inMemoryNotes: liveDraftNotes),
               !AmbientLocalAttachmentStore.hasAttachments(meetingId: doc.id) {
                MeetingStore.discardSessionDirectory(dir)
                self.forgetSyncedPhotos(ofMeeting: doc.id)
                Log.info("meeting: discarded empty session \(doc.id) (0 words, no notes)")
                if self.store?.selectedMeetingId == doc.id {
                    self.store?.selectMeeting(id: nil)
                }
                self.store?.reloadMeetings()
                if self.config.hud && self.phase.isIdle && !self.speaker.isSpeaking {
                    self.hud.flash(
                        symbol: "waveform.slash",
                        "No speech detected",
                        detail: "Empty meeting discarded",
                        for: 2.4)
                }
                self.refresh()
                return
            }

            self.store?.reloadMeetings()
            // Only auto-open the finalized transcript if the user is waiting on this exact meeting
            // (never yank them away from another meeting or a new live recording).
            if self.store?.selectedMeetingId == doc.id {
                self.store?.selectMeeting(id: doc.id)
            }
            // Moments upgrade first, then the title, so the two never fight over the local LLM server.
            // `meeting.finalized` fires once both settle (the title gets at most 15 s).
            self.upgradeMeetingMoments(for: doc) { [weak self] in
                guard let self else { return }
                if MeetingTitleGenerator.isDefaultTitle(doc.title), MeetingTitleGenerator.isAvailable {
                    let notesForTitle = self.store?.selectedMeetingId == doc.id
                        ? (self.store?.selectedMeetingNotes ?? MeetingStore.loadNotes(in: dir))
                        : MeetingStore.loadNotes(in: dir)
                    self.generateAndApplyMeetingTitle(
                        for: doc,
                        notes: notesForTitle,
                        onlyIfStillDefault: true,
                        notifyOnFailure: false
                    ) { [weak self] latest in
                        self?.emitMeetingFinalized(latest, reason: reason)
                        self?.writeMeetingBrief(for: latest, reason: reason)
                    }
                } else {
                    self.emitMeetingFinalized(doc, reason: reason)
                    self.writeMeetingBrief(for: doc, reason: reason)
                }
            }
            if self.config.hud && self.phase.isIdle && !self.speaker.isSpeaking {
                let hasSpeech = doc.metrics.wordCount > 0 || !doc.segments.isEmpty
                let speakerWord = doc.speakers.count == 1 ? "speaker" : "speakers"
                let detail = hasSpeech
                    ? "\(doc.speakers.count) \(speakerWord) · \(doc.metrics.wordCount) words"
                    : "Notes saved · no speech detected"
                self.hud.flash(
                    symbol: "checkmark.circle.fill",
                    hasSpeech ? "Meeting Ready" : "Meeting Saved",
                    detail: detail,
                    for: 2.8)
            }
            self.refresh()
        }
        meetingController.onError = { [weak self] msg in
            guard let self else { return }
            Log.info("meeting error: \(msg)")
            if self.config.hud && self.phase.isIdle && !self.speaker.isSpeaking {
                self.hud.flash(symbol: "exclamationmark.triangle.fill", "Meeting Error", detail: msg, for: 3.0)
            }
        }
    }

    /// Main thread: pushes dictation / TTS state into the ambient controller (thread-safe flag +
    /// `SIGSTOP`/`SIGCONT` of its finalizer worker) instead of letting it read `phase` off-main.
    private func syncAmbientDictationFlag() {
        if !phase.isIdle { makimaAssistant?.reset() }
        let busy = !phase.isIdle || speaker.isSpeaking || readBackSpanStartUptime != nil || store?.chats.voice.isRecording == true
            || store?.spaces.voice.isRecording == true
        if busy {
            ambientSearch?.reset()
            if config.meetingQuestionSearch != .off { meetingSearch.reset() }
        }
        ambientController.setDictationOrTTSActive(busy)
    }

    private func configureMakima() {
        makimaAssistant?.reset()
        makimaAssistant = nil
        makimaControlEngine?.stop()
        makimaControlEngine = nil
        store?.makimaDiagnostics = nil
        guard config.lylaEnabled else {
            connectAmbientListeners()
            return
        }
        Speaker.configureMakimaLogging(environment: ProcessInfo.processInfo.environment, enabled: true)
        if config.lylaComputerControlEnabled {
            let engine = MakimaControlEngine(
                mode: { [weak self] in self?.config.lylaComputerControlMode ?? .assist },
                sessionUnlocked: { MakimaFocus.unlocked },
                snapshotProvider: { [weak self] in
                    let excluded = self?.config.ambientExcludedApps ?? []
                    return MakimaAXLiveCache.shared.snapshotFrontmost(excludedBundleIDs: excluded)
                },
                notify: { [weak self] message in self?.hud.flash(symbol: "cursorarrow.click.2", message, for: 3) }
            )
            MakimaAXLiveCache.shared.updateExcludedBundleIDs(config.ambientExcludedApps)
            engine.safetyGate.updateExcludedBundleIDs(config.ambientExcludedApps)
            engine.start()
            makimaControlEngine = engine
        }
        let assistant = MakimaAssistant(
            speaker: speaker, allowSend: config.lylaAllowSend,
            focus: { [weak self] in
                guard let self, self.config.lylaEnabled, self.config.ambientEnabled, !self.config.paused, self.phase.isIdle,
                      self.ambientController.snapshot.isActivelyListening,
                      self.ambientController.activeMutedPeers.isEmpty,
                      AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
                return MakimaFocus.capture(excluded: self.config.ambientExcludedApps)
            },
            transcribe: { [weak self] pcm in
                guard let self, self.state.modelReady else { return nil }
                return try await self.transcriber?.transcribe(pcm, plan: nil, locateWord: true)
            },
            canRead: { [weak self] in self?.config.screenContext == true },
            notify: { [weak self] message in self?.hud.flash(symbol: "mic", message, for: 3) }
        )
        assistant.customCommands = { [weak self] in self?.store?.makimaCommands.activeMakimaCommands ?? [] }
        assistant.runCommand = { [weak self] hook, commands, permit in
            self?.makimaEngine.emitMakima(hook, matching: commands, permit: permit)
        }
        assistant.authorizeNarration = { [weak self] hook, commands, permit, step in
            await self?.makimaEngine.authorizeMakimaNarration(hook, matching: commands, permit: permit, step: step) ?? false
        }
        if let engine = makimaControlEngine {
            assistant.handleComputerControl = { [weak self, weak engine] transcript in
                guard let engine else { return false }
                self?.tellMakimaWhereYapIs()
                return engine.handleUtterance(transcript) != nil
            }
            assistant.onComputerControlReset = { [weak engine] in
                engine?.safetyGate.resetTask()
            }
        }
        makimaAssistant = assistant
        store?.makimaDiagnostics = assistant.diagnostics
        connectAmbientListeners()
    }

    private func configureAmbientSearch() {
        ambientSearch?.stop()
        ambientSearch = nil
        defer { connectAmbientListeners() }
        guard config.ambientEnabled, config.ambientLiveSearch, !config.paused else { return }
        ambientSearch = AmbientSearchStream(
            ownerID: config.ambientSearchOwnerID, localAnswers: config.ambientLocalAnswers,
            webEngine: config.ambientWebSearch ? config.ambientWebEngine : nil,
            webAnswers: config.ambientWebSearch && config.ambientWebAnswers, includeTopics: config.ambientSearchTopics, allowed: { [weak self] in
            guard let self, self.config.ambientLiveSearch, self.config.ambientEnabled, !self.config.paused,
                  self.phase.isIdle, !self.speaker.isSpeaking, self.voiceSampleRecorder == nil,
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return false }
            let state = self.ambientController.snapshot
            return state.isActivelyListening && !state.isDeferredByThermalOrBattery &&
                self.ambientController.activeMutedPeers.isEmpty &&
                AmbientSearchStream.screenAllowed(excluded: self.config.ambientExcludedApps)
        }, savedIDs: { [weak self] in
            guard let sessions = self?.store?.meetingSessions else { return [] }
            return sessions.lazy.filter {
                $0.isAmbient && $0.isAudioProtected && $0.status == .completed && !$0.isEncrypted && !$0.isCollaborative
            }.prefix(24).map(\.id)
        }, status: { [weak self] message in
            self?.store?.ambientSearchStatus = message
        }, open: { [weak self] target in
            self?.openSettings(tab: .ambient)
            self?.store?.openAmbientMoment(id: target.session, at: target.time, focused: true)
        })
    }

    private func connectAmbientListeners() {
        let assistant = makimaAssistant
        let search = ambientSearch
        guard assistant != nil || search != nil else {
            ambientController.setAssistantCallbacks(mic: nil, reset: nil)
            return
        }
        ambientController.setAssistantCallbacks(mic: { [weak assistant, weak search] samples, speech, blocked, suppressed, captured in
            DispatchQueue.main.async {
                assistant?.ingest(samples, speech: speech, blocked: blocked, suppressed: suppressed, captured: captured)
                search?.ingest(samples, speech: speech, blocked: blocked || suppressed, captured: captured)
            }
        }, reset: { [weak assistant, weak search] in
            DispatchQueue.main.async {
                assistant?.reset()
                search?.reset()
            }
        })
    }

    private var ghost: GhostService?

    /// This Mac takes down what its user says at a table.
    private var isAtTable = false

    /// Before Ambient is switched on, so that nothing is recorded that Ghost Mode has no say in.
    @MainActor
    private func setupGhostMode() {
        let ghost = GhostService(
            ambient: ambientController, meeting: meetingController,
            transport: GhostService.makeTransport(isLocked: { [ambientController] in ambientController.isPrivacyMutedOrAboutToBe }),
            tokenHashes: { [pairedPhones] in pairedPhones.devices.map(\.tokenHash) })
        self.ghost = ghost
        store?.ghost = ghost
        store?.mesh.follow(ghost)
        ghost.onTable = { [weak self] cutoff in self?.store?.spaces.somebodyNearbyIsOut(cutoff != nil, since: cutoff ?? Date()) }
        store?.spaces.table.onListening = { [weak self] isListening in
            self?.isAtTable = isListening
            // A turn later, when whatever changed is done changing.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ghostRecordingChanged() } }
        }
    }

    @MainActor
    private func ghostRecordingChanged() {
        ghost?.recordingChanged(
            ambient: ambientController.snapshot, isMeetingRecording: meetingController.isRecording, isAtTable: isAtTable)
    }

    @objc private func setGhostModeFromMenu(_ sender: NSMenuItem) {
        MainActor.assumeIsolated {
            let duration = (sender.representedObject as? String).flatMap(GhostDuration.init)
            ghost?.set(duration != nil, for: duration ?? .oneHour)
        }
    }

    /// Under the status line: that nothing is recorded because of somebody nearby, and this Mac's
    /// own switch once there is somebody to tell.
    private func addGhostMenuItems(to menu: NSMenu) {
        MainActor.assumeIsolated {
            guard let ghost else { return }
            if ghost.isPausedNearby {
                let paused = menuItem(
                    ghost.isMeetingPaused ? GhostCopy.meetingPaused : GhostCopy.ambientPaused, symbol: "eye.slash")
                paused.isEnabled = false
                menu.addItem(paused)
                menu.addItem(.separator())
            }
            guard ghost.isOffered, ghost.canSwitch else { return }
            let root = menuItem(GhostCopy.title, symbol: ghost.isOn ? "eye.slash.fill" : "eye.slash")
            root.state = !ghost.isOn ? .off : ghost.reach == .ready ? .on : .mixed
            if #available(macOS 14.4, *) { root.subtitle = ghost.status }
            let sub = NSMenu()
            for duration in GhostDuration.allCases {
                let item = menuItem(duration.label, symbol: nil, action: #selector(setGhostModeFromMenu(_:)))
                item.representedObject = duration.rawValue
                sub.addItem(item)
            }
            if ghost.isOn || ghost.isTurningOn {
                sub.addItem(.separator())
                sub.addItem(menuItem("Turn Off", symbol: nil, action: #selector(setGhostModeFromMenu(_:))))
            }
            root.submenu = sub
            menu.addItem(root)
            menu.addItem(.separator())
        }
    }

    private func setupAmbientController() {
        ambientController.onPrivacyClosing = { [weak self] in self?.systemPrivacyClosed() }
        syncAmbientDictationFlag()
        configureMakima()
        ambientController.onSnapshotChange = { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self else { return }
                if !snapshot.isActivelyListening || snapshot.isDeferredByThermalOrBattery {
                    self.ambientSearch?.reset()
                }
                // Privacy Mute coming on also drops a dictation clip that is still being encoded.
                if snapshot.isPrivacyMuted, self.store?.ambientSnapshot.isPrivacyMuted != true {
                    DictationAudioStore.cancelPending()
                    self.editObserver.cancel()
                }
                if self.store?.ambientSnapshot != snapshot {
                    let wasMuted = self.store?.ambientSnapshot.isPrivacyMuted
                    self.store?.ambientSnapshot = snapshot
                    if wasMuted != snapshot.isPrivacyMuted {
                        self.store?.trace.engine?.privacyChanged()
                        self.store?.yapper.model.photoPrivacyChanged()
                        if !snapshot.isPrivacyMuted { self.store?.yapper.ask() }
                        self.store?.mesh.privacyChanged()
                    }
                }
                if self.store?.activeAmbientMutedPeers != snapshot.activeMutedPeerNames {
                    self.store?.activeAmbientMutedPeers = snapshot.activeMutedPeerNames
                }
                if self.store?.activeAmbientMutedPeerSummaries != snapshot.activeMutedPeers {
                    self.store?.activeAmbientMutedPeerSummaries = snapshot.activeMutedPeers
                }
                self.collab.setAmbientListening(snapshot.isActivelyListening)
                MainActor.assumeIsolated { self.ghostRecordingChanged() }
                self.refresh()
                if snapshot.phase.isEffectivelyIdleForUpdate && snapshot.pendingSlicesCount == 0 {
                    self.onUpdater { $0.notifyIdle() }
                }
            }
        }
        ambientController.onMutedPeersChanged = { [weak self] names in
            DispatchQueue.main.async {
                guard let self else { return }
                self.ambientSearch?.reset()
                if self.store?.activeAmbientMutedPeers != names {
                    self.store?.activeAmbientMutedPeers = names
                }
                let summaries = self.ambientController.activeMutedPeers
                if self.store?.activeAmbientMutedPeerSummaries != summaries {
                    self.store?.activeAmbientMutedPeerSummaries = summaries
                }
            }
        }
        ambientController.onEpisodeUpdated = { [weak self] sessionId in
            DispatchQueue.main.async {
                guard let self else { return }
                self.store?.reloadMeetings()
                if self.store?.selectedMeetingId == sessionId {
                    self.store?.selectMeeting(id: sessionId)
                }
            }
        }
        ambientController.onAmbientAlert = { [weak self] event in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.hookEngine.hasActiveSubscriber(for: .ambientAlert) {
                    self.hookEngine.emit(.ambientAlert(event))
                }
                if self.config.hud {
                    self.hud.flash(symbol: event.symbol, event.title, detail: event.detail, for: 5.0)
                }
                if self.config.sounds {
                    self.playSound(.press)
                }
            }
        }
        ambientController.onOpenLoopsUpdated = { [weak self] loops in
            DispatchQueue.main.async {
                self?.openLoopsDidUpdate(loops)
            }
        }
        ambientController.onOpenLoopsDocumentIngested = { [weak self] doc in
            DispatchQueue.main.async {
                self?.checkOpenLoopCompletions(in: doc)
            }
        }
        ambientController.onForgotten = { [weak self] receipt in
            guard let self, self.hookEngine.hasActiveSubscriber(for: .privacyForgotten) else { return }
            self.hookEngine.emit(
                .privacyForgotten(
                    sessionIds: receipt.sessionIds, loopIds: receipt.loopIds, window: receipt.window, at: receipt.at))
        }
        ambientController.onCuesUpdated = { [weak self] cues in
            DispatchQueue.main.async {
                if self?.store?.ambientCues != cues {
                    self?.store?.ambientCues = cues
                }
            }
        }
        // A first slice's photos were given their session, or Forget removed some.
        ambientController.onMediaUpdated = { [weak self] in
            DispatchQueue.main.async { self?.store?.reloadSyncedMedia() }
        }
        ambientController.onDayCoverWithdrawn = { [weak self] in
            DispatchQueue.main.async { self?.store?.homeDayCoversChanged() }
        }
        ambientController.onEpisodeEarlyTitle = { [weak self] doc in
            DispatchQueue.main.async {
                guard let self, MeetingTitleGenerator.isAvailable else { return }
                self.generateAmbientTitle(for: doc, notes: "", source: .early, completion: nil)
            }
        }
        ambientController.onEpisodeClosedForTitle = { [weak self] doc, notes in
            DispatchQueue.main.async {
                guard let self else { return }
                // `ambient.episode_finalized` is separate from `meeting.finalized` so meeting agents
                // never auto-run on ambient snippets. It fires whether or not a title is generated.
                let dir = MeetingStore.sessionDirectory(id: doc.id)
                let needsTitle = AmbientTitlePolicy.shouldGenerateAtClose(
                    userTitle: MeetingStore.loadTitleOverride(in: dir),
                    generated: MeetingStore.loadGeneratedTitle(in: dir),
                    currentTitle: doc.title,
                    wordCount: AmbientTitlePolicy.wordCount(of: doc))
                guard needsTitle, MeetingTitleGenerator.isAvailable else {
                    self.emitMeetingFinalized(doc, reason: .initial, ambient: true)
                    return
                }
                self.generateAmbientTitle(for: doc, notes: notes, source: .final) { [weak self] latest in
                    self?.emitMeetingFinalized(latest, reason: .initial, ambient: true)
                }
            }
        }
    }

    /// LLM title for an ambient episode (early while open, final / refined at close), written to
    /// the `title.generated` sidecar through the controller so it never races slice commits and
    /// never overrides a user rename. `completion` runs once (title settled or 15 s elapsed).
    private func generateAmbientTitle(
        for doc: MeetingTranscriptDocument,
        notes: String,
        source: MeetingTitleSource,
        completion: ((MeetingTranscriptDocument) -> Void)?
    ) {
        let keepWarm = config.localPolish || speaker.isSpeaking
        let dir = MeetingStore.sessionDirectory(id: doc.id)
        let words = AmbientTitlePolicy.wordCount(of: doc)
        let once = OnceGate()
        let finish: (MeetingTranscriptDocument?) -> Void = { latest in
            guard let completion, once.claim() else { return }
            completion(latest ?? MeetingStore.loadTranscript(in: dir) ?? doc)
        }
        if completion != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.hookTitleWaitSeconds) { finish(nil) }
        }
        Task { @MainActor [weak self] in
            let generated = await MeetingTitleGenerator.generate(for: doc, notes: notes, keepServerWarm: keepWarm)
            guard let self, let title = generated, MeetingStore.loadTitleOverride(in: dir) == nil else {
                finish(nil)
                return
            }
            self.ambientController.applyGeneratedTitle(
                sessionId: doc.id, title: title, source: source, wordCount: words
            ) { updated in
                if updated != nil { Log.info("ambient: applied \(source.rawValue) title to \(doc.id)") }
                finish(updated)
            }
        }
    }

    private func forgetAmbient(_ window: AmbientRecordingController.ForgetWindow, completion: ((Int) -> Void)? = nil) {
        ambientSearch?.reset()
        catchUpPrivacyClosed()
        // Which moments it reaches is only known once it is done.
        store?.withholdRelated(nil)
        ambientController.forget(window) { [weak self] count in
            guard let self else { return }
            self.catchUpPrivacyClosed()
            self.store?.releaseRelated(nil)
            self.store?.reloadMeetings()
            self.store?.reloadSyncedMedia()
            if self.config.hud && self.phase.isIdle && !self.speaker.isSpeaking {
                let detail = count == 0
                    ? "Cleared in-memory buffer"
                    : (count == 1 ? "Permanently removed 1 ambient episode" : "Permanently removed \(count) ambient episodes")
                self.hud.flash(symbol: "eraser.fill", "Forgot \(window.label)", detail: detail, for: 2.4)
            }
            completion?(count)
        }
    }

    private func enforceMeetingStoragePolicy() {
        let budgetBytes = Int64(max(0.5, config.meetingStorageBudgetGB) * 1_073_741_824.0)
        let maxAgeDays = config.meetingAudioRetentionDays > 0 ? config.meetingAudioRetentionDays : nil
        let activeId = meetingController.activeSessionID ?? ambientController.snapshot.activeEpisodeId
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let evicted = MeetingRetentionManager.enforcePolicy(
                budgetBytes: budgetBytes,
                maxAudioAgeDays: maxAgeDays,
                activeSessionId: activeId)
            DispatchQueue.main.async {
                self?.store?.reloadMeetings()
                if evicted > 0 {
                    Log.info("meeting retention: evicted audio from \(evicted) older unpinned session(s)")
                }
            }
        }
    }

    @objc private func toggleAmbientPrivacyMuteFromMenu() {
        let isMuted: Bool = {
            if case .privacyMuted = ambientController.snapshot.phase { return true }
            return false
        }()
        ambientController.setPrivacyMuted(!isMuted, durationSeconds: nil)
    }

    @objc private func snoozeAmbient15mFromMenu() {
        ambientController.setPrivacyMuted(true, durationSeconds: 15 * 60)
    }

    @objc private func snoozeAmbient1hFromMenu() {
        ambientController.setPrivacyMuted(true, durationSeconds: 60 * 60)
    }

    @objc private func snoozeAmbientTomorrowFromMenu() {
        let cal = Calendar.current
        let now = Date()
        let secs: TimeInterval
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
           let target = cal.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) {
            secs = max(300, target.timeIntervalSince(now))
        } else {
            secs = 12 * 3600
        }
        ambientController.setPrivacyMuted(true, durationSeconds: secs)
    }

    @objc private func forgetAmbient15mFromMenu() { forgetAmbient(.last15Minutes) }
    @objc private func forgetAmbient1hFromMenu() { forgetAmbient(.lastHour) }
    @objc private func forgetAmbientEpisodeFromMenu() { forgetAmbient(.currentEpisode) }

    private func startMeetingIPCServer() {
        let server = MeetingIPCServer { [weak self] req, reply in
            DispatchQueue.main.async {
                guard let self else {
                    reply(MeetingIPCResponse(ok: false, sessionId: nil, message: nil, error: "Yap daemon is shutting down."))
                    return
                }
                switch req.command {
                case "start":
                    let mode = req.mode.flatMap(MeetingCaptureMode.init(rawValue:))
                    let lang = req.lang.flatMap(MeetingLanguageMode.init(rawValue:))
                    let result = self.startMeetingRecording(
                        title: req.title, modeOverride: mode, languageOverride: lang, fromExternalIPC: true,
                        hookDepth: req.hookDepth ?? 0)
                    switch result {
                    case .success(let id):
                        reply(MeetingIPCResponse(
                            ok: true, sessionId: id,
                            message: "Started meeting recording (\(id)).", error: nil))
                    case .failure(let error):
                        reply(MeetingIPCResponse(
                            ok: false, sessionId: nil, message: nil,
                            error: error.localizedDescription))
                    }
                case "stop":
                    guard self.meetingController.isRecording else {
                        reply(MeetingIPCResponse(
                            ok: false, sessionId: nil, message: nil,
                            error: "No meeting is currently recording."))
                        return
                    }
                    let id = self.meetingController.activeSessionID
                    self.stopMeetingRecording(hookDepth: req.hookDepth ?? 0)
                    reply(MeetingIPCResponse(
                        ok: true, sessionId: id,
                        message: "Stopped meeting recording and queued finalization.", error: nil))
                case "ambient-on":
                    var next = self.config
                    next.ambientEnabled = true
                    self.applyConfig(next, persist: true)
                    self.ambientController.setPrivacyMuted(false, durationSeconds: nil)
                    reply(MeetingIPCResponse(
                        ok: true, sessionId: self.ambientController.snapshot.activeEpisodeId,
                        message: "Always-On Ambient recording enabled.", error: nil))
                case "ambient-off":
                    var next = self.config
                    next.ambientEnabled = false
                    self.applyConfig(next, persist: true)
                    reply(MeetingIPCResponse(
                        ok: true, sessionId: nil,
                        message: "Always-On Ambient recording disabled.", error: nil))
                case "ambient-pause":
                    let secs = req.minutes.map { TimeInterval(max(1, $0) * 60) }
                    self.ambientController.setPrivacyMuted(true, durationSeconds: secs)
                    let msg = req.minutes.map { "Ambient privacy-muted for \($0) minutes." } ?? "Ambient privacy-muted."
                    reply(MeetingIPCResponse(ok: true, sessionId: nil, message: msg, error: nil))
                case "ambient-resume":
                    self.ambientController.setPrivacyMuted(false, durationSeconds: nil)
                    reply(MeetingIPCResponse(ok: true, sessionId: self.ambientController.snapshot.activeEpisodeId, message: "Ambient listening resumed.", error: nil))
                case "ambient-forget":
                    let window = AmbientRecordingController.ForgetWindow(rawValue: req.window ?? "15m") ?? .last15Minutes
                    self.forgetAmbient(window) { count in
                        let msg = count == 0
                            ? "Cleared ambient in-memory buffer (\(window.label))."
                            : "Permanently removed \(count) ambient episode(s) (\(window.label))."
                        reply(MeetingIPCResponse(ok: true, sessionId: nil, message: msg, error: nil))
                    }
                case "loops-complete", "loops-reopen", "loops-dismiss":
                    let change: OpenLoopChange = req.command == "loops-complete"
                        ? .completed : (req.command == "loops-reopen" ? .reopened : .dismissed)
                    guard let id = req.loopId,
                          let loop = self.applyOpenLoopChange(id: id, change: change, depth: req.hookDepth ?? 0)
                    else {
                        reply(MeetingIPCResponse(
                            ok: false, sessionId: nil, message: nil, error: "No open loop \"\(req.loopId ?? "")\"."))
                        return
                    }
                    reply(MeetingIPCResponse(
                        ok: true, sessionId: loop.sessionId, message: "\(change.rawValue): \(loop.text)", error: nil))
                case "makima-status":
                    let info = self.makimaAssistant?.diagnostics
                    let snap = self.ambientController.snapshot
                    let status: String
                    if info == nil { status = "MAKIMA is off" }
                    else if self.config.paused || !snap.isActivelyListening { status = "Ambient is paused or off" }
                    else if !self.ambientController.activeMutedPeers.isEmpty { status = "Nearby privacy mute" }
                    else if !self.state.modelReady { status = "Loading speech model" }
                    else if !self.state.accessibility { status = "Accessibility permission required" }
                    else if !self.phase.isIdle || self.speaker.isSpeaking { status = "Dictation or playback active" }
                    else if !self.config.hooksEnabled { status = "Event Hooks are off" }
                    else { status = "Ambient microphone active" }
                    var result: [String: Any] = ["status": status,
                        "activeCommands": self.store?.makimaCommands.activeMakimaCommands.count ?? 0,
                        "counts": info?.counts ?? [:]]
                    if let info, let last = info.last, let at = info.lastAt {
                        result["last"] = last.rawValue
                        result["at"] = ISO8601DateFormatter().string(from: at)
                    }
                    let data = try? JSONSerialization.data(withJSONObject: result)
                    reply(MeetingIPCResponse(ok: data != nil, sessionId: nil,
                        message: data.flatMap { String(data: $0, encoding: .utf8) }, error: nil))
                case "reload-data":
                    self.reloadDataChangedOnDisk()
                    reply(MeetingIPCResponse(ok: true, sessionId: nil, message: "Reloaded.", error: nil))
                case "ambient-status":
                    let snap = self.ambientController.snapshot
                    let routePart = snap.routeReason.isEmpty ? "" : " · \(snap.routeReason)"
                    let deferredPart = snap.isDeferredByThermalOrBattery ? " · deferred (battery/thermal)" : ""
                    reply(MeetingIPCResponse(
                        ok: true,
                        sessionId: snap.activeEpisodeId,
                        message: "\(snap.isEnabled ? "on" : "off") (\(snap.phase.savedLabel)\(routePart)\(deferredPart))",
                        error: nil))
                default:
                    reply(MeetingIPCResponse(
                        ok: false, sessionId: self.meetingController.activeSessionID,
                        message: self.meetingController.isRecording ? "recording" : "idle", error: nil))
                }
            }
        }
        server.start()
        meetingIPCServer = server
    }

    private var shouldShowMeetingHUD: Bool {
        guard meetingController.isRecording else { return false }
        if meetingHUDMinimized { return false }
        return config.hud || meetingStartedExternally || meetingHUDExplicitlyShown
    }

    private func restoreMeetingHUDIfNeeded() {
        if shouldShowMeetingHUD {
            meetingHUD.show(
                elapsed: MeetingFormatting.clock(meetingController.elapsedSeconds),
                dualChannel: meetingController.activeCaptureMode == .dualChannel,
                title: meetingController.activeTitle,
                isPaused: meetingController.isPaused,
                systemAudioWarning: meetingController.systemAudioWarning,
                notes: store?.activeMeetingNotes)
        } else {
            meetingHUD.hide()
        }
        updateMeetingStatusBarButton()
    }

    private func updateMeetingStatusBarButton() {
        guard let statusItem, let button = statusItem.button else { return }
        if meetingController.isRecording && !shouldShowMeetingHUD {
            let clock = MeetingFormatting.clock(meetingController.elapsedSeconds)
            let isPaused = meetingController.isPaused
            statusItem.length = NSStatusItem.variableLength
            button.imagePosition = .imageLeading
            let attr = NSMutableAttributedString(
                string: isPaused ? " ⏸ " : " ● ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                    .foregroundColor: isPaused ? NSColor.systemOrange : NSColor.systemRed,
                    .baselineOffset: 1.0,
                ])
            attr.append(NSAttributedString(
                string: clock,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.labelColor,
                ]))
            button.attributedTitle = attr
            button.toolTip = isPaused
                ? "Yap — Meeting Paused (\(clock)). Click for controls."
                : "Yap — Recording Meeting (\(clock)). Click for controls."
        } else {
            statusItem.length = NSStatusItem.squareLength
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.toolTip = meetingController.isRecording
                ? (meetingController.isPaused
                    ? "Yap — Meeting Paused (\(MeetingFormatting.clock(meetingController.elapsedSeconds)))"
                    : "Yap — Recording Meeting (\(MeetingFormatting.clock(meetingController.elapsedSeconds)))")
                : "Yap"
        }
    }

    private func minimizeMeetingHUD() {
        guard meetingController.isRecording else { return }
        meetingHUDMinimized = true
        meetingHUDExplicitlyShown = false
        restoreMeetingHUDIfNeeded()
        updateStatusItems()
    }

    @objc private func toggleMeetingHUDMinimized() {
        guard meetingController.isRecording else { return }
        if meetingHUDMinimized || !shouldShowMeetingHUD {
            meetingHUDMinimized = false
            meetingHUDExplicitlyShown = true
        } else {
            meetingHUDMinimized = true
            meetingHUDExplicitlyShown = false
        }
        restoreMeetingHUDIfNeeded()
        updateStatusItems()
    }

    @objc private func openActiveMeetingFromMenu() {
        store?.showingSpeakerProfiles = false
        store?.selectMeeting(id: nil)
        store?.viewingLiveMeeting = meetingController.isRecording
        openSettings(tab: .home)
    }

    @objc private func openMeetingFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        store?.showingSpeakerProfiles = false
        store?.viewingLiveMeeting = false
        store?.selectMeeting(id: id)
        openSettings(tab: .home)
    }

    private func toggleMeetingRecording() {
        if meetingController.isRecording {
            playSound(.release)
            stopMeetingRecording()
        } else {
            playSound(.press)
            _ = startMeetingRecording(title: nil)
        }
    }

    @objc private func startMeetingFromMenu() {
        _ = startMeetingRecording(title: nil)
    }

    @objc private func toggleQuickCaptureFromMenu() {
        guard let store else { return }
        quickCaptureController.toggle(store: store)
    }

    // MARK: - Rewrite Selection and Scan to Cursor

    private func configureCaretTools() {
        rewriteCapsule.onOutcome = { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .replaced: break
            case .copied(let refusal):
                self.hud.flash(symbol: "doc.on.clipboard.fill", "Copied", detail: refusal.reason, for: 2.6)
            case .unchanged:
                self.hud.flash(symbol: "text.badge.checkmark", "No changes suggested")
            case .failed(let reason):
                self.hud.flash(symbol: "exclamationmark.triangle.fill", reason, for: 2.2)
            }
        }
        quickCaptureController.onWillShow = { [weak self] in
            guard let self else { return }
            self.scanToCursor.hide()
            self.fieldBeforeQuickCapture = nil
            self.scanToCursor.currentTarget { [weak self] in self?.fieldBeforeQuickCapture = $0 }
        }
        quickCaptureController.onScanText = { [weak self] in
            // A beat for the keyboard to go back to the app in front.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self?.openScanToCursor() }
        }
    }

    @objc private func rewriteSelection() {
        guard !config.paused, phase.isIdle else { return }
        if rewriteCapsule.isActive {
            rewriteCapsule.dismiss()
            return
        }
        rewriteCapsule.begin(atCaret: config.anchorPillAtCaret)
    }

    @objc private func toggleScanToCursor() {
        guard !config.paused else { return }
        if scanToCursor.isActive {
            scanToCursor.hide()
            return
        }
        fieldBeforeQuickCapture = nil
        openScanToCursor()
    }

    private func openScanToCursor() {
        guard !config.paused else { return }
        let fallback = fieldBeforeQuickCapture
        fieldBeforeQuickCapture = nil
        // One camera at a time.
        if quickCaptureController.isVisible { quickCaptureController.hide() }
        var live: (label: String, attach: (String) -> Void)?
        if let store, config.ambientEnabled || meetingController.isRecording {
            live = (store.attachmentTargetLabel, { [weak store] text in
                guard let store else { return }
                store.attachments.attach(
                    data: Data(text.utf8), fileExtension: "txt", as: .droppedFile, target: store.liveAttachmentTarget,
                    displayName: Self.truncated(text, to: 40))
            })
        }
        scanToCursor.open(fallback: fallback, live: live)
    }

    @objc private func stopMeetingFromMenu() {
        stopMeetingRecording()
    }

    @objc private func endRoomForAllFromMenu() {
        stopMeetingRecording(endRoomForAll: true)
    }

    @objc private func togglePauseMeetingFromMenu() {
        togglePauseMeetingRecording()
    }

    private func togglePauseMeetingRecording() {
        guard meetingController.isRecording else { return }
        meetingController.togglePause()
        playSound(meetingController.isPaused ? .release : .press)
    }

    @discardableResult
    private func startMeetingRecording(
        title: String? = nil,
        modeOverride: MeetingCaptureMode? = nil,
        languageOverride: MeetingLanguageMode? = nil,
        initialMicSamples: [Float] = [],
        fromExternalIPC: Bool = false,
        hookDepth: Int = 0
    ) -> Result<String, Error> {
        // Whoever is in a meeting with contacts was told that only words are taken down. This would take their voices.
        // Nor while they are being let into one.
        if let session = store?.spaces.table.session, let obstacle = YapSpaceWords.recordingObstacle(session.phase) {
            hud.flash(symbol: "person.2.fill", session.isSeated ? "End the meeting with contacts first" : "Still joining a meeting with contacts")
            return .failure(NSError(domain: "Yap", code: 12, userInfo: [NSLocalizedDescriptionKey: obstacle]))
        }
        store?.chats.voice.giveWay()
        store?.spaces.voice.giveWay()
        // A meeting owns the microphone; an unfinished voice sample is dropped, never half-saved.
        if voiceSampleRecorder != nil {
            cancelVoiceSampleRecording(message: "Voice sample cancelled — a meeting started.")
        }
        guard state.microphone == "granted" else {
            hud.flash(symbol: "mic.slash.fill", "Microphone access needed")
            return .failure(NSError(
                domain: "Yap", code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Microphone access is required before starting a meeting."]))
        }
        // Nobody can let them in any more once this records. They can still join afterwards.
        if let session = store?.spaces.table.session, session.phase == .unheard { session.leave() }
        let useAutoCapture = modeOverride == nil && config.meetingCaptureAuto
        let mode = modeOverride ?? (useAutoCapture ? .dualChannel : config.meetingCaptureMode)
        let lang = languageOverride ?? config.meetingLanguage
        meetingController.localDisplayName = config.resolvedCollabDisplayName
        collab.refreshSelfVoiceCard()
        ambientController.setPausedForManualMeeting(true)
        Task { await LocalImageGenerator.shared.cancelActiveBackgroundCoverRender() }
        do {
            try meetingController.start(
                title: title,
                captureMode: mode,
                excludeMediaApps: useAutoCapture,
                languageMode: lang,
                initialMicSamples: initialMicSamples
            )
            meetingStartedExternally = fromExternalIPC
            meetingHUDMinimized = false
            meetingHUDExplicitlyShown = false
            store?.showingSpeakerProfiles = false
            store?.selectMeeting(id: nil)
            store?.viewingLiveMeeting = true
            store?.activeMeetingNotes = ""
            resetActiveMeetingMoments(sessionId: meetingController.activeSessionID, moments: [])
            meetingHUD.syncNotes("")
            meetingHUD.setNotesExpanded(false)
            refresh()
            store?.reloadMeetings()
            restoreMeetingHUDIfNeeded()
            if let id = meetingController.activeSessionID {
                hookEngine.emit(
                    .meetingStarted(
                        meetingId: id, title: meetingController.activeTitle,
                        captureMode: meetingController.activeCaptureMode.rawValue, languageMode: lang.rawValue,
                        isCollaborative: meetingController.isInCollabRoom, resumed: false, depth: hookDepth))
            }
            return .success(meetingController.activeSessionID ?? "")
        } catch {
            ambientController.setPausedForManualMeeting(false)
            Log.info("meeting start failed: \(error.localizedDescription)")
            hud.flash(symbol: "exclamationmark.triangle.fill", "Could not start meeting", detail: error.localizedDescription, for: 2.8)
            return .failure(error)
        }
    }

    @discardableResult
    private func resumeMeetingRecording(id: String) -> Result<String, Error> {
        guard state.microphone == "granted" else {
            hud.flash(symbol: "mic.slash.fill", "Microphone access needed")
            return .failure(NSError(
                domain: "Yap", code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Microphone access is required before resuming a meeting."]))
        }
        guard !meetingController.isRecording else {
            hud.flash(symbol: "exclamationmark.triangle.fill", "Meeting already recording", for: 2.2)
            return .failure(NSError(
                domain: "Yap", code: 10,
                userInfo: [NSLocalizedDescriptionKey: "Stop the current meeting before resuming another."]))
        }
        flushPendingNotesSave()
        meetingController.localDisplayName = config.resolvedCollabDisplayName
        let dir = MeetingStore.sessionDirectory(id: id)
        ambientController.setPausedForManualMeeting(true)
        do {
            let resumed = try meetingController.resume(
                sessionDirectory: dir,
                excludeMediaApps: config.meetingCaptureAuto
            )
            meetingStartedExternally = false
            meetingHUDMinimized = false
            meetingHUDExplicitlyShown = false
            store?.showingSpeakerProfiles = false
            store?.selectMeeting(id: nil)
            store?.viewingLiveMeeting = true
            store?.activeMeetingNotes = resumed.existingNotes
            resetActiveMeetingMoments(sessionId: resumed.id, moments: MeetingStore.loadMoments(in: dir))
            meetingHUD.syncNotes(resumed.existingNotes)
            meetingHUD.setNotesExpanded(false)
            updateMeetingStatusBarButton()
            refresh()
            store?.reloadMeetings()
            restoreMeetingHUDIfNeeded()
            hookEngine.emit(
                .meetingStarted(
                    meetingId: resumed.id, title: resumed.title,
                    captureMode: meetingController.activeCaptureMode.rawValue,
                    languageMode: config.meetingLanguage.rawValue, isCollaborative: meetingController.isInCollabRoom,
                    resumed: true))
            return .success(resumed.id)
        } catch {
            ambientController.setPausedForManualMeeting(false)
            Log.info("meeting resume failed: \(error.localizedDescription)")
            hud.flash(symbol: "exclamationmark.triangle.fill", "Could not resume meeting", detail: error.localizedDescription, for: 2.8)
            return .failure(error)
        }
    }

    /// Saves the Voice IDs room-mates shared during a meeting into `voiceprints.json`.
    private func saveRoomVoiceIDs(meetingId: String) {
        let dir = MeetingStore.sessionDirectory(id: meetingId)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let cards = CollabRoomVoiceIDs.unsaved(in: dir, local: SpeakerVoiceprintStore.load())
            // The user pressed Save, so these are applied, with a receipt each.
            for card in cards {
                VoiceprintSyncEngine.receive([card], from: SyncPeer(id: "card:\(card.id)", name: card.name, kind: .mac), accepted: true)
            }
            var stored = CollabRoomVoiceIDs.load(in: dir)
            stored.dismissed = true
            stored.save(in: dir)
            DispatchQueue.main.async {
                self?.store?.reloadMeetings()
                if !cards.isEmpty {
                    self?.hud.flash(symbol: "person.crop.circle.badge.checkmark", "Voice IDs saved", detail: cards.map(\.name).joined(separator: ", "), for: 2.2)
                }
            }
        }
    }

    private func dismissRoomVoiceIDs(meetingId: String) {
        let dir = MeetingStore.sessionDirectory(id: meetingId)
        var stored = CollabRoomVoiceIDs.load(in: dir)
        stored.dismissed = true
        stored.save(in: dir)
        store?.selectedMeetingRoomVoiceIDs = []
    }

    private func stopMeetingRecording(endRoomForAll: Bool = false, hookDepth: Int = 0) {
        guard meetingController.isRecording else { return }
        // Keep whatever was typed in an open Quick-Note before the notes are captured below.
        meetingHUD.commitComposer(keepText: true)
        flushPendingNotesSave()
        let stoppedId = meetingController.activeSessionID
        let stoppedTitle = meetingController.activeTitle
        let stoppedElapsed = meetingController.currentSessionSeconds
        let savedNotes = store?.activeMeetingNotes ?? ""
        let hasNotes = !savedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let stoppedId, hasNotes {
            MeetingStore.saveNotes(savedNotes, in: MeetingStore.sessionDirectory(id: stoppedId))
        }
        meetingStartedExternally = false
        meetingHUDMinimized = false
        meetingHUDExplicitlyShown = false
        meetingHUD.hide()
        MainActor.assumeIsolated { ghost?.settleHold() }
        let queued = meetingController.stop(
            config: config,
            pendingExcludedSpanStart: dictationSpanStartUptime ?? ttsSpanStartUptime ?? readBackSpanStartUptime,
            hasNotes: hasNotes,
            endRoomForAll: endRoomForAll)
        ambientController.setPausedForManualMeeting(false)
        if let stoppedId {
            // Always fires, even when the recording is discarded as empty right after.
            hookEngine.flushNotes(meetingId: stoppedId)
            hookEngine.emit(
                .meetingStopped(
                    meetingId: stoppedId, title: stoppedTitle, elapsedSeconds: stoppedElapsed, hasNotes: hasNotes,
                    queuedForFinalization: queued, depth: hookDepth))
        }
        store?.viewingLiveMeeting = false
        if queued, let stoppedId {
            // Keep the just-stopped meeting open so the user can keep tidying notes while diarization runs.
            store?.selectedMeetingNotes = savedNotes
            store?.selectMeeting(id: stoppedId)
        } else if !queued {
            // Too short to keep: its folder is gone, and nothing is kept for it.
            if let stoppedId, !FileManager.default.fileExists(atPath: MeetingStore.sessionDirectory(id: stoppedId).path) {
                forgetSyncedPhotos(ofMeeting: stoppedId)
            }
            if store?.selectedMeetingId == stoppedId {
                store?.selectMeeting(id: nil)
            }
            if config.hud && phase.isIdle && !speaker.isSpeaking {
                hud.flash(symbol: "waveform.slash", "No speech detected", detail: "Empty meeting discarded", for: 2.2)
            }
        }
        updateMeetingStatusBarButton()
        refresh()
        store?.reloadMeetings()
        onUpdater { $0.notifyIdle() }
    }

    private func deleteMeetingSession(id: String) {
        if id == meetingController.activeSessionID || meetingController.pendingFinalizingSessionIds.contains(id) {
            hud.flash(symbol: "exclamationmark.triangle.fill", "Meeting is active", detail: "Stop or wait for finalization first.", for: 2.2)
            return
        }
        do {
            try MeetingStore.deleteSession(id: id, activeSessionId: meetingController.activeSessionID)
            forgetSyncedPhotos(ofMeeting: id)
            store?.removeMeetingLoops(id: id)
            if store?.selectedMeetingId == id {
                store?.selectMeeting(id: nil)
            }
            store?.reloadMeetings()
        } catch {
            hud.flash(symbol: "exclamationmark.triangle.fill", "Could not delete", detail: error.localizedDescription, for: 2.5)
        }
    }

    /// A meeting left this Mac (deleted, or discarded as empty): the photos a paired iPhone
    /// sent for it go with it, and a day cover made from one is withdrawn. A picture that is
    /// Ambient's as well stays for Ambient. Off the main thread: it reads the whole folder.
    private func forgetSyncedPhotos(ofMeeting id: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let pruned = MeetingSyncedPhotos.forgetMeeting(id: id)
            // What was dropped, snapped or grabbed on this Mac for the meeting goes with it.
            let attachments = AmbientLocalAttachmentStore.pruneMeeting(id: id)
            guard pruned.changedMedia || pruned.withdrewDayCover || attachments > 0 else { return }
            // A photo that went was an Ambient moment's too (a moment made a meeting, or one
            // that could not be handed over): `recent.md` stops telling of it.
            for moment in pruned.removedAmbientSessions.sorted() {
                self?.ambientController.refreshAgentContextForRemovedMedia(ofSession: moment)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.store?.reloadSyncedMedia()
                if pruned.withdrewDayCover { self.store?.homeDayCoversChanged() }
            }
        }
    }

    private func refinalizeMeetingSession(id: String) {
        if id == meetingController.activeSessionID {
            hud.flash(symbol: "exclamationmark.triangle.fill", "Meeting is still recording", for: 2.2)
            return
        }
        let dir = MeetingStore.sessionDirectory(id: id)
        meetingController.finalizeSessionDirectory(dir, config: config)
        refresh()
        store?.reloadMeetings()
    }

    private func renameMeetingSpeaker(id: String, speakerId: String, displayName rawDisplayName: String) {
        // "hitesh" resolves to the enrolled "Hitesh" so one person never splits across casings.
        let displayName = SpeakerVoiceprintStore.canonicalName(
            for: rawDisplayName, enrolled: SpeakerVoiceprintStore.load().map(\.name))
        // Serialized with ambient slice commits; closed sessions fall through to MeetingStore.
        ambientController.applySpeakerEdit(
            sessionId: id, speakerId: speakerId, name: displayName, enrollVoiceprint: true
        ) { [weak self] updated in
            guard let self, let updated else { return }
            self.store?.meetingsRevision &+= 1
            self.store?.reloadMeetings()
            self.store?.selectMeeting(id: updated.id)
            self.harvestAndRetroactivelyMatchSpeaker(sessionId: updated.id, speakerName: displayName, markAsSelf: false)
            self.refreshEnrolledSpeakerNamesIfStale(force: true)
        }
    }

    private func tagMeetingSpeakerAsMe(id: String, speakerId: String) {
        let name = store?.selfVoiceProfile?.name ?? config.resolvedCollabDisplayName
        ambientController.applySpeakerEdit(
            sessionId: id, speakerId: speakerId, name: name, markAsSelf: true, enrollVoiceprint: true
        ) { [weak self] updated in
            guard let self, let updated else { return }
            self.collab.refreshSelfVoiceCard()
            self.store?.meetingsRevision &+= 1
            self.store?.reloadMeetings()
            self.store?.selectMeeting(id: updated.id)
            self.harvestAndRetroactivelyMatchSpeaker(sessionId: updated.id, speakerName: name, markAsSelf: true)
        }
    }

    /// Background pass triggered after labeling/confirming a speaker: immediately propagates the
    /// newly updated voiceprint across other saved meetings & Ambient episodes, then extracts
    /// diverse turn-level voice clips from this session's audio and re-matches once enriched.
    private func harvestAndRetroactivelyMatchSpeaker(sessionId: String, speakerName: String, markAsSelf: Bool, reviewedIDs: Set<String>? = nil) {
        let sensitivity = config.speakerMatchSensitivity
        Task.detached(priority: .utility) { [weak self] in
            let firstPass = MeetingStore.retroactivelyMatchSavedSessions(
                sensitivity: sensitivity, excludingSessionId: sessionId)
            if firstPass.updatedSessions > 0 {
                await MainActor.run { [weak self] in
                    self?.store?.meetingsRevision &+= 1
                    self?.store?.reloadMeetings()
                }
            }
            let added = await MeetingFinalizer.harvestMultiTurnVoiceSamples(
                sessionId: sessionId, speakerName: speakerName, markAsSelf: markAsSelf, reviewedIDs: reviewedIDs)
            if added > 0 {
                let secondPass = MeetingStore.retroactivelyMatchSavedSessions(
                    sensitivity: sensitivity, excludingSessionId: sessionId)
                Log.info("voiceprints: harvested \(added) turn clip(s); retroactively updated \(secondPass.updatedSessions) session(s)")
                await MainActor.run { [weak self] in
                    self?.store?.meetingsRevision &+= 1
                    self?.store?.reloadMeetings()
                    if markAsSelf { self?.collab.refreshSelfVoiceCard() }
                }
            }
        }
    }

    /// Runs any pending cheap local data migrations once in the background after an update,
    /// refreshing Meetings / Ambient / Vibes views and scheduling off-ANE mood backfill if needed.
    private func runBackgroundDataMigrationsIfNeeded() {
        let sensitivity = config.speakerMatchSensitivity
        let wantsMoodBackfill = config.meetingEmotionHeatmap
        Task.detached(priority: .utility) { [weak self] in
            guard let report = DataMigrationRunner.runIfNeeded(sensitivity: sensitivity) else { return }
            Log.info(
                "migration: v\(report.fromVersion)->v\(report.toVersion) "
                + "repaired=\(report.repairedEmbeddingsSessions) "
                + "backfilled=\(report.backfilledVoiceprintSamples) "
                + "updatedSessions=\(report.retroactivelyUpdatedSessions) "
                + "(labeled=\(report.newlyLabeledSpeakers), suggested=\(report.newlySuggestedSpeakers))"
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.collab.refreshSelfVoiceCard()
                self.store?.meetingsRevision &+= 1
                self.store?.reloadMeetings()
                if report.shouldTriggerMoodBackfill && wantsMoodBackfill && MeetingEmotionAnalyzer.isModelCached {
                    self.store?.scanUntaggedMeetingsForMood(forceRescan: false)
                }
            }
        }
        speakerCollapseMigrationRunner.start(
            initialDelaySeconds: 8.0,
            busyBackoffSeconds: 10.0,
            betweenMeetingsDelaySeconds: 2.0,
            configProvider: { [weak self] in
                let app = self
                return await MainActor.run { app?.config ?? Config.load() }
            },
            isBusy: { [weak self] in
                let app = self
                return await MainActor.run {
                    guard let app else { return true }
                    return !app.phase.isIdle
                        || app.speaker.isSpeaking
                        || app.meetingController.isRecording
                        || app.meetingController.isFinalizing
                }
            },
            activeSessionIDs: { [weak self] in
                let app = self
                return await MainActor.run {
                    guard let app else { return (nil, []) }
                    return (
                        app.meetingController.activeSessionID,
                        app.meetingController.pendingFinalizingSessionIds
                    )
                }
            },
            onSessionMigrated: { [weak self] sessionId in
                let app = self
                await MainActor.run {
                    guard let app else { return }
                    app.store?.meetingsRevision &+= 1
                    app.store?.reloadMeetings()
                    if app.store?.selectedMeetingId == sessionId {
                        app.store?.selectMeeting(id: sessionId)
                    }
                }
            },
            onActivityChange: { [weak self] _ in
                let app = self
                await MainActor.run {
                    app?.hud.refreshResourcePressure()
                }
            }
        )
    }

    /// After an ambient Save / rename / bookmark: refresh lists, bump the revision the Ambient
    /// Timeline and Vibes observe, and re-open the session if it is selected.
    private func ambientUserEditApplied(sessionId: String) {
        store?.meetingsRevision &+= 1
        store?.reloadMeetings()
        if store?.selectedMeetingId == sessionId {
            store?.selectMeeting(id: sessionId)
        }
    }

    private func renameMeetingTitle(id: String, title: String) {
        if let updated = try? MeetingStore.renameTitle(id: id, title: title) {
            store?.reloadMeetings()
            // Re-read only a meeting that is already open: renaming an ambient moment from the
            // Ambient tab must never select it into MEETINGS.
            if store?.selectedMeetingId == id || store?.selectedMeetingId == updated.id {
                store?.selectMeeting(id: updated.id)
            }
        }
    }

    private func regenerateMeetingTitle(id: String) {
        let dir = MeetingStore.sessionDirectory(id: id)
        guard let doc = MeetingStore.loadTranscript(in: dir) else { return }
        let notes = store?.selectedMeetingId == id
            ? (store?.selectedMeetingNotes ?? MeetingStore.loadNotes(in: dir))
            : MeetingStore.loadNotes(in: dir)
        generateAndApplyMeetingTitle(for: doc, notes: notes, onlyIfStillDefault: false, notifyOnFailure: true)
    }

    private func combineMeetingSessions(
        ids: [String],
        title: String?,
        trashOriginals: Bool,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        flushPendingNotesSave()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let combined = try MeetingStore.combineSessions(
                    ids: ids,
                    title: title,
                    moveOriginalsToTrash: trashOriginals
                )
                if trashOriginals {
                    // The originals are gone: their photos are the combined meeting's now.
                    var environment = PhoneSyncMediaEnvironment()
                    environment.root = PhoneSyncMedia.rootDirectory
                    PhoneSyncMediaFiles.moveMeetingPhotos(
                        from: Set(combined.sourceIds), to: combined.document.id, environment: environment)
                    // So is what was dropped, snapped or grabbed on this Mac for them.
                    AmbientLocalAttachmentStore.moveMeetings(
                        offsets: combined.sourceOffsets, to: combined.document.id)
                }
                DispatchQueue.main.async {
                    guard let self else {
                        completion(.success(combined.document.id))
                        return
                    }
                    self.store?.reloadMeetings()
                    self.store?.reloadSyncedMedia()
                    self.store?.selectMeeting(id: combined.document.id)
                    // Panels are not copied into a combined meeting; agents regenerate them from this event.
                    if !combined.usedCustomTitle && MeetingTitleGenerator.isAvailable {
                        self.generateAndApplyMeetingTitle(
                            for: combined.document,
                            notes: combined.notes,
                            onlyIfStillDefault: false,
                            expectedTitle: combined.document.title,
                            notifyOnFailure: false
                        ) { [weak self] latest in
                            self?.emitMeetingFinalized(latest, reason: .combined)
                        }
                    } else {
                        self.emitMeetingFinalized(combined.document, reason: .combined)
                    }
                    completion(.success(combined.document.id))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private func generateAndApplyMeetingTitle(
        for doc: MeetingTranscriptDocument,
        notes: String,
        onlyIfStillDefault: Bool,
        expectedTitle: String? = nil,
        notifyOnFailure: Bool,
        completion: ((MeetingTranscriptDocument) -> Void)? = nil
    ) {
        let keepWarm = config.localPolish || speaker.isSpeaking
        let dir = MeetingStore.sessionDirectory(id: doc.id)
        // `completion` runs exactly once: when the title settles, or after 15 s with whatever is on
        // disk, so a slow local LLM never holds back `meeting.finalized` hooks.
        let once = OnceGate()
        let finish: (MeetingTranscriptDocument?) -> Void = { latest in
            guard let completion, once.claim() else { return }
            completion(latest ?? MeetingStore.loadTranscript(in: dir) ?? doc)
        }
        if completion != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.hookTitleWaitSeconds) { finish(nil) }
        }
        Task { @MainActor [weak self] in
            let generated = await MeetingTitleGenerator.generate(
                for: doc,
                notes: notes,
                keepServerWarm: keepWarm,
                mayAskServer: true
            )
            guard let self else { return }
            defer { finish(nil) }
            guard let title = generated else {
                if notifyOnFailure && self.config.hud && self.phase.isIdle && !self.speaker.isSpeaking {
                    self.hud.flash(
                        symbol: "sparkles",
                        "Could not generate title",
                        detail: "Not enough content or local LLM unavailable",
                        for: 2.2
                    )
                }
                return
            }
            if let expectedTitle {
                // Never overwrite if the user manually renamed the combined meeting while the LLM ran.
                if let latest = MeetingStore.loadTranscript(in: dir), latest.title != expectedTitle {
                    return
                }
            } else if onlyIfStillDefault {
                // Never overwrite if the user manually renamed the meeting while the LLM was running.
                if let latest = MeetingStore.loadTranscript(in: dir),
                   !MeetingTitleGenerator.isDefaultTitle(latest.title)
                {
                    return
                }
            }
            if let updated = try? MeetingStore.renameTitle(id: doc.id, title: title) {
                Log.info("meeting: applied a generated title to \(doc.id)")
                self.store?.reloadMeetings()
                if self.store?.selectedMeetingId == updated.id {
                    self.store?.selectMeeting(id: updated.id)
                }
                finish(updated)
            }
        }
    }

    /// Local-model brief (summary, decisions, open questions, action items) written into the
    /// meeting rail after the title settles. Runs after `meeting.finalized` is emitted, so it never
    /// delays hooks, and never writes when an agent already owns the rail.
    private func writeMeetingBrief(for doc: MeetingTranscriptDocument, reason: MeetingFinalizedReason) {
        guard config.meetingBrief, MeetingBriefGenerator.isAvailable else { return }
        let dir = MeetingStore.sessionDirectory(id: doc.id)
        let keepWarm = config.localPolish || speaker.isSpeaking
        let selectedNotes = store?.selectedMeetingId == doc.id ? store?.selectedMeetingNotes : nil
        let automatic = reason == .initial && config.meetingAutoReminders
        Task.detached(priority: .utility) { [weak self] in
            let notes = selectedNotes ?? MeetingStore.loadNotes(in: dir)
            guard
                MeetingBriefGenerator.shouldGenerate(
                    enabled: true, doc: doc, notes: notes, existing: MeetingAgentPanelStore.loadSurface(in: dir)),
                let brief = await MeetingBriefGenerator.generate(
                    for: doc, notes: notes, keepServerWarm: keepWarm, mayAskServer: true),
                Config.load().meetingBrief, let current = MeetingStore.loadTranscript(in: dir),
                current.id == doc.id, !current.isAmbient, current.status == .completed,
                current.segments == doc.segments, current.speakers == doc.speakers,
                current.speakerRenames == doc.speakerRenames, MeetingStore.loadNotes(in: dir) == notes
            else { return }
            do {
                guard try MeetingBriefGenerator.write(brief, in: dir) else { return }
            } catch {
                Log.info("meeting: brief not written for \(doc.id): \(error.localizedDescription)")
                return
            }
            guard automatic else { return }
            let items = brief.actions.filter { !$0.sharedOwner }.map { ChecklistItem(text: $0.text, assignee: $0.owner, due: $0.due) }
            do {
                let added = try await MeetingReminderSync.shared.export(meetingID: doc.id, items: items, automatic: true)
                if added > 0 {
                    DispatchQueue.main.async { [weak self] in self?.store?.refreshBriefReminderKeys() }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.store?.briefReminderError = error.localizedDescription }
            }
        }
    }

    private func configureReminderSync() {
        reminderSyncCancellable = nil
        guard config.meetingReminderSync else { return }
        let center = NotificationCenter.default
        reminderSyncCancellable = center.publisher(for: .EKEventStoreChanged)
            .merge(with: center.publisher(for: NSApplication.didBecomeActiveNotification))
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncReminders() }
        syncReminders()
    }

    private func syncReminders(meetingID: String? = nil) {
        guard config.meetingReminderSync else { return }
        Task { @MainActor [weak self] in
            do {
                try await MeetingReminderSync.shared.reconcile(meetingID: meetingID)
            } catch {
                self?.store?.briefReminderError = error.localizedDescription
            }
        }
    }

    // MARK: - Event hooks & agent panels

    private func setupHooksAndPanels() {
        configureReminderSync()
        guard let store else { return }
        makimaEngine.onSnapshot = { [weak store] snapshot in
            if store?.makimaCommands != snapshot { store?.makimaCommands = snapshot }
        }
        store.makimaDiagnostics = makimaAssistant?.diagnostics
        store.reloadMakimaCommands = { [weak self] in self?.makimaEngine.reload() }
        makimaEngine.start(hooksEnabled: config.hooksEnabled, historyEnabled: config.history)
        hookEngine.onSnapshot = { [weak self] snapshot in
            guard let store = self?.store, store.hooksSnapshot != snapshot else { return }
            store.hooksSnapshot = snapshot
        }
        setupHookActions()
        knownOpenLoopIds = Set(store.openLoops.map(\.id))
        store.onOpenLoopChanged = { [weak self] loop, change in
            guard let self else { return }
            self.knownOpenLoopIds = Set(self.store?.openLoops.map(\.id) ?? [])
            self.emitOpenLoopChanges([(loop, change)])
        }
        hookEngine.start(hooksEnabled: config.hooksEnabled, historyEnabled: config.history)
        let report: (Error?) -> Void = { [weak self] error in
            self?.store?.hookActionError = error?.localizedDescription
        }
        store.onApproveHook = { [weak self] id in self?.hookEngine.approve(id: id, completion: report) }
        store.onRemoveHook = { [weak self] id in
            self?.hookEngine.remove(id: id, completion: report)
            self?.store?.hookTestResults[id] = nil
        }
        store.onSetHookEnabled = { [weak self] id, enabled in
            self?.hookEngine.setHookEnabled(id: id, enabled: enabled, completion: report)
        }
        store.onSetHooksEnabled = { [weak self] enabled in
            guard let self else { return }
            // One switch for both: hooks.json `enabled` (what agents read) and config.hooksEnabled.
            self.store?.updateConfig { $0.hooksEnabled = enabled }
            self.hookEngine.setGloballyEnabled(enabled, completion: report)
        }
        store.onTestHook = { [weak self] id in
            guard let self, let store = self.store, !store.testingHookIds.contains(id) else { return }
            store.testingHookIds.insert(id)
            self.hookEngine.test(hookId: id) { [weak store] record in
                store?.testingHookIds.remove(id)
                if let record { store?.hookTestResults[id] = record }
            }
        }
        store.onClearHookHistory = { [weak self] in
            self?.hookEngine.clearHistory()
            self?.store?.hookTestResults = [:]
        }

        panelWatcher = MeetingPanelWatcher { [weak self] id, surface, state in
            self?.store?.applyAgentPanels(meetingId: id, surface: surface, state: state)
        }
        // `@Published` emits before the property changes; act on the next turn of the run loop.
        panelWatchCancellable = store.$selectedMeetingId.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.selectedMeetingChangedForHooks() }
        }
        store.onToggleAgentChecklistItem = { [weak self] meetingId, panelId, blockId, item, checked, previous in
            self?.persistAgentChecklistToggle(
                meetingId: meetingId, panelId: panelId, blockId: blockId, item: item, checked: checked,
                previousChecked: previous)
        }
        store.onUpdateAgentPanelState = { [weak self] meetingId, change in
            let dir = MeetingStore.sessionDirectory(id: meetingId)
            self?.notesIOQueue.async {
                do {
                    try MeetingAgentPanelStore.updateState(in: dir, change)
                } catch {
                    Log.info("agent panels: could not save panel state (\(error.localizedDescription))")
                }
            }
        }
    }

    /// What approved, actionable hooks may do (`{"yap": 1, …}` responses), all on the main queue.
    private func setupHookActions() {
        hookEngine.onNotify = { notify, origin in
            HookActionPresenter.postNotification(notify, origin: origin)
        }
        hookEngine.onHUD = { [weak self] hud, _ in
            guard let self, self.config.hud, self.phase.isIdle, !self.speaker.isSpeaking else { return }
            self.hud.flash(symbol: "bolt.horizontal.fill", hud.title, detail: hud.detail, for: hud.seconds)
        }
        hookEngine.onSpeak = { [weak self] text, origin in
            // The audio check is a CoreAudio query: keep it off the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let otherAudio = HookActionPresenter.isOtherAudioPlaying
                DispatchQueue.main.async {
                    guard let self else { return }
                    let blocker: String? =
                        !self.phase.isIdle ? "dictating"
                        : self.speaker.isSpeaking ? "already speaking"
                        : self.meetingController.isRecording ? "recording a meeting"
                        : otherAudio ? "audio is playing" : nil
                    if let blocker {
                        Log.info("hook \(origin.hookId): speak suppressed (\(blocker))")
                        return
                    }
                    self.speaker.speak(text, mode: .verbatim, voice: SpeakOptions.fromConfig(self.config))
                }
            }
        }
        hookEngine.onAnnotateOpenLoop = { [weak self] loopId, summary, _ in
            self?.notesIOQueue.async {
                guard let updated = AmbientOpenLoopStore.setContextSummary(id: loopId, summary: summary) else { return }
                DispatchQueue.main.async { self?.store?.openLoops = updated }
            }
        }
        hookEngine.onOpenURL = { url, _ in
            HookActionPresenter.openURL(url)
        }
    }

    /// Every ingest lands here: publishes the list, fires `open_loop.changed` (created) for new
    /// loops, and lets the warm on-device model make vague ones self-contained.
    private func openLoopsDidUpdate(_ loops: [AmbientOpenLoop]) {
        let previous = knownOpenLoopIds ?? Set(store?.openLoops.map(\.id) ?? [])
        store?.openLoops = loops
        knownOpenLoopIds = Set(loops.map(\.id))
        let created = OpenLoopHookBridge.createdLoops(previousIds: previous, current: loops)
        guard !created.isEmpty else { return }
        emitOpenLoopChanges(created.map { ($0, .created) })
        OpenLoopContextResolver.shared.enqueue(created) { [weak self] updated in
            self?.store?.openLoops = updated
        }
    }

    /// Runs the two-stage local auto-completion detector against open loops whenever a new
    /// ambient slice or meeting finishes ingesting. Stage 1 is pure Swift (< 1 ms, 0 LLM calls
    /// on unrelated chatter); Stage 2 only runs on matches and fails closed without a local LLM.
    private func checkOpenLoopCompletions(in doc: MeetingTranscriptDocument) {
        guard config.ambientExtractOpenLoops else { return }
        let openLoops = (store?.openLoops ?? AmbientOpenLoopStore.load()).filter { !$0.completed }
        guard !openLoops.isEmpty else { return }
        OpenLoopCompletionDetector.shared.enqueue(document: doc.excludingOverlappedSpans(), openLoops: openLoops) { [weak self] updated, newlySuggested in
            guard let self else { return }
            self.store?.openLoops = updated
            self.knownOpenLoopIds = Set(updated.map(\.id))
            if !newlySuggested.isEmpty {
                self.emitOpenLoopChanges(newlySuggested.map { ($0, .completed) })
            }
        }
    }

    private func emitOpenLoopChanges(_ changes: [(AmbientOpenLoop, OpenLoopChange)], depth: Int = 0) {
        guard !changes.isEmpty, hookEngine.hasActiveSubscriber(for: .openLoopChanged) else { return }
        let engine = hookEngine
        let items = changes.map { (loop: $0.0, change: $0.1) }
        notesIOQueue.async {
            for event in OpenLoopHookBridge.events(for: items, depth: depth) { engine.emit(event) }
        }
    }

    /// Completes, reopens, or dismisses a loop for `yap loops …`. Returns the loop, or nil when
    /// there is no loop with that id.
    private func applyOpenLoopChange(id: String, change: OpenLoopChange, depth: Int) -> AmbientOpenLoop? {
        guard let loop = AmbientOpenLoopStore.load().first(where: { $0.id == id }) else { return nil }
        let updated: [AmbientOpenLoop]
        var subject = loop
        switch change {
        case .completed, .reopened:
            updated = AmbientOpenLoopStore.setCompleted(id: id, completed: change == .completed)
            subject = updated.first(where: { $0.id == id }) ?? loop
        case .dismissed:
            updated = AmbientOpenLoopStore.delete(id: id)
        case .created:
            return nil
        }
        store?.openLoops = updated
        knownOpenLoopIds = Set(updated.map(\.id))
        emitOpenLoopChanges([(subject, change)], depth: depth)
        return subject
    }

    private func selectedMeetingChangedForHooks() {
        let current = store?.selectedMeetingId
        if let previous = lastSelectedMeetingIdForHooks, previous != current {
            // Closing a meeting settles its notes now instead of 10 s later.
            flushPendingNotesSave()
            hookEngine.flushNotes(meetingId: previous)
        }
        lastSelectedMeetingIdForHooks = current
        updatePanelWatcher()
    }

    /// The watcher runs only while the window is visible and a meeting is open.
    private func updatePanelWatcher() {
        panelWatcher?.watch(meetingId: windowIsOpen ? store?.selectedMeetingId : nil)
    }

    /// Called only from the SwiftUI checkbox: persists the override and fires `meeting.todo_toggled`.
    private func persistAgentChecklistToggle(
        meetingId: String, panelId: String, blockId: String, item: ChecklistItem, checked: Bool, previousChecked: Bool
    ) {
        let dir = MeetingStore.sessionDirectory(id: meetingId)
        let engine = hookEngine
        notesIOQueue.async { [weak self] in
            do {
                try MeetingAgentPanelStore.updateState(in: dir) { state in
                    state.setChecked(checked, panelId: panelId, itemId: item.id, contentChecked: item.checked)
                }
                if panelId == MeetingBriefGenerator.panelId, blockId == MeetingBriefGenerator.actionsBlockId {
                    DispatchQueue.main.async { [weak self] in self?.syncReminders(meetingID: meetingId) }
                }
            } catch {
                Log.info("agent panels: could not save check-off (\(error.localizedDescription))")
            }
            engine.emit(
                .meetingTodoToggled(
                    meetingId: meetingId, panelId: panelId, blockId: blockId, item: item, checked: checked,
                    previousChecked: previousChecked))
        }
    }

    /// `meeting.finalized` / `ambient.episode_finalized`. Notes and moments are read off main, and
    /// only when some approved hook listens.
    private func emitMeetingFinalized(
        _ doc: MeetingTranscriptDocument, reason: MeetingFinalizedReason, ambient: Bool = false
    ) {
        if config.ambientExtractOpenLoops {
            let docCopy = doc
            notesIOQueue.async { [weak self] in
                let selfAliases = Set(
                    SpeakerVoiceprintStore.load()
                        .filter { $0.isSelf == true }
                        .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                        .filter { !$0.isEmpty }
                )
                let updated = AmbientOpenLoopStore.ingestCommitments(from: docCopy, youAliases: selfAliases)
                DispatchQueue.main.async {
                    self?.openLoopsDidUpdate(updated)
                    self?.checkOpenLoopCompletions(in: docCopy)
                }
            }
        }
        let type: HookEventType = ambient ? .ambientEpisodeFinalized : .meetingFinalized
        guard hookEngine.hasActiveSubscriber(for: type) else { return }
        let dir = MeetingStore.sessionDirectory(id: doc.id)
        let engine = hookEngine
        notesIOQueue.async {
            let hasNotes = !MeetingStore.loadNotes(in: dir).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let momentCount = MeetingStore.loadMoments(in: dir).count
            engine.emit(
                .meetingFinalized(doc: doc, reason: reason, hasNotes: hasNotes, momentCount: momentCount, ambient: ambient))
        }
    }

    private func emitMeetingFinalized(id: String, reason: MeetingFinalizedReason) {
        guard hookEngine.hasActiveSubscriber(for: .meetingFinalized) else { return }
        let dir = MeetingStore.sessionDirectory(id: id)
        notesIOQueue.async { [weak self] in
            guard let doc = MeetingStore.loadTranscript(in: dir) else { return }
            DispatchQueue.main.async { self?.emitMeetingFinalized(doc, reason: reason) }
        }
    }

    // MARK: - Meeting moments (bookmarks & timestamped notes)

    private func resetActiveMeetingMoments(sessionId: String?, moments: [MeetingMoment]) {
        meetingMomentsSessionId = sessionId
        meetingMoments = moments
        store?.activeMeetingMoments = moments
    }

    /// Pins the meeting clock. Instant bookmarks never take focus; with `openComposer` the
    /// Quick-Note composer opens on the pill, anchored to the same timestamp.
    private func addMeetingMoment(openComposer: Bool) {
        guard meetingController.isRecording, let sessionId = meetingController.activeSessionID else { return }
        if meetingMomentsSessionId != sessionId {
            resetActiveMeetingMoments(
                sessionId: sessionId, moments: MeetingStore.loadMoments(in: MeetingStore.sessionDirectory(id: sessionId)))
        }
        let t = meetingController.currentSessionSeconds
        var moments = meetingMoments
        let moment: MeetingMoment
        let merged: Bool
        if openComposer {
            moment = MeetingMoment(timestampSeconds: t)
            moments.append(moment)
            moments.sort { $0.timestampSeconds < $1.timestampSeconds }
            merged = false
        } else {
            (moment, merged) = MeetingStore.mergeOrAppendMoment(timestamp: t, userNote: nil, into: &moments)
        }
        // Pure 1-tap bookmarks render cleanly in the interactive Moments section (never cluttering
        // the freeform notes editor with raw `- [00:28] ...` lines). Notes typed in the Quick-Note
        // composer still sync into `notes.md` when committed.
        commitActiveMeetingMoments(moments, sessionId: sessionId, inserting: [])

        if openComposer {
            if !shouldShowMeetingHUD {
                meetingHUDMinimized = false
                meetingHUDExplicitlyShown = true
                restoreMeetingHUDIfNeeded()
            }
            let dictateHint = "hold \(store?.hotkeyDisplay ?? "fn") to dictate"
            meetingHUD.openComposer(momentId: moment.id, clock: moment.clockLabel, hint: dictateHint)
        } else if shouldShowMeetingHUD {
            meetingHUD.flashMarked(clock: moment.clockLabel, merged: merged)
        } else if config.hud && phase.isIdle && !speaker.isSpeaking {
            hud.flash(symbol: "bookmark.fill", merged ? "Extended" : "Marked · \(moment.clockLabel)", for: 1.2)
        }

        hookEngine.emit(
            .meetingMomentAdded(
                meetingId: sessionId, momentId: moment.id, timestampSeconds: moment.timestampSeconds,
                clockLabel: moment.clockLabel, userNote: moment.userNote, merged: merged, isNoteUpdate: false))

        // Stage 1: a live one-line draft once nearby speech is in, and again after the +10 s tail.
        scheduleMomentDraft(momentId: moment.id, sessionId: sessionId, after: 2.0)
        scheduleMomentDraft(momentId: moment.id, sessionId: sessionId, after: 18.0)
    }

    /// Saves `moments.json`, publishes the moments, and renders their `- [14:22]` lines into the
    /// live notes (only `inserting` may add new lines; others are refreshed in place).
    private func commitActiveMeetingMoments(_ moments: [MeetingMoment], sessionId: String, inserting: Set<String>) {
        meetingMoments = moments
        meetingMomentsSessionId = sessionId
        if store?.activeMeetingMoments != moments { store?.activeMeetingMoments = moments }
        let dir = MeetingStore.sessionDirectory(id: sessionId)
        notesIOQueue.async { MeetingStore.saveMoments(moments, in: dir) }
        let notes = store?.activeMeetingNotes ?? ""
        let synced = MeetingStore.syncMomentsToNotesMarkdown(
            moments: moments, existingNotes: notes, insertingIds: inserting)
        if synced != notes {
            store?.activeMeetingNotes = synced
            saveMeetingNotes(id: sessionId, notes: synced)
        }
    }

    /// The composer closed: attach the typed note, or keep the pure bookmark (already saved).
    private func commitMeetingMomentNote(momentId: String, note: String?) {
        guard let note, !note.isEmpty else { return }
        guard let sessionId = meetingMomentsSessionId, sessionId == meetingController.activeSessionID,
            let idx = meetingMoments.firstIndex(where: { $0.id == momentId })
        else { return }
        var moments = meetingMoments
        moments[idx].userNote = note
        commitActiveMeetingMoments(moments, sessionId: sessionId, inserting: [momentId])
        let moment = moments[idx]
        hookEngine.emit(
            .meetingMomentAdded(
                meetingId: sessionId, momentId: moment.id, timestampSeconds: moment.timestampSeconds,
                clockLabel: moment.clockLabel, userNote: note, merged: false, isNoteUpdate: true))
    }

    private func scheduleMomentDraft(momentId: String, sessionId: String, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.draftMeetingMoment(momentId: momentId, sessionId: sessionId)
        }
    }

    /// Stage 1: slices the live preview transcript around the moment and drafts one line with the
    /// local LFM2.5 server if it is already running (never started mid-meeting, never while
    /// dictating), else keeps the trimmed quote. Runs off the hotkey path entirely.
    private func draftMeetingMoment(momentId: String, sessionId: String) {
        guard meetingController.isRecording, meetingController.activeSessionID == sessionId,
            meetingMomentsSessionId == sessionId,
            let moment = meetingMoments.first(where: { $0.id == momentId })
        else { return }
        let segments = MeetingStore.momentContextSegments(fromLive: meetingController.liveSegments)
        let ctx = MeetingStore.extractContextWindow(
            timestamp: moment.timestampSeconds,
            before: max(0, moment.timestampSeconds - moment.windowStart),
            after: max(0, moment.windowEnd - moment.timestampSeconds),
            from: segments)
        guard !ctx.quote.isEmpty else { return }
        // Nothing new since the last draft.
        if ctx.quote == moment.sourceQuote, !(moment.autoDraft ?? "").isEmpty { return }
        let mayUseModel = phase.isIdle
        Task { @MainActor [weak self] in
            let summary = mayUseModel
                ? await MeetingMomentSummarizer.summarize(
                    quote: ctx.quote, userNote: moment.userNote, startServerIfNeeded: false, timeoutSeconds: 3.0)
                : nil
            guard let self, self.meetingMomentsSessionId == sessionId,
                self.meetingController.activeSessionID == sessionId,
                let idx = self.meetingMoments.firstIndex(where: { $0.id == momentId })
            else { return }
            var moments = self.meetingMoments
            moments[idx].sourceQuote = ctx.quote
            moments[idx].speakerNames = ctx.speakers
            moments[idx].autoDraft = summary ?? MeetingStore.momentMarkdownText(ctx.quote)
            self.commitActiveMeetingMoments(moments, sessionId: sessionId, inserting: [])
        }
    }

    /// Stage 2: after finalization, re-slices every moment from the diarized transcript (speaker
    /// names, closest segment) and writes `finalSummary` for pure bookmarks. `userNote` is never
    /// touched. Calls `completion` when done (immediately when there are no moments).
    private func upgradeMeetingMoments(for doc: MeetingTranscriptDocument, completion: @escaping () -> Void) {
        let dir = MeetingStore.sessionDirectory(id: doc.id)
        let original = MeetingStore.loadMoments(in: dir)
        guard !original.isEmpty else {
            completion()
            return
        }
        let keepWarm = config.localPolish || speaker.isSpeaking
        Task { @MainActor [weak self] in
            let wasRunning = await SpeechRewriter.shared.isRunning
            let upgraded = await MeetingMomentSummarizer.upgradeFromFinalTranscript(original, doc: doc) { quote in
                await MeetingMomentSummarizer.summarize(quote: quote, startServerIfNeeded: true, timeoutSeconds: 6.0)
            }
            // The title generator runs next and reuses a warm server; it shuts it down itself.
            let titleNext = MeetingTitleGenerator.isDefaultTitle(doc.title) && MeetingTitleGenerator.isAvailable
            if !wasRunning && !keepWarm && !titleNext {
                await SpeechRewriter.shared.shutdown()
            }
            guard let self else { return }
            self.flushPendingNotesSave()
            // Remember pre-upgrade draft/quote texts so any existing synced `- [MM:SS]` line in
            // `notes.md` refreshes cleanly instead of leaving a stale Stage 1 draft behind.
            var extraMachine: [String: Set<String>] = [:]
            for m in original {
                var set = Set<String>()
                for c in [m.autoDraft, m.sourceQuote, m.finalSummary] {
                    if let c, !MeetingStore.oneLine(c).isEmpty { set.insert(MeetingStore.momentMarkdownText(c)) }
                }
                if !set.isEmpty { extraMachine[m.id] = set }
            }
            // Merge onto the latest file so edits made while the LLM ran are kept.
            var latest = MeetingStore.loadMoments(in: dir)
            let byId = Dictionary(upgraded.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for idx in latest.indices {
                guard let up = byId[latest[idx].id] else { continue }
                for c in [latest[idx].autoDraft, latest[idx].sourceQuote, latest[idx].finalSummary] {
                    if let c, !MeetingStore.oneLine(c).isEmpty {
                        extraMachine[latest[idx].id, default: []].insert(MeetingStore.momentMarkdownText(c))
                    }
                }
                latest[idx].sourceQuote = up.sourceQuote
                latest[idx].speakerNames = up.speakerNames
                latest[idx].segmentId = up.segmentId
                if latest[idx].isBookmarkOnly { latest[idx].finalSummary = up.finalSummary }
            }
            MeetingStore.saveMoments(latest, in: dir)
            let isSelected = self.store?.selectedMeetingId == doc.id
            let notes = isSelected ? (self.store?.selectedMeetingNotes ?? "") : MeetingStore.loadNotes(in: dir)
            let synced = MeetingStore.syncMomentsToNotesMarkdown(
                moments: latest, existingNotes: notes, insertingIds: [], extraMachineTexts: extraMachine)
            if synced != notes {
                MeetingStore.saveNotes(synced, in: dir)
                if isSelected { self.store?.selectedMeetingNotes = synced }
            }
            if isSelected {
                self.store?.selectedMeetingMoments = latest
                self.store?.selectMeeting(id: doc.id)
            }
            self.store?.reloadMeetings()
            Log.info("meeting: upgraded \(latest.count) moment(s) for \(doc.id)")
            completion()
        }
    }

    private func saveMeetingNotes(id: String, notes: String) {
        if id == meetingController.activeSessionID {
            meetingHUD.syncNotes(notes)
        }
        // 10 s trailing debounce + content-hash dedupe happen inside the engine, off main.
        hookEngine.notesChanged(meetingId: id, notes: notes)
        pendingNotesSaveWork?.cancel()
        pendingNotesSavePayload = (id, notes)
        let work = DispatchWorkItem { [weak self] in
            guard let self, let payload = self.pendingNotesSavePayload else { return }
            self.pendingNotesSavePayload = nil
            let dir = MeetingStore.sessionDirectory(id: payload.id)
            self.notesIOQueue.async {
                MeetingStore.saveNotes(payload.notes, in: dir)
            }
        }
        pendingNotesSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func flushPendingNotesSave() {
        pendingNotesSaveWork?.cancel()
        pendingNotesSaveWork = nil
        guard let payload = pendingNotesSavePayload else { return }
        pendingNotesSavePayload = nil
        MeetingStore.saveNotes(payload.notes, in: MeetingStore.sessionDirectory(id: payload.id))
    }

    private func saveSpeakerProfile(oldName: String?, newName: String, role: String?, notes: String?, colorHex: String?) {
        if let oldName, !oldName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            SpeakerVoiceprintStore.updateProfile(
                oldName: oldName,
                newName: newName,
                role: role,
                notes: notes,
                colorHex: colorHex,
                updateColor: true,
                propagateToMeetings: true)
        } else {
            SpeakerVoiceprintStore.ensureProfile(name: newName, role: role, notes: notes, colorHex: colorHex)
        }
        store?.reloadMeetings()
    }

    private func clearSpeakerVoiceprint(name: String) {
        SpeakerVoiceprintStore.clearVoiceprint(name: name)
        store?.reloadMeetings()
    }

    private func deleteSpeakerProfile(name: String) {
        SpeakerVoiceprintStore.deleteProfile(name: name)
        store?.reloadMeetings()
    }

    private func removeSpeakerVoiceSample(speakerName: String, sampleId: String) {
        SpeakerVoiceprintStore.removeVoiceSample(from: speakerName, sampleId: sampleId)
        store?.reloadMeetings()
    }

    private func attachMeetingSpeakerSample(
        speakerName: String,
        candidate: MeetingStore.MeetingSpeakerEmbeddingCandidate,
        renameInMeeting: Bool
    ) {
        let label = "\(candidate.meetingTitle) · \(candidate.speakerLabel)"
        SpeakerVoiceprintStore.enroll(
            name: speakerName,
            embedding: candidate.embedding,
            sourceLabel: label,
            meetingId: candidate.meetingId,
            speakerId: candidate.speakerId)
        if renameInMeeting {
            _ = try? MeetingStore.renameSpeaker(
                id: candidate.meetingId,
                speakerId: candidate.speakerId,
                displayName: speakerName)
        }
        store?.reloadMeetings()
    }

    private func toggleRecordVoiceSample(for speakerName: String) {
        if let activeRec = voiceSampleRecorder {
            if case .profile = voiceSampleTarget {
                finishVoiceSampleRecording(recorder: activeRec)
            }
            return
        }
        guard store?.isProcessingVoiceSample != true, store?.selfVoiceEnrollment.isBusy != true else { return }
        if let problem = voiceSampleBlocker() {
            store?.voiceSampleStatusMessage = problem
            return
        }
        guard startVoiceSampleRecorder(for: .profile(speakerName)) else { return }
        store?.isRecordingVoiceSample = true
        store?.voiceSampleStatusMessage = "Speak naturally for 3–8 seconds, then click Stop…"
    }

    // MARK: - Nearby Ambient 5-Second Voice Check & Menu Actions

    @objc private func muteSelfFromNearbyAmbientMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let scope = AmbientMuteScope(rawValue: raw),
              let store
        else { return }
        if store.selfVoiceProfile?.hasVoiceprint != true {
            openSettings(tab: .home)
        }
        store.requestMuteSelfFromAmbient(scope: scope)
    }

    @objc private func muteAndEraseRecentNearbyAmbientMenu() {
        guard let store else { return }
        if store.selfVoiceProfile?.hasVoiceprint != true {
            openSettings(tab: .home)
        }
        store.requestMuteSelfFromAmbient(scope: .session, eraseLastSeconds: 300)
    }

    private func startQuickVoiceCheck(request: NearbyAmbientVoiceCheckRequest) {
        systemPacks.stopSpeaking()
        cancelQuickVoiceCheck()
        if let problem = voiceSampleBlocker() {
            store?.nearbyAmbientQuickVoiceCheckState = .failed(problem)
            return
        }
        let rec = Recorder(learnsVoice: false)
        rec.keepsPrepared = false
        do {
            try rec.start()
        } catch {
            store?.nearbyAmbientQuickVoiceCheckState = .failed("Could not start microphone: \(error.localizedDescription)")
            return
        }
        let startedAt = Date()
        let duration = NearbyAmbientVoiceCheckSheet.recordingDuration
        quickVoiceCheckRecorder = rec
        quickVoiceCheckRequest = request
        store?.nearbyAmbientQuickVoiceCheckState = .recording(startedAt: startedAt, duration: duration, level: 0)

        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            guard let self, let activeRec = self.quickVoiceCheckRecorder else { return }
            self.store?.nearbyAmbientQuickVoiceCheckState = .recording(
                startedAt: startedAt,
                duration: duration,
                level: Double(activeRec.level)
            )
        }
        RunLoop.main.add(timer, forMode: .common)
        quickVoiceCheckLevelTimer = timer

        let stopWork = DispatchWorkItem { [weak self] in
            guard let self, let activeRec = self.quickVoiceCheckRecorder else { return }
            self.finishQuickVoiceCheck(recorder: activeRec)
        }
        quickVoiceCheckAutoStopWork = stopWork
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: stopWork)
    }

    private func cancelQuickVoiceCheck() {
        quickVoiceCheckAutoStopWork?.cancel()
        quickVoiceCheckAutoStopWork = nil
        quickVoiceCheckLevelTimer?.invalidate()
        quickVoiceCheckLevelTimer = nil
        if let rec = quickVoiceCheckRecorder {
            quickVoiceCheckRecorder = nil
            _ = rec.stopRaw()
        }
        quickVoiceCheckRequest = nil
    }

    private func finishQuickVoiceCheck(recorder rec: Recorder) {
        quickVoiceCheckAutoStopWork?.cancel()
        quickVoiceCheckAutoStopWork = nil
        quickVoiceCheckLevelTimer?.invalidate()
        quickVoiceCheckLevelTimer = nil
        let request = quickVoiceCheckRequest
        quickVoiceCheckRecorder = nil
        quickVoiceCheckRequest = nil

        let raw = rec.stopRaw()
        let samples16k = Recorder.resample(raw)
        let dur = Double(samples16k.count) / MeetingRecorder.targetSampleRate
        if dur < 1.5 {
            store?.nearbyAmbientQuickVoiceCheckState = .failed("We didn’t hear enough speech. Try reading the line aloud once more.")
            return
        }
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let name = store?.selfVoiceProfile?.name ?? config.resolvedCollabDisplayName
        store?.nearbyAmbientQuickVoiceCheckState = .processing

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let embedding = try SelfVoiceEnrollment.extractEmbedding(samples16k: samples16k, executable: executable)
                let profiles = SpeakerVoiceprintStore.upsertSelfSample(
                    name: name,
                    embedding: embedding,
                    label: String(format: "Quick voice check (%.0f s)", dur)
                )
                DispatchQueue.main.async {
                    guard let self, let request, self.store?.nearbyAmbientVoiceCheckTarget?.id == request.id else { return }
                    guard SpeakerVoiceprintStore.selfEntry(in: profiles)?.hasVoiceprint == true else {
                        self.store?.nearbyAmbientQuickVoiceCheckState = .failed("Couldn’t save Voice ID.")
                        return
                    }
                    self.store?.reloadMeetings()
                    self.collab.refreshSelfVoiceCard()
                    for peerId in request.peerIds {
                        self.collab.muteSelfFromAmbient(
                            peerId: peerId,
                            scope: request.scope,
                            eraseLastSeconds: request.eraseLastSeconds
                        )
                    }
                    self.store?.nearbyAmbientQuickVoiceCheckState = .enrolled
                }
            } catch {
                DispatchQueue.main.async {
                    guard let request, self?.store?.nearbyAmbientVoiceCheckTarget?.id == request.id else { return }
                    self?.store?.nearbyAmbientQuickVoiceCheckState = .failed(error.localizedDescription)
                }
            }
        }
    }

    /// "Enroll My Voice ID": 10 seconds of the user reading a sentence, saved as their own profile.
    private func enrollSelfVoiceID() {
        guard voiceSampleRecorder == nil, store?.isProcessingVoiceSample != true,
              store?.selfVoiceEnrollment.isBusy != true
        else { return }
        if let problem = voiceSampleBlocker() {
            store?.selfVoiceEnrollment = .failed(problem)
            return
        }
        guard startVoiceSampleRecorder(for: .selfVoiceID, duration: SelfVoiceEnrollment.recordingSeconds) else { return }
        store?.selfVoiceEnrollment = .recording(startedAt: Date())
    }

    /// Why a voice sample cannot be recorded right now, if it can't.
    private func voiceSampleBlocker() -> String? {
        if state.microphone != "granted" { return "Microphone access is required to record a voice sample." }
        if meetingController.isRecording { return "Voice samples can’t be recorded while a meeting is recording." }
        if !phase.isIdle { return "Finish dictating first, then record your voice sample." }
        return nil
    }

    private func startVoiceSampleRecorder(for target: VoiceSampleTarget, duration: TimeInterval = 10) -> Bool {
        systemPacks.stopSpeaking()
        let rec = Recorder(learnsVoice: false)
        rec.keepsPrepared = false
        do {
            try rec.start()
        } catch {
            let message = "Could not start microphone: \(error.localizedDescription)"
            switch target {
            case .profile: store?.voiceSampleStatusMessage = message
            case .selfVoiceID: store?.selfVoiceEnrollment = .failed(message)
            }
            return false
        }
        voiceSampleRecorder = rec
        voiceSampleTarget = target
        let stopWork = DispatchWorkItem { [weak self] in
            guard let self, let activeRec = self.voiceSampleRecorder else { return }
            self.finishVoiceSampleRecording(recorder: activeRec)
        }
        voiceSampleAutoStopWork?.cancel()
        voiceSampleAutoStopWork = stopWork
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: stopWork)
        return true
    }

    /// Stops the sample microphone and throws the audio away.
    private func cancelVoiceSampleRecording(message: String?) {
        guard let rec = voiceSampleRecorder else { return }
        voiceSampleAutoStopWork?.cancel()
        voiceSampleAutoStopWork = nil
        let target = voiceSampleTarget
        voiceSampleRecorder = nil
        voiceSampleTarget = nil
        _ = rec.stopRaw()
        switch target {
        case .profile?:
            store?.isRecordingVoiceSample = false
            store?.voiceSampleStatusMessage = message
        case .selfVoiceID?:
            store?.selfVoiceEnrollment = message.map { .failed($0) } ?? .idle
        case nil:
            break
        }
        Log.info("voice sample cancelled")
    }

    private func finishVoiceSampleRecording(recorder rec: Recorder) {
        voiceSampleAutoStopWork?.cancel()
        voiceSampleAutoStopWork = nil
        let target = voiceSampleTarget
        voiceSampleRecorder = nil
        voiceSampleTarget = nil

        let raw = rec.stopRaw()
        let samples16k = Recorder.resample(raw)
        let dur = Double(samples16k.count) / MeetingRecorder.targetSampleRate
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]

        switch target {
        case .selfVoiceID?:
            if let issue = SelfVoiceEnrollment.evaluate(samples16k: samples16k) {
                store?.selfVoiceEnrollment = .failed(issue.errorDescription ?? "Try again.")
                return
            }
            store?.selfVoiceEnrollment = .processing
            let name = store?.selfVoiceProfile?.name ?? config.resolvedCollabDisplayName
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let embedding = try SelfVoiceEnrollment.extractEmbedding(samples16k: samples16k, executable: executable)
                    let entries = SpeakerVoiceprintStore.upsertSelfSample(
                        name: name, embedding: embedding,
                        label: String(format: "Voice ID recording (%.0f s)", dur))
                    let count = SpeakerVoiceprintStore.selfEntry(in: entries)?.sampleCount ?? 1
                    DispatchQueue.main.async {
                        self?.store?.selfVoiceEnrollment = .succeeded(sampleCount: count)
                        self?.store?.reloadMeetings()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self?.store?.selfVoiceEnrollment = .failed(error.localizedDescription)
                    }
                }
            }

        case .profile(let targetName)?:
            store?.isRecordingVoiceSample = false
            guard !targetName.isEmpty, dur >= 1.5 else {
                store?.voiceSampleStatusMessage = "Too short — please speak for at least 2 seconds."
                return
            }
            store?.isProcessingVoiceSample = true
            store?.voiceSampleStatusMessage = "Extracting voice signature…"
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let embedding = try SelfVoiceEnrollment.extractEmbedding(samples16k: samples16k, executable: executable)
                    let label = String(format: "Recorded sample (%.0f s)", dur)
                    SpeakerVoiceprintStore.enroll(name: targetName, embedding: embedding, sourceLabel: label)
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.store?.isProcessingVoiceSample = false
                        self.store?.voiceSampleStatusMessage = nil
                        self.store?.reloadMeetings()
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.store?.isProcessingVoiceSample = false
                        self.store?.voiceSampleStatusMessage = error.localizedDescription
                    }
                }
            }

        case nil:
            store?.isRecordingVoiceSample = false
        }
    }

    @objc private func openHomeTab() {
        openSettings(tab: .home)
    }

    @objc private func openHistoryTab() {
        openSettings(tab: .history)
    }

    @objc private func openSettingsTab() {
        openSettings(tab: .settings)
    }

    /// ⌘K, on whichever page. Opens the window first when it is closed.
    @objc private func searchEverything() {
        guard let store, !store.showOnboarding else { return }
        if windowController?.isVisible == true, store.isMainWindowKey { return store.globalSearch.toggle() }
        openSettings()
        store.globalSearch.open()
    }

    private func openSettings(tab: AppStore.Tab? = nil) {
        windowController?.show(tab: tab)
    }

    /// Ticks the tab that is showing in the View menu.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let tabs: [Selector: AppStore.Tab] = [
            #selector(openHomeTab): .home, #selector(openHistoryTab): .history, #selector(openSettingsTab): .settings,
        ]
        if let action = menuItem.action, let tab = tabs[action], menuItem.menu?.title == "View" {
            let showing = windowController?.isVisible == true && store?.showOnboarding == false
            menuItem.state = showing && store?.selectedTab == tab ? .on : .off
        }
        return true
    }

    // MARK: - System packs

    /// What macOS may ask of Yap, each with the checks of the control it stands in for.
    private func makeSystemActions() -> MacSystemActions {
        var actions = MacSystemActions()
        actions.isRecordingMeeting = { [weak self] in self?.meetingController.isRecording ?? false }
        actions.startMeeting = { [weak self] in
            guard let self, !self.config.paused else { return false }
            if self.meetingController.isRecording { return true }
            guard case .success = self.startMeetingRecording(title: nil) else { return false }
            self.playSound(.press)
            return true
        }
        actions.stopMeeting = { [weak self] in
            guard let self, self.meetingController.isRecording else { return }
            self.playSound(.release)
            self.stopMeetingRecording()
        }
        actions.markMoment = { [weak self] in
            guard let self, self.meetingController.isRecording else { return false }
            self.addMeetingMoment(openComposer: false)
            return true
        }
        actions.pinNote = { [weak self] text in self?.pinNoteToMeeting(text) ?? false }
        actions.pushToTalkDown = { [weak self] in self?.systemTalkDown() }
        actions.pushToTalkUp = { [weak self] in self?.systemTalkUp() }
        actions.setPrivacyMute = { [weak self] on in self?.ambientController.setPrivacyMuted(on, durationSeconds: nil) }
        actions.openQuickCatchUp = { [weak self] in self?.toggleQuickRecapFromHotkey() }
        actions.jogPlayback = { seconds in
            guard let player = MeetingAudioPlayer.lastPlayed, player.isAvailable else { return false }
            player.skip(by: seconds)
            return true
        }
        actions.rewriteText = { text, bundleID in await SelectionRewriteCapsule.localRewrite(text, bundleID) }
        actions.readAloud = { [weak self] text in
            guard let self, !self.config.paused, self.phase.isIdle else { return }
            self.readAloud(text, mode: .smart)
        }
        actions.searchMeetings = { [weak self] query in
            self?.openActiveMeetingFromMenu()
            self?.store?.viewingLiveMeeting = false
            self?.store?.librarySearchRequest = query
        }
        actions.openMeeting = { [weak self] id in
            guard let self, let store = self.store else { return }
            if store.meetingSessions.first(where: { $0.id == id })?.isAmbient == true {
                store.openAmbientMoment(id: id, focused: true, autoplay: false)
                self.openSettings()
                return
            }
            store.showingSpeakerProfiles = false
            store.viewingLiveMeeting = false
            store.selectMeeting(id: id)
            self.openSettings(tab: .home)
        }
        actions.privacy = { [ambientVaultSwitch, ambientController] in
            MacSystemPrivacy(
                privacyLocked: ambientController.isPrivacyMutedOrAboutToBe, vaultLocked: ambientVaultSwitch.isOn,
                macLocked: MacSystemPrivacy.isMacLocked)
        }
        actions.privacyEpoch = { [systemPrivacyEpoch] in systemPrivacyEpoch.count }
        let pass = actions.privacyPass
        MainActor.assumeIsolated { DayCardDesk.shared.pass = pass }
        actions.transcribeFile = { [weak self] url in self?.transcribeFileForUser(url, pass: pass()) }
        actions.notify = { [weak self] symbol, title, detail in
            guard let self, self.config.hud, self.phase.isIdle else { return }
            self.hud.flash(symbol: symbol, title, detail: detail, for: 2.4)
        }
        actions.setReadBackActive = { [weak self] on in self?.setReadBackActive(on) }
        return actions
    }

    /// A moment of its own at this second of the meeting, with `text` as its note.
    private func pinNoteToMeeting(_ text: String) -> Bool {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty, meetingController.isRecording, let sessionId = meetingController.activeSessionID else { return false }
        if meetingMomentsSessionId != sessionId {
            resetActiveMeetingMoments(
                sessionId: sessionId, moments: MeetingStore.loadMoments(in: MeetingStore.sessionDirectory(id: sessionId)))
        }
        var moments = meetingMoments
        let (moment, _) = MeetingStore.mergeOrAppendMoment(
            timestamp: meetingController.currentSessionSeconds, userNote: note, into: &moments)
        commitActiveMeetingMoments(moments, sessionId: sessionId, inserting: [moment.id])
        // Without the text: a hook's output is kept in its run history, and this came out of another app.
        hookEngine.emit(
            .meetingMomentAdded(
                meetingId: sessionId, momentId: moment.id, timestampSeconds: moment.timestampSeconds,
                clockLabel: moment.clockLabel, userNote: nil, merged: false, isNoteUpdate: false))
        return true
    }

    /// A button outside the keyboard is held: a take for as long as it is, in either hotkey mode.
    private func systemTalkDown() {
        guard !config.paused, !hotkeySuspended, phase.isIdle else { return }
        if voiceSampleRecorder != nil {
            cancelVoiceSampleRecording(message: "Voice sample cancelled — you started dictating.")
        }
        yieldCoverRenderToDictation()
        beginRecording()
        if case .recording = phase { systemTalkTake = take }
    }

    private func systemTalkUp() {
        LocalImageGenerator.recordDictationHotkeyActivity(held: false)
        let held = systemTalkTake
        systemTalkTake = nil
        guard held == take, case .recording(let since, _) = phase else { return }
        if Date().timeIntervalSince(since) < Self.minimumHold { cancelRecording() } else { finishRecording() }
    }

    /// `pass` is nil while anything is locked.
    private func transcribeFileForUser(_ url: URL, pass: MacPrivacyPass?) {
        guard !config.paused, let pass else { return }
        guard !fileTranscriber.isBusy else {
            hud.flash(symbol: "waveform", "Already transcribing a file", for: 2)
            return
        }
        if phase.isIdle { hud.flash(symbol: "waveform", "Transcribing…", detail: "The text will show up here", for: 2.6) }
        fileTranscriber.transcribe(url, pass: pass) { [weak self] result in self?.showFileTranscript(result, pass: pass) }
    }

    /// Waits for a dictation to end: its indicator and its clipboard come first.
    /// Asked every time: something can be locked or forgotten while it waits.
    private func showFileTranscript(_ result: Result<String, MacFileTranscriber.Failure>, pass: MacPrivacyPass) {
        guard phase.isIdle else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showFileTranscript(result, pass: pass) }
            return
        }
        switch pass.isValid ? result : .failure(.locked) {
        case .success(let text) where config.autoCopyWhenNoField || !config.hud:
            guard NSPasteboard.general.replace(with: text, ifAllowedBy: pass) else { return flashTranscriptThrownAway() }
            if config.hud { hud.flash(symbol: "doc.on.clipboard.fill", "Transcript copied", detail: "⌘V to paste", for: 3) }
        case .success(let text):
            hud.showCopyPrompt(text: text, for: 30, pass: pass)
        case .failure(.locked):
            flashTranscriptThrownAway()
        case .failure(.empty):
            hud.flash(symbol: "waveform.slash", "No speech in that file", for: 2.6)
        case .failure:
            hud.flash(symbol: "exclamationmark.triangle.fill", "Could not transcribe that file", for: 2.6)
        }
    }

    private func flashTranscriptThrownAway() {
        hud.flash(symbol: "lock.fill", "Transcript thrown away", detail: "Something was locked or forgotten meanwhile", for: 2.6)
    }

    // MARK: - Home Day Cover Evolution (`B. Horizon`)

    /// Computes today's dictation volume, last-60-minute pace, and peak hour directly from `History`
    /// so evolution works for dictation-only users (Ambient OFF, zero meetings) even when the window is closed.
    private func computeTodayDictationMetrics(now: Date = Date(), calendar: Calendar = .current) -> (wordsToday: Int, lastHourWords: Int, peakHour: Int?) {
        let entries = History.entries(limit: 500)
        let startOfToday = calendar.startOfDay(for: now)
        let hourCutoff = now.addingTimeInterval(-3600)
        var wordsToday = 0
        var lastHourWords = 0
        var wordsByHour: [Int: Int] = [:]

        for entry in entries {
            guard let date = entry.date, date >= startOfToday else { continue }
            let count = entry.text.split(whereSeparator: \.isWhitespace).count
            guard count > 0 else { continue }
            wordsToday += count
            if date >= hourCutoff {
                lastHourWords += count
            }
            let hour = calendar.component(.hour, from: date)
            wordsByHour[hour, default: 0] += count
        }

        let peakHour = wordsByHour.max(by: { $0.value < $1.value })?.key
        return (wordsToday, lastHourWords, peakHour)
    }

    /// Schedules an idle check after a dictation lands. Strictly waits for the 10 s hotkey idle window
    /// and cancels immediately on any new hotkey press.
    private func scheduleHomeDayCoverCheck() {
        guard config.history, LocalImageGenerator.isCached else { return }
        homeCoverEvolutionWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.evaluateHomeDayCoverTriggerIfIdle()
        }
        homeCoverEvolutionWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + HomeDayCoverEvolution.hotkeyIdleSeconds + 0.5,
            execute: work
        )
    }

    private func evaluateHomeDayCoverTriggerIfIdle() {
        homeCoverEvolutionWork = nil
        guard LocalImageGenerator.isCached else { return }
        let now = Date()
        let hour = Calendar.current.component(.hour, from: now)
        let metrics = computeTodayDictationMetrics(now: now)
        let dayKey = HomeDayCoverEvolution.dayKey(for: now)
        let manifest = HomeDayCoverEvolution.loadManifest(dayKey: dayKey)
            ?? HomeDayCoverManifest(dayKey: dayKey, aesthetic: config.homeCoverAesthetic)
        // A photo chosen on the iPhone stays the day's cover until the user changes it.
        guard !PhoneSyncMediaDayCover.isPhoto(manifest.currentEntry) else { return }

        let context = HomeDayCoverEvolution.TriggerContext(
            now: now,
            hour: hour,
            wordsToday: metrics.wordsToday,
            lastHourWords: metrics.lastHourWords,
            secondsSinceLastDictationHotkey: LocalImageGenerator.secondsSinceLastDictationHotkey(now: now),
            isDictationHotkeyHeld: LocalImageGenerator.isDictationHotkeyCurrentlyHeld,
            isLiveSpeechActive: !phase.isIdle,
            isRecordingMeeting: meetingController.isRecording || (store?.isRecordingMeeting == true) || (store?.isFinalizingMeeting == true),
            pendingTranscriptions: phase.isIdle ? 0 : 1
        )
        let decision = HomeDayCoverEvolution.evaluateTrigger(manifest: manifest, context: context)
        guard case .eligible(let reason) = decision else { return }
        regenerateHomeDayCover(manual: false, reasonLabel: reason.label, metricsOverride: metrics)
    }

    private func stepHomeCoverAesthetic(delta: Int) {
        let next = config.homeCoverAesthetic.stepped(by: delta)
        if let store {
            store.updateConfig { $0.homeCoverAesthetic = next }
        } else {
            config.homeCoverAesthetic = next
            Config.persist("homeCoverAesthetic", next.rawValue)
        }
        if LocalImageGenerator.isCached {
            regenerateHomeDayCover(manual: true, reasonLabel: "Switched to \(next.displayName)")
        }
    }

    private func selectHomeCoverVersion(_ version: HomeDayCoverVersion) {
        let dayKey = HomeDayCoverEvolution.dayKey(for: Date())
        // Read and written under the lock a photo from an iPhone is saved under.
        guard HomeDayCoverEvolution.selectVersion(version.version, dayKey: dayKey) else { return }
        store?.homeCoverRevision += 1
        store?.refreshCachedHomeCover()
    }

    private func regenerateHomeDayCover(
        manual: Bool,
        reasonLabel: String = "Manual regenerate",
        metricsOverride: (wordsToday: Int, lastHourWords: Int, peakHour: Int?)? = nil
    ) {
        guard LocalImageGenerator.isCached else { return }
        let now = Date()
        let hour = Calendar.current.component(.hour, from: now)
        let metrics = metricsOverride ?? computeTodayDictationMetrics(now: now)
        let aesthetic = config.homeCoverAesthetic
        let dayKey = HomeDayCoverEvolution.dayKey(for: now)
        let existingManifest = HomeDayCoverEvolution.loadManifest(dayKey: dayKey)
        let nextVersionNumber = (existingManifest?.versions.map(\.version).max() ?? 0) + 1
        let outputURL = HomeDayCoverEvolution.versionImageURL(dayKey: dayKey, version: nextVersionNumber)
        let fileName = outputURL.lastPathComponent

        let caption = HomeDayCoverEvolution.captionLine(
            wordsToday: metrics.wordsToday,
            peakHour: metrics.peakHour,
            lastHourWords: metrics.lastHourWords,
            hour: hour
        )
        let initialPrompt = HomeDayCoverEvolution.buildPrompt(
            aesthetic: aesthetic,
            wordsToday: metrics.wordsToday,
            lastHourWords: metrics.lastHourWords,
            hour: hour
        )
        let brief = HomeDayCoverEvolution.buildBrief(
            aesthetic: aesthetic,
            wordsToday: metrics.wordsToday,
            lastHourWords: metrics.lastHourWords,
            hour: hour,
            peakHour: metrics.peakHour
        )

        homeCoverRenderTask?.cancel()
        store?.isGeneratingHomeCover = true

        homeCoverRenderTask = Task { [weak self] in
            defer {
                DispatchQueue.main.async {
                    self?.store?.isGeneratingHomeCover = false
                }
            }
            do {
                _ = try await LocalImageGenerator.shared.generateCoverWithQA(
                    brief: brief,
                    destinationURL: outputURL,
                    seed: Flux2PromptSanitizer.stableSeed(from: ["home", LocalImageGenerator.landscapeCoverCacheVersion, dayKey, "v\(nextVersionNumber)", aesthetic.rawValue]),
                    width: LocalImageGenerator.landscapeCoverWidth,
                    height: LocalImageGenerator.landscapeCoverHeight,
                    forceRegenerate: manual,
                    backgroundCover: true,
                    version: nextVersionNumber,
                    recordHistory: false,
                    minimumChromaFraction: aesthetic.qaMinimumChromaFraction,
                    promptBuilder: { corrective in
                        if let corrective {
                            return HomeDayCoverEvolution.buildPrompt(
                                aesthetic: aesthetic,
                                wordsToday: metrics.wordsToday,
                                lastHourWords: metrics.lastHourWords,
                                hour: hour,
                                correctiveClause: corrective,
                                isLandscape: true
                            )
                        }
                        return initialPrompt
                    }
                )
                guard !Task.isCancelled else { return }
                // The manifest read before painting is out of date by now. The commit reads it
                // again under the lock `POST /v1/media` writes under, so a photo that arrived
                // from the iPhone while this was painting keeps the day and stays in the list.
                let outcome = HomeDayCoverEvolution.commitRenderedVersion(
                    dayKey: dayKey,
                    plannedVersion: nextVersionNumber,
                    fileName: fileName,
                    aesthetic: aesthetic,
                    wordsToday: metrics.wordsToday,
                    hour: hour,
                    reason: reasonLabel,
                    captionLine: caption,
                    automatic: !manual,
                    now: now
                )
                guard case .committed(let committedVersion) = outcome else {
                    Log.info("Home cover render set aside (\(dayKey)): a photo from iPhone is the day's cover")
                    return
                }

                await MainActor.run {
                    self?.store?.homeCoverRevision += 1
                    self?.store?.refreshCachedHomeCover()
                }
                Log.info("Home cover rendered (\(dayKey) v\(committedVersion), \(aesthetic.displayName), \(metrics.wordsToday) words, manual=\(manual))")
            } catch is CancellationError {
                Log.info("Home cover render cancelled cleanly (dictation priority)")
            } catch {
                Log.info("Home cover render skipped/failed: \(error.localizedDescription)")
            }
        }
    }

    @objc private func quit() {
        try? FileManager.default.removeItem(at: Paths.state)
        NSApp.terminate(nil)
    }
}

/// A menu row with a title and a switch, like the Wi-Fi and Bluetooth menus. Flipping it leaves
/// the menu open, so the status line below can be seen changing.
final class MenuSwitchRow: NSView {
    private let toggle = NSSwitch()
    private let onChange: (Bool) -> Void

    init(title: String, isOn: Bool, onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
        autoresizingMask = [.width]
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        toggle.controlSize = .small
        toggle.state = isOn ? .on : .off
        toggle.target = self
        toggle.action = #selector(changed)
        toggle.setAccessibilityLabel(title)
        for view in [label, toggle] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            toggle.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 12),
            // Lines up with the key equivalents and submenu arrows below.
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func changed() { onChange(toggle.state == .on) }
}


/// Latest speculative result for the live take, keyed strictly by sample-clock coverage
/// rather than wall-clock timestamps so feed lag, soft post-pause speech, and tight key-up
/// releases can never accept a truncated transcript. Thread-safe.
final class SpeculationBox: @unchecked Sendable {
    struct Result: Sendable {
        let take: UInt64
        let loudEndAtSpec: Double
        var coveredEndSeconds: Double
        let raw: String
        let text: String
        /// Recognition plus formatting, both done before key-up.
        let ms: Int
        /// The recognition part of `ms`.
        var asrMs: Int = 0
        var trace = DictationTrace.none
        var screenVersion: Int = 0
    }

    private struct PendingASR {
        let take: UInt64
        let loudEnd: Double
        var coveredEnd: Double
        let raw: String
        let screenVersion: Int
        var acoustic: [String: Float] = [:]
    }

    private let lock = NSLock()
    private var latest: Result?
    private var pending: (take: UInt64, loudEnd: Double, coveredEnd: Double)?
    private var latestASR: PendingASR?
    private var lastAttempted: (take: UInt64, loudEnd: Double, coveredEnd: Double)?
    /// Sealed takes (after key-up or cancel) refuse any new speculative passes so the feed loop
    /// never launches wasted post-key-up work or contends with the normal path.
    private var sealedTake: UInt64 = 0

    /// Pure sample-clock acceptance invariant:
    /// 1) `spec.take == take`, speech was heard, and the ambient noise floor was established.
    /// 2) `spec.text` is non-empty.
    /// 3) `timeline.loudEndSeconds + stopSilenceSeconds <= spec.coveredEndSeconds`: the model
    ///    ingested every loud sample plus full stop silence (rejects feed lag, quiet post-pause
    ///    resumption, and early/mid-word release).
    /// 4) `timeline.totalSeconds - spec.coveredEndSeconds <= maxUncoveredSeconds`: no large tail
    ///    of un-examined audio arrived after speculation ran.
    static func canAccept(
        spec: Result, take: UInt64, timeline: Recorder.CaptureTimeline,
        stopSilenceSeconds: Double, maxUncoveredSeconds: Double
    ) -> Bool {
        spec.take == take && !spec.text.isEmpty && coversSpeech(
            through: spec.coveredEndSeconds, timeline: timeline,
            stopSilenceSeconds: stopSilenceSeconds, maxUncoveredSeconds: maxUncoveredSeconds)
    }

    /// What a key-up may paste: `canAccept`, on a recorder whose newest buffer is at most
    /// `maxCaptureAge` old. `canAccept` alone proves the speculation covers every buffer
    /// delivered so far; speech after the newest buffer has not moved `loudEndSeconds` yet,
    /// and a hit discards the recorder.
    static func canDeliver(
        spec: Result, take: UInt64, timeline: Recorder.CaptureTimeline,
        stopSilenceSeconds: Double, maxUncoveredSeconds: Double,
        now: TimeInterval, maxCaptureAge: TimeInterval
    ) -> Bool {
        timeline.isCurrent(at: now, maxAge: maxCaptureAge) && canAccept(
            spec: spec, take: take, timeline: timeline,
            stopSilenceSeconds: stopSilenceSeconds, maxUncoveredSeconds: maxUncoveredSeconds)
    }

    /// The history record of a delivered speculation. `tailMs`, `asrMs` and `formatMs` are what
    /// key-up waited for, which is nothing; the work itself happened earlier and is recorded as
    /// `speculateMs` with its recognition share in `speculateAsrMs`. `speculateUncoveredMs` is
    /// the captured audio the recognizer never heard, which only the loudness gate called silence.
    static func telemetry(
        for spec: Result, timeline: Recorder.CaptureTimeline, joined: Bool, model: String,
        silenceAtKeyUpMs: Double?, captureLagMs: Double?, handsFree: Bool, lowLatencyAudio: Bool
    ) -> HistoryTelemetry {
        HistoryTelemetry(
            model: model,
            path: joined ? "speculative_join" : "speculative_hit",
            tailMs: 0,
            asrMs: 0,
            formatMs: 0,
            speculateMs: Double(spec.ms),
            speculateAsrMs: Double(spec.asrMs),
            speculateUncoveredMs: max(0, timeline.totalSeconds - spec.coveredEndSeconds) * 1000.0,
            silenceAtKeyUpMs: silenceAtKeyUpMs,
            captureLagMs: captureLagMs,
            handsFree: handsFree,
            lowLatencyAudio: lowLatencyAudio)
    }

    private static func coversSpeech(
        through end: Double, timeline: Recorder.CaptureTimeline,
        stopSilenceSeconds: Double, maxUncoveredSeconds: Double
    ) -> Bool {
        timeline.heard && timeline.noiseFloorReady &&
            timeline.loudEndSeconds + stopSilenceSeconds <= end + 1e-6 &&
            timeline.totalSeconds - end <= maxUncoveredSeconds + 1e-6
    }

    /// Prevents any further speculative passes from starting for `take` once key-up has occurred.
    func seal(take: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if take > sealedTake { sealedTake = take }
    }

    /// Decides whether to launch a new speculation pass at `(loudEnd, coveredEnd)`.
    /// Refreshes at most once per `refreshInterval` of continued silence.
    func shouldAttempt(take: UInt64, loudEnd: Double, coveredEnd: Double, refreshInterval: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard take > sealedTake else { return false }
        if let prev = lastAttempted, prev.take == take {
            let sameSpeech = abs(prev.loudEnd - loudEnd) < 1e-6
            if sameSpeech, coveredEnd - prev.coveredEnd < refreshInterval - 1e-6 {
                return false
            }
        }
        lastAttempted = (take, loudEnd, coveredEnd)
        pending = (take, loudEnd, coveredEnd)
        return true
    }

    /// Coverage extension by ASR equality: if silence continued without `loudEnd` moving and ASR
    /// returned the exact same `raw` transcript (under the same screen vocabulary), advance
    /// `coveredEndSeconds` in O(1) without re-running the LLM.
    func extendCoverageIfUnchanged(
        take: UInt64, loudEnd: Double, coveredEnd: Double, raw: String, screenVersion: Int,
        acoustic: [String: Float] = [:]
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if var cur = latestASR, cur.take == take,
            abs(cur.loudEnd - loudEnd) < 1e-6,
            cur.raw == raw, cur.acoustic == acoustic,
            cur.screenVersion == screenVersion
        {
            cur.coveredEnd = max(cur.coveredEnd, coveredEnd)
            latestASR = cur
            if var res = latest, res.take == take,
                abs(res.loudEndAtSpec - loudEnd) < 1e-6,
                res.raw == raw,
                res.screenVersion == screenVersion
            {
                res.coveredEndSeconds = max(res.coveredEndSeconds, coveredEnd)
                latest = res
            }
            if let p = pending, p.take == take, p.coveredEnd <= coveredEnd + 1e-6 {
                pending = nil
            }
            return true
        }
        return false
    }

    /// Records the newest ASR hypothesis for `take` before handing it off to the decoupled polisher.
    /// Invariant I5: older polishes for superseded `raw` hypotheses are ignored when they finish.
    func recordPendingASR(
        take: UInt64, loudEnd: Double, coveredEnd: Double, raw: String, screenVersion: Int,
        acoustic: [String: Float] = [:]
    ) {
        lock.lock(); defer { lock.unlock() }
        let evidenceChanged = latestASR?.acoustic != acoustic
        latestASR = PendingASR(
            take: take, loudEnd: loudEnd, coveredEnd: coveredEnd, raw: raw, screenVersion: screenVersion,
            acoustic: acoustic)
        if let res = latest, res.take == take,
            (evidenceChanged || res.raw != raw || res.screenVersion != screenVersion || abs(res.loudEndAtSpec - loudEnd) >= 1e-6)
        {
            latest = nil
        }
    }

    /// Stores a completed decoupled polish ONLY if its `(raw, screenVersion, loudEnd)` still matches
    /// the newest ASR snapshot for `take`, inheriting any coverage extension accumulated while the
    /// LLM was running.
    func storePolish(
        take: UInt64, loudEnd: Double, coveredEnd: Double, raw: String, text: String, ms: Int,
        asrMs: Int = 0, trace: DictationTrace = .none, screenVersion: Int = 0, acoustic: [String: Float] = [:]
    ) {
        lock.lock(); defer { lock.unlock() }
        if let cur = latestASR, cur.take == take {
            guard cur.raw == raw, cur.acoustic == acoustic, cur.screenVersion == screenVersion, abs(cur.loudEnd - loudEnd) < 1e-6 else {
                return
            }
            let effectiveCovered = max(coveredEnd, cur.coveredEnd)
            latest = Result(
                take: take, loudEndAtSpec: loudEnd, coveredEndSeconds: effectiveCovered, raw: raw,
                text: text, ms: ms, asrMs: asrMs, trace: trace, screenVersion: screenVersion)
        } else {
            latest = Result(
                take: take, loudEndAtSpec: loudEnd, coveredEndSeconds: coveredEnd, raw: raw,
                text: text, ms: ms, asrMs: asrMs, trace: trace, screenVersion: screenVersion)
        }
        if let p = pending, p.take == take, p.coveredEnd <= coveredEnd + 1e-6 {
            pending = nil
        }
    }

    func store(
        take: UInt64, loudEnd: Double, coveredEnd: Double, raw: String, text: String, ms: Int,
        trace: DictationTrace = .none, screenVersion: Int = 0
    ) {
        lock.lock(); defer { lock.unlock() }
        latestASR = PendingASR(
            take: take, loudEnd: loudEnd, coveredEnd: coveredEnd, raw: raw, screenVersion: screenVersion)
        latest = Result(
            take: take, loudEndAtSpec: loudEnd, coveredEndSeconds: coveredEnd, raw: raw, text: text, ms: ms,
            trace: trace, screenVersion: screenVersion)
        if let p = pending, p.take == take, p.coveredEnd <= coveredEnd + 1e-6 {
            pending = nil
        }
    }

    /// Return only fully covered audio. A preview or an earlier pause must
    /// never be mistaken for the final words of a live take.
    func coveredTranscript(
        take: UInt64, timeline: Recorder.CaptureTimeline, screenVersion: Int,
        stopSilenceSeconds: Double, maxUncoveredSeconds: Double
    ) -> Transcriber.Transcript? {
        lock.lock(); defer { lock.unlock() }
        guard let cur = latestASR, cur.take == take, cur.screenVersion == screenVersion,
              abs(cur.loudEnd - timeline.loudEndSeconds) < 1e-6,
              !cur.raw.isEmpty, Self.coversSpeech(
                through: cur.coveredEnd, timeline: timeline,
                stopSilenceSeconds: stopSilenceSeconds, maxUncoveredSeconds: maxUncoveredSeconds)
        else { return nil }
        return Transcriber.Transcript(text: cur.raw, acoustic: cur.acoustic)
    }

    /// nil means the live poller should decode. An empty string means a matching
    /// pass is in flight. These previews are never evidence for final delivery.
    func livePartial(take: UInt64, timeline: Recorder.CaptureTimeline, screenVersion: Int) -> String? {
        lock.lock(); defer { lock.unlock() }
        // Quiet speech can leave loudEnd unchanged. Offline speculation stops at
        // 15s, so an old pause must not bypass the poller's quiet-speech probe.
        // Expire both completed and pending snapshots on the capture clock.
        let earliest = timeline.totalSeconds - 0.6
        if let cur = latestASR, cur.take == take, cur.screenVersion == screenVersion,
           cur.coveredEnd >= earliest,
           abs(timeline.loudEndSeconds - cur.loudEnd) < 1e-6 {
            return cur.raw
        }
        if let p = pending, p.take == take, p.coveredEnd >= earliest,
           abs(timeline.loudEndSeconds - p.loudEnd) < 1e-6 {
            return ""
        }
        return nil
    }

    /// Returns the anchored `loudEnd` when `take` already has a speculative ASR snapshot or pending
    /// pass matching the current `timeline.loudEndSeconds` (eligible for fine join / evidence wait).
    func joinableLoudEnd(take: UInt64, timeline: Recorder.CaptureTimeline) -> Double? {
        lock.lock(); defer { lock.unlock() }
        if let cur = latestASR, cur.take == take, abs(timeline.loudEndSeconds - cur.loudEnd) < 1e-6 {
            return cur.loudEnd
        }
        if let p = pending, p.take == take, abs(timeline.loudEndSeconds - p.loudEnd) < 1e-6 {
            return p.loudEnd
        }
        return nil
    }

    func isPending(take: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pending?.take == take
    }

    /// True only when an in-flight speculation for `take` has enough coverage (`coveredEnd >= loudEnd + stopSilence`)
    /// to pass `canAccept` once it finishes — avoiding futile key-up joins.
    func canJoinPending(take: UInt64, timeline: Recorder.CaptureTimeline, stopSilenceSeconds: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let p = pending, p.take == take else { return false }
        return timeline.loudEndSeconds + stopSilenceSeconds <= p.coveredEnd + 1e-6
    }

    func fail(take: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if pending?.take == take { pending = nil }
    }

    /// Joins an in-flight speculation (polls at 0.25 ms; returns nil on failure or timeout).
    func wait(take: UInt64, timeout: TimeInterval) async -> Result? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if !isPending(take: take) { return result(take: take) }
            try? await Task.sleep(nanoseconds: 250_000)
        }
        return result(take: take)
    }

    func result(take: UInt64) -> Result? {
        lock.lock(); defer { lock.unlock() }
        return latest?.take == take ? latest : nil
    }
}

/// A one-shot latch for callbacks that may be raced by a timeout. Main-thread only.
private final class OnceGate {
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
