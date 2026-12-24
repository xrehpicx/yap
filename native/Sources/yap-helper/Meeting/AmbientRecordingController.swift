import AppKit
import CoreAudio
import CryptoKit
import FluidAudio
import Foundation

// MARK: - Always-On Ambient Recording Controller

/// Manages Always-On Ambient recording using the unified meeting storage & bounded-slice substrate:
/// - **AirPods HFP protection** via `AmbientAudioRouter` (pins Built-in Mic when AirPods are idle).
/// - **Demand-gated System Audio Tap:** opens only while a non-excluded app is outputting audio
///   and tears down after idle silence.
/// - **Two-stage VAD + 3.0 s RAM pre-roll:** 0 bytes written to SSD during silence; 4096-frame
///   capture drained at 256 ms with 50 ms leeway (< 1% idle E-core CPU).
/// - **Warm-TTL off-ANE incremental finalization** (`yap-helper ambient-finalize` at `.background`
///   QoS) with battery/thermal deferral and cooperative dictation/TTS yield.
/// - **Privacy controls:** 1-click Privacy Mute (with optional timed snooze) fully stops audio
///   units so macOS's orange mic dot clears immediately; atomic permanent-unlink `Forget` scrubs
///   RAM pre-roll, in-flight jobs, disk audio, transcripts, and FTS5 index.
final class AmbientRecordingController: @unchecked Sendable {
    enum Phase: Equatable, Sendable {
        case off
        case idleListening
        case capturingEpisode(sessionId: String)
        case privacyMuted(until: Date?)
        /// Somebody nearby is in Ghost Mode. Only ever for the screen: see `savedLabel`.
        case pausedGhostNearby
        case pausedClamshell
        case pausedForManualMeeting
        case sleeping
        /// Ambient was switched off (mic already closed) but sealed slices are still transcribing.
        case finalizing(remainingSlices: Int)

        var isEffectivelyIdleForUpdate: Bool {
            switch self {
            case .off, .idleListening, .privacyMuted, .pausedGhostNearby, .pausedClamshell, .sleeping: return true
            case .capturingEpisode, .pausedForManualMeeting, .finalizing: return false
            }
        }

        var label: String {
            switch self {
            case .off: return "Off"
            case .idleListening: return "Listening quietly"
            case .capturingEpisode: return "Capturing speech"
            case .privacyMuted(let until):
                if let until {
                    return "Privacy muted until \(until.formatted(date: .omitted, time: .shortened))"
                }
                return "Privacy muted"
            case .pausedGhostNearby: return GhostCopy.ambientPaused
            case .pausedClamshell: return "Paused (clamshell Bluetooth protection)"
            case .pausedForManualMeeting: return "Paused during meeting"
            case .sleeping: return "Sleeping"
            case .finalizing(let n):
                return n == 1 ? "Finalizing last clip…" : "Finalizing \(n) clips…"
            }
        }

        /// For `state.json`, the command line and everything else that is kept or read by others:
        /// that somebody in Ghost Mode was near is not for them.
        var savedLabel: String { self == .pausedGhostNearby ? "Paused" : label }
    }

    /// Result of finalizing one sealed slice (surfaced in logs and `Snapshot` diagnostics).
    enum SliceOutcome: Equatable, Sendable {
        case committed(sessionId: String)
        case audioOnly(sessionId: String, reason: String)
        case discarded(words: Int)
        case failed(String)
        case forgotten
    }

    /// Identifiers erased by one Forget, for `privacy.forgotten` (never any transcript content).
    struct ForgetReceipt: Equatable, Sendable {
        var sessionIds: [String]
        var loopIds: [String]
        /// `15m`, `1h`, `episode`, or `moment`.
        var window: String
        var at: Date
    }

    enum ForgetWindow: String, Sendable {
        case last15Minutes = "15m"
        case lastHour = "1h"
        case currentEpisode = "episode"

        var seconds: TimeInterval? {
            switch self {
            case .last15Minutes: return 15 * 60
            case .lastHour: return 60 * 60
            case .currentEpisode: return nil
            }
        }

        var label: String {
            switch self {
            case .last15Minutes: return "Last 15 minutes"
            case .lastHour: return "Last hour"
            case .currentEpisode: return "Current episode"
            }
        }
    }

    struct Snapshot: Equatable, Sendable {
        var isEnabled: Bool = false
        var phase: Phase = .off
        var routeReason: String = ""
        var activeEpisodeId: String? = nil
        /// When the open episode began (nil between episodes). A time, never what was said.
        var activeEpisodeStartedAt: Date? = nil
        var isDeferredByThermalOrBattery: Bool = false
        /// Queued + actively transcribing slices (an in-flight slice counts until it commits).
        var pendingSlicesCount: Int = 0
        var privacyMuteUntil: Date? = nil
        var isPrivacyMuted: Bool = false
        /// When the current speech capture began (nil while idle).
        var capturingStartedAt: Date? = nil
        var lastSealedSessionId: String? = nil
        var lastSealedAt: Date? = nil
        var lastFinalizeError: String? = nil
        /// Current progressive-finalization tier (`AmbientResourceGovernor`).
        var resourceTier: AmbientResourceTier = .balanced
        /// Nearby peers currently self-muted from this listener's Ambient recording.
        var activeMutedPeerNames: [String] = []
        /// Detailed summaries of nearby peers currently self-muted (for the listener's read-only popover).
        var activeMutedPeers: [AmbientMutedPeerSummary] = []

        var isCapturing: Bool {
            if case .capturingEpisode = phase { return true }
            return false
        }

        /// True when Ambient is actively listening with a live mic (not off, muted, snoozed, paused,
        /// sleeping, or merely finalizing). Drives Bonjour `amb=1` presence advertisement.
        var isActivelyListening: Bool {
            guard isEnabled, !isPrivacyMuted else { return false }
            switch phase {
            case .idleListening, .capturingEpisode:
                return true
            case .off, .privacyMuted, .pausedGhostNearby, .pausedClamshell, .pausedForManualMeeting, .sleeping, .finalizing:
                return false
            }
        }

        /// True while any sealed slice is still being transcribed, whatever the mic state.
        var isFinalizing: Bool { pendingSlicesCount > 0 }

        /// Ambient is on, or still finishing work after being switched off.
        var isRunningOrFinalizing: Bool { isEnabled || isFinalizing }
    }

    /// Whether Ambient is on, muted, and has the microphone, for iPhone Remote to answer from.
    struct Listening: Equatable, Sendable {
        enum Microphone: Equatable, Sendable {
            case open
            /// Given up for now and taken back by itself: a meeting, sleep, or Bluetooth protection.
            case waiting
            /// There is none, or it would not open.
            case unavailable
        }

        var isEnabled = false
        var isMuted = false
        var microphone = Microphone.unavailable
    }

    /// Where an ambient controller keeps its files (injectable so tests never touch real data).
    struct Storage: Sendable {
        var meetingsRoot: URL
        var cuesURL: URL
        var loopsURL: URL
        /// Photos a paired iPhone sent (`SyncedMedia`): a first slice's photos are given their
        /// session here, and Forget removes them from here.
        var mediaRoot: URL
        /// Home's day covers, where a cover made from a forgotten photo is withdrawn.
        var homeCoversDir: URL
        /// `recent.md`, the rolling context coding agents read. A test names its own.
        var agentContextURL: URL
        /// Files dropped, snapped or grabbed on this Mac for Ambient: Forget removes them from here.
        var attachmentsRoot: URL

        init(
            meetingsRoot: URL = MeetingStore.rootDirectory,
            cuesURL: URL = AmbientTimelineStore.cuesURL,
            loopsURL: URL = AmbientOpenLoopStore.defaultURL,
            mediaRoot: URL = PhoneSyncMedia.rootDirectory,
            homeCoversDir: URL = PhoneSyncVibes.coversDirectory("home"),
            agentContextURL: URL = AmbientAgentContextBridge.recentMarkdownURL,
            attachmentsRoot: URL = AmbientLocalAttachmentStore.rootDirectory
        ) {
            self.attachmentsRoot = attachmentsRoot
            self.meetingsRoot = meetingsRoot
            self.cuesURL = cuesURL
            self.loopsURL = loopsURL
            self.mediaRoot = mediaRoot
            self.homeCoversDir = homeCoversDir
            self.agentContextURL = agentContextURL
        }

        /// What `PhoneSyncMediaFiles` needs to remove a photo and the day cover made from it.
        var mediaEnvironment: PhoneSyncMediaEnvironment {
            var environment = PhoneSyncMediaEnvironment()
            environment.root = mediaRoot
            environment.meetingsRoot = meetingsRoot
            environment.homeCovers = homeCoversDir
            return environment
        }
    }

    private let workQueue = DispatchQueue(label: "yap.ambient.controller", qos: .utility)
    private static let workQueueKey = DispatchSpecificKey<UInt8>()
    /// How loud the microphone is right now, for a deck's meters. A number, never audio.
    private let levelMeter = AmbientLevelMeter()
    /// The microphone's level as Ambient hears it, `0...1`, falling to silence when nothing has
    /// been heard for a moment. Safe from any thread.
    var micLevel: Float { levelMeter.current() }

    /// The microphone picked for Ambient on its deck, by its UID; `nil` for Automatic. It moves
    /// there at once and goes on listening.
    var pickedMicUID: String? { router.pickedUID }
    func pickMicrophone(uid: String?) { router.pick(uid) }

    /// The microphone Ambient listens through, or would. Asks CoreAudio: not on the main thread.
    func resolvedMicID(in snapshot: AmbientAudioRouter.HardwareSnapshot) -> AudioDeviceID? {
        guard case .capture(let id, _) = router.currentDecision() else { return nil }
        return id ?? snapshot.defaultInput?.deviceID
    }
    private let router = AmbientAudioRouter()
    private let micRing = SPSCFloatRingBuffer(minCapacity: 16_000 * 16)
    private let sysRing = SPSCFloatRingBuffer(minCapacity: 16_000 * 16)
    private let micResampler = StreamingResampler(targetSampleRate: 16_000)
    private let sysResampler = StreamingResampler(targetSampleRate: 16_000)

    private var micCapture: MeetingMicCapture?
    private var halCapture: AmbientHALCapture?
    private var tapCaptureStorage: AnyObject?
    private var drainTimer: DispatchSourceTimer?
    private var housekeepingTimer: DispatchSourceTimer?
    private var snoozeTimer: DispatchSourceTimer?
    private var lastHALCallbackCount: UInt64 = 0
    private var halStallTicks: Int = 0

    /// Starts from how the user talks and follows whoever is in the room, so its levels are never saved.
    private let gateMic = TwoStageSpeechGate(voice: PersonalVoiceFloorStore.shared.load())
    private let gateSys = TwoStageSpeechGate()
    private var sileroManager: VadManager?
    private var sileroLoading = false
    private var stateMachine = AmbientSliceStateMachine(config: .default, isDualChannel: false)

    private var config = Config()
    private var isEnabled = false
    private var privacyMuted = false {
        didSet {
            VoiceLearningPolicy.shared.setPrivacyMuted(privacyMuted)
            BilingualSubtitles.engine.setLocked(.privacyMute, privacyMuted)
        }
    }
    /// The mute `liftPrivacyMute` took off, until anything else mutes or unmutes.
    private var liftedPrivacyMute: LiftedPrivacyMute?
    private struct LiftedPrivacyMute {
        /// When it was to end by itself (nil is until it is unmuted).
        var until: Date?
    }
    private var privacyMuteUntil: Date?
    /// Somebody nearby is in Ghost Mode, and the microphone is closed for it.
    private var ghostHeld = false
    /// Whether that is so is still being found out: nothing is handed out meanwhile.
    private var ghostHolding = false
    /// What was heard from `cutoff` until the microphone closed is not to be kept, however late it
    /// is transcribed. In memory only, as is everything here about Ghost Mode.
    private var ghostWindows: [(cutoff: Date, openedAt: Date)] = []
    /// How long after its last sound a slice waits before it is transcribed, so that a window finds
    /// it in memory and nothing that was learned from it has to be taken back. Zero while nobody
    /// can be noticed.
    private var ghostSettleSeconds: Double = 0
    private var ghostSettleScheduled = false
    /// While the rest of an open slice is being sealed for a window: when that ends. The clock the
    /// machine counts by is a chunk or so off, and would have the last words of it cut again.
    private var ghostSealEnd: Date?
    private var pausedForManualMeeting = false
    private var isSleeping = false
    private var currentRoute: AmbientAudioRouter.RouteDecision = .unavailable(reason: "")
    private var sysSilentSeconds: Double = 0

    // Demand-gated system tap lifecycle (decoupled from slice cadence).
    /// System-tap silence that closes the tap (independent of the slice silence seal).
    static let systemTapIdleSeconds: Double = 35
    /// Consecutive ~2 s checks with no other app outputting audio before the tap closes.
    static let systemTapOutputStoppedChecks = 3
    private var tapOutputStoppedChecks = 0
    private var tapOpenedAt: Date?
    private var tapReopenNotBefore: Date?
    private var tapBackoffSeconds: Double = 0
    /// Another app was outputting audio at the last ~2 s check (even if the tap couldn't open).
    private var otherAppOutputtingAudio = false
    /// Sustained-output hysteresis before the demand-gated tap opens.
    private var tapDemandGate = SystemTapDemandGate()

    // Resource-aware progressive finalization.
    private var tierHysteresis: AmbientTierHysteresis?
    private var currentTier: AmbientResourceTier = .balanced
    private var currentOnACPower = true
    private var recentRTF: Double?
    private var lastJobProcessingSeconds: Double = 0
    /// After leaving Deferred: drain the backlog with a 1× duty-cycle gap between jobs.
    private var drainingAfterDefer = false
    private var drainGapPending = false
    private var agentContextCheckTicks = 0
    /// Test seam / injection point for governor inputs (defaults to live power/thermal/load).
    var resourceInputsProvider: (() -> AmbientResourceGovernor.Inputs)?
    /// Hardware Secure Enclave key backend for encrypting Ambient episodes (injectable for tests).
    var vaultBackend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    /// The user asked for Ambient to be encrypted. Whether it can be right now is not part of the
    /// question: with no usable Secure Enclave nothing is saved, rather than saved readable.
    private var vaultRequired: Bool { config.ambientEncryptWithSecureEnclave }
    /// Ephemeral in-RAM Accessibility term sampler (active ONLY during speech when Screen Context
    /// is enabled and Privacy Mute is off; never stored on disk).
    private let screenCollector = MeetingScreenContextCollector()

    private struct PendingSliceJob {
        let episodeToken: UUID
        let captureMode: MeetingCaptureMode
        var slice: SealedAudioSlice
        // A deferred job can outlive a session-scoped mute.
        var mutedWhenSealed = false
        /// Nobody was at the Mac for at least part of this slice.
        var unattended = false
        let isEpisodeStart: Bool
        /// Set by "Pin last 2m": the committed session is protected from LRU audio eviction.
        var pinOnCommit: Bool = false
        /// Slice-local hold-to-talk dictation / TTS spans to drop from the transcript.
        var excludedSpans: [[Double]] = []
        var emotionTagging: Bool = false
        var detectSounds: Bool = true
        /// Ephemeral in-RAM screen terms captured while this slice's speech was active.
        var ephemeralScreen: EphemeralScreenTerms? = nil
        /// Wall-clock UNIX timestamp (seconds) corresponding to sample 0 of this slice.
        var sliceWallClockStart: Double = Date().timeIntervalSince1970
        /// The same, for Ghost Mode: counted back from the moment it was sealed, so that sound that
        /// went missing earlier in the episode does not make it seem older than it is.
        var heardFrom = Date()
        /// When the slice was sealed and queued (backlog diagnostics).
        var enqueuedAt: Date = Date()
    }

    /// Audio-side state of one episode. Touched only on `ioQueue`.
    private final class EpisodeIO: @unchecked Sendable {
        var lock: SessionFolder.Lock?
        var materialized = false
        var spool: AmbientEpisodeSpool?
        var gain: Float = 1
        var gainLocked = false
        var lastAACAt: Date?
        var audioDisabled = false
        /// Voice ID duplicate merges found by the last commit, applied to the stitcher right after.
        var pendingVoiceIdMerges: [(drop: String, keep: String)] = []
        /// Ephemeral in-RAM DEK held ONLY while an encrypted Ambient episode is actively recording.
        /// Discarded in `releaseEpisodeIO` the moment the episode closes.
        var vaultDEK: SymmetricKey?
        /// The last transcript handed to the vault, sealed or not. Only ever in RAM: it is what the
        /// next write carries the user's edits over from, since the sealed one cannot be read back.
        var lastEncryptedDoc: MeetingTranscriptDocument?
        /// The folder has a readable transcript from before the vault was switched on.
        var holdsPreVaultTranscript = false
        /// The first slice's photos from a paired iPhone have been given this episode's session.
        var mediaBackfilled = false
        let autoSelf = AmbientAutoSelfLedger()
    }

    /// One ambient episode (a conversation bounded by >= 4 min quiet, Mute, Sleep, or a meeting).
    /// Everything except `io` is touched only on `workQueue`.
    private final class EpisodeState: @unchecked Sendable {
        let token: UUID
        let createdAt: Date
        /// Where its clock begins on the slice machine's.
        let startSample: Int64
        let stitcher = CrossSliceSpeakerStitcher(stableSpeakerLabels: true, quarantinesFragments: true)
        let io = EpisodeIO()
        /// Pre-generated so snapshots can be built before the folder exists on disk.
        var sessionId: String?
        var dir: URL?
        var closed = false
        /// Queued + in-flight slice jobs.
        var pendingJobs = 0
        /// Episode-relative end of the last committed slice.
        var durationSeconds: Double = 0
        /// Episode-relative end of the last enqueued slice.
        var queuedEndSeconds: Double = 0
        var captureMode: MeetingCaptureMode = .singleMic
        var asrEngine = ""
        var diarizerEngine = ""
        var processingSeconds: Double = 0
        var asrSeconds: Double = 0
        var diarizationSeconds: Double = 0
        var attributionSeconds: Double = 0
        var sliceDiagnostics: [AmbientSliceDiagnostics] = []
        /// What a voice's turns were like, for its speaker profile once the episode closes.
        var turnLevels: [String: AmbientSelfPolicy.TurnLevel] = [:]
        var fillers: [String: [String: Int]] = [:]
        var globalPass = GlobalPassState.notStarted
        var globalPassResult: AmbientEpisodeDiagnostics.GlobalPass?
        /// Where the merges of the close begin in the stitcher's log.
        var closeMergesFrom: Int?
        /// User renames applied while the episode is open (authoritative over voiceprint matches).
        var speakerRenames: [String: String] = [:]
        /// Speakers the user marked as unknown while the episode is open: no name, never re-guessed.
        var unknownSpeakerIds: Set<String> = []
        var selfSpeakerIds: Set<String> = []
        var presence = AmbientPresenceLog()
        /// Explicit Save / Unsave from the UI; nil = keep what's on disk.
        var pinnedOverride: Bool?
        var pinOnCommit = false
        /// Episode-relative spans when dictation / TTS was active during capture. One from before the
        /// episode is negative: the pre-roll may still have the last of it.
        var excludedSpans: [(start: Double, end: Double)] = []
        /// Where the kept audio has what was not for it. What was heard before such a span ended is
        /// taken out of the capture buffer up to `readBackHoldSeconds` after it.
        var excludedAudioSpans: [[Double]] {
            excludedSpans.map { [max(0, $0.start), $0.end + CollabSourceZeroGate.readBackHoldSeconds] }.filter { $0[1] > 0 }
        }
        /// An early (first-minute) LLM title has been requested for this episode.
        var earlyTitleRequested = false
        var closedAt: Date?
        /// Set once a committed slice came back mood-tagged by SenseVoice, so the background
        /// "Reading the room" scan never re-runs on this episode.
        var moodScanVersion: Int?
        /// IDs of live room cues captured during this episode before `sessionId` was assigned at
        /// first-slice commit; backfilled in `cues.json` once `sessionId` is minted.
        var pendingCueIds: [String] = []

        init(token: UUID, createdAt: Date, startSample: Int64) {
            self.token = token
            self.createdAt = createdAt
            self.startSample = startSample
        }

        var defaultTitle: String {
            let f = DateFormatter()
            f.dateFormat = "MMM d, h:mm a"
            return "Ambient — \(f.string(from: createdAt))"
        }

        var endDate: Date { createdAt.addingTimeInterval(max(durationSeconds, queuedEndSeconds)) }
    }

    /// The diarization over a whole closed episode, which has to be back before it is finished.
    private enum GlobalPassState { case notStarted, running, done }

    /// What one transcript write must preserve from the user (captured on `workQueue`).
    private struct PersistPlan {
        let snapshot: MeetingTranscriptDocument
        let dir: URL
        let pinnedOverride: Bool?
        let pinOnCommit: Bool
        let merges: [(drop: String, keep: String)]
        let sensitivity: SpeakerMatchSensitivity
        let encryptWithVault: Bool
        let autoSelf: AmbientAutoSelfLedger
        /// Speakers the user named while the episode was open.
        var userNamed: Set<String> = []
    }

    private struct PersistResult {
        let doc: MeetingTranscriptDocument
        let enrolled: [SpeakerVoiceprintStore.Entry]
        let voiceIdMerges: [(drop: String, keep: String)]
        /// Why the vault could not seal it, in words that are safe to log and show.
        let sealFailure: String?
    }

    private struct CommitPlan {
        let episode: EpisodeState
        let sessionId: String
        let dir: URL
        let title: String
        let captureMode: MeetingCaptureMode
        let languageMode: MeetingLanguageMode
        var persist: PersistPlan
        let budgetBytes: Int64
        let maxAudioDays: Int?
        let roomAlerts: Bool
        let extractOpenLoops: Bool
        let agentContext: Bool
        let extraAlertNames: [String]
        let requestEarlyTitle: Bool
        let encryptWithVault: Bool
        /// This commit is the one that gave the episode its session identifier.
        var isFirstMaterializedCommit = false
        var episodeCreatedAt = Date.distantPast
    }

    private var episodes: [UUID: EpisodeState] = [:]
    private var activeEpisode: EpisodeState?
    private var activeEpisodeIndex: Int?
    /// Forgotten episodes. Lock-backed so the audio I/O queue can check it without hopping to
    /// `workQueue` (which could deadlock against `AmbientAgentContextBridge`'s write lock).
    private let forgottenLock = NSLock()
    private var forgottenTokensStorage: Set<UUID> = []
    private func markForgotten(_ token: UUID) {
        forgottenLock.lock(); forgottenTokensStorage.insert(token); forgottenLock.unlock()
    }
    private func isForgotten(_ token: UUID) -> Bool {
        forgottenLock.lock(); defer { forgottenLock.unlock() }
        return forgottenTokensStorage.contains(token)
    }
    private var didRunLaunchMaintenance = false

    // Out-of-process warm-TTL off-ANE worker (guarded by `workerLock`; requests by `requestLock`).
    private var workerProcess: Process?
    private var workerStderr: FileHandle?
    private var workerStdin: FileHandle?
    private var workerStdout: FileHandle?
    /// Bumped on every termination so an in-flight request can tell "killed on purpose"
    /// (Forget / quit) from "worker crashed" (relaunch + retry once).
    private var workerGeneration = 0
    private var workerSuspended = false
    private var suspendWatchdog: DispatchSourceTimer?
    private var workerIdleTTLSeconds: Double = AmbientFinalizeWorker.defaultIdleTTLSeconds
    private var workerQoS: QualityOfService = .background
    /// Longest a dictation/TTS `SIGSTOP` may hold the worker before it is resumed anyway.
    static let workerSuspendWatchdogSeconds: Double = 90
    private var pendingFinalizeSlices: [PendingSliceJob] = []
    private var isDrainingFinalizeQueue = false
    /// The job the finalizer is working on right now (already removed from the queue above).
    private var inFlightFinalizeJob: PendingSliceJob?
    private var scratchDrain: [Float] = []
    private var scratchMic16: [Float] = []
    private var scratchSys16: [Float] = []
    private var tapCheckTicks: Int = 0
    private var lastPublished = Snapshot()
    private struct RecentIdleSoundCue {
        let cueId: String
        let cursorSamples: Int64
        let windowSamples: Int64
        let at: Date
    }

    private let roomAwareness = AmbientRoomAwareness()
    private var recentIdleSoundCues: [RecentIdleSoundCue] = []
    private var capturingStartedAt: Date?
    private var lastSealedSessionId: String?
    private var lastSealedAt: Date?
    private var lastFinalizeError: String?
    /// False in unit tests: never touches the router, mic, or system tap.
    private let hardwareEnabled: Bool
    /// Fixed queue for heavy slice finalization (tests); nil = a global queue at the tier's QoS.
    private let finalizeQueueOverride: DispatchQueue?
    /// Serial audio + transcript disk I/O (spool, AAC, waveform, retention, transcript writes).
    /// `workQueue` never waits on it, so it may hop back to `workQueue` synchronously.
    private let ioQueue: DispatchQueue
    let storage: Storage

    /// Test seam: replaces the out-of-process finalizer (called on a background queue).
    /// Bypasses committing entirely.
    var sliceFinalizerOverride: ((SealedAudioSlice) -> SliceOutcome)?
    /// Test seam: replaces only the worker's transcription; the real stitch / commit / audio
    /// spool path still runs. Return nil to simulate a worker failure.
    var sliceTranscriberOverride: ((AmbientFinalizeWorker.Request, SealedAudioSlice) -> MeetingTranscriptDocument?)?
    /// Test seam: whether somebody is at the Mac (defaults to the live system state).
    var userPresenceProvider: (() -> AmbientUserPresence)?
    /// workQueue: the last time the Mac was seen with nobody at it.
    private var lastUnattendedAt: Date?
    /// Test seam: supplies the CAM++ `auxEmbeddings` handed to the stitcher for a slice.
    var auxEmbeddingsOverride: ((SealedAudioSlice, MeetingTranscriptDocument) -> [String: [Float]])?
    /// Test seam: hears the spool of a closed episode in place of the worker (called on a background queue).
    var episodeDiarizerOverride: ((URL) -> AmbientEpisodeDiarization?)?
    /// workQueue: closed episodes being heard once more.
    private var globalPassesInFlight = 0
    /// Test seam: observes worker terminations with a reason (`drained`, `quit`, `forget`, …).
    var onWorkerTerminated: ((String) -> Void)?
    /// Test seam: supplies the listener's own voiceprint centroid (defaults to `SpeakerVoiceprintStore`).
    var selfVoiceprintOverride: (() -> [Float]?)?
    /// Test seam: supplies locally enrolled voiceprint entries (defaults to `SpeakerVoiceprintStore.load`).
    var enrolledVoiceprintsOverride: (() -> [SpeakerVoiceprintStore.Entry])?
    /// Active nearby peers who muted themselves from this Mac's Ambient recording.
    let mutedPeerRegistry: AmbientMutedPeerRegistry
    var activeMutedPeerNames: [String] { mutedPeerRegistry.activeMutedPeerNames() }
    var activeMutedPeers: [AmbientMutedPeerSummary] { mutedPeerRegistry.activeMutedPeerSummaries() }
    /// Fired on the main thread whenever `activeMutedPeerNames` changes.
    var onMutedPeersChanged: (([String]) -> Void)?

    /// Hold-to-talk dictation / TTS state, pushed from the main thread (`setDictationOrTTSActive`)
    /// and read lock-free-ish from `workQueue` and the finalizer threads.
    private let dictationLock = NSLock()
    private var dictationOrTTSActive = false
    /// workQueue: the last stretches that were dictation or Yap speaking, on the slice machine's
    /// clock and whether or not an episode was open. Audio can change episodes after it was heard (the
    /// tail of a rollover, the pre-roll of an onset), and takes these along: `carryExclusionsLocked`.
    private var recentExclusions: [(start: Int64, end: Int64)] = []
    /// When a new episode is started. Tests cannot wait for 3 hours.
    var episodeCapSeconds = AmbientEpisodeSpool.maxSpoolSeconds

    /// Closed while Yap reads in the user's own voice: nothing of that is kept, not even unheard.
    let readBackGate = CollabSourceZeroGate()

    var isDictationOrTTSActive: Bool {
        dictationLock.lock(); defer { dictationLock.unlock() }
        return dictationOrTTSActive
    }

    /// Called on dictation / TTS transitions. Suspends (`SIGSTOP`) the finalizer worker while
    /// dictation or speech is active and resumes it afterwards (90 s safety watchdog).
    func setDictationOrTTSActive(_ active: Bool) {
        dictationLock.lock()
        let changed = dictationOrTTSActive != active
        dictationOrTTSActive = active
        dictationLock.unlock()
        guard changed else { return }
        halCapture?.setDictationYield(active)
        if active {
            suspendWorkerForDictation()
        } else {
            resumeWorker(reason: "dictation ended")
        }
    }

    // Optional consumer of the existing 16 kHz microphone stream. Never pass the system channel.
    // Runtime settings changes must be serialized with mic delivery.
    func setAssistantCallbacks(
        mic: (([Float], Bool, Bool, Bool, TimeInterval) -> Void)?,
        reset: (() -> Void)?
    ) {
        workQueue.async { [self] in
            onAssistantMic = mic
            onAssistantReset = reset
        }
    }

    var onAssistantMic: (([Float], Bool, Bool, Bool, TimeInterval) -> Void)?
    var onAssistantReset: (() -> Void)?
    var onSnapshotChange: ((Snapshot) -> Void)?
    var onEpisodeUpdated: ((String) -> Void)?
    var onEpisodeClosedForTitle: ((MeetingTranscriptDocument, String) -> Void)?
    /// Fired once per episode after a commit reaches `AmbientTitlePolicy.earlyTitleMinWords`
    /// (Fast / Balanced tier, not dictating) so long conversations get a real title early.
    var onEpisodeEarlyTitle: ((MeetingTranscriptDocument) -> Void)?
    var onAmbientAlert: ((AmbientAlertEvent) -> Void)?
    /// A Privacy Mute or a Forget was asked for: at the click, on the caller's thread, before any of
    /// it is done. Set once, at launch.
    var onPrivacyClosing: (@Sendable () -> Void)?
    /// After a Forget (window or single moment) finishes: what was erased, as identifiers only.
    var onForgotten: ((ForgetReceipt) -> Void)?
    var onOpenLoopsUpdated: (([AmbientOpenLoop]) -> Void)?
    /// Fired alongside `onOpenLoopsUpdated` after an ambient slice commits, so the local
    /// completion detector can check if newly spoken turns resolved any earlier open loops.
    var onOpenLoopsDocumentIngested: ((MeetingTranscriptDocument) -> Void)?
    var onCuesUpdated: (([AmbientTimelineCue]) -> Void)?
    /// Photos from a paired iPhone changed on disk: a first slice's photos were given their
    /// session, or Forget removed some. Main thread.
    var onMediaUpdated: (() -> Void)?
    /// Forget withdrew a cover made from a photo: the one a day showed, or another version. Main thread.
    var onDayCoverWithdrawn: (() -> Void)?

    private let snapshotLock = NSLock()
    private var currentSnapshot = Snapshot()

    var snapshot: Snapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return currentSnapshot
    }

    /// Mutes asked for that `workQueue` has not got to yet. Guarded by `snapshotLock`.
    private var pendingPrivacyMutes = 0
    /// Every mute ever asked for, counted at the click. Guarded by `snapshotLock`.
    private var privacyMutesAsked = 0

    /// Goes up with each Privacy Mute, so that one switched on and off again is not missed.
    var privacyMuteCount: Int { snapshotLock.withLock { privacyMutesAsked } }

    /// Privacy Mute is on, or was just asked for. `snapshot` only says so once the microphone
    /// has been closed, which is too late for anything that must stop at the click.
    var isPrivacyMutedOrAboutToBe: Bool {
        snapshotLock.withLock { pendingPrivacyMutes > 0 || currentSnapshot.isPrivacyMuted }
    }

    /// Forgets asked for whose files are not all gone yet. Guarded by `snapshotLock`.
    private var pendingForgets = 0

    /// Something is being forgotten right now, and may still be on the disk.
    var isForgetting: Bool { snapshotLock.withLock { pendingForgets > 0 } }

    /// Runs `mute` on `workQueue`, counted as pending from now until its snapshot is out.
    private func enqueuePrivacyMute(_ mute: @escaping () -> Void) {
        snapshotLock.withLock {
            pendingPrivacyMutes += 1
            privacyMutesAsked += 1
        }
        onPrivacyClosing?()
        workQueue.async { [self] in
            mute()
            snapshotLock.withLock { pendingPrivacyMutes -= 1 }
        }
    }

    /// Read on `workQueue`, so a switch or a mute asked for before this has taken effect, and a
    /// microphone it opens has opened or failed to. Opening one takes a moment: not for the main thread.
    func listeningNow() -> Listening {
        workQueue.sync { [self] in
            let microphone: Listening.Microphone
            if pausedForManualMeeting || isSleeping || ghostHeld {
                microphone = .waiting
            } else if halCapture != nil || micCapture != nil || (!hardwareEnabled && isEnabled && !privacyMuted) {
                microphone = .open
            } else if case .pauseToProtectBluetooth = currentRoute {
                microphone = .waiting
            } else {
                microphone = .unavailable
            }
            return Listening(isEnabled: isEnabled, isMuted: privacyMuted, microphone: microphone)
        }
    }

    var allowsAutoUpdateNow: Bool {
        snapshot.phase.isEffectivelyIdleForUpdate && snapshot.pendingSlicesCount == 0
    }

    init(
        hardwareEnabled: Bool = true,
        finalizeQueue: DispatchQueue? = nil,
        storage: Storage = Storage(),
        mutedPeerRegistry: AmbientMutedPeerRegistry = AmbientMutedPeerRegistry()
    ) {
        self.hardwareEnabled = hardwareEnabled
        self.finalizeQueueOverride = finalizeQueue
        self.storage = Self.testSafeStorage(storage)
        self.mutedPeerRegistry = mutedPeerRegistry
        self.ioQueue = DispatchQueue(label: "yap.ambient.audio-io", qos: .utility)
        workQueue.setSpecific(key: Self.workQueueKey, value: 1)
        router.onRouteChange = { [weak self] decision in
            self?.workQueue.async {
                self?.handleRouteChangeLocked(decision)
            }
        }
        mutedPeerRegistry.onMutedPeersChanged = { [weak self] names in
            guard let self else { return }
            self.workQueue.async { self.publishSnapshotLocked() }
            let cb = self.onMutedPeersChanged
            DispatchQueue.main.async { cb?(names) }
        }
    }

    /// Under XCTest, any storage location inside the real Yap support folder is redirected to a
    /// fresh temp sandbox so a test can never sweep, rewrite or create real Meetings / cues / loops.
    static func testSafeStorage(_ storage: Storage, underTest: Bool = TestDataGuard.isRunningUnderXCTest) -> Storage {
        guard underTest else { return storage }
        let touchesReal = [storage.meetingsRoot, storage.cuesURL, storage.loopsURL]
            .contains { TestDataGuard.refusesToTouch($0, underTest: true) }
        // Photos and day covers are redirected the same way. They are only ever read or removed
        // here, so their sandbox is a path that need not exist: nothing is made and nothing said.
        let touchesRealMedia = [storage.mediaRoot, storage.homeCoversDir]
            .contains { TestDataGuard.refusesToTouch($0, underTest: true) }
        guard touchesReal || touchesRealMedia else { return storage }
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-ambient-test-sandbox-\(UUID().uuidString.prefix(8))", isDirectory: true)
        if touchesReal {
            try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
            Log.info("ambient: XCTest storage redirected away from the real support folder → \(sandbox.path)")
        }
        return Storage(
            meetingsRoot: TestDataGuard.refusesToTouch(storage.meetingsRoot, underTest: true)
                ? sandbox.appendingPathComponent("Meetings", isDirectory: true) : storage.meetingsRoot,
            cuesURL: TestDataGuard.refusesToTouch(storage.cuesURL, underTest: true)
                ? sandbox.appendingPathComponent("cues.json") : storage.cuesURL,
            loopsURL: TestDataGuard.refusesToTouch(storage.loopsURL, underTest: true)
                ? sandbox.appendingPathComponent("loops.json") : storage.loopsURL,
            mediaRoot: TestDataGuard.refusesToTouch(storage.mediaRoot, underTest: true)
                ? sandbox.appendingPathComponent("SyncedMedia", isDirectory: true) : storage.mediaRoot,
            homeCoversDir: TestDataGuard.refusesToTouch(storage.homeCoversDir, underTest: true)
                ? sandbox.appendingPathComponent("home/covers", isDirectory: true) : storage.homeCoversDir)
    }

    deinit {
        // Never schedule work that captures `self` here: stop hardware + worker synchronously and
        // release open episodes' locks. Leftover spools are rebuilt by the next launch's sweep.
        let teardown = { [unowned(unsafe) self] in
            isEnabled = false
            snoozeTimer?.cancel()
            drainTimer?.cancel()
            drainTimer = nil
            housekeepingTimer?.cancel()
            housekeepingTimer = nil
            halCapture?.stop()
            halCapture = nil
            micCapture?.stop()
            micCapture = nil
            stopSystemTapLocked()
            if hardwareEnabled { router.stopMonitoring() }
            terminateWorkerLocked(reason: "quit")
        }
        // The last reference may be dropped by a block running on `workQueue` itself.
        if DispatchQueue.getSpecific(key: Self.workQueueKey) != nil {
            teardown()
        } else {
            workQueue.sync(execute: teardown)
        }
        for ep in episodes.values {
            ep.io.spool?.close()
            ep.io.lock?.release()
            ep.io.lock = nil
        }
    }

    func applyConfig(_ newConfig: Config) {
        workQueue.async { [self] in
            let wasEnabled = isEnabled
            config = newConfig
            VoiceLearningPolicy.shared.setPrivacyMuted(privacyMuted)
            isEnabled = newConfig.ambientEnabled && !newConfig.paused
            if !newConfig.ambientAgentContext || !isEnabled {
                AmbientAgentContextBridge.clear(at: storage.agentContextURL)
            }
            if !newConfig.ambientRoomAlerts || !isEnabled {
                roomAwareness.reset()
            }
            evaluateResourceTierLocked()
            if isEnabled && !wasEnabled {
                startLocked()
            } else if !isEnabled && wasEnabled {
                // User toggle-off: mic closes now, queued slices keep transcribing.
                stopLocked(flushOpenEpisode: true, terminateWorkerImmediately: false)
            } else {
                publishSnapshotLocked()
            }
        }
    }

    /// App quit / deinit: stops everything, including the finalizer worker.
    func stop() {
        var closing: [(ep: EpisodeState, plan: PersistPlan?)] = []
        workQueue.sync { [self] in
            isEnabled = false
            stopLocked(flushOpenEpisode: true, terminateWorkerImmediately: true)
            closing = takeEpisodesForShutdownLocked()
        }
        guard !closing.isEmpty else { return }
        // Outside workQueue: ioQueue may call back into workQueue, never the other way round.
        let done = DispatchSemaphore(value: 0)
        ioQueue.async { [self] in
            for (ep, plan) in closing {
                if let plan { retryUnsealedFolderIO(ep.io, plan: plan, token: ep.token) }
                if let plan, ep.io.materialized, !isForgottenFromIO(ep.token),
                   FileManager.default.fileExists(atPath: plan.dir.path)
                {
                    let failure = persistMergedIO(plan, io: ep.io).sealFailure
                    // Nothing reads a sealed episode's WAV chunks after this; its audio is sealed
                    // as of the last commit.
                    if failure == nil, ep.io.vaultDEK != nil {
                        ep.io.spool?.close()
                        AmbientVault.removeSpool(in: plan.dir)
                    }
                    Log.info("ambient: episode \(ep.sessionId ?? "?") \(failure == nil ? "flushed at quit" : "not saved at quit")")
                }
                releaseEpisodeIO(ep)
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + Self.shutdownFlushTimeoutSeconds)
    }

    /// One-time launch maintenance (background): repairs legacy ambient transcript clocks and
    /// rebuilds audio for episodes whose spool was left behind by a crash or quit.
    func runLaunchMaintenance() {
        workQueue.async { [self] in
            guard !didRunLaunchMaintenance else { return }
            didRunLaunchMaintenance = true
            let root = storage.meetingsRoot
            let sweepWorkers = hardwareEnabled
            ioQueue.async { [self] in
                if sweepWorkers { Self.sweepOrphanedFinalizeWorkers() }
                AmbientLegacyClockRepair.repairAll(root: root)
                sweepAndRecoverInterruptedEpisodesIO(root: root)
            }
        }
    }

    /// ioQueue: crash sweep + completion of half-finished episodes. Each recovered episode gets
    /// the same close-time callbacks as a live close (final LLM title upgrade when its title is
    /// still `.early` / default, `ambient.episode_finalized`, and a UI refresh).
    private func sweepAndRecoverInterruptedEpisodesIO(root: URL) {
        let titleCb = onEpisodeClosedForTitle
        let updatedCb = onEpisodeUpdated
        AmbientEpisodeArchiver.sweepOrphanedSpools(root: root) { doc in
            let dir = root.appendingPathComponent(doc.id, isDirectory: true)
            let notes = MeetingStore.loadNotes(in: dir)
            DispatchQueue.main.async {
                if doc.titleSource != .user && doc.titleSource != .final { titleCb?(doc, notes) }
                updatedCb?(doc.id)
            }
        }
    }

    /// Kills `ambient-finalize` workers orphaned by a crashed daemon (re-parented to launchd),
    /// including ones left `SIGSTOP`ped mid-dictation: `SIGCONT` first so `SIGTERM` is delivered.
    static func sweepOrphanedFinalizeWorkers() {
        let ownName = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).lastPathComponent
        guard let out = runCapturing("/usr/bin/pgrep", ["-P", "1", "-f", "ambient-finalize --idle-ttl"]) else { return }
        let me = getpid()
        for pid in out.split(whereSeparator: \.isNewline).compactMap({ Int32($0.trimmingCharacters(in: .whitespaces)) })
        where pid != me {
            guard let comm = runCapturing("/bin/ps", ["-o", "comm=", "-p", "\(pid)"])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                URL(fileURLWithPath: comm).lastPathComponent == ownName
            else { continue }
            kill(pid, SIGCONT)
            kill(pid, SIGTERM)
            Log.info("ambient: terminated orphaned finalizer worker \(pid)")
        }
    }

    private static func runCapturing(_ tool: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    /// "Pin last 2m": seals the slice being captured right now so it lands on the timeline
    /// without waiting for silence, and protects the resulting moment from audio eviction.
    /// When nothing is being captured, pins the moment sealed in the last 2 minutes instead.
    func pinNow(completion: ((String?) -> Void)? = nil) {
        workQueue.async { [self] in
            guard isEnabled else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            if stateMachine.state == .active, let tail = stateMachine.finish(trigger: .manualFlush) {
                Log.info("ambient: pin now sealed slice \(tail.index) (\(String(format: "%.1f", tail.endSeconds - tail.startSeconds)) s)")
                capturingStartedAt = nil
                handleSealedSliceLocked(tail, pinOnCommit: true)
                publishSnapshotLocked()
                let id = activeEpisode?.sessionId
                DispatchQueue.main.async { completion?(id) }
                return
            }
            let recentId: String? = {
                guard let id = lastSealedSessionId, let at = lastSealedAt,
                      Date().timeIntervalSince(at) <= 120 else { return nil }
                return id
            }()
            guard let recentId else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            setPinnedLocked(sessionId: recentId, pinned: true) { _ in completion?(recentId) }
        }
    }

    // MARK: - User edits (serialized with slice commits so open episodes never lose them)

    /// Saves (pins) or un-saves an ambient session. For an open episode the choice is kept in
    /// memory and re-applied on every later slice commit; closed sessions are updated on disk.
    /// Saved sessions keep their whole audio (protected from LRU eviction).
    func setPinned(sessionId: String, pinned: Bool, completion: ((MeetingTranscriptDocument?) -> Void)? = nil) {
        workQueue.async { [self] in
            setPinnedLocked(sessionId: sessionId, pinned: pinned, completion: completion)
        }
    }

    private func setPinnedLocked(
        sessionId: String, pinned: Bool, completion: ((MeetingTranscriptDocument?) -> Void)?
    ) {
        let root = storage.meetingsRoot
        if let ep = episodes.values.first(where: { $0.sessionId == sessionId }) {
            ep.pinnedOverride = pinned
            guard let plan = persistPlanLocked(ep) else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            let io = ep.io
            let cb = onEpisodeUpdated
            ioQueue.async { [self] in
                var doc: MeetingTranscriptDocument? = nil
                if io.materialized, FileManager.default.fileExists(atPath: plan.dir.path) {
                    doc = persistMergedIO(plan, io: io).doc
                }
                DispatchQueue.main.async {
                    cb?(sessionId)
                    completion?(doc)
                }
            }
            return
        }
        let cb = onEpisodeUpdated
        ioQueue.async {
            let doc = MeetingRetentionManager.setPinned(pinned, id: sessionId, root: root)
            DispatchQueue.main.async {
                cb?(sessionId)
                completion?(doc)
            }
        }
    }

    /// Renames (and optionally tags as yourself / enrolls the Voice ID of) a speaker. For an open
    /// episode the rename lives in memory and survives every later slice commit; renaming to a
    /// name another speaker already has merges the two in the stitcher. Closed sessions go
    /// through `MeetingStore.renameSpeaker`.
    func applySpeakerEdit(
        sessionId: String,
        speakerId: String,
        name: String,
        markAsSelf: Bool = false,
        enrollVoiceprint: Bool = true,
        completion: ((MeetingTranscriptDocument?) -> Void)? = nil
    ) {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        workQueue.async { [self] in
            let root = storage.meetingsRoot
            // Typed "hitesh" resolves to the enrolled "Hitesh" (one person, one casing).
            let enrolled = SpeakerVoiceprintStore.load(root: root)
            let clean = typed.isEmpty ? typed : SpeakerVoiceprintStore.canonicalName(
                for: typed, enrolled: enrolled.map(\.name))
            guard !clean.isEmpty else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            // Split-off turns live in the saved document, outside the live stitcher.
            guard !speakerId.hasPrefix("UNKNOWN-"),
                  let ep = episodes.values.first(where: { $0.sessionId == sessionId }), let dir = ep.dir else {
                let cb = onEpisodeUpdated
                ioQueue.async {
                    let doc = try? MeetingStore.renameSpeaker(
                        id: sessionId, speakerId: speakerId, displayName: clean, markAsSelf: markAsSelf,
                        enrollVoiceprint: enrollVoiceprint, root: root)
                    DispatchQueue.main.async {
                        cb?(sessionId)
                        completion?(doc)
                    }
                }
                return
            }

            // Resolve current labels (user renames, then voiceprint names already on disk).
            let prior = MeetingStore.loadTranscript(in: dir)
            let current = buildSnapshotLocked(ep)
            func resolved(_ id: String) -> String {
                ep.speakerRenames[id] ?? prior?.speakerRenames[id]
                    ?? current?.speakers.first(where: { $0.id == id })?.displayName ?? id
            }
            let embedding = ep.stitcher.canonical[speakerId]?.centroid
                ?? MeetingStore.loadSpeakerEmbeddings(in: dir)[speakerId]
            let mine = SpeakerVoiceprintStore.selfEntry(in: enrolled)
            let somebodyElse = SpeakerVoiceprintStore.isSomebodyElse(clean, than: mine)
            var target = speakerId
            if let other = ep.stitcher.canonical.keys.sorted().first(where: {
                $0 != speakerId && resolved($0).caseInsensitiveCompare(clean) == .orderedSame
            }), ep.stitcher.mergeSpeaker(drop: speakerId, into: other) {
                target = other
                ep.speakerRenames.removeValue(forKey: speakerId)
                // "Me" corrected to somebody else doesn't make that person you.
                if ep.selfSpeakerIds.remove(speakerId) != nil, !somebodyElse { ep.selfSpeakerIds.insert(other) }
            }
            ep.speakerRenames[target] = clean
            ep.unknownSpeakerIds.remove(speakerId)
            ep.unknownSpeakerIds.remove(target)
            if markAsSelf {
                ep.selfSpeakerIds.insert(target)
            } else if somebodyElse, mine != nil || target == speakerId {
                ep.selfSpeakerIds.remove(target) // Corrected to somebody else.
            }

            guard let plan = persistPlanLocked(ep) else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            let io = ep.io
            let cb = onEpisodeUpdated
            ioQueue.async { [self] in
                var doc: MeetingTranscriptDocument? = nil
                if io.materialized, FileManager.default.fileExists(atPath: dir.path) {
                    // With the vault on, names go only into the sealed transcript.
                    if !plan.encryptWithVault {
                        for id in Set([speakerId, target]).sorted() {
                            try? MeetingStore.appendManifestEvent(
                                .speakerRenamed(speakerId: id, displayName: clean), in: dir)
                        }
                    }
                    doc = persistMergedIO(plan, io: io).doc
                }
                // Nor is a voice learned from it: the Voice IDs are not in the vault.
                if enrollVoiceprint, !plan.encryptWithVault, io.vaultDEK == nil, let doc, !doc.mixedVoiceIDs.contains(speakerId) {
                    MeetingStore.enrollRenamedSpeakerVoiceprint(
                        name: clean, embedding: embedding, markAsSelf: markAsSelf,
                        sourceLabel: doc.title, meetingId: sessionId, speakerId: speakerId, root: root)
                }
                DispatchQueue.main.async {
                    cb?(sessionId)
                    completion?(doc)
                }
            }
        }
    }

    /// Serialize the split with live slice writes. Only name the remaining turns after
    /// the exclusion has been saved. A reviewed selection never enrolls a mixed centroid.
    func reviewSpeakerTurns(sessionId: String, speakerID: String, review: SpeakerTurnReview,
                            completion: @escaping (MeetingTranscriptDocument?) -> Void) {
        let dir = MeetingStore.sessionDirectory(id: sessionId, root: storage.meetingsRoot)
        workQueue.async { [self] in
            let cb = onEpisodeUpdated
            ioQueue.async { [self] in
                let doc = try? MeetingStore.excludeSpeakerTurns(review, speakerID: speakerID, in: dir)
                if doc != nil, let name = review.name {
                    applySpeakerEdit(sessionId: sessionId, speakerId: speakerID, name: name,
                                     markAsSelf: review.isMe, enrollVoiceprint: false, completion: completion)
                } else {
                    DispatchQueue.main.async {
                        cb?(sessionId)
                        completion(doc)
                    }
                }
            }
        }
    }

    /// "Mark as Unknown": drops a speaker's name and `?` guess, back to `Speaker N`, and
    /// remembers the decision so later slice commits never re-guess that speaker. Serialized with
    /// the open episode's transcript writes; closed sessions go through `MeetingStore`.
    func markSpeakerUnknown(
        sessionId: String,
        speakerId: String,
        completion: ((MeetingTranscriptDocument?) -> Void)? = nil
    ) {
        workQueue.async { [self] in
            let root = storage.meetingsRoot
            let cb = onEpisodeUpdated
            // Split-off turns live in the saved document, outside the live stitcher.
            guard !speakerId.hasPrefix("UNKNOWN-"),
                  let ep = episodes.values.first(where: { $0.sessionId == sessionId }), let dir = ep.dir else {
                ioQueue.async {
                    let doc = MeetingStore.markSpeakerUnknown(
                        speakerId: speakerId, in: MeetingStore.sessionDirectory(id: sessionId, root: root))
                    DispatchQueue.main.async {
                        cb?(sessionId)
                        completion?(doc)
                    }
                }
                return
            }
            ep.speakerRenames.removeValue(forKey: speakerId)
            ep.selfSpeakerIds.remove(speakerId)
            ep.unknownSpeakerIds.insert(speakerId)
            guard let plan = persistPlanLocked(ep) else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            let io = ep.io
            ioQueue.async { [self] in
                var doc: MeetingTranscriptDocument? = nil
                if io.materialized, FileManager.default.fileExists(atPath: dir.path) {
                    if !plan.encryptWithVault {
                        try? MeetingStore.appendManifestEvent(.speakerMarkedUnknown(speakerId: speakerId), in: dir)
                    }
                    doc = persistMergedIO(plan, io: io).doc
                }
                DispatchQueue.main.async {
                    cb?(sessionId)
                    completion?(doc)
                }
            }
        }
    }

    /// Bookmarks / un-bookmarks one transcript turn as a saved moment (serialized with the
    /// episode's transcript writes). Any saved moment protects the session's whole audio.
    func toggleTurnBookmark(
        sessionId: String,
        segmentId: String?,
        start: Double,
        end: Double,
        quote: String,
        speakerNames: [String],
        completion: ((_ moments: [MeetingMoment], _ isBookmarked: Bool) -> Void)? = nil
    ) {
        let dir = MeetingStore.sessionDirectory(id: sessionId, root: storage.meetingsRoot)
        let cb = onEpisodeUpdated
        workQueue.async { [self] in
            ioQueue.async {
                guard FileManager.default.fileExists(atPath: dir.path) else {
                    DispatchQueue.main.async { completion?([], false) }
                    return
                }
                let result = MeetingStore.toggleTurnBookmark(
                    segmentId: segmentId, start: start, end: end, quote: quote,
                    speakerNames: speakerNames, in: dir)
                DispatchQueue.main.async {
                    cb?(sessionId)
                    completion?(result.moments, result.isBookmarked)
                }
            }
        }
    }

    /// Records an LLM-generated title (`early` or `final`) in the `title.generated` sidecar,
    /// serialized with the episode's transcript writes. A user title (`title.txt`) always wins.
    func applyGeneratedTitle(
        sessionId: String,
        title: String,
        source: MeetingTitleSource,
        wordCount: Int,
        completion: ((MeetingTranscriptDocument?) -> Void)? = nil
    ) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        workQueue.async { [self] in
            guard !clean.isEmpty else {
                DispatchQueue.main.async { completion?(nil) }
                return
            }
            let root = storage.meetingsRoot
            let cb = onEpisodeUpdated
            let generated = MeetingGeneratedTitle(title: clean, source: source, wordCount: wordCount)
            if let ep = episodes.values.first(where: { $0.sessionId == sessionId }), !isForgotten(ep.token) {
                let plan = persistPlanLocked(ep)
                let io = ep.io
                ioQueue.async { [self] in
                    var doc: MeetingTranscriptDocument? = nil
                    if let plan, !plan.encryptWithVault, io.vaultDEK == nil, io.materialized,
                       FileManager.default.fileExists(atPath: plan.dir.path)
                    {
                        MeetingStore.saveGeneratedTitle(generated, in: plan.dir)
                        doc = persistMergedIO(plan, io: io).doc
                    }
                    DispatchQueue.main.async {
                        cb?(sessionId)
                        completion?(doc)
                    }
                }
                return
            }
            ioQueue.async {
                let doc = MeetingStore.applyGeneratedTitle(generated, id: sessionId, root: root)
                DispatchQueue.main.async {
                    cb?(sessionId)
                    completion?(doc)
                }
            }
        }
    }

    // MARK: - Forget

    /// Permanently forgets one ambient moment: its folder, open loops, and room cues heard during it.
    func forgetSession(id: String, completion: ((Bool) -> Void)? = nil) {
        snapshotLock.withLock { pendingForgets += 1 }
        onPrivacyClosing?()
        workQueue.async { [self] in
            let storage = self.storage
            var span: ClosedRange<Date>? = nil
            if let rec = MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
                .first(where: { $0.id == id })
            {
                span = AmbientTimelineStore.span(of: rec)
            }
            if let ep = activeEpisode, ep.sessionId == id {
                stateMachine.scrubInMemoryBuffers()
                stateMachine.breakEpisode()
                capturingStartedAt = nil
                activeEpisode = nil
                activeEpisodeIndex = nil
            }
            let doomed = episodes.values.filter { $0.sessionId == id }
            for ep in doomed {
                markForgotten(ep.token)
                episodes.removeValue(forKey: ep.token)
            }
            pendingFinalizeSlices.removeAll { isForgotten($0.episodeToken) }
            if lastSealedSessionId == id {
                lastSealedSessionId = nil
                lastSealedAt = nil
            }
            AmbientAgentContextBridge.clear(at: storage.agentContextURL)
            publishSnapshotLocked()
            let loopsCb = onOpenLoopsUpdated
            let cuesCb = onCuesUpdated
            let forgottenCb = onForgotten
            let mediaCb = onMediaUpdated
            let coverCb = onDayCoverWithdrawn
            ioQueue.async { [self] in
                for ep in doomed { releaseEpisodeIO(ep) }
                let loopsBefore = Set(AmbientOpenLoopStore.load(from: storage.loopsURL).map(\.id))
                let result = AmbientTimelineStore.forgetMoment(
                    id: id, span: span, root: storage.meetingsRoot,
                    loopsURL: storage.loopsURL, cuesURL: storage.cuesURL,
                    mediaRoot: storage.mediaRoot, homeCovers: storage.homeCoversDir,
                    attachmentsRoot: storage.attachmentsRoot)
                // A commit that was already on this queue may have rewritten recent.md.
                AmbientAgentContextBridge.clear(at: storage.agentContextURL)
                Log.info("ambient: forgot moment \(id) (\(result.cues.count) cue(s), \(result.loops.count) open loop(s) remain)")
                let receipt = ForgetReceipt(
                    sessionIds: [id], loopIds: Array(loopsBefore.subtracting(result.loops.map(\.id))),
                    window: "moment", at: Date())
                let media = result.media
                snapshotLock.withLock { pendingForgets -= 1 }
                DispatchQueue.main.async {
                    loopsCb?(result.loops)
                    cuesCb?(result.cues)
                    if media.changedMedia { mediaCb?() }
                    if media.withdrewDayCover { coverCb?() }
                    forgottenCb?(receipt)
                    completion?(true)
                }
            }
        }
    }

    /// 1-click Privacy Mute (with optional snooze duration in seconds, nil = indefinite).
    /// Immediately stops all audio units so macOS's orange mic dot disappears.
    func setPrivacyMuted(_ muted: Bool, durationSeconds: TimeInterval? = nil) {
        guard muted else {
            workQueue.async { [self] in setPrivacyMutedLocked(false, durationSeconds: durationSeconds) }
            return
        }
        enqueuePrivacyMute { [self] in setPrivacyMutedLocked(true, durationSeconds: durationSeconds) }
    }

    /// Unmutes for something that may not work out, and remembers the mute for
    /// `restoreLiftedPrivacyMute`.
    func liftPrivacyMute() {
        workQueue.async { [self] in
            guard privacyMuted else { return }
            let lifted = LiftedPrivacyMute(until: privacyMuteUntil)
            setPrivacyMutedLocked(false, durationSeconds: nil)
            liftedPrivacyMute = lifted
        }
    }

    /// Puts back the mute `liftPrivacyMute` took off, a snooze ending when it was to. Does nothing
    /// if Ambient was muted or unmuted since: looked at and put back in one turn of `workQueue`,
    /// so whatever was chosen on this Mac meanwhile stays.
    func restoreLiftedPrivacyMute() {
        enqueuePrivacyMute { [self] in
            guard let lifted = liftedPrivacyMute else { return }
            setPrivacyMutedLocked(true, durationSeconds: lifted.until.map { max(1, $0.timeIntervalSinceNow) })
        }
    }

    private func setPrivacyMutedLocked(_ muted: Bool, durationSeconds: TimeInterval?) {
        liftedPrivacyMute = nil
        privacyMuted = muted
        snoozeTimer?.cancel()
        snoozeTimer = nil
        if muted {
            if let durationSeconds, durationSeconds > 0 {
                let until = Date().addingTimeInterval(durationSeconds)
                privacyMuteUntil = until
                let timer = DispatchSource.makeTimerSource(queue: workQueue)
                timer.schedule(deadline: .now() + durationSeconds)
                timer.setEventHandler { [weak self] in
                    // Already on `workQueue`: queued again, it could undo a mute made in between.
                    self?.setPrivacyMutedLocked(false, durationSeconds: nil)
                }
                snoozeTimer = timer
                timer.resume()
            } else {
                privacyMuteUntil = nil
            }
            teardownCaptureLocked(flushOpenSlice: true)
            roomAwareness.reset()
            screenCollector.clear()
            AmbientAgentContextBridge.clear(at: storage.agentContextURL)
        } else {
            privacyMuteUntil = nil
            if isEnabled && !ghostHeld && !pausedForManualMeeting && !isSleeping {
                applyCurrentRouteLocked()
            }
        }
        publishSnapshotLocked()
    }

    /// Pauses Ambient cleanly while a manual meeting or Nearby Room is active.
    func setPausedForManualMeeting(_ paused: Bool) {
        let apply = { [self] in
            guard pausedForManualMeeting != paused else { return }
            pausedForManualMeeting = paused
            if paused {
                teardownCaptureLocked(flushOpenSlice: true)
                roomAwareness.reset()
                screenCollector.clear()
                AmbientAgentContextBridge.clear(at: storage.agentContextURL)
            } else if isEnabled && !privacyMuted && !ghostHeld && !isSleeping {
                applyCurrentRouteLocked()
            }
            publishSnapshotLocked()
        }
        // Release Ambient's mic synchronously before a manual meeting opens the microphone.
        if paused {
            workQueue.sync(execute: apply)
        } else {
            workQueue.async(execute: apply)
        }
    }

    // MARK: - Ghost Mode Nearby

    /// Whether somebody in Ghost Mode would be noticed at all. While they would, a slice waits for
    /// `GhostWindowEngine.reach` before anything is made of it.
    func setGhostWatched(_ isWatched: Bool, settleSeconds: Double = GhostWindowEngine.reach) {
        workQueue.async { [self] in
            ghostSettleSeconds = isWatched ? settleSeconds : 0
            drainFinalizeQueueLocked()
        }
    }

    /// Somebody's beacon is being read. Capture goes on in memory.
    func holdWindow() {
        workQueue.async { [self] in ghostHolding = true }
    }

    func releaseWindow() {
        workQueue.async { [self] in ghostHolding = false }
    }

    /// Takes back what this Mac heard from `cutoff` on, whoever said it, and closes the microphone.
    /// By time and nothing else: nobody is recognised, and nothing kept about anybody is touched.
    /// Not written to the log.
    func dropWindow(from cutoff: Date) {
        workQueue.async { [self] in
            let now = Date()
            ghostHolding = false
            ghostHeld = true
            ghostWindows.append((cutoff, now))
            ghostWindows.removeFirst(max(0, ghostWindows.count - 16))
            stateMachine.trimTail(seconds: now.timeIntervalSince(cutoff))

            var emptied: Set<UUID> = []
            pendingFinalizeSlices = pendingFinalizeSlices.compactMap { job in
                guard let cut = ghostCutLocked(job) else { return job }
                guard let slice = job.slice.cut(atSeconds: cut) else {
                    if let ep = episodes[job.episodeToken] { ep.pendingJobs = max(0, ep.pendingJobs - 1) }
                    emptied.insert(job.episodeToken)
                    return nil
                }
                var kept = job
                kept.slice = slice
                // What is left of the audio is all there is, and these are its words as well.
                kept.excludedSpans = job.excludedSpans.filter { ($0.first ?? 0) < cut }
                return kept
            }
            // Before the episode is closed, which finishes it from what is in memory.
            scrubCommittedLocked(from: cutoff)
            // The rest of the open slice is sealed, and the microphone closed, as for a mute.
            ghostSealEnd = cutoff
            teardownCaptureLocked(flushOpenSlice: true)
            ghostSealEnd = nil
            _ = micRing.drain(into: &scratchDrain)
            _ = sysRing.drain(into: &scratchDrain)
            scratchDrain.removeAll()
            roomAwareness.reset()
            screenCollector.clear()
            let cues = AmbientTimelineStore.pruneCues(since: cutoff, in: storage.cuesURL)
            let cuesCb = onCuesUpdated
            DispatchQueue.main.async { cuesCb?(cues) }
            emptied.forEach(finalizeEpisodeIfDrained)
            publishSnapshotLocked()
        }
    }

    /// Nobody near is in it any more. A mute, a meeting and sleep hold on.
    func endWindow() {
        workQueue.async { [self] in
            guard ghostHeld else { return }
            ghostHeld = false
            if isEnabled && !privacyMuted && !pausedForManualMeeting && !isSleeping {
                if hardwareEnabled { currentRoute = router.currentDecision() }
                applyCurrentRouteLocked()
            }
            publishSnapshotLocked()
        }
    }

    /// Where in a slice begins what is not to be kept. Nil when all of it is.
    private func ghostCutLocked(_ job: PendingSliceJob) -> Double? {
        let start = job.heardFrom
        let end = start.addingTimeInterval(Double(job.slice.primarySamples.count) / SealedAudioSlice.sampleRate)
        return ghostWindows.filter { end.timeIntervalSince($0.cutoff) > 0.001 && start < $0.openedAt }
            .map { max(0, $0.cutoff.timeIntervalSince(start)) }.min()
    }

    /// Whether a window could still reach into this slice. Asked again once none can.
    private func waitsForGhostLocked(_ job: PendingSliceJob) -> Bool {
        guard ghostSettleSeconds > 0 else { return false }
        let end = job.heardFrom.addingTimeInterval(Double(job.slice.primarySamples.count) / SealedAudioSlice.sampleRate)
        let wait = min(ghostSettleSeconds, ghostSettleSeconds - Date().timeIntervalSince(end))
        guard wait > 0 else { return false }
        if !ghostSettleScheduled {
            ghostSettleScheduled = true
            workQueue.asyncAfter(deadline: .now() + wait + 0.05) { [weak self] in
                self?.ghostSettleScheduled = false
                self?.drainFinalizeQueueLocked()
            }
        }
        return true
    }

    /// A window may have opened between the commit in memory and this write.
    private func withoutGhostWindowsLocked(_ plan: CommitPlan, _ job: PendingSliceJob) -> (CommitPlan, PendingSliceJob) {
        guard let cut = ghostCutLocked(job) else { return (plan, job) }
        var (plan, job) = (plan, job)
        job.slice = job.slice.cut(atSeconds: cut) ?? job.slice.withAudio(primary: [], secondary: nil)
        if let persist = persistPlanLocked(plan.episode, merges: plan.persist.merges) { plan.persist = persist }
        return (plan, job)
    }

    /// Slices wait for `ghostSettleSeconds`, so nothing that was written down is this recent. Should
    /// it be all the same, it goes from the transcript and from its audio.
    private func scrubCommittedLocked(from cutoff: Date) {
        for ep in Array(episodes.values) where !isForgotten(ep.token) && ep.sessionId != nil {
            let from = max(0, cutoff.timeIntervalSince(ep.createdAt))
            guard ep.durationSeconds > from else { continue }
            ep.stitcher.scrubWindow(from: from)
            ep.durationSeconds = from
            for index in ep.sliceDiagnostics.indices { ep.sliceDiagnostics[index].dropTextHashes() }
            guard let plan = persistPlanLocked(ep), let sid = ep.sessionId else { continue }
            let io = ep.io
            let updatedCb = onEpisodeUpdated
            let loopsCb = onOpenLoopsUpdated
            ioQueue.async { [self] in
                guard io.materialized, !isForgottenFromIO(ep.token),
                      FileManager.default.fileExists(atPath: plan.dir.path) else { return }
                let persisted = persistMergedIO(plan, io: io)
                let spans = [(start: from, end: from + 3600)]
                if let spool = io.spool, spool.scrubSpans(spans) {
                    if let waveform = spool.waveformCache() { WaveformCache.save(waveform, in: plan.dir) }
                    _ = MeetingStorageTier.writeCompactAAC(
                        streamingFromWAVChunksIn: spool.micDirectory,
                        mixingWith: spool.hasSystemChannel ? spool.sysDirectory : nil,
                        to: plan.dir.appendingPathComponent("audio.m4a"), gain: io.gain)
                } else {
                    AmbientEpisodeArchiver.scrubArchivedAudio(in: plan.dir, spans: spans)
                }
                if io.vaultDEK != nil, persisted.sealFailure == nil { _ = resealIO(io, dir: plan.dir, doc: persisted.doc) }
                AmbientAgentContextBridge.clear(at: storage.agentContextURL)
                let loops = AmbientOpenLoopStore.prune(since: cutoff, in: storage.loopsURL)
                DispatchQueue.main.async {
                    loopsCb?(loops)
                    updatedCb?(sid)
                }
            }
        }
    }

    func handleSystemSleep() {
        workQueue.async { [self] in
            guard isEnabled else { return }
            isSleeping = true
            teardownCaptureLocked(flushOpenSlice: true)
            publishSnapshotLocked()
        }
    }

    func handleSystemWake() {
        workQueue.async { [self] in
            guard isSleeping else { return }
            isSleeping = false
            guard isEnabled && !privacyMuted && !ghostHeld && !pausedForManualMeeting else {
                publishSnapshotLocked()
                return
            }
            workQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.isEnabled, !self.privacyMuted, !self.ghostHeld, !self.pausedForManualMeeting, !self.isSleeping else { return }
                self.applyCurrentRouteLocked()
                self.publishSnapshotLocked()
            }
        }
    }

    /// Instant atomic privacy scrub: clears Tier 0 RAM pre-roll, cancels in-flight finalization,
    /// permanently unlinks affected ambient episodes (never `trashItem`), and cleans FTS5 index.
    /// Time windows match any episode whose span **overlaps** the window (`end >= cutoff`).
    func forget(_ window: ForgetWindow, completion: ((Int) -> Void)? = nil) {
        BilingualSubtitles.engine.beginForgetting()
        snapshotLock.withLock { pendingForgets += 1 }
        onPrivacyClosing?()
        workQueue.async { [self] in
            let storage = self.storage
            onAssistantReset?()
            // 1. Scrub RAM pre-roll & active buffers immediately.
            stateMachine.scrubInMemoryBuffers()
            stateMachine.breakEpisode()
            roomAwareness.reset()
            recentIdleSoundCues.removeAll()
            AmbientAgentContextBridge.clear(at: storage.agentContextURL)
            scratchMic16.removeAll()
            scratchSys16.removeAll()
            _ = micRing.drain(into: &scratchDrain)
            _ = sysRing.drain(into: &scratchDrain)

            // 2. Kill any in-flight ambient finalizer worker so nothing writes back to scrubbed folders.
            terminateWorkerLocked(reason: "forget")
            var episodeStart = activeEpisode?.createdAt
            capturingStartedAt = nil

            var doomed: [EpisodeState] = []
            if let ep = activeEpisode { doomed.append(ep) }
            activeEpisode = nil
            activeEpisodeIndex = nil

            var idsToScrub: Set<String> = []
            let cutoff: Date? = window.seconds.map { Date().addingTimeInterval(-$0) }
            if let cutoff {
                for ep in episodes.values where ep.endDate >= cutoff && !doomed.contains(where: { $0 === ep }) {
                    doomed.append(ep)
                }
                // Committed ambient sessions on disk whose span reaches into the window.
                for rec in MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "") where rec.isAmbient {
                    if AmbientTimelineStore.span(of: rec).upperBound >= cutoff {
                        idsToScrub.insert(rec.id)
                    }
                }
            } else if doomed.isEmpty {
                // Mute (or Sleep) already closed the episode: "current" means the one that just
                // ended — still finalizing, or sealed within the last few minutes.
                let target = Self.recentEpisodeTarget(
                    pending: episodes.values.map { (token: $0.token, createdAt: $0.createdAt, closedAt: $0.closedAt, sessionId: $0.sessionId) },
                    lastSealedSessionId: lastSealedSessionId,
                    lastSealedAt: lastSealedAt)
                if let token = target.token, let ep = episodes[token] {
                    doomed.append(ep)
                    episodeStart = ep.createdAt
                }
                if let sid = target.sessionId {
                    idsToScrub.insert(sid)
                    if episodeStart == nil,
                       let rec = MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
                        .first(where: { $0.id == sid })
                    {
                        episodeStart = AmbientTimelineStore.span(of: rec).lowerBound
                    }
                }
            }
            for ep in doomed {
                markForgotten(ep.token)
                episodes.removeValue(forKey: ep.token)
                if let sid = ep.sessionId { idsToScrub.insert(sid) }
            }
            pendingFinalizeSlices.removeAll { isForgotten($0.episodeToken) }
            if let last = lastSealedSessionId, idsToScrub.contains(last) {
                lastSealedSessionId = nil
                lastSealedAt = nil
            }
            publishSnapshotLocked()

            let loopsCb = onOpenLoopsUpdated
            let cuesCb = onCuesUpdated
            let forgottenCb = onForgotten
            let mediaCb = onMediaUpdated
            let coverCb = onDayCoverWithdrawn
            let scrubbedCount = idsToScrub.count
            let cueSince = cutoff ?? episodeStart
            // A photo taken up to a minute before an episode began is kept as that episode's
            // (`PhoneSyncMediaTarget.resolve`), so "this episode" reaches that far back for photos.
            let mediaSince = cutoff ?? episodeStart?.addingTimeInterval(-AmbientTimelineStore.photoSlackSeconds)
            // An episode that reaches into the window began before it: a photo taken in its
            // first minutes, and never given its session, is still its photo.
            let doomedSpans = doomed.map { $0.createdAt...max($0.createdAt, $0.endDate) }
            ioQueue.async { [self] in
                for ep in doomed { releaseEpisodeIO(ep) }
                var mediaSpans = doomedSpans
                if !idsToScrub.isEmpty {
                    mediaSpans += MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
                        .filter { idsToScrub.contains($0.id) }.map(AmbientTimelineStore.span(of:))
                }
                for id in idsToScrub {
                    MeetingRetentionManager.permanentlyDeleteSession(id: id, root: storage.meetingsRoot)
                }
                // Only now may the turns that are left be asked about again.
                BilingualSubtitles.engine.endForgetting(idsToScrub)
                let loopsBefore = Set(AmbientOpenLoopStore.load(from: storage.loopsURL).map(\.id))
                let updatedLoops = AmbientOpenLoopStore.prune(sessionIds: idsToScrub, since: cutoff, in: storage.loopsURL)
                let goneLoops = loopsBefore.subtracting(updatedLoops.map(\.id))
                let receipt = ForgetReceipt(
                    sessionIds: Array(idsToScrub), loopIds: Array(goneLoops), window: window.rawValue, at: Date())
                let cuesBefore = Set(AmbientTimelineStore.loadCues(from: storage.cuesURL).map(\.id))
                let updatedCues = AmbientTimelineStore.pruneCues(
                    sessionIds: idsToScrub, since: cueSince, in: storage.cuesURL)
                // Those that name no session did not leave the search index with one.
                MeetingSearchIndex.holding(storage.meetingsRoot)?.index.removeForgottenSync(
                    cues: cuesBefore.subtracting(updatedCues.map(\.id)), loops: goneLoops)
                // Photos a paired iPhone sent for those episodes, or in that time, go with them.
                var media = PhoneSyncMediaFiles.prune(
                    sessionIds: idsToScrub, since: mediaSince, environment: storage.mediaEnvironment)
                for span in mediaSpans {
                    let more = PhoneSyncMediaFiles.prune(
                        within: AmbientTimelineStore.photoSpan(around: span), environment: storage.mediaEnvironment)
                    media = media.merging(more)
                    media.removedCount += AmbientLocalAttachmentStore.prune(
                        within: AmbientTimelineStore.photoSpan(around: span), root: storage.attachmentsRoot)
                }
                // Files dropped, snapped or grabbed on this Mac in that time go as well, and any slides
                // caught in it. Forgetting an episode names no time, and a meeting's slides are not in it.
                media.removedCount += AmbientLocalAttachmentStore.prune(
                    sessionIds: idsToScrub, since: mediaSince, slidesSince: .at(cutoff), root: storage.attachmentsRoot)
                // A commit that was already queued here may have rewritten recent.md.
                AmbientAgentContextBridge.clear(at: storage.agentContextURL)
                Log.info("ambient: privacy forget (\(window.rawValue)) permanently scrubbed \(scrubbedCount) episode(s)")
                snapshotLock.withLock { pendingForgets -= 1 }
                DispatchQueue.main.async {
                    loopsCb?(updatedLoops)
                    cuesCb?(updatedCues)
                    if media.changedMedia { mediaCb?() }
                    if media.withdrewDayCover { coverCb?() }
                    forgottenCb?(receipt)
                    completion?(scrubbedCount)
                }
            }
        }
    }

    /// How recently an episode must have ended for "Forget current episode" to reach it once
    /// Mute / Sleep has already closed it.
    static let recentEpisodeForgetSeconds: TimeInterval = 5 * 60

    /// Pure choice for "Forget current episode" with no open episode: the newest episode still
    /// finalizing (or closed within the window), else the session sealed within the window.
    static func recentEpisodeTarget(
        pending: [(token: UUID, createdAt: Date, closedAt: Date?, sessionId: String?)],
        lastSealedSessionId: String?,
        lastSealedAt: Date?,
        now: Date = Date()
    ) -> (token: UUID?, sessionId: String?) {
        let window = recentEpisodeForgetSeconds
        let candidates = pending.filter { item in
            guard let closed = item.closedAt else { return true }
            return now.timeIntervalSince(closed) <= window
        }
        if let newest = candidates.max(by: { $0.createdAt < $1.createdAt }) {
            return (newest.token, newest.sessionId)
        }
        if let sid = lastSealedSessionId, let at = lastSealedAt, now.timeIntervalSince(at) <= window {
            return (nil, sid)
        }
        return (nil, nil)
    }

    // MARK: - Nearby Peer Self-Mute & Retroactive Erase

    private func resolveEnrolledVoiceprints() -> [SpeakerVoiceprintStore.Entry] {
        if let override = enrolledVoiceprintsOverride { return override() }
        return SpeakerVoiceprintStore.load(root: storage.meetingsRoot)
    }

    private func resolveSelfVoiceprint(from enrolled: [SpeakerVoiceprintStore.Entry]? = nil) -> [Float]? {
        if let override = selfVoiceprintOverride { return override() }
        let entries = enrolled ?? resolveEnrolledVoiceprints()
        return SpeakerVoiceprintStore.selfEntry(in: entries)?.centroid
    }

    /// Processes a sanitized inbound `AmbientMuteRequest` from a nearby peer: updates the active
    /// muted-peer registry and, when `eraseLastSeconds` is set, retroactively scrubs that peer's
    /// recent speech from open and recent closed Ambient episodes before replying with an ack.
    func handleAmbientMuteRequest(
        _ request: AmbientMuteRequest,
        sessionToken: String?,
        listenerPeerId: String = "",
        now: Date = Date()
    ) async -> AmbientMuteAck {
        let entry = mutedPeerRegistry.upsertMute(request: request, sessionToken: sessionToken, now: now)
        var erasedCount: Int? = nil
        if request.active, let eraseSecs = request.eraseLastSeconds, eraseSecs > 0 {
            let emb = request.voiceprintEmbedding ?? entry?.embedding
            let spans = mutedPeerRegistry.vadSpans(for: request.peerId, now: now)
            erasedCount = await eraseRecentPeerSpeech(
                peerId: request.peerId,
                peerDisplayName: entry?.displayName ?? request.displayName,
                embedding: emb,
                vadSpans: spans,
                eraseLastSeconds: eraseSecs,
                now: now
            )
        }
        return AmbientMuteAck(
            listenerPeerId: listenerPeerId,
            sessionToken: sessionToken ?? "",
            active: request.active && entry != nil,
            expiresAt: entry?.expiresAt,
            erasedSegmentsCount: erasedCount
        )
    }

    /// Records a fallback wall-clock VAD span for an actively muted peer without a Voice ID.
    func handleAmbientVadSpan(
        _ span: AmbientVadSpan,
        clockOffsetSeconds: Double = 0,
        now: Date = Date()
    ) {
        _ = mutedPeerRegistry.recordVadSpan(
            peerId: span.peerId,
            startWallClock: span.startWallClock,
            endWallClock: span.endWallClock,
            clockOffsetSeconds: clockOffsetSeconds,
            now: now
        )
    }

    /// Clears `.session`-scoped peer mutes when an Ambient listening session stops or rotates.
    func clearSessionScopedMutes(forSessionToken token: String? = nil) {
        mutedPeerRegistry.clearSessionScopedMutes(forSessionToken: token)
    }

    /// Retroactively erases a muted peer's speech turns within the trailing `eraseLastSeconds`
    /// window (capped at 900 s = 15 min) from open episodes and recent closed Ambient episodes.
    func eraseRecentPeerSpeech(
        peerId: String,
        peerDisplayName: String? = nil,
        embedding: [Float]?,
        vadSpans: [AmbientMutedPeer.WallClockSpan],
        eraseLastSeconds: Double,
        now: Date = Date()
    ) async -> Int {
        await withCheckedContinuation { continuation in
            eraseRecentPeerSpeech(
                peerId: peerId,
                peerDisplayName: peerDisplayName,
                embedding: embedding,
                vadSpans: vadSpans,
                eraseLastSeconds: eraseLastSeconds,
                now: now
            ) { count in
                continuation.resume(returning: count)
            }
        }
    }

    func eraseRecentPeerSpeech(
        peerId: String,
        peerDisplayName: String? = nil,
        embedding: [Float]?,
        vadSpans: [AmbientMutedPeer.WallClockSpan],
        eraseLastSeconds: Double,
        now: Date = Date(),
        completion: @escaping @Sendable (Int) -> Void
    ) {
        let clampedSeconds = min(AmbientMuteRequest.maxEraseLastSeconds, max(0, eraseLastSeconds))
        guard clampedSeconds > 0 else {
            completion(0)
            return
        }
        let resolvedPeerName = peerDisplayName
            ?? mutedPeerRegistry.peer(for: peerId, now: now)?.displayName
            ?? "Nearby peer"
        let cutoffDate = now.addingTimeInterval(-clampedSeconds)
        let maxScanCutoff = now.addingTimeInterval(-AmbientMuteRequest.maxEraseLastSeconds)
        let pad = AmbientMutedPeerRegistry.vadSpanPaddingSeconds

        workQueue.async { [self] in
            let storage = self.storage
            let enrolledVoiceprints = resolveEnrolledVoiceprints()
            let selfVoiceprint = resolveSelfVoiceprint(from: enrolledVoiceprints)
            let targetEmbedding: [Float]? = embedding.flatMap { raw in
                let u = SpeakerVoiceprintStore.normalize(raw)
                return u.isEmpty ? nil : u
            }

            struct OpenUpdate {
                let episode: EpisodeState
                let plan: PersistPlan
                let spans: [(start: Double, end: Double)]
            }

            var totalErased = 0
            var handledSessionIds: Set<String> = []
            var openUpdates: [OpenUpdate] = []
            var emptyOpenEpisodes: [EpisodeState] = []
            var emptySessionIds: Set<String> = []
            var updatedSessionIds: [String] = []

            // 1. Scan open / in-memory episodes overlapping the trailing erase window.
            for ep in Array(episodes.values) where !isForgotten(ep.token) && ep.endDate >= cutoffDate {
                if let sid = ep.sessionId { handledSessionIds.insert(sid) }
                let epCutoff = max(0, cutoffDate.timeIntervalSince(ep.createdAt))
                let epStartWall = ep.createdAt.timeIntervalSince1970

                var matchedIds: Set<String> = []
                for (gid, cs) in ep.stitcher.canonical {
                    if AmbientMutedPeerRegistry.matchesTargetEmbedding(
                        speakerId: gid,
                        isYou: cs.isYou,
                        embedding: cs.centroid,
                        targetEmbedding: targetEmbedding,
                        targetDisplayName: resolvedPeerName,
                        selfVoiceprint: selfVoiceprint,
                        enrolledVoiceprints: enrolledVoiceprints
                    ) {
                        matchedIds.insert(gid)
                    }
                }
                let epVadSpans: [(start: Double, end: Double)] = vadSpans.compactMap { span in
                    let lo = max(epCutoff, (span.start - pad) - epStartWall)
                    let hi = (span.end + pad) - epStartWall
                    return hi > lo ? (lo, hi) : nil
                }

                let scrub = ep.stitcher.scrubSegments(
                    matchingSpeakerIds: matchedIds,
                    vadSpansEpisodeRelative: epVadSpans,
                    fromEpisodeSeconds: epCutoff,
                    mutedPeerId: peerId,
                    mutedPeerDisplayName: resolvedPeerName
                )
                guard scrub.removedSegments > 0 else { continue }
                totalErased += scrub.removedSegments

                for i in ep.sliceDiagnostics.indices { ep.sliceDiagnostics[i].dropTextHashes() }
                for dropped in scrub.removedSpeakerIds {
                    ep.fillers[dropped] = nil
                    ep.speakerRenames.removeValue(forKey: dropped)
                    ep.unknownSpeakerIds.remove(dropped)
                    ep.selfSpeakerIds.remove(dropped)
                }

                if scrub.isNowEmpty {
                    if activeEpisode === ep {
                        stateMachine.scrubInMemoryBuffers()
                        stateMachine.breakEpisode()
                        capturingStartedAt = nil
                        activeEpisode = nil
                        activeEpisodeIndex = nil
                    }
                    markForgotten(ep.token)
                    episodes.removeValue(forKey: ep.token)
                    emptyOpenEpisodes.append(ep)
                    if let sid = ep.sessionId {
                        emptySessionIds.insert(sid)
                        if lastSealedSessionId == sid {
                            lastSealedSessionId = nil
                            lastSealedAt = nil
                        }
                    }
                } else if let plan = persistPlanLocked(ep), let sid = ep.sessionId {
                    openUpdates.append(OpenUpdate(
                        episode: ep,
                        plan: plan,
                        spans: scrub.scrubbedSpans
                    ))
                    updatedSessionIds.append(sid)
                }
            }

            if !emptyOpenEpisodes.isEmpty {
                pendingFinalizeSlices.removeAll { isForgotten($0.episodeToken) }
                publishSnapshotLocked()
            }

            let updatedCb = onEpisodeUpdated
            let loopsCb = onOpenLoopsUpdated
            let cuesCb = onCuesUpdated
            let mediaCb = onMediaUpdated
            let coverCb = onDayCoverWithdrawn
            let vaultBackend = self.vaultBackend

            // 2. Apply open episode I/O updates + scan recent closed episodes on ioQueue.
            ioQueue.async { [self] in
                var finalErased = totalErased
                var deletedIds = emptySessionIds
                var touchedIds = updatedSessionIds

                // 2a. Delete open episodes that became completely empty.
                for ep in emptyOpenEpisodes {
                    releaseEpisodeIO(ep)
                }
                for sid in emptySessionIds {
                    MeetingRetentionManager.permanentlyDeleteSession(id: sid, root: storage.meetingsRoot)
                }

                // 2b. Persist scrubbed open episodes (transcript + spooled audio + vault re-seal).
                for upd in openUpdates {
                    let io = upd.episode.io
                    guard io.materialized, FileManager.default.fileExists(atPath: upd.plan.dir.path) else { continue }
                    let persisted = persistMergedIO(upd.plan, io: io)
                    guard persisted.sealFailure == nil else { continue }
                    if !upd.spans.isEmpty {
                        if let spool = io.spool, spool.scrubSpans(upd.spans) {
                            if let wf = spool.waveformCache() { WaveformCache.save(wf, in: upd.plan.dir) }
                            _ = MeetingStorageTier.writeCompactAAC(
                                streamingFromWAVChunksIn: spool.micDirectory,
                                mixingWith: spool.hasSystemChannel ? spool.sysDirectory : nil,
                                to: upd.plan.dir.appendingPathComponent("audio.m4a"),
                                gain: io.gain
                            )
                        } else {
                            // Also when a chunk still has the sound: `audio.m4a` is not made from it then,
                            // but erased by itself.
                            AmbientEpisodeArchiver.scrubArchivedAudio(in: upd.plan.dir, spans: upd.spans)
                        }
                    }
                    if io.vaultDEK != nil { _ = resealIO(io, dir: upd.plan.dir, doc: persisted.doc) }
                }

                // 2c. Scan closed Ambient sessions from the last 15 min on disk.
                let iso = ISO8601DateFormatter()
                let recentSessions = MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
                    .filter { rec in
                        rec.isAmbient
                            && !handledSessionIds.contains(rec.id)
                            && !deletedIds.contains(rec.id)
                            && AmbientTimelineStore.span(of: rec).upperBound >= max(cutoffDate, maxScanCutoff)
                    }

                for rec in recentSessions {
                    let dir = MeetingStore.sessionDirectory(id: rec.id, root: storage.meetingsRoot)
                    let isEncrypted = AmbientVault.isSessionEncrypted(in: dir)

                    let loadedDoc: MeetingTranscriptDocument?
                    var unlockedSession: UnlockedAmbientSession? = nil
                    if isEncrypted {
                        guard !vaultBackend.isHardwareBacked else { continue }
                        unlockedSession = try? AmbientVault.unlockSession(
                            in: dir, reason: "Erase nearby muted peer speech", backend: vaultBackend
                        )
                        loadedDoc = unlockedSession?.doc
                    } else {
                        loadedDoc = MeetingStore.loadTranscript(in: dir)
                    }
                    guard let doc = loadedDoc else { continue }

                    let docStart = iso.date(from: doc.createdAt) ?? rec.createdDate ?? now
                    let docCutoff = max(0, cutoffDate.timeIntervalSince(docStart))
                    let extraEmbs = isEncrypted ? [:] : MeetingStore.loadSpeakerEmbeddings(in: dir)

                    var (scrubbedDoc, removed, zeroedSpans) = AmbientSliceScrubber.scrubDocumentRetroactively(
                        doc,
                        docStartDate: docStart,
                        cutoffEpisodeSeconds: docCutoff,
                        targetPeerId: peerId,
                        targetDisplayName: resolvedPeerName,
                        targetEmbedding: targetEmbedding,
                        vadSpans: vadSpans,
                        extraSpeakerEmbeddings: extraEmbs,
                        selfVoiceprint: selfVoiceprint,
                        enrolledVoiceprints: enrolledVoiceprints
                    )
                    guard removed > 0 else { continue }
                    finalErased += removed
                    scrubbedDoc.ambientDiagnostics?.dropTextHashes()
                    SpeakerOperationJournal.erase(in: dir)
                    SpeakerAdaptationStore(root: storage.meetingsRoot).forget(sessionIds: [rec.id])

                    let hasUnmutedTurns = scrubbedDoc.segments.contains { !$0.isPeerMuted }
                    if !hasUnmutedTurns {
                        MeetingRetentionManager.permanentlyDeleteSession(id: rec.id, root: storage.meetingsRoot)
                        deletedIds.insert(rec.id)
                        touchedIds.append(rec.id)
                    } else {
                        if let unlocked = unlockedSession {
                            do {
                                try unlocked.saveUpdatedTranscript(scrubbedDoc)
                                if !zeroedSpans.isEmpty {
                                    try unlocked.editAudio(backend: vaultBackend) {
                                        AmbientEpisodeArchiver.scrubArchivedAudio(in: $0, spans: zeroedSpans)
                                    }
                                }
                            } catch {
                                Log.info("ambient: vault reseal failed for \(rec.id) (code=\(AmbientVault.failureCode(error)))")
                            }
                        } else {
                            try? MeetingStore.saveTranscript(scrubbedDoc, in: dir)
                            let presentIds = Set(scrubbedDoc.speakers.map(\.id))
                            let keptEmbs = extraEmbs.filter { presentIds.contains($0.key) }
                            if !keptEmbs.isEmpty || !extraEmbs.isEmpty {
                                MeetingStore.saveSpeakerEmbeddings(keptEmbs, in: dir)
                            }
                            if !zeroedSpans.isEmpty {
                                AmbientEpisodeArchiver.scrubArchivedAudio(in: dir, spans: zeroedSpans)
                            }
                        }
                        touchedIds.append(rec.id)
                    }
                }

                if finalErased > 0 {
                    AmbientAgentContextBridge.clear(at: storage.agentContextURL)
                }
                var prunedLoops: [AmbientOpenLoop]? = nil
                var prunedCues: [AmbientTimelineCue]? = nil
                var prunedMedia = PhoneSyncMediaFiles.Pruned()
                if !deletedIds.isEmpty {
                    prunedLoops = AmbientOpenLoopStore.prune(sessionIds: deletedIds, since: nil, in: storage.loopsURL)
                    prunedCues = AmbientTimelineStore.pruneCues(sessionIds: deletedIds, since: nil, in: storage.cuesURL)
                    // An episode erased whole takes the photos kept with it.
                    prunedMedia = PhoneSyncMediaFiles.prune(
                        sessionIds: Set(deletedIds), environment: storage.mediaEnvironment)
                    prunedMedia.removedCount += AmbientLocalAttachmentStore.prune(
                        sessionIds: Set(deletedIds), root: storage.attachmentsRoot)
                }

                // What was erased is out of the search index, and off the disk, before this says so.
                YapGlobalSearchIndex.shared.waitForWrites()
                Log.info("ambient: retroactive peer erase (\(Int(clampedSeconds)) s) removed \(finalErased) segment(s)")
                let resultCount = finalErased
                let notifyIds = Array(Set(touchedIds))
                let loopsOut = prunedLoops
                let cuesOut = prunedCues
                let mediaOut = prunedMedia
                DispatchQueue.main.async {
                    if let loopsOut { loopsCb?(loopsOut) }
                    if let cuesOut { cuesCb?(cuesOut) }
                    if mediaOut.changedMedia { mediaCb?() }
                    if mediaOut.withdrewDayCover { coverCb?() }
                    for sid in notifyIds { updatedCb?(sid) }
                    completion(resultCount)
                }
            }
        }
    }

    // MARK: - Lifecycle Internals

    private func startLocked() {
        // Crash sweep: rebuild audio for any unlocked ambient episode with a leftover spool.
        let root = storage.meetingsRoot
        ioQueue.async { [self] in sweepAndRecoverInterruptedEpisodesIO(root: root) }
        guard hardwareEnabled else {
            publishSnapshotLocked()
            return
        }
        router.startMonitoring()
        // Note: Silero Core ML is NOT eagerly loaded at startup (~15–20 MB idle RAM saved;
        // Stage-1 raw-rate SIMD pre-gate + Stage-2 DSP gate handle live speech onset at ~0.002% CPU).
        evaluateResourceTierLocked(force: true)
        if !privacyMuted && !ghostHeld && !pausedForManualMeeting && !isSleeping {
            currentRoute = router.currentDecision()
            applyCurrentRouteLocked()
        }
        publishSnapshotLocked()
    }

    /// - `terminateWorkerImmediately: false` (user toggle-off): mic + system tap close right away
    ///   (the orange dot clears), the open slice is sealed, and queued/in-flight slices finish
    ///   transcribing. The worker is terminated by `finishDrainIfStoppedLocked()` once drained.
    /// - `terminateWorkerImmediately: true` (app quit / deinit): kills the worker now.
    private func stopLocked(flushOpenEpisode: Bool, terminateWorkerImmediately: Bool) {
        // Switched off, a mute stays, so its snooze must still end it: without the timer Ambient would
        // be muted for good. Ending one while off opens no microphone.
        if terminateWorkerImmediately {
            snoozeTimer?.cancel()
            snoozeTimer = nil
        }
        if hardwareEnabled { router.stopMonitoring() }
        teardownCaptureLocked(flushOpenSlice: flushOpenEpisode)
        if terminateWorkerImmediately {
            terminateWorkerLocked(reason: "quit")
        } else {
            let remaining = inFlightSlicesCount
            if remaining > 0 {
                Log.info("ambient: switched off — mic closed, finalizing \(remaining) remaining slice(s)")
            }
            drainFinalizeQueueLocked()
            finishDrainIfStoppedLocked()
        }
        publishSnapshotLocked()
    }

    private var inFlightSlicesCount: Int {
        pendingFinalizeSlices.count + (isDrainingFinalizeQueue ? 1 : 0)
    }

    /// After a toggle-off, once every slice has committed: release the warm worker instead of
    /// waiting for its idle TTL. (Episodes close themselves via `finalizeEpisodeIfDrained`.)
    private func finishDrainIfStoppedLocked() {
        guard !isEnabled, inFlightSlicesCount == 0, globalPassesInFlight == 0 else { return }
        if workerProcess != nil || sliceFinalizerOverride != nil || sliceTranscriberOverride != nil {
            terminateWorkerLocked(reason: "drained")
        }
    }

    private func loadSileroIfNeededLocked() {
        guard sileroManager == nil, !sileroLoading else { return }
        sileroLoading = true
        Task.detached(priority: .background) { [weak self] in
            let mgr = try? await VadManager(config: VadConfig(computeUnits: .cpuOnly))
            self?.workQueue.async {
                self?.sileroManager = mgr
                self?.sileroLoading = false
                if mgr != nil {
                    Log.info("ambient: Silero VAD ready (.cpuOnly, 0% ANE)")
                }
            }
        }
    }

    private func handleRouteChangeLocked(_ decision: AmbientAudioRouter.RouteDecision) {
        onAssistantReset?()
        currentRoute = decision
        guard isEnabled, !privacyMuted, !ghostHeld, !pausedForManualMeeting, !isSleeping else {
            publishSnapshotLocked()
            return
        }
        applyCurrentRouteLocked()
        publishSnapshotLocked()
    }

    private func applyCurrentRouteLocked() {
        switch currentRoute {
        case .capture(let devID, _):
            if let existing = halCapture {
                existing.setPreferredInputDevice(devID)
            } else if let existing = micCapture {
                existing.setPreferredInputDevice(devID)
            } else {
                startMicCaptureLocked(deviceID: devID)
            }
            startHousekeepingTimerLocked()
            // Only keep the 256 ms drain timer running when using the fallback AVAudioEngine path
            // or while a speech/impulse wake is active; in HAL deep-quiet mode, zero-timer sleep runs!
            if halCapture == nil || stateMachine.state == .active {
                startDrainTimerLocked()
            }
        case .pauseToProtectBluetooth, .unavailable:
            teardownCaptureLocked(flushOpenSlice: true)
        }
    }

    private func startMicCaptureLocked(deviceID: AudioDeviceID?) {
        gateMic.voice = PersonalVoiceFloorStore.shared.load()
        // Prefer lightweight direct AUHAL capture (4096-frame IO buffer + zero-alloc SIMD raw pre-gate
        // -> ~11.7 hw wakeups/s and zero worker wakeups in a quiet room!).
        let hal = AmbientHALCapture(preferredInputDeviceID: deviceID, desiredBufferFrames: 4096)
        hal.onGateAwake = { [weak self] _ in
            self?.workQueue.async { [weak self] in
                guard let self, self.isEnabled, !self.privacyMuted, !self.ghostHeld, !self.pausedForManualMeeting, !self.isSleeping else { return }
                self.startDrainTimerLocked()
                self.drainTickLocked()
            }
        }
        do {
            try hal.start()
            halCapture = hal
            lastHALCallbackCount = hal.currentCallbackCount
            halStallTicks = 0
            Log.info("ambient: direct AUHAL capture active (buffer=\(hal.currentActualBufferFrames) frames, zero-timer quiet gate enabled)")
            return
        } catch {
            Log.info("ambient: direct AUHAL unavailable (\(error.localizedDescription)); falling back to AVAudioEngine capture")
        }

        let cap = MeetingMicCapture(ringBuffer: micRing, preferredInputDeviceID: deviceID, tapBufferSize: 4096)
        do {
            try cap.start()
            micCapture = cap
        } catch {
            Log.info("ambient: failed to start mic capture: \(error.localizedDescription)")
        }
    }

    /// Stops capture. With `flushOpenSlice`, the slice being captured is sealed; the episode is
    /// then always split (`breakEpisode`) so Mute / Sleep / a manual meeting close it cleanly.
    private func teardownCaptureLocked(flushOpenSlice: Bool) {
        onAssistantReset?()
        // What the room sounded like goes with the capture.
        gateMic.voice = PersonalVoiceFloorStore.shared.load()
        drainTimer?.cancel()
        drainTimer = nil
        housekeepingTimer?.cancel()
        housekeepingTimer = nil
        halCapture?.stop()
        halCapture = nil
        micCapture?.stop()
        micCapture = nil
        stopSystemTapLocked(reason: "capture stopped")
        roomAwareness.unloadModelIfIdle(now: Date().addingTimeInterval(AmbientRoomAwareness.modelIdleUnloadSeconds + 1))
        // Mute / Sleep / a meeting are not tap churn: reopen freely afterwards.
        tapBackoffSeconds = 0
        tapReopenNotBefore = nil
        otherAppOutputtingAudio = false
        if flushOpenSlice, let tail = stateMachine.finish(trigger: .manualFlush) {
            Log.info("ambient: sealed open slice \(tail.index) on capture stop")
            handleSealedSliceLocked(tail)
        }
        capturingStartedAt = nil
        stateMachine.scrubInMemoryBuffers()
        stateMachine.breakEpisode()
        recentIdleSoundCues.removeAll()
        closeActiveEpisodeLocked()
        scratchMic16.removeAll()
        scratchSys16.removeAll()
    }

    /// Single low-frequency (10 s, 3 s leeway) coalesced housekeeping timer for deep-quiet mode:
    /// checks demand-gated system audio tap, resource tier, episode idle close, CED idle unload,
    /// recent.md expiry, and HAL callback health with minimal energy impact (~0.1 wakeups/s).
    private func startHousekeepingTimerLocked() {
        guard housekeepingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + .seconds(10), repeating: .seconds(10), leeway: .seconds(3))
        timer.setEventHandler { [weak self] in
            self?.housekeepingTickLocked()
        }
        housekeepingTimer = timer
        timer.resume()
    }

    private func housekeepingTickLocked() {
        guard isEnabled, !privacyMuted, !ghostHeld, !pausedForManualMeeting, !isSleeping else { return }
        updateDemandGatedSystemTapLocked()
        evaluateResourceTierLocked()
        notePresenceLocked()
        roomAwareness.unloadModelIfIdle()

        if stateMachine.state == .idle, activeEpisode != nil,
           let quiet = stateMachine.secondsSinceLastSeal
        {
            let deepQuietExtra = drainTimer == nil ? (halCapture?.quietSecondsSinceLastDrain ?? 0) : 0
            if quiet + deepQuietExtra >= stateMachine.config.episodeGapSeconds {
                stateMachine.breakEpisode()
                closeActiveEpisodeLocked()
                publishSnapshotLocked()
            }
        }
        if config.ambientAgentContext {
            ioQueue.async { [url = storage.agentContextURL] in AmbientAgentContextBridge.expireIfStale(at: url) }
        }
        mutedPeerRegistry.pruneExpired()
        // Check direct AUHAL health (every 10 s; recover only if 3 consecutive ticks = 30 s with 0 callbacks).
        if let hal = halCapture {
            let count = hal.currentCallbackCount
            if count == lastHALCallbackCount {
                halStallTicks += 1
                if halStallTicks >= 3 {
                    halStallTicks = 0
                    Log.info("ambient-hal: no callbacks for 30 s; restarting capture")
                    let devID: AudioDeviceID?
                    if case .capture(let id, _) = currentRoute { devID = id } else { devID = nil }
                    hal.stop()
                    halCapture = nil
                    startMicCaptureLocked(deviceID: devID)
                }
            } else {
                lastHALCallbackCount = count
                halStallTicks = 0
            }
        }
    }

    private func startDrainTimerLocked() {
        guard drainTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        // 256 ms coalesced drain with 50 ms leeway — active ONLY while speech/impulse gate is open
        // (or on fallback AVAudioEngine capture); cancelled automatically on return to deep quiet!
        timer.schedule(deadline: .now() + .milliseconds(256), repeating: .milliseconds(256), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.drainTickLocked()
        }
        drainTimer = timer
        timer.resume()
    }

    private func stopDrainTimerLocked() {
        drainTimer?.cancel()
        drainTimer = nil
    }

    private func drainTickLocked() {
        guard isEnabled, !privacyMuted, !ghostHeld, !pausedForManualMeeting, !isSleeping else { return }

        // Demand-gated system audio tap check + resource tier every ~2 s when actively draining.
        tapCheckTicks += 1
        if tapCheckTicks % 8 == 0 {
            updateDemandGatedSystemTapLocked()
        }

        var halGateOpen = false
        var micEnd = TimeInterval.nan
        if let hal = halCapture {
            let (n, micSR, open, skippedRaw, endTime) = hal.drainUnreadWithSkipped(into: &scratchDrain)
            if onAssistantMic != nil, endTime != 0 { micEnd = MeetingClock.seconds(from: 0, to: endTime) }
            halGateOpen = open
            if skippedRaw > 0, micSR > 0, stateMachine.state == .idle {
                stateMachine.advanceIdleSilence(seconds: Double(skippedRaw) / micSR)
                recentIdleSoundCues.removeAll()
                if activeEpisode != nil,
                   let quiet = stateMachine.secondsSinceLastSeal,
                   quiet >= stateMachine.config.episodeGapSeconds
                {
                    closeActiveEpisodeLocked()
                    publishSnapshotLocked()
                }
            }
            if n > 0 {
                let s16 = micResampler.process(scratchDrain, sampleRate: micSR)
                scratchMic16.append(contentsOf: s16)
            }
        } else {
            let (startTime, micSR, dropped) = micRing.drain(into: &scratchDrain)
            if !scratchDrain.isEmpty {
                if onAssistantMic != nil, startTime != 0, micSR > 0, dropped == 0 {
                    micEnd = min(ProcessInfo.processInfo.systemUptime,
                                 MeetingClock.seconds(from: 0, to: startTime) + Double(scratchDrain.count) / micSR)
                }
                let s16 = micResampler.process(scratchDrain, sampleRate: micSR)
                scratchMic16.append(contentsOf: s16)
            }
        }
        if tapCaptureStorage != nil {
            let (_, sysSR, _) = sysRing.drain(into: &scratchDrain)
            if !scratchDrain.isEmpty {
                let s16 = sysResampler.process(scratchDrain, sampleRate: sysSR)
                scratchSys16.append(contentsOf: s16)
            }
        }

        let chunkN = TwoStageSpeechGate.chunkSamples
        let suppressOnset = isDictationOrTTSActive

        while scratchMic16.count >= chunkN {
            var micChunk = Array(scratchMic16.prefix(chunkN))
            scratchMic16.removeFirst(chunkN)
            readBackGate.apply(&micChunk)

            var sysChunk: [Float]?
            if tapCaptureStorage != nil, scratchSys16.count >= chunkN {
                sysChunk = Array(scratchSys16.prefix(chunkN))
                scratchSys16.removeFirst(chunkN)
            } else {
                sysChunk = nil
            }

            if sysChunk != nil { readBackGate.applyRoomPause(&sysChunk!) }

            let dMic = gateMic.analyzeDSP(micChunk)
            levelMeter.note(micChunk, voice: gateMic.voice, noiseRMS: gateMic.noiseRMS)
            let dSys = sysChunk.map { gateSys.analyzeDSP($0) }
            processChunkLocked(
                micChunk: micChunk, sysChunk: sysChunk,
                micAwake: dMic.stage1Awake, micSpeech: dMic.isSpeech,
                sysSpeech: dSys?.isSpeech, suppressOnset: suppressOnset,
                captured: micEnd - Double(scratchMic16.count) / 16000)
        }

        // Return to zero-timer deep quiet sleep once HAL raw gate closes, state machine is idle,
        // and no system audio tap is open!
        if halCapture != nil && !halGateOpen && stateMachine.state == .idle && tapCaptureStorage == nil && scratchMic16.count < chunkN {
            scratchMic16.removeAll(keepingCapacity: true)
            stopDrainTimerLocked()
            return
        }

        // Close the episode once the room has been quiet for the episode gap (4 min).
        if stateMachine.state == .idle, activeEpisode != nil,
           let quiet = stateMachine.secondsSinceLastSeal, quiet >= stateMachine.config.episodeGapSeconds
        {
            closeActiveEpisodeLocked()
            publishSnapshotLocked()
        }

        if tapCheckTicks % 8 == 0 {
            evaluateResourceTierLocked()
        }
        // recent.md expires after 15 min of quiet (checked every ~30 s off the drain path).
        agentContextCheckTicks += 1
        if agentContextCheckTicks >= 120 {
            agentContextCheckTicks = 0
            if config.ambientAgentContext {
                ioQueue.async { [url = storage.agentContextURL] in AmbientAgentContextBridge.expireIfStale(at: url) }
            }
        }
    }

    /// One 256 ms chunk through room alerts, the system-tap idle clock, and the slice state
    /// machine. Only **mic** speech wakes or holds a slice open: system audio (a YouTube video,
    /// a call's far end) never starts or extends an ambient conversation on its own.
    private func processChunkLocked(
        micChunk: [Float],
        sysChunk: [Float]?,
        micAwake: Bool,
        micSpeech: Bool,
        sysSpeech: Bool?,
        suppressOnset: Bool,
        captured: TimeInterval
    ) {
        let chunkSeconds = Double(micChunk.count) / 16_000.0
        // Live room alerts are noise while the Mac itself is playing audio (speakers bleed
        // into the mic), so they're suppressed while the system tap is open.
        let systemAudioPlaying = tapCaptureStorage != nil || otherAppOutputtingAudio
        if let onAssistantMic, isEnabled, !privacyMuted, !ghostHeld, !isSleeping, !pausedForManualMeeting {
            let blocked = !captured.isFinite || systemAudioPlaying || sysSpeech == true || !activeMutedPeers.isEmpty
            onAssistantMic(blocked ? [] : micChunk, micSpeech, blocked, suppressOnset, captured)
        }
        let detectedAlert: AmbientAlertEvent? = (config.ambientRoomAlerts && !suppressOnset && !systemAudioPlaying)
            ? roomAwareness.ingestLiveMicChunk(micChunk)
            : nil

        if let sysSpeech {
            if sysSpeech {
                sysSilentSeconds = 0
            } else {
                sysSilentSeconds += chunkSeconds
                if sysSilentSeconds >= Self.systemTapIdleSeconds {
                    stopSystemTapLocked(reason: "idle")
                }
            }
        }

        if suppressOnset { noteExclusionLocked(samples: micChunk.count) }
        var speech = micSpeech
        if suppressOnset && stateMachine.state == .idle {
            speech = false
        }
        // Hold-to-talk dictation / TTS inside an open slice: remember the span so it never
        // leaks into the ambient transcript (or double-counts in Vibes).
        if suppressOnset && stateMachine.state == .active, let ep = activeEpisode {
            recordExcludedSpan(
                ep, start: stateMachine.episodeElapsedSeconds,
                end: stateMachine.episodeElapsedSeconds + chunkSeconds)
        }

        let wasIdle = stateMachine.state == .idle
        let sealed = stateMachine.ingest(
            primary: micChunk,
            secondaryMic: sysChunk,
            stage1Awake: micAwake,
            isSpeech: speech
        )
        // Dictated words must never become the next episode's pre-roll.
        if suppressOnset && stateMachine.state == .idle {
            stateMachine.clearPreRoll()
        }
        if wasIdle && stateMachine.state == .active {
            if let idx = activeEpisodeIndex, idx != stateMachine.episodeIndex {
                closeActiveEpisodeLocked()
            } else if let ep = activeEpisode, ep.queuedEndSeconds == 0, ep.startSample != stateMachine.currentEpisodeStartSample {
                // Nothing came of it, and the machine began anew without a new number: another clock.
                closeActiveEpisodeLocked()
            }
            let ep = ensureActiveEpisodeLocked(createdAt: Date().addingTimeInterval(-stateMachine.episodeElapsedSeconds))
            attachRecentIdleSoundCuesToActiveEpisodeLocked(ep)
            carryExclusionsLocked(to: ep)
            capturingStartedAt = Date()
            publishSnapshotLocked()
        }
        // Stamp live room sound alerts with exact episode-clock timestamps ONLY when this chunk is
        // actually inside an active/sealed slice (never binding an unspooled quiet-gap alert to a
        // previous episode).
        if var alert = detectedAlert {
            let winSeconds = Double(MeetingSoundEventDetector.windowSamples) / 16_000.0
            if stateMachine.state == .active, let ep = activeEpisode {
                let endSec = stateMachine.episodeElapsedSeconds
                alert.timestampSeconds = max(0, endSec - winSeconds)
                alert.endSeconds = endSec
                if let cueId = emitAlertLocked(alert, sessionId: ep.sessionId), ep.sessionId == nil {
                    ep.pendingCueIds.append(cueId)
                }
            } else if let sealed,
                      stateMachine.episodeElapsedSeconds <= sealed.episodeRelativeEndSeconds + 1.0,
                      let ep = activeEpisode
            {
                let endSec = min(stateMachine.episodeElapsedSeconds, sealed.episodeRelativeEndSeconds)
                alert.timestampSeconds = max(0, endSec - winSeconds)
                alert.endSeconds = endSec
                if let cueId = emitAlertLocked(alert, sessionId: ep.sessionId), ep.sessionId == nil {
                    ep.pendingCueIds.append(cueId)
                }
            } else {
                // Quiet gap: no audio is currently spooled. Record with `sessionId: nil`, and keep
                // a brief pre-roll breadcrumb in case speech starts within `preRollSeconds`.
                if let cueId = emitAlertLocked(alert, sessionId: nil) {
                    recentIdleSoundCues.append(RecentIdleSoundCue(
                        cueId: cueId,
                        cursorSamples: stateMachine.currentCursorSamples,
                        windowSamples: Int64(MeetingSoundEventDetector.windowSamples),
                        at: alert.at
                    ))
                    let cutoff = alert.at.addingTimeInterval(-10.0)
                    recentIdleSoundCues.removeAll { $0.at < cutoff }
                    if recentIdleSoundCues.count > 4 {
                        recentIdleSoundCues = Array(recentIdleSoundCues.suffix(4))
                    }
                }
            }
        }
        // Sample ephemeral AX screen terms sparsely (<= 1/15s, off-audio-thread, RAM-only) ONLY
        // while speech is active and Screen Context is enabled with Privacy Mute off.
        if stateMachine.state == .active && speech && config.screenContext && !privacyMuted && hardwareEnabled {
            screenCollector.sampleIfDue()
        }
        if let sealed {
            if stateMachine.state == .idle { capturingStartedAt = nil }
            Log.info("ambient: sealed slice \(sealed.index) (\(sealed.trigger.rawValue), \(String(format: "%.1f", sealed.endSeconds - sealed.startSeconds)) s)")
            handleSealedSliceLocked(sealed)
            publishSnapshotLocked()
        }
    }

    /// Test seam: runs synthetic chunks through the live per-chunk path (VAD flags supplied).
    func ingestLiveChunksForTesting(
        _ chunks: [(samples: [Float], speech: Bool)],
        dictationActive: Bool = false, systemSpeech: Bool? = nil,
        batchEnd: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        workQueue.async { [self] in
            var remaining = chunks.reduce(0) { $0 + $1.samples.count }
            for c in chunks {
                remaining -= c.samples.count
                processChunkLocked(
                    micChunk: c.samples, sysChunk: nil, micAwake: c.speech, micSpeech: c.speech,
                    sysSpeech: systemSpeech, suppressOnset: dictationActive,
                    captured: batchEnd - Double(remaining) / 16000)
            }
        }
    }

    /// Test seam: applies a resource cadence to the live state machine.
    func applyCadenceForTesting(_ tier: AmbientResourceTier) {
        workQueue.sync { stateMachine.applyCadence(AmbientCadence.forTier(tier)) }
    }

    private func recordExcludedSpan(_ ep: EpisodeState, start: Double, end: Double) {
        if let last = ep.excludedSpans.last, start - last.end <= 0.3 {
            ep.excludedSpans[ep.excludedSpans.count - 1].end = max(last.end, end)
        } else {
            ep.excludedSpans.append((start, end))
        }
    }

    /// workQueue, before the chunk is ingested.
    private func noteExclusionLocked(samples: Int) {
        let start = stateMachine.currentCursorSamples, end = start + Int64(samples)
        // Nothing older than the open slice, or than any pre-roll, can still be kept.
        let minuteAgo = start - 60 * 16_000
        let oldest = (stateMachine.state == .active ? min(stateMachine.currentSliceStartSample, minuteAgo) : minuteAgo)
            - Int64(CollabSourceZeroGate.readBackHoldSeconds * 16_000)
        recentExclusions.removeAll { $0.end < oldest }
        if let last = recentExclusions.last, last.end >= start {
            recentExclusions[recentExclusions.count - 1].end = end
        } else {
            recentExclusions.append((start, end))
        }
    }

    /// workQueue: gives `ep` the excluded stretches it does not have yet, on its own clock.
    private func carryExclusionsLocked(to ep: EpisodeState) {
        let episodeStart = stateMachine.currentEpisodeStartSample
        for span in recentExclusions {
            let start = Double(span.start - episodeStart) / 16_000, end = Double(span.end - episodeStart) / 16_000
            let known = ep.excludedSpans.last?.end ?? -.infinity
            guard end > known, end + CollabSourceZeroGate.readBackHoldSeconds > 0 else { continue }
            recordExcludedSpan(ep, start: max(start, known), end: end)
        }
    }

    private func updateDemandGatedSystemTapLocked() {
        guard #available(macOS 14.2, *) else { return }
        let userExcluded = Set(config.ambientExcludedApps.filter { !$0.isEmpty })
        let excluded = CoreAudioProcessTapCapture.excludedMediaBundleIDs
            .union(AudioCaptureProfileResolver.withServices(userExcluded.sorted()))
        let otherAudioActive = CoreAudioProcessTapCapture.isAnyOtherProcessOutputtingAudio(excludingBundleIDs: excluded)
        otherAppOutputtingAudio = otherAudioActive
        if tapCaptureStorage != nil {
            // Output stopped for ~6 s: close now instead of waiting out the silence timer.
            tapOutputStoppedChecks = otherAudioActive ? 0 : tapOutputStoppedChecks + 1
            if tapOutputStoppedChecks >= Self.systemTapOutputStoppedChecks {
                stopSystemTapLocked(reason: "output stopped")
            }
            return
        }
        // Brief pulses (a notification chime, a 1 s UI sound) never spin up a tap: output must be
        // seen on two checks at least `SystemTapDemandGate.sustainSeconds` apart.
        guard tapDemandGate.observe(outputActive: otherAudioActive, now: Date()) else { return }
        if let notBefore = tapReopenNotBefore, Date() < notBefore { return }
        let tap = CoreAudioProcessTapCapture(
            ringBuffer: sysRing, excludeMediaApps: true, additionalExcludedBundleIDs: userExcluded)
        if (try? tap.start()) != nil {
            tapCaptureStorage = tap
            sysSilentSeconds = 0
            tapOutputStoppedChecks = 0
            tapOpenedAt = Date()
            tapDemandGate.reset()
            Log.info("ambient: opened demand-gated system audio tap")
        }
    }

    /// Next reopen delay after a tap closes: a tap that stayed open < 90 s backs off
    /// exponentially (10 s → 160 s) so silent / excluded output can't cycle it every minute.
    static func nextTapBackoff(previous: Double, openSeconds: Double) -> Double {
        guard openSeconds < 90 else { return 0 }
        return previous <= 0 ? 10 : min(160, previous * 2)
    }

    private func stopSystemTapLocked(reason: String = "stopped") {
        if #available(macOS 14.2, *), let tap = tapCaptureStorage as? CoreAudioProcessTapCapture {
            tap.stop()
            tapCaptureStorage = nil
            scratchSys16.removeAll()
            sysSilentSeconds = 0
            tapOutputStoppedChecks = 0
            let openFor = tapOpenedAt.map { Date().timeIntervalSince($0) } ?? 0
            tapOpenedAt = nil
            tapBackoffSeconds = Self.nextTapBackoff(previous: tapBackoffSeconds, openSeconds: openFor)
            tapReopenNotBefore = tapBackoffSeconds > 0 ? Date().addingTimeInterval(tapBackoffSeconds) : nil
            Log.info("ambient: closed system audio tap (\(reason); reopen backoff \(Int(tapBackoffSeconds)) s)")
        }
    }

    /// Starts an in-memory draft episode without creating any folder in `Meetings/`.
    /// A real session folder is materialized lazily only after a slice produces at least
    /// 2 real transcribed words — preventing empty `[Recover]` rows.
    @discardableResult
    private func ensureActiveEpisodeLocked(createdAt: Date) -> EpisodeState {
        if let ep = activeEpisode { return ep }
        let ep = EpisodeState(
            token: UUID(), createdAt: createdAt, startSample: stateMachine.currentEpisodeStartSample)
        episodes[ep.token] = ep
        activeEpisode = ep
        carryExclusionsLocked(to: ep)
        return ep
    }

    /// Fires the live HUD alert and persists a lightweight cue on the Ambient Timeline.
    /// Returns the persisted cue's ID so first-slice cues can backfill `sessionId` on commit.
    @discardableResult
    private func emitAlertLocked(_ alert: AmbientAlertEvent, sessionId: String?) -> String? {
        // `cues.json` is never sealed: with the vault on it does not say who spoke or what was said.
        let cues = AmbientTimelineStore.recordCue(
            vaultRequired ? alert.withoutSpeech : alert, sessionId: sessionId, in: storage.cuesURL)
        let persistedId = cues.first?.id
        var alert = alert
        if alert.sessionId == nil { alert.sessionId = sessionId }
        let alertCb = onAmbientAlert
        let cuesCb = onCuesUpdated
        DispatchQueue.main.async {
            alertCb?(alert)
            cuesCb?(cues)
        }
        return persistedId
    }

    /// Promotes any recent idle room-sound cues whose audio fell inside the flushed 3.0 s pre-roll
    /// of a newly opened slice onto `ep` with exact episode-clock timestamps.
    private func attachRecentIdleSoundCuesToActiveEpisodeLocked(_ ep: EpisodeState) {
        guard !recentIdleSoundCues.isEmpty else { return }
        let sliceStart = stateMachine.currentSliceStartSample
        let epStart = stateMachine.currentEpisodeStartSample
        var updatedCues: [AmbientTimelineCue]?
        for c in recentIdleSoundCues where c.cursorSamples >= sliceStart {
            let endSec = Double(max(0, c.cursorSamples - epStart)) / 16_000.0
            let startSec = max(0, endSec - Double(c.windowSamples) / 16_000.0)
            updatedCues = AmbientTimelineStore.updateCueTiming(
                id: c.cueId,
                sessionId: ep.sessionId,
                timestampSeconds: startSec,
                endSeconds: endSec,
                in: storage.cuesURL
            )
            if ep.sessionId == nil {
                ep.pendingCueIds.append(c.cueId)
            }
        }
        recentIdleSoundCues.removeAll()
        if let updatedCues {
            let cuesCb = onCuesUpdated
            DispatchQueue.main.async { cuesCb?(updatedCues) }
        }
    }

    /// Test seam: feeds a sealed slice as if the VAD had just closed it.
    func ingestSealedSliceForTesting(_ slice: SealedAudioSlice, pinOnCommit: Bool = false) {
        workQueue.async { [self] in
            handleSealedSliceLocked(slice, pinOnCommit: pinOnCommit)
            publishSnapshotLocked()
        }
    }

    /// Test seam: closes the open episode as if Mute / Sleep / a 4-minute gap had happened.
    func closeEpisodeForTesting() {
        workQueue.async { [self] in
            stateMachine.breakEpisode()
            closeActiveEpisodeLocked()
            publishSnapshotLocked()
        }
    }

    /// Test seam: blocks until no slice job is queued or in flight and the audio I/O queue is idle.
    @discardableResult
    func waitUntilQuiescentForTesting(timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let busy = workQueue.sync { inFlightSlicesCount + globalPassesInFlight > 0 }
            if !busy {
                ioQueue.sync {}
                let stillBusy = workQueue.sync { inFlightSlicesCount + globalPassesInFlight > 0 }
                if !stillBusy {
                    ioQueue.sync {}
                    return true
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    /// workQueue: samples whether somebody is at the Mac (housekeeping, and as each slice seals).
    private func notePresenceLocked() {
        let presence = userPresenceProvider?() ?? (hardwareEnabled ? AmbientUserPresence.current() : .active)
        if presence.isUnattended { lastUnattendedAt = Date() }
    }

    /// workQueue: false when the Mac was seen unattended at any point in the last `seconds`.
    private func wasAttendedLocked(lastSeconds seconds: Double) -> Bool {
        notePresenceLocked()
        guard let lastUnattendedAt else { return true }
        return Date().timeIntervalSince(lastUnattendedAt) > max(0, seconds)
    }

    private func handleSealedSliceLocked(_ slice: SealedAudioSlice, pinOnCommit: Bool = false) {
        if let idx = activeEpisodeIndex, idx != slice.episodeIndex {
            closeActiveEpisodeLocked()
        }
        let ep = ensureActiveEpisodeLocked(
            createdAt: Date().addingTimeInterval(-slice.episodeRelativeEndSeconds))
        activeEpisodeIndex = slice.episodeIndex

        let relStart = slice.episodeRelativeStartSeconds
        let relEnd = slice.episodeRelativeEndSeconds
        let localSpans: [[Double]] = ep.excludedSpans.compactMap { span in
            let lo = max(0, span.start - relStart)
            let hi = min(relEnd - relStart, span.end - relStart)
            return hi > lo ? [lo, hi] : nil
        }
        let attended = wasAttendedLocked(lastSeconds: relEnd - relStart)
        if !attended { ep.presence.unattended.append([relStart, relEnd]) }
        let sliceWallStart = slice.wallClockStart
            ?? (ep.createdAt.timeIntervalSince1970 + relStart)
        let length = Double(slice.primarySamples.count) / SealedAudioSlice.sampleRate
        let age = Double(
            stateMachine.currentCursorSamples - stateMachine.currentEpisodeStartSample - slice.episodeRelativeStartSample
        ) / SealedAudioSlice.sampleRate
        let heardFrom = ghostSealEnd?.addingTimeInterval(-length)
            // A slice that did not come from the machine has no place on its clock.
            ?? (age >= length - 0.001 ? Date().addingTimeInterval(-age) : Date(timeIntervalSince1970: sliceWallStart))
        let job = PendingSliceJob(
            episodeToken: ep.token,
            captureMode: tapCaptureStorage != nil ? .dualChannel : .singleMic,
            slice: slice,
            mutedWhenSealed: !mutedPeerRegistry.activeMutedPeers().isEmpty,
            unattended: !attended,
            isEpisodeStart: ep.queuedEndSeconds == 0,
            pinOnCommit: pinOnCommit,
            excludedSpans: localSpans,
            emotionTagging: config.meetingEmotionHeatmap,
            detectSounds: true,
            ephemeralScreen: (config.screenContext && !privacyMuted && hardwareEnabled)
                ? screenCollector.snapshot()
                : nil,
            sliceWallClockStart: sliceWallStart,
            heardFrom: heardFrom
        )
        pendingFinalizeSlices.append(job)
        ep.pendingJobs += 1
        ep.queuedEndSeconds = max(ep.queuedEndSeconds, relEnd)

        // Disk safety: cap one episode's spool at ~3 h, then start a fresh episode.
        if relEnd >= episodeCapSeconds {
            Log.info("ambient: episode reached the 3 h spool cap; starting a new episode")
            stateMachine.breakEpisode()
            closeActiveEpisodeLocked()
            // The end of this slice goes on as the beginning of the next one. Its episode opens now:
            // what is dictated before that slice is sealed has to be written down somewhere.
            if stateMachine.state == .active {
                ensureActiveEpisodeLocked(createdAt: Date().addingTimeInterval(-stateMachine.episodeElapsedSeconds))
            }
        }

        // Respect the resource governor before dispatching heavy off-ANE work.
        evaluateResourceTierLocked()
        if shouldDeferFinalization() {
            Log.info("ambient: deferring slice \(slice.index) finalization (resource tier: Deferred)")
            publishSnapshotLocked()
            return
        }
        drainFinalizeQueueLocked()
    }

    private func shouldDeferFinalization() -> Bool {
        currentTier == .deferred
    }

    // MARK: - Resource governor

    private func liveResourceInputs() -> AmbientResourceGovernor.Inputs {
        if let provider = resourceInputsProvider { return provider() }
        guard hardwareEnabled else { return .nominal }
        let monitor = AmbientPowerMonitor.shared
        return AmbientResourceGovernor.Inputs(
            onACPower: monitor.onACPower,
            batteryPercent: monitor.batteryPercent,
            thermal: ProcessInfo.processInfo.thermalState,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            normalizedLoad: AmbientResourceGovernor.currentNormalizedLoad())
    }

    /// Re-decides the tier (instant downgrade, 60 s upgrade) and applies its cadence.
    private func evaluateResourceTierLocked(force: Bool = false, now: Date = Date()) {
        var inputs = liveResourceInputs()
        inputs.backlog = pendingFinalizeSlices.count
        inputs.jobRTF = recentRTF
        inputs.allowDeferral = config.ambientDeferOnBatteryThermal
        let decided = AmbientResourceGovernor.decide(inputs)
        let previous = currentTier
        let next: AmbientResourceTier
        if tierHysteresis == nil {
            tierHysteresis = AmbientTierHysteresis(initial: decided)
            next = decided
        } else {
            next = tierHysteresis!.update(decided: decided, now: now)
        }
        currentTier = next
        let powerChanged = currentOnACPower != inputs.onACPower
        currentOnACPower = inputs.onACPower
        guard force || next != previous || powerChanged else { return }
        let cadence = AmbientCadence.forTier(next, onACPower: inputs.onACPower)
        stateMachine.applyCadence(cadence)
        workerLock.lock()
        workerIdleTTLSeconds = cadence.workerIdleTTLSeconds
        workerQoS = cadence.qos == .utility ? .utility : .background
        workerLock.unlock()
        if next != previous {
            Log.info("ambient: resource tier \(previous.label) → \(next.label)")
            if previous == .deferred, !pendingFinalizeSlices.isEmpty {
                drainingAfterDefer = true
                drainFinalizeQueueLocked()
            }
            publishSnapshotLocked()
        }
    }

    /// Test seam: re-runs the governor now (with `resourceInputsProvider`).
    func evaluateResourceTierForTesting(now: Date = Date()) -> AmbientResourceTier {
        workQueue.sync {
            evaluateResourceTierLocked(now: now)
            return currentTier
        }
    }

    private func drainFinalizeQueueLocked() {
        guard !isDrainingFinalizeQueue, !drainGapPending, !pendingFinalizeSlices.isEmpty else { return }
        guard !shouldDeferFinalization() else { return }
        guard !waitsForGhostLocked(pendingFinalizeSlices[0]) else { return }
        isDrainingFinalizeQueue = true
        let job = pendingFinalizeSlices.removeFirst()
        inFlightFinalizeJob = job
        publishSnapshotLocked()

        let queue = finalizeQueueOverride
            ?? DispatchQueue.global(qos: AmbientCadence.forTier(currentTier).qos)
        queue.async { [weak self] in
            guard let self else { return }
            let started = Date()
            Self.markSliceFinalizing(1)
            let outcome = self.processSliceJob(job)
            Self.markSliceFinalizing(-1)
            let elapsed = Date().timeIntervalSince(started)
            self.workQueue.async {
                self.isDrainingFinalizeQueue = false
                self.inFlightFinalizeJob = nil
                self.logSliceBacklogIfSlowLocked(job, started: started, elapsed: elapsed)
                // A Forget that killed the worker mid-slice is not a transcription failure.
                let resolved = self.isForgotten(job.episodeToken) ? .forgotten : outcome
                self.recordOutcomeLocked(resolved, slice: job.slice)
                self.recordJobTimingLocked(outcome: resolved, slice: job.slice, elapsed: elapsed)
                if let ep = self.episodes[job.episodeToken] {
                    ep.pendingJobs = max(0, ep.pendingJobs - 1)
                    self.finalizeEpisodeIfDrained(job.episodeToken)
                }
                self.scheduleNextDrainLocked()
                self.finishDrainIfStoppedLocked()
                self.publishSnapshotLocked()
            }
        }
    }

    private func logSliceBacklogIfSlowLocked(_ job: PendingSliceJob, started: Date, elapsed: Double) {
        workerLock.lock()
        let running = workerProcess?.isRunning == true
        let suspended = workerSuspended
        workerLock.unlock()
        if let line = Self.sliceBacklogWarning(
            sliceIndex: job.slice.index,
            waitedSeconds: max(0, started.timeIntervalSince(job.enqueuedAt)),
            processingSeconds: elapsed,
            queueDepth: pendingFinalizeSlices.count,
            workerRunning: running, workerSuspended: suspended, tier: currentTier,
            thermal: ProcessInfo.processInfo.thermalState, dictating: isDictationOrTTSActive)
        {
            Log.info(line)
        }
    }

    private func recordJobTimingLocked(outcome: SliceOutcome, slice: SealedAudioSlice, elapsed: Double) {
        switch outcome {
        case .committed, .discarded:
            lastJobProcessingSeconds = elapsed
            let audio = max(1, slice.endSeconds - slice.startSeconds)
            let rtf = elapsed / audio
            recentRTF = recentRTF.map { 0.5 * $0 + 0.5 * rtf } ?? rtf
        case .audioOnly, .failed, .forgotten:
            break
        }
    }

    /// Draining a post-Deferred backlog leaves a 1× duty-cycle gap (idle as long as the last
    /// job ran) between jobs so the Mac cools down instead of pinning a core for minutes.
    private func scheduleNextDrainLocked() {
        guard drainingAfterDefer else {
            drainFinalizeQueueLocked()
            return
        }
        guard !pendingFinalizeSlices.isEmpty else {
            drainingAfterDefer = false
            return
        }
        let gap = min(120, max(0, lastJobProcessingSeconds))
        guard gap > 0.05 else {
            drainFinalizeQueueLocked()
            return
        }
        drainGapPending = true
        workQueue.asyncAfter(deadline: .now() + gap) { [weak self] in
            guard let self else { return }
            self.drainGapPending = false
            self.drainFinalizeQueueLocked()
            self.publishSnapshotLocked()
        }
    }

    private func recordOutcomeLocked(_ outcome: SliceOutcome, slice: SealedAudioSlice) {
        switch outcome {
        case .committed(let sid):
            lastSealedSessionId = sid
            lastSealedAt = Date()
            lastFinalizeError = nil
            Log.info("ambient: committed slice \(slice.index) to \(sid) (\(inFlightSlicesCount) remaining)")
        case .audioOnly(let sid, let reason):
            lastSealedSessionId = sid
            lastSealedAt = Date()
            lastFinalizeError = reason
            Log.info("ambient: retained audio for slice \(slice.index) without a transcript: \(reason)")
        case .discarded(let words):
            Log.info("ambient: discarded slice \(slice.index) (\(words) word(s) < 2)")
        case .failed(let reason):
            lastFinalizeError = reason
            Log.info("ambient: slice \(slice.index) finalize failed: \(reason)")
        case .forgotten:
            Log.info("ambient: dropped slice \(slice.index) (privacy forget)")
        }
    }

    // MARK: - Slice commit (finalizeQueue → workQueue stitch → ioQueue disk)

    private func processSliceJob(_ job: PendingSliceJob) -> SliceOutcome {
        if let override = sliceFinalizerOverride {
            return override(job.slice)
        }
        var sliceDoc: MeetingTranscriptDocument
        switch transcribeSlice(job) {
        case .success(let doc): sliceDoc = doc
        case .failure(let reason):
            return preserveFailedSlice(job, reason: reason.message)
        }
        AmbientSelfPolicy.resolveMicChannel(in: &sliceDoc)

        // Fast (~0.1–1 ms) deterministic spelling cleanup using user vocabulary, replacements,
        // learned edits, enrolled speaker names, and ephemeral in-RAM AX screen terms.
        let vocabContext: MeetingVocabularyContext = workQueue.sync {
            if hardwareEnabled {
                return MeetingVocabularyContext.from(
                    config: config,
                    learned: LearnedStore.load(),
                    enrolledSpeakers: SpeakerVoiceprintStore.load(root: storage.meetingsRoot),
                    ephemeralScreen: job.ephemeralScreen)
            }
            // Hermetic test mode: honor only this controller's explicit config + injected screen terms.
            return MeetingVocabularyContext(
                userVocabulary: config.vocabulary,
                replacements: config.replacements,
                learnedRules: .empty,
                enrolledSpeakerNames: [],
                ephemeralScreen: job.ephemeralScreen)
        }
        if !vocabContext.isEmpty {
            MeetingVocabularyCorrector.apply(to: &sliceDoc, context: vocabContext)
        }

        // Nearby Peer Self-Mute scrubbing: replace muted peers' turns with zero-text, zero-audio
        // redacted placeholders (`isPeerMutedRedaction = true`), strip muted speakers from enrollment,
        // and zero matching PCM audio spans (with 15 ms cosine fades) BEFORE stitching, saving,
        // summarization, open-loops, cues, Vibes, or audio spooling.
        var effectiveJob = job
        var keepPlaceholderForOpenEpisode = false
        let activeMutedPeers = mutedPeerRegistry.activeMutedPeers()
        if !activeMutedPeers.isEmpty {
            let enrolledVoiceprints = resolveEnrolledVoiceprints()
            let selfVoiceprint = resolveSelfVoiceprint(from: enrolledVoiceprints)
            let scrubbed = AmbientSliceScrubber.scrubSlice(
                doc: sliceDoc,
                primarySamples: job.slice.primarySamples,
                secondaryMicSamples: job.slice.secondaryMicSamples,
                sliceWallClockStart: job.sliceWallClockStart,
                mutedPeers: activeMutedPeers,
                selfVoiceprint: selfVoiceprint,
                enrolledVoiceprints: enrolledVoiceprints
            )
            sliceDoc = scrubbed.doc
            if scrubbed.removedSegmentCount > 0 { sliceDoc.ambientDiagnostics?.dropTextHashes() }
            if scrubbed.removedSegmentCount > 0 || !scrubbed.zeroedSpans.isEmpty {
                effectiveJob.slice = job.slice.withAudio(
                    primary: scrubbed.primarySamples, secondary: scrubbed.secondaryMicSamples)
                Log.info("ambient: redacted \(scrubbed.removedSegmentCount) segment(s) and zeroed \(scrubbed.zeroedSpans.count) audio span(s) for nearby muted peer(s)")
            }
            if scrubbed.isAllSpeechMuted {
                // Don't mint orphan solo-muted episodes! Keep redacted placeholders ONLY when an
                // episode is already open and contains prior unmuted speech.
                let hasRedactions = sliceDoc.segments.contains(where: \.isPeerMuted)
                let hasOpenUnmutedEpisode: Bool = hasRedactions && workQueue.sync {
                    guard !isForgotten(job.episodeToken), let ep = episodes[job.episodeToken],
                          ep.sessionId != nil
                    else { return false }
                    return ep.stitcher.committedSegments.contains { !$0.isPeerMuted }
                }
                guard hasOpenUnmutedEpisode else {
                    return .discarded(words: 0)
                }
                keepPlaceholderForOpenEpisode = true
            }
        }

        // Discard near-empty noise slices (< 2 unmuted words) before ever touching Meetings/,
        // unless this slice carries a redacted placeholder belonging to an already-open episode.
        let sliceWords = sliceDoc.segments.reduce(0) { partial, seg in
            guard !seg.isPeerMuted else { return partial }
            return partial + seg.text.split(whereSeparator: \.isWhitespace).count
        }
        guard sliceWords >= 2 || keepPlaceholderForOpenEpisode else { return .discarded(words: sliceWords) }

        // CAM++ second opinion for cross-slice stitching (same as long-session finalization).
        let auxEmbeddings = computeAuxEmbeddings(for: effectiveJob, sliceDoc: sliceDoc)

        // Only stitch + snapshot on workQueue; every disk write happens on ioQueue.
        guard let plan = workQueue.sync(execute: {
            commitSliceLocked(effectiveJob, sliceDoc: sliceDoc, auxEmbeddings: auxEmbeddings)
        }) else {
            return .forgotten
        }
        let outcome = ioQueue.sync { performCommitIO(plan, job: effectiveJob) }
        guard case .committed = outcome else { return outcome }
        // A Voice ID match that duplicates a confirmed name folds into that speaker.
        let io = plan.episode.io
        let merges: [(drop: String, keep: String)] = ioQueue.sync {
            defer { io.pendingVoiceIdMerges = [] }
            return io.pendingVoiceIdMerges
        }
        if !merges.isEmpty,
           let followUp = workQueue.sync(execute: { applyVoiceIdMergesLocked(job.episodeToken, merges: merges) })
        {
            let failure: String? = ioQueue.sync {
                guard io.materialized, !isForgottenFromIO(job.episodeToken) else { return nil }
                return persistMergedIO(followUp, io: io).sealFailure
            }
            if let failure { return .failed(failure) }
        }
        return outcome
    }

    /// Losing the ASR worker must not punch a hole in the episode clock. Commit
    /// confirmed speech through the ordinary spool, vault and retention path. Without
    /// speaker labels we cannot safely redact a muted peer, so fail closed there.
    private func preserveFailedSlice(_ job: PendingSliceJob, reason: String) -> SliceOutcome {
        guard !isForgotten(job.episodeToken) else { return .forgotten }
        guard job.slice.confirmedSpeechSeconds > 0, !job.slice.primarySamples.isEmpty,
              !job.mutedWhenSealed, mutedPeerRegistry.activeMutedPeers().isEmpty else {
            return .failed(reason)
        }

        var safeJob = job
        if !job.excludedSpans.isEmpty {
            let spans = job.excludedSpans.compactMap { pair -> (start: Double, end: Double)? in
                guard pair.count == 2, pair[1] > pair[0] else { return nil }
                return (pair[0], pair[1])
            }
            func scrub(_ samples: [Float]) -> [Float] {
                var copy = samples
                AmbientSliceScrubber.zeroAudioSpans(&copy, spans: spans)
                return copy
            }
            safeJob.slice = job.slice.withAudio(primary: scrub(job.slice.primarySamples),
                                                secondary: job.slice.secondaryMicSamples.map(scrub))
        }
        let empty = MeetingTranscriptDocument(id: "slice", title: "", createdAt: "",
                                              captureMode: job.captureMode, speakers: [], segments: [])
        guard let plan = workQueue.sync(execute: {
            commitSliceLocked(safeJob, sliceDoc: empty, auxEmbeddings: [:])
        }) else { return .forgotten }
        return ioQueue.sync { performCommitIO(plan, job: safeJob, transcriptionError: reason) }
    }

    /// workQueue: the user gave these two speakers different names, so nothing may fold them together.
    private func namedApart(_ a: String, _ b: String, in ep: EpisodeState) -> Bool {
        guard let ra = ep.speakerRenames[a], let rb = ep.speakerRenames[b] else { return false }
        return ra.caseInsensitiveCompare(rb) != .orderedSame
    }

    /// workQueue: moves what the user said about a speaker onto the one it was folded into. Runs
    /// between merges too: the next merge has to see the name the last one brought along.
    private func carryMergesLocked(_ ep: EpisodeState, from next: inout Int) {
        while next < ep.stitcher.mergeLog.count {
            let (drop, keep) = ep.stitcher.mergeLog[next]
            next += 1
            if let r = ep.speakerRenames.removeValue(forKey: drop), ep.speakerRenames[keep] == nil {
                ep.speakerRenames[keep] = r
            }
            if ep.selfSpeakerIds.remove(drop) != nil { ep.selfSpeakerIds.insert(keep) }
            // An "unknown" speaker folded into another one follows it unless that one is named.
            if ep.unknownSpeakerIds.remove(drop) != nil, ep.speakerRenames[keep] == nil {
                ep.unknownSpeakerIds.insert(keep)
            }
        }
    }

    /// workQueue: `ids` as the last save knew them, followed through any merges since.
    private func currentIds(_ ids: Set<String>, in ep: EpisodeState) -> Set<String> {
        ep.stitcher.mergeLog.reduce(into: ids) { out, merge in
            if out.remove(merge.drop) != nil { out.insert(merge.keep) }
        }
    }

    /// workQueue: which speakers are you right now, whoever said so.
    private func selfSpeakersLocked(_ ep: EpisodeState, profile: SpeakerVoiceprintStore.Entry?) -> Set<String> {
        var ids = currentIds(ep.io.autoSelf.ids, in: ep).union(ep.selfSpeakerIds)
        for (id, name) in ep.speakerRenames where !ep.selfSpeakerIds.contains(id) {
            if let profile, profile.name.caseInsensitiveCompare(name) == .orderedSame {
                ids.insert(id)
            } else {
                ids.remove(id)
            }
        }
        return ids
    }

    /// workQueue: whether consolidation (after a slice, or as the episode closes) may fold two
    /// speakers together. Names the user gave keep them apart, and nothing slips into you that
    /// `AmbientSelfPolicy` would not have called you.
    private func mayConsolidateLocked(
        _ a: String, _ b: String, in ep: EpisodeState, profile: SpeakerVoiceprintStore.Entry?
    ) -> Bool {
        if namedApart(a, b, in: ep) { return false }
        let mine = selfSpeakersLocked(ep, profile: profile)
        let guesses = currentIds(ep.io.autoSelf.guesses, in: ep)
        if mine.contains(a), mine.contains(b) { return true }
        guard let me = [a, b].first(where: mine.contains) ?? [a, b].first(where: guesses.contains) else { return true }
        let other = me == a ? b : a
        if mine.contains(me), ep.unknownSpeakerIds.contains(other) || ep.speakerRenames[other] != nil {
            return false // The user said who that is, and it isn't you.
        }
        return AmbientSelfPolicy.mayJoinYou(
            voice: ep.stitcher.canonical[other]?.centroid, yours: ep.stitcher.canonical[me]?.centroid,
            profile: profile,
            evidence: AmbientSelfEvidence.bySpeaker(in: ep.stitcher.committedSegments, log: ep.presence)[other])
    }

    /// workQueue: folds Voice ID duplicates into the speaker that already holds the name.
    private func applyVoiceIdMergesLocked(_ token: UUID, merges: [(drop: String, keep: String)]) -> PersistPlan? {
        guard !isForgotten(token), let ep = episodes[token] else { return nil }
        return applyVoiceIdMergesLocked(to: ep, merges: merges)
    }

    /// workQueue: same as above for an episode already removed from `episodes` (closing).
    private func applyVoiceIdMergesLocked(to ep: EpisodeState, merges: [(drop: String, keep: String)]) -> PersistPlan? {
        guard !isForgotten(ep.token) else { return nil }
        var applied: [(drop: String, keep: String)] = []
        for (drop, keep) in merges where !namedApart(drop, keep, in: ep) && ep.stitcher.mergeSpeaker(drop: drop, into: keep) {
            Log.info("ambient: Voice ID merged \(drop) into \(keep) (same enrolled voice)")
            applied.append((drop, keep))
            if let r = ep.speakerRenames.removeValue(forKey: drop), ep.speakerRenames[keep] == nil {
                ep.speakerRenames[keep] = r
            }
            if ep.selfSpeakerIds.remove(drop) != nil { ep.selfSpeakerIds.insert(keep) }
            ep.unknownSpeakerIds.remove(drop)
        }
        guard !applied.isEmpty else { return nil }
        return persistPlanLocked(ep, merges: applied)
    }

    /// True when Ambient should compute CAM++ vectors for stitching: the user did not pin
    /// WeSpeaker, CAM++ is on disk, and nobody is dictating (keeps the ANE free for hold-to-talk).
    static func shouldComputeAuxEmbeddings(
        embedderChoice: MeetingSpeakerEmbedderChoice, campPlusCached: Bool, dictating: Bool
    ) -> Bool {
        guard !dictating else { return false }
        return MeetingSpeakerEmbedder.resolveBackend(embedderChoice, campPlusAvailable: campPlusCached) == .campplus
    }

    /// finalize queue: CAM++ embeddings per slice speaker, or `[:]` when not applicable.
    private func computeAuxEmbeddings(
        for job: PendingSliceJob, sliceDoc: MeetingTranscriptDocument
    ) -> [String: [Float]] {
        if let override = auxEmbeddingsOverride { return override(job.slice, sliceDoc) }
        guard hardwareEnabled else { return [:] }
        let (choice, dictating) = workQueue.sync {
            (MeetingSpeakerEmbedderChoice(configValue: config.meetingSpeakerEmbedder), isDictationOrTTSActive)
        }
        guard Self.shouldComputeAuxEmbeddings(
            embedderChoice: choice, campPlusCached: MeetingSpeakerEmbedder.isCampPlusCached, dictating: dictating)
        else { return [:] }
        let segments = sliceDoc.segments.filter { !$0.isPeerMuted }
        let ids = sliceDoc.speakers.map(\.id)
        guard !segments.isEmpty, !ids.isEmpty else { return [:] }
        let mic = job.slice.primarySamples
        let sys = job.slice.secondaryMicSamples ?? []
        let box = AuxEmbeddingBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            box.value = await MeetingSpeakerEmbedder.shared.campPlusEmbeddings(
                segments: segments, speakerIds: ids, mic: mic, sys: sys)
            done.signal()
        }
        // Bounded wait: stitching falls back to WeSpeaker alone rather than stalling the queue.
        guard done.wait(timeout: .now() + 20) == .success else { return [:] }
        return box.value
    }

    private final class AuxEmbeddingBox: @unchecked Sendable {
        var value: [String: [Float]] = [:]
    }

    private struct SliceFailure: Error {
        let message: String
    }

    private func transcribeSlice(_ job: PendingSliceJob) -> Result<MeetingTranscriptDocument, SliceFailure> {
        func request(dir: String, mic: String, sys: String?) -> AmbientFinalizeWorker.Request {
            AmbientFinalizeWorker.Request(
                sessionDir: dir,
                sliceIndex: job.slice.index,
                startSeconds: job.slice.startSeconds,
                endSeconds: job.slice.endSeconds,
                overlapPrefixSeconds: job.slice.overlapPrefixSeconds,
                micPath: mic,
                sysPath: sys,
                isDualChannel: sys != nil,
                emotionTagging: job.emotionTagging,
                detectSounds: job.detectSounds,
                excludedSpans: job.excludedSpans
            )
        }
        if let override = sliceTranscriberOverride {
            let hasSys = !(job.slice.secondaryMicSamples ?? []).isEmpty
            guard let doc = override(request(dir: "", mic: "", sys: hasSys ? "" : nil), job.slice) else {
                return .failure(SliceFailure(message: "finalizer returned no transcript"))
            }
            return .success(doc)
        }
        // Stage temporary slice WAVs in /tmp so noise / <2-word slices never create a
        // phantom `Meetings/<id>/` directory that shows up as `[Recover] 00:00 · 0 speakers`.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-ambient-\(job.episodeToken.uuidString)-\(job.slice.index)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let micURL = tmpDir.appendingPathComponent("mic.wav")
        guard let micWav = try? PCM16WAVFile(creating: micURL, sampleRate: 16_000) else {
            return .failure(SliceFailure(message: "could not stage slice audio"))
        }
        try? micWav.append(floats: job.slice.primarySamples)
        micWav.close(sync: true)

        var sysPath: String? = nil
        if let sysSamples = job.slice.secondaryMicSamples, !sysSamples.isEmpty {
            let sysURL = tmpDir.appendingPathComponent("sys.wav")
            if let sysWav = try? PCM16WAVFile(creating: sysURL, sampleRate: 16_000) {
                try? sysWav.append(floats: sysSamples)
                sysWav.close(sync: true)
                sysPath = sysURL.path
            }
        }

        guard let resp = sendToAmbientWorker(request(dir: tmpDir.path, mic: micURL.path, sys: sysPath)) else {
            return .failure(SliceFailure(message: "finalizer worker unavailable"))
        }
        guard resp.ok, let sliceDoc = resp.document else {
            return .failure(SliceFailure(message: resp.error ?? "finalizer returned no transcript"))
        }
        return .success(sliceDoc)
    }

    /// workQueue: stitch the slice onto its episode and snapshot the document. No disk I/O.
    private func commitSliceLocked(
        _ job: PendingSliceJob, sliceDoc: MeetingTranscriptDocument, auxEmbeddings: [String: [Float]] = [:]
    ) -> CommitPlan? {
        guard !isForgotten(job.episodeToken), let ep = episodes[job.episodeToken] else {
            return nil
        }
        var (job, sliceDoc, auxEmbeddings) = (job, sliceDoc, auxEmbeddings)
        if let cut = ghostCutLocked(job) {
            let hadWords = !sliceDoc.segments.isEmpty
            guard let slice = job.slice.cut(atSeconds: cut) else { return nil }
            job.slice = slice
            sliceDoc.dropWindow(from: cut)
            auxEmbeddings = [:]
            // Nothing is left to make an episode of.
            if hadWords, sliceDoc.segments.isEmpty, ep.sessionId == nil { return nil }
        }
        var isFirstMaterializedCommit = false
        if ep.sessionId == nil {
            isFirstMaterializedCommit = true
            let id = UUID().uuidString.lowercased()
            ep.sessionId = id
            ep.dir = MeetingStore.sessionDirectory(id: id, root: storage.meetingsRoot)
            if !ep.pendingCueIds.isEmpty {
                let ids = Set(ep.pendingCueIds)
                ep.pendingCueIds.removeAll()
                let updatedCues = AmbientTimelineStore.assignSessionId(id, toCueIds: ids, in: storage.cuesURL)
                let cuesCb = onCuesUpdated
                DispatchQueue.main.async { cuesCb?(updatedCues) }
            }
        }
        guard let sid = ep.sessionId, let dir = ep.dir else { return nil }

        // Zero-anchored episode clock: the stitcher, transcript and audio spool all agree.
        let mergesBefore = ep.stitcher.mergeLog.count
        let sliceStart = job.slice.episodeRelativeStartSeconds
        let levels = AmbientSelfPolicy.turnLevels(in: sliceDoc.segments, samples: job.slice.primarySamples)
        let farField = levels.filter { $0.snr < AmbientSelfPolicy.nearFieldSNR }.map { [$0.start, $0.end] }
        for level in levels { ep.turnLevels[level.segmentId] = level }
        ep.presence.farField += farField.map { [sliceStart + $0[0], sliceStart + $0[1]] }
        let profile = SpeakerVoiceprintStore.selfEntry(in: resolveEnrolledVoiceprints())
        // Nobody was at the Mac: each voice has to be you by itself before it joins you.
        let sliceEvidence = !job.unattended ? [:] : AmbientSelfEvidence.bySpeaker(
            in: sliceDoc.segments,
            log: AmbientPresenceLog(
                unattended: [[0, job.slice.episodeRelativeEndSeconds - sliceStart]], farField: farField))
        let stitched = ep.stitcher.ingestSlice(
            sliceIndex: job.slice.index,
            sliceStartSeconds: job.slice.episodeRelativeStartSeconds,
            sliceEndSeconds: job.slice.episodeRelativeEndSeconds,
            overlapPrefixSeconds: job.slice.overlapPrefixSeconds,
            doc: sliceDoc,
            auxEmbeddings: auxEmbeddings,
            guardedIds: job.unattended
                ? selfSpeakersLocked(ep, profile: profile).union(currentIds(ep.io.autoSelf.guesses, in: ep)) : [],
            mayJoinGuarded: { local, global in
                AmbientSelfPolicy.mayJoinYou(
                    voice: sliceDoc.speakers.first { $0.id == local }?.embedding,
                    yours: ep.stitcher.canonical[global]?.centroid,
                    profile: profile, evidence: sliceEvidence[local])
            }
        )
        for var slice in sliceDoc.ambientDiagnostics?.slices ?? [] {
            // A speaker who is not in the episode (a muted peer) leaves no counts behind either.
            for (local, counts) in slice.fillersBySpeaker ?? [:] {
                guard let speaker = stitched[local] else { continue }
                ep.fillers[speaker, default: [:]].merge(counts, uniquingKeysWith: +)
            }
            slice.fillersBySpeaker = nil
            // On the episode clock, like everything else in the transcript.
            slice.startSeconds = sliceStart
            slice.endSeconds = job.slice.episodeRelativeEndSeconds
            ep.sliceDiagnostics.append(slice)
        }
        // Light post-commit consolidation heals early over-splits while the episode is open;
        // two speakers the user named differently are never folded together.
        var carried = mergesBefore
        ep.stitcher.lightConsolidate { [self] a, b in
            carryMergesLocked(ep, from: &carried)
            return mayConsolidateLocked(a, b, in: ep, profile: profile)
        }
        carryMergesLocked(ep, from: &carried)
        let merges = Array(ep.stitcher.mergeLog[mergesBefore...])
        ep.durationSeconds = max(ep.durationSeconds, job.slice.episodeRelativeEndSeconds)
        if !(job.slice.secondaryMicSamples ?? []).isEmpty { ep.captureMode = .dualChannel }
        if !sliceDoc.metrics.asrEngine.isEmpty { ep.asrEngine = sliceDoc.metrics.asrEngine }
        if !sliceDoc.metrics.diarizerEngine.isEmpty { ep.diarizerEngine = sliceDoc.metrics.diarizerEngine }
        ep.processingSeconds += sliceDoc.metrics.processingSeconds
        ep.asrSeconds += sliceDoc.metrics.asrSeconds
        ep.diarizationSeconds += sliceDoc.metrics.diarizationSeconds
        ep.attributionSeconds += sliceDoc.metrics.attributionSeconds
        if job.pinOnCommit { ep.pinOnCommit = true }
        if Self.sliceWasMoodTagged(sliceDoc, emotionTagging: job.emotionTagging) {
            ep.moodScanVersion = MeetingTranscriptDocument.currentMoodScanVersion
        }

        let words = ep.stitcher.committedSegments.reduce(0) {
            $0 + $1.text.split(whereSeparator: \.isWhitespace).count
        }
        let requestEarlyTitle = onEpisodeEarlyTitle != nil && AmbientTitlePolicy.shouldRequestEarlyTitle(
            alreadyRequested: ep.earlyTitleRequested, wordCount: words,
            tier: currentTier, dictating: isDictationOrTTSActive)
        if requestEarlyTitle { ep.earlyTitleRequested = true }

        guard let persist = persistPlanLocked(ep, merges: merges) else { return nil }
        var names: [String] = []
        let fallbackName = config.resolvedCollabDisplayName
        if !fallbackName.isEmpty { names.append(fallbackName) }
        if !config.ambientAlertNames.isEmpty { names.append(config.ambientAlertNames) }
        let encrypt = vaultRequired
        return CommitPlan(
            episode: ep,
            sessionId: sid,
            dir: dir,
            title: ep.defaultTitle,
            captureMode: ep.captureMode,
            languageMode: config.meetingLanguage,
            persist: persist,
            budgetBytes: Int64(max(0.5, config.meetingStorageBudgetGB) * 1024 * 1024 * 1024),
            maxAudioDays: config.meetingAudioRetentionDays > 0 ? config.meetingAudioRetentionDays : nil,
            roomAlerts: config.ambientRoomAlerts,
            extractOpenLoops: config.ambientExtractOpenLoops && !encrypt,
            agentContext: config.ambientAgentContext && !encrypt,
            extraAlertNames: names,
            requestEarlyTitle: requestEarlyTitle && !encrypt,
            encryptWithVault: encrypt,
            isFirstMaterializedCommit: isFirstMaterializedCommit,
            episodeCreatedAt: ep.createdAt
        )
    }

    /// Snapshot of the live in-memory Ambient episode for Quick Catch-Up.
    /// Strictly refuses to expose plaintext when Ambient Vault / Touch ID encryption is active.
    func liveRecapInput() -> LiveAmbientRecapInput {
        let read: () -> LiveAmbientRecapInput = { [self] in
            let vaultLocked = vaultRequired
            if privacyMuted {
                return LiveAmbientRecapInput(
                    isEnabled: isEnabled,
                    isVaultLocked: vaultLocked,
                    hasActiveLockedEpisode: false,
                    activeDocument: nil,
                    isPrivacyMuted: true
                )
            }
            if vaultLocked {
                return LiveAmbientRecapInput(
                    isEnabled: isEnabled,
                    isVaultLocked: true,
                    hasActiveLockedEpisode: activeEpisode != nil,
                    activeDocument: nil
                )
            }
            let doc = activeEpisode.flatMap { buildSnapshotLocked($0) }
            // An open episode with no identifier yet: its first slice is still being heard.
            let draftStart = activeEpisode.flatMap { $0.sessionId == nil ? $0.createdAt : nil }
            return LiveAmbientRecapInput(
                isEnabled: isEnabled,
                isVaultLocked: false,
                hasActiveLockedEpisode: false,
                activeDocument: doc,
                activeDraftStartedAt: draftStart,
                isTailWithheld: isEnabled && !mutedPeerRegistry.activeMutedPeers().isEmpty
            )
        }
        if DispatchQueue.getSpecific(key: Self.workQueueKey) != nil {
            return read()
        }
        return workQueue.sync(execute: read)
    }

    /// The audio Ambient has captured but not yet committed to a transcript, oldest first: the
    /// slice being finalized, the slices queued behind it, and the slice still open. Quick
    /// Catch-Up transcribes it on demand, because a commit can trail the room by several minutes.
    ///
    /// Read-only: nothing is sealed, flushed or dequeued, so capture and finalization carry on
    /// untouched. Nil when Ambient is off, privacy-muted or vault-encrypted, while a nearby peer
    /// is muted (they can only be told apart after diarization), and when the tail is silence.
    func liveAudioTailForCatchUp(maxTailSeconds: Double = 360, now: Date = Date()) -> LiveAmbientAudioTail? {
        let read: () -> LiveAmbientAudioTail? = { [self] in
            liveAudioTailLocked(maxTailSeconds: maxTailSeconds, now: now)
        }
        if DispatchQueue.getSpecific(key: Self.workQueueKey) != nil {
            return read()
        }
        return workQueue.sync(execute: read)
    }

    private func liveAudioTailLocked(maxTailSeconds: Double, now: Date) -> LiveAmbientAudioTail? {
        // Privacy guards first: no audio leaves the pipeline in any of these states.
        let vaultLocked = vaultRequired
        guard isEnabled, !privacyMuted, !ghostHolding, !vaultLocked, maxTailSeconds > 0 else { return nil }
        guard mutedPeerRegistry.activeMutedPeers().isEmpty else { return nil }

        let rate = SealedAudioSlice.sampleRate
        let earliest = now.addingTimeInterval(-maxTailSeconds)
        // Transcripts store `createdAt` to the second; use the same clock so live and committed
        // turns of one episode line up exactly.
        let iso = ISO8601DateFormatter()
        func clock(_ date: Date) -> Date { iso.date(from: iso.string(from: date)) ?? date }

        var chunks: [LiveAudioTailChunk] = []
        /// Appends `[startSample, ...)` minus whatever is already covered or older than the cap.
        func append(
            mic: [Float], system: [Float]?, startSample: Int64, coveredUntil: Int64,
            excluded: [(start: Double, end: Double)], sessionId: String?, createdAt: Date, isOpenSlice: Bool
        ) {
            let capSample = Int64((earliest.timeIntervalSince(createdAt) * rate).rounded())
            let from = max(startSample, coveredUntil, capSample)
            let skip = Int(from - startSample)
            guard skip < mic.count else { return }
            var micOut = skip == 0 ? mic : Array(mic[skip...])
            var sysOut = system.flatMap { $0.count == mic.count ? (skip == 0 ? $0 : Array($0[skip...])) : nil }
            // Hold-to-talk dictation and Yap's own speech never reach a transcript.
            let local = excluded.compactMap { span -> (start: Double, end: Double)? in
                let lo = max(0, span.start - Double(from) / rate)
                let hi = min(Double(micOut.count) / rate, span.end - Double(from) / rate)
                return hi > lo ? (lo, hi) : nil
            }
            if !local.isEmpty {
                AmbientSliceScrubber.zeroAudioSpans(&micOut, spans: local)
                if sysOut != nil { AmbientSliceScrubber.zeroAudioSpans(&sysOut!, spans: local) }
            }
            chunks.append(LiveAudioTailChunk(
                sessionId: sessionId, episodeCreatedAt: createdAt, startSample: from,
                micSamples: micOut, systemSamples: sysOut, isOpenSlice: isOpenSlice))
        }

        // Per episode: the episode-relative sample everything before which is already accounted
        // for (committed, or handed out by an earlier chunk, e.g. a rolling slice's overlap).
        var covered: [UUID: Int64] = [:]
        func coveredUntil(_ ep: EpisodeState) -> Int64 {
            covered[ep.token] ?? Int64((ep.durationSeconds * rate).rounded())
        }

        let jobs = (inFlightFinalizeJob.map { [$0] } ?? []) + pendingFinalizeSlices
        for job in jobs {
            guard !isForgotten(job.episodeToken), let ep = episodes[job.episodeToken] else { continue }
            let start = job.slice.episodeRelativeStartSample
            let end = start + Int64(job.slice.primarySamples.count)
            let already = coveredUntil(ep)
            covered[ep.token] = max(already, end)
            // Sealed while a peer was muted: only the diarized pass may touch this audio.
            guard !job.mutedWhenSealed, end > already else { continue }
            let relStart = Double(start) / rate
            let spans = job.excludedSpans.compactMap { pair -> (start: Double, end: Double)? in
                pair.count == 2 && pair[1] > pair[0] ? (relStart + pair[0], relStart + pair[1]) : nil
            }
            append(
                mic: job.slice.primarySamples, system: job.slice.secondaryMicSamples, startSample: start,
                coveredUntil: already, excluded: spans, sessionId: ep.sessionId,
                createdAt: clock(ep.createdAt), isOpenSlice: false)
        }

        if let open = stateMachine.peekUncommittedAudioTail(maxSeconds: maxTailSeconds) {
            // An open slice with no episode yet (a break moved it into a fresh one) starts its own clock.
            let ep = activeEpisodeIndex == nil || activeEpisodeIndex == open.episodeIndex ? activeEpisode : nil
            append(
                mic: open.primarySamples, system: open.secondaryMicSamples, startSample: open.startSample,
                coveredUntil: ep.map(coveredUntil) ?? 0, excluded: ep?.excludedSpans ?? [],
                sessionId: ep?.sessionId,
                createdAt: clock(ep?.createdAt ?? now.addingTimeInterval(-stateMachine.episodeElapsedSeconds)),
                isOpenSlice: true)
        }

        guard let newest = chunks.last else { return nil }
        let heard = chunks.reduce(0.0) { total, chunk in
            total + max(
                QuickRecapLiveTail.nonSilentSeconds(chunk.micSamples),
                chunk.systemSamples.map(QuickRecapLiveTail.nonSilentSeconds) ?? 0)
        }
        guard heard >= QuickRecapLiveTail.minimumNonSilentSeconds else { return nil }
        return LiveAmbientAudioTail(
            sessionId: newest.sessionId, episodeCreatedAt: newest.episodeCreatedAt, chunks: chunks)
    }

    /// workQueue: the in-memory episode document (stitcher + user edits), episode-relative times.
    private func buildSnapshotLocked(_ ep: EpisodeState) -> MeetingTranscriptDocument? {
        guard let sid = ep.sessionId else { return nil }
        let iso = ISO8601DateFormatter()
        var doc = ep.stitcher.buildDocument(
            id: sid,
            title: ep.defaultTitle,
            createdAt: iso.string(from: ep.createdAt),
            endedAt: nil,
            captureMode: ep.captureMode,
            languageMode: config.meetingLanguage,
            durationSeconds: ep.durationSeconds,
            asrEngine: ep.asrEngine,
            diarizerEngine: ep.diarizerEngine,
            processingSeconds: ep.processingSeconds,
            isAmbient: true,
            diarization: diarizationContextLocked(ep)
        )
        doc.metrics.asrSeconds = ep.asrSeconds
        doc.metrics.diarizationSeconds = ep.diarizationSeconds
        doc.metrics.attributionSeconds = ep.attributionSeconds
        doc.ambientDiagnostics?.slices = ep.sliceDiagnostics
        doc.ambientDiagnostics?.globalPass = ep.globalPassResult
        doc.endedAt = iso.string(from: ep.createdAt.addingTimeInterval(doc.metrics.durationSeconds))
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        doc.moodScanVersion = ep.moodScanVersion
        doc.ambientPresence = ep.presence
        doc.excludedAudioSpans = ep.excludedAudioSpans
        let present = Set(doc.speakers.map(\.id))
        doc.speakerRenames = ep.speakerRenames.filter { present.contains($0.key) }
        doc.speakerMatchDecisions = Dictionary(
            uniqueKeysWithValues: ep.unknownSpeakerIds.filter(present.contains).map { ($0, SpeakerMatchDecision.unknown) })
        for i in doc.speakers.indices where ep.selfSpeakerIds.contains(doc.speakers[i].id) {
            doc.speakers[i].isYou = true
        }
        return doc
    }

    /// workQueue: whose voice has to stay a speaker of its own, however little was heard of it.
    private func diarizationContextLocked(_ ep: EpisodeState) -> AmbientDiarizationContext {
        // Read from disk only when there is a voice to compare.
        lazy var enrolled = resolveEnrolledVoiceprints().filter(\.hasVoiceprint)
        return AmbientDiarizationContext(
            protectedIds: Set(ep.speakerRenames.keys).union(ep.unknownSpeakerIds).union(ep.selfSpeakerIds)
                .union(currentIds(ep.io.autoSelf.ids, in: ep)),
            farField: ep.presence.farField,
            isKnownVoice: { voice in
                enrolled.contains {
                    SpeakerVoiceprintStore.profileScore(voice, $0) >= SpeakerMatchSensitivity.balanced.confidentCosine
                }
            })
    }

    private func persistPlanLocked(_ ep: EpisodeState, merges: [(drop: String, keep: String)] = []) -> PersistPlan? {
        guard let dir = ep.dir, let snapshot = buildSnapshotLocked(ep) else { return nil }
        let encrypt = vaultRequired
        return PersistPlan(
            snapshot: snapshot, dir: dir, pinnedOverride: ep.pinnedOverride,
            pinOnCommit: ep.pinOnCommit, merges: merges, sensitivity: config.speakerMatchSensitivity,
            encryptWithVault: encrypt, autoSelf: ep.io.autoSelf,
            userNamed: Set(ep.speakerRenames.keys))
    }

    /// ioQueue: writes the snapshot while preserving what the user (or another writer) put on
    /// disk: title, promote-to-meeting, Saved, renames, `?` guesses and "unknown" decisions.
    /// Voiceprint matching only ever touches speakers the user has not named, confirmed or marked
    /// unknown: a clear match is labeled outright (a match to your own `isSelf` Voice ID marks
    /// the speaker as You), an unsure one shows the assumed name plus a `?` suggestion, and a
    /// speaker still on a guess is re-scored on every commit as their voiceprint fills in. You are
    /// matched by `AmbientSelfPolicy`, and a voice Ambient itself called you is checked again on
    /// every commit.
    ///
    /// With the vault on (or an episode it has already sealed) the transcript is sealed or it is
    /// not written: `sealFailure` then says why, and nothing readable of it is on disk.
    @discardableResult
    private func persistMergedIO(_ plan: PersistPlan, io: EpisodeIO) -> PersistResult {
        let dir = plan.dir
        let prior = io.lastEncryptedDoc ?? MeetingStore.loadTranscript(in: dir)
        var doc = plan.snapshot
        if let prior {
            doc.title = prior.title
            doc.isAmbient = prior.isAmbient
            doc.titleSource = prior.titleSource
        }
        doc.moodScanVersion = Self.mergedMoodScanVersion(prior: prior?.moodScanVersion, snapshot: doc.moodScanVersion)
        // Title precedence: user (`title.txt`) > generated (`title.generated`) > default.
        let resolved = AmbientTitlePolicy.resolve(
            user: MeetingStore.loadTitleOverride(in: dir),
            generated: MeetingStore.loadGeneratedTitle(in: dir),
            current: doc.title)
        doc.title = resolved.title
        doc.titleSource = resolved.source
        doc.isPinned = plan.pinnedOverride ?? ((prior?.isPinned ?? false) || plan.pinOnCommit)

        var renames = prior?.speakerRenames ?? [:]
        var suggestions = prior?.speakerSuggestions ?? [:]
        var unknown = Set((prior?.speakerMatchDecisions ?? [:]).filter { $0.value == .unknown }.keys)
        var selfIds = Set(prior?.speakers.filter(\.isYou).map(\.id) ?? [])
        for (drop, keep) in plan.merges {
            // You follow the name: onto the surviving speaker unless it has another one.
            let wasSelf = selfIds.remove(drop) != nil
            let wasAutoSelf = plan.autoSelf.remove(drop)
            if wasSelf, renames[keep] == nil, renames[drop] != nil, suggestions[drop] == nil {
                selfIds.insert(keep)
                if wasAutoSelf { plan.autoSelf.insert(keep) }
            }
            let droppedGuess = suggestions.removeValue(forKey: drop)
            if let r = renames.removeValue(forKey: drop), renames[keep] == nil {
                renames[keep] = r
                suggestions[keep] = droppedGuess
            }
            if unknown.remove(drop) != nil, renames[keep] == nil { unknown.insert(keep) }
        }
        // What the user did while the episode is open wins over anything on disk.
        for (k, v) in plan.snapshot.speakerRenames {
            renames[k] = v
            suggestions[k] = nil
            unknown.remove(k)
        }
        for k in (plan.snapshot.speakerMatchDecisions ?? [:]).keys {
            renames[k] = nil
            suggestions[k] = nil
            unknown.insert(k)
        }
        selfIds.formUnion(plan.snapshot.speakers.filter(\.isYou).map(\.id))
        selfIds.subtract(unknown)

        let enrolled = SpeakerVoiceprintStore.load(root: storage.meetingsRoot)
        var embs: [String: [Float]] = [:]
        // Every speaker's voice, You included: duplicate checks must compare You clusters too.
        var allEmbs: [String: [Float]] = [:]
        var mixed = prior?.mixedVoiceIDs ?? []
        for (drop, keep) in plan.merges where mixed.contains(drop) { mixed.insert(keep) }
        for spk in doc.speakers where !mixed.contains(spk.id) {
            guard let e = spk.embedding, !e.isEmpty else { continue }
            allEmbs[spk.id] = e
            if !spk.isYou { embs[spk.id] = e }
        }
        let speakingSeconds = Dictionary(
            doc.speakers.map { ($0.id, $0.totalSpeakingSeconds) }, uniquingKeysWith: { a, _ in a })
        let evidence = AmbientSelfEvidence.bySpeaker(in: doc.segments, log: doc.ambientPresence)
        let selfProfile = SpeakerVoiceprintStore.selfEntry(in: enrolled)
        let markedSelf = Set(plan.snapshot.speakers.filter(\.isYou).map(\.id))
        for (id, name) in plan.snapshot.speakerRenames
        where !markedSelf.contains(id) && SpeakerVoiceprintStore.isSomebodyElse(name, than: selfProfile) {
            selfIds.remove(id) // Corrected to somebody else.
        }
        for id in plan.autoSelf.ids {
            if plan.snapshot.speakerRenames[id] != nil || markedSelf.contains(id) || unknown.contains(id) {
                plan.autoSelf.remove(id) // The user decided.
            } else if !AmbientSelfPolicy.retains(embs[id], profile: selfProfile, evidence: evidence[id]) {
                Log.info("ambient: \(id) no longer sounds like your Voice ID")
                plan.autoSelf.remove(id)
                selfIds.remove(id)
                renames[id] = nil
            }
        }
        // Guessable: no name yet, or a name that is itself still a guess.
        let guessable = embs.filter { id, _ in
            !unknown.contains(id) && (renames[id] == nil || suggestions[id] != nil)
        }
        var voiceIdMerges: [(drop: String, keep: String)] = []
        if !guessable.isEmpty {
            // Names already confirmed on another speaker in this episode are claimed: a later slice
            // can never mint a second, independent confirmed "Raj".
            let presentIds = Set(doc.speakers.map(\.id))
            let confirmedHolders = renames.filter { id, _ in
                presentIds.contains(id) && guessable[id] == nil && suggestions[id] == nil && !unknown.contains(id)
            }
            let matches = SpeakerVoiceprintStore.matchDetailed(
                embeddings: guessable, against: enrolled, sensitivity: plan.sensitivity,
                allowDuplicateUnsureSuggestions: true,
                claimedNames: Set(confirmedHolders.values),
                ambientSelfEvidence: evidence)
            voiceIdMerges = Self.duplicateVoiceIdMerges(
                claimedDuplicates: matches.claimedDuplicates,
                confirmedHolders: confirmedHolders,
                embeddings: allEmbs,
                segments: doc.segments,
                speakingSeconds: speakingSeconds,
                selfIds: selfIds)
            // A repeated `?` guess naming someone already confirmed here (`Raj ?` at 75–83 % while
            // `Raj` is confirmed) is that same person split in two.
            var holders = confirmedHolders
            let selfNames = enrolled.filter { $0.isSelf == true }.map(\.name)
            if let selfName = selfNames.first {
                for id in selfIds where presentIds.contains(id) && holders[id] == nil && !unknown.contains(id) {
                    holders[id] = selfName
                }
            }
            voiceIdMerges += AmbientSpeakerCleanup.guessedDuplicateMerges(
                guesses: matches.unsure.filter { guessable[$0.key] != nil },
                confirmedHolders: holders,
                embeddings: allEmbs,
                segments: doc.segments,
                speakingSeconds: speakingSeconds,
                excluding: Set(voiceIdMerges.map(\.drop)),
                selfIds: selfIds)
            let confident = MeetingTranscriptDocument.applyMatches(
                matches,
                guessed: Set(guessable.keys),
                originalLabels: Dictionary(doc.speakers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a }),
                renames: &renames,
                suggestions: &suggestions)
            for spkId in confident {
                guard let name = renames[spkId] else { continue }
                if enrolled.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame && $0.isSelf == true }) {
                    selfIds.insert(spkId)
                    plan.autoSelf.insert(spkId)
                }
            }
        }
        plan.autoSelf.guesses = Set(suggestions.filter { _, guess in
            selfProfile.map { guess.assumedName.caseInsensitiveCompare($0.name) == .orderedSame } ?? false
        }.keys)
        // Two clusters both confirmed as You are one person (e.g. `SPEAKER_00` + `SPEAKER_32`).
        let alreadyDropped = Set(voiceIdMerges.map(\.drop))
        voiceIdMerges += AmbientSpeakerCleanup.duplicateSelfMerges(
            selfIds: selfIds.intersection(Set(doc.speakers.map(\.id))),
            embeddings: allEmbs,
            segments: doc.segments,
            speakingSeconds: speakingSeconds,
            excluding: alreadyDropped)
        let present = Set(doc.speakers.map(\.id))
        doc.speakerRenames = renames.filter { present.contains($0.key) }
        doc.speakerSuggestions = suggestions.filter { present.contains($0.key) && doc.speakerRenames[$0.key] != nil }
        doc.speakerMatchDecisions = Dictionary(
            uniqueKeysWithValues: unknown.filter(present.contains).map { ($0, SpeakerMatchDecision.unknown) })
        for i in doc.speakers.indices {
            if let r = doc.speakerRenames[doc.speakers[i].id] { doc.speakers[i].displayName = r }
            doc.speakers[i].isYou = selfIds.contains(doc.speakers[i].id)
        }
        for i in doc.segments.indices where !doc.segments[i].isPeerMuted {
            if let r = doc.speakerRenames[doc.segments[i].speakerId] { doc.segments[i].speakerLabel = r }
        }
        // Words only one of the speakers uses, spelled the way they say them.
        SpeakerAdaptationStore(root: storage.meetingsRoot).correct(&doc, enrolled: enrolled)
        if let prior { doc.preserveTurnCorrections(from: prior) }
        if plan.encryptWithVault || io.vaultDEK != nil || AmbientVault.isSessionEncrypted(in: dir) {
            // The voiceprints are in the transcript itself, so no `embeddings.json` beside it.
            io.lastEncryptedDoc = doc
            if let failure = resealIO(io, dir: dir, doc: doc) {
                return PersistResult(doc: doc, enrolled: enrolled, voiceIdMerges: [], sealFailure: failure)
            }
        } else {
            // A name the user gave follows its speaker through a merge, and so does the record of it.
            for keep in Set(plan.merges.map(\.keep)).sorted() {
                guard let name = plan.snapshot.speakerRenames[keep] else { continue }
                try? MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: keep, displayName: name), in: dir)
            }
            if (try? MeetingStore.saveTranscript(doc, in: dir)) != nil {
                io.holdsPreVaultTranscript = true
                io.lastEncryptedDoc = nil
            }
            if !embs.isEmpty { MeetingStore.saveSpeakerEmbeddings(embs, in: dir) }
        }
        if doc.status == .completed {
            MeetingSpeakerCollapseMigrator.stampFinalized(
                sessionId: doc.id,
                root: dir.deletingLastPathComponent())
        }
        return PersistResult(doc: doc, enrolled: enrolled, voiceIdMerges: voiceIdMerges, sealFailure: nil)
    }

    /// ioQueue: seals `doc` and whatever readable files the recorder has put in the folder, under
    /// the episode's key. Returns nil once nothing readable is left, or why it could not be done,
    /// after clearing up (`failClosedIO`). There is no readable fallback.
    private func resealIO(_ io: EpisodeIO, dir: URL, doc: MeetingTranscriptDocument?) -> String? {
        // The key is made here, so that it is not lost when the folder ends up sealed under it
        // and the call still fails (a readable file that would not go).
        let key = io.vaultDEK ?? (AmbientVault.isSessionEncrypted(in: dir) ? nil : SymmetricKey(size: .bits256))
        do {
            // Slides are caught in meetings alone (`MeetingCaptureSignal`), never in an episode. One that
            // cannot be placed is another recording's, and no reason to lose this one.
            io.vaultDEK = try AmbientVault.sealSession(
                in: dir, doc: doc, existingDEK: key, backend: vaultBackend, cannotOwnSlides: true)
            io.holdsPreVaultTranscript = false
            return nil
        } catch {
            if AmbientVault.isSessionEncrypted(in: dir) { io.vaultDEK = key }
            let code = AmbientVault.failureCode(error)
            Log.info("ambient: vault seal failed for \(dir.lastPathComponent) (code=\(code)); nothing was saved unencrypted")
            failClosedIO(io, dir: dir)
            let reason = "Ambient Vault could not encrypt it, so it was not saved (\(code))"
            workQueue.async { [self] in
                lastFinalizeError = reason
                publishSnapshotLocked()
            }
            return reason
        }
    }

    /// ioQueue: leaves nothing readable of an episode that could not be sealed. The words are
    /// still in RAM, so the next commit tries the whole transcript again.
    private func failClosedIO(_ io: EpisodeIO, dir: URL) {
        io.spool?.close()
        io.spool = nil
        if io.vaultDEK != nil || AmbientVault.isSessionEncrypted(in: dir) {
            // What was sealed before stays. No more audio: a new spool would begin with silence
            // and replace the sealed recording.
            AmbientVault.removeUnsealedArtifacts(in: dir)
            io.audioDisabled = true
        } else if io.holdsPreVaultTranscript {
            // Saved readable while the vault was off, like any older moment, and still the only
            // copy on disk. It is not the vault's to delete; nothing is added to it.
            io.audioDisabled = true
        } else {
            // Made for this episode, which has nothing on disk worth keeping. Made again next time.
            io.lock?.release()
            io.lock = nil
            io.materialized = false
            do { try SessionFolder.removeTree(at: dir) } catch {
                Log.info("ambient: could not remove an unsealed episode folder (code=\(AmbientVault.failureCode(error)))")
            }
        }
    }

    /// ioQueue: as an episode ends, makes the folder again if it was taken away because it could
    /// not be sealed: one last try, while the words are still in RAM.
    private func retryUnsealedFolderIO(_ io: EpisodeIO, plan: PersistPlan, token: UUID) {
        guard plan.encryptWithVault, !io.materialized, io.lastEncryptedDoc != nil, !isForgottenFromIO(token) else { return }
        _ = materializeIO(io, snapshot: plan.snapshot, title: plan.snapshot.title, dir: plan.dir)
    }

    /// ioQueue: makes the episode's folder and takes its lock, unless that is done already.
    private func materializeIO(_ io: EpisodeIO, snapshot: MeetingTranscriptDocument, title: String, dir: URL) -> Bool {
        guard !io.materialized else { return true }
        guard (try? MeetingStore.createSession(
            id: snapshot.id, title: title, captureMode: snapshot.captureMode,
            languageMode: snapshot.languageMode, root: storage.meetingsRoot)) != nil
        else { return false }
        // Held until the episode closes so retention / recovery never touch the live spool.
        io.lock = MeetingStore.acquireSessionLock(in: dir)
        io.materialized = true
        io.spool = AmbientEpisodeSpool(sessionDir: dir)
        return true
    }

    /// Ambient slices being finalized right now across every controller (any thread), so
    /// background SenseVoice / GPU work can wait instead of contending with the worker.
    private static let finalizingLock = NSLock()
    nonisolated(unsafe) private static var finalizingSlices = 0
    static var isFinalizingSliceNow: Bool {
        finalizingLock.lock()
        defer { finalizingLock.unlock() }
        return finalizingSlices > 0
    }
    private static func markSliceFinalizing(_ delta: Int) {
        finalizingLock.lock()
        finalizingSlices = max(0, finalizingSlices + delta)
        finalizingLock.unlock()
    }

    /// True when a slice came back from the worker mood-tagged (stamped by the worker, or
    /// carrying SenseVoice tags while mood tagging was on).
    static func sliceWasMoodTagged(_ sliceDoc: MeetingTranscriptDocument, emotionTagging: Bool) -> Bool {
        if (sliceDoc.moodScanVersion ?? 0) >= MeetingTranscriptDocument.currentMoodScanVersion { return true }
        return emotionTagging && sliceDoc.segments.contains { $0.parsedEmotion != nil }
    }

    /// The episode's mood-scan stamp never goes backwards across rewrites.
    static func mergedMoodScanVersion(prior: Int?, snapshot: Int?) -> Int? {
        switch (prior, snapshot) {
        case let (p?, s?): return max(p, s)
        case let (p?, nil): return p
        case let (nil, s?): return s
        case (nil, nil): return nil
        }
    }

    /// Slices that sat longer than this between sealing and commit get a diagnostic log line.
    static let sliceBacklogWarnSeconds: Double = 60

    /// The structured backlog warning for one committed slice, or nil when it was prompt.
    static func sliceBacklogWarning(
        sliceIndex: Int, waitedSeconds: Double, processingSeconds: Double, queueDepth: Int,
        workerRunning: Bool, workerSuspended: Bool, tier: AmbientResourceTier,
        thermal: ProcessInfo.ThermalState, dictating: Bool
    ) -> String? {
        let total = waitedSeconds + processingSeconds
        guard total > sliceBacklogWarnSeconds else { return nil }
        var reasons: [String] = []
        if tier == .deferred { reasons.append("deferred-tier") }
        if workerSuspended { reasons.append("worker-suspended") }
        if dictating { reasons.append("dictation") }
        switch thermal {
        case .serious: reasons.append("thermal-serious")
        case .critical: reasons.append("thermal-critical")
        default: break
        }
        if reasons.isEmpty { reasons.append(waitedSeconds >= processingSeconds ? "queue" : "slow-finalize") }
        let worker = workerSuspended ? "suspended" : (workerRunning ? "running" : "cold")
        return String(
            format: "ambient: slice backlog warning slice=%d waited=%.1fs finalize=%.1fs total=%.1fs queue=%d worker=%@ tier=%@ reason=%@",
            sliceIndex, waitedSeconds, processingSeconds, total, queueDepth, worker, tier.label,
            reasons.joined(separator: "+"))
    }

    /// Voice ID duplicate resolution: a speaker that matches a name some other speaker in the
    /// episode already holds (confirmed) is the same person split in two when they barely talk
    /// over each other (overlap `< 25 %` of the quieter one's time), or when their voices agree
    /// (`>= 0.52` cosine) with at most moderate overlap (`< 50 %`). Heavy simultaneous talk means
    /// two people, so those stay apart (the newcomer keeps only a `?` guess).
    static let voiceIdMergeMaxOverlapRatio: Double = 0.25
    static let voiceIdMergeCosine: Float = 0.52
    static let voiceIdMergeCosineMaxOverlapRatio: Double = 0.5

    static func duplicateVoiceIdMerges(
        claimedDuplicates: [String: String],
        confirmedHolders: [String: String],
        embeddings: [String: [Float]],
        segments: [MeetingSegment],
        speakingSeconds: [String: Double],
        selfIds: Set<String> = []
    ) -> [(drop: String, keep: String)] {
        var out: [(drop: String, keep: String)] = []
        var dropped: Set<String> = []
        for (dupId, name) in claimedDuplicates.sorted(by: { $0.key < $1.key }) {
            let holders = confirmedHolders
                .filter { $0.value.caseInsensitiveCompare(name) == .orderedSame && $0.key != dupId && !dropped.contains($0.key) }
                .map(\.key).sorted()
            guard let keep = holders.first else { continue }
            let overlap = speakerOverlapSeconds(dupId, keep, segments: segments)
            let quieter = max(0.5, min(speakingSeconds[dupId] ?? 0, speakingSeconds[keep] ?? 0))
            let ratio = overlap / quieter
            var cos: Float? = nil
            if let a = embeddings[dupId], let b = embeddings[keep], a.count == b.count {
                cos = SpeakerVoiceprintStore.cosine(SpeakerVoiceprintStore.normalize(a), SpeakerVoiceprintStore.normalize(b))
            }
            // Into you, two voices that can be compared must agree.
            let lowOverlap = ratio < voiceIdMergeMaxOverlapRatio && (cos == nil || !selfIds.contains(keep))
            let sameVoice = (cos ?? -1) >= voiceIdMergeCosine && ratio < voiceIdMergeCosineMaxOverlapRatio
            guard lowOverlap || sameVoice else { continue }
            out.append((dupId, keep))
            dropped.insert(dupId)
        }
        return out
    }

    /// Seconds two speakers' turns overlap in `segments`.
    static func speakerOverlapSeconds(_ a: String, _ b: String, segments: [MeetingSegment]) -> Double {
        let segsA = segments.filter { $0.speakerId == a }
        let segsB = segments.filter { $0.speakerId == b }
        var total = 0.0
        for x in segsA {
            for y in segsB {
                let d = min(x.end, y.end) - max(x.start, y.start)
                if d > 0 { total += d }
            }
        }
        return total
    }

    private func isForgottenFromIO(_ token: UUID) -> Bool {
        isForgotten(token)
    }

    /// ioQueue: materialize the folder (+ `recording.lock`), write the transcript, spool audio,
    /// refresh waveform / `audio.m4a`, enforce retention, and run room intelligence.
    private func performCommitIO(
        _ plan: CommitPlan, job: PendingSliceJob, transcriptionError: String? = nil
    ) -> SliceOutcome {
        let (plan, job) = workQueue.sync { withoutGhostWindowsLocked(plan, job) }
        let fm = FileManager.default
        let ep = plan.episode
        let io = ep.io
        guard !isForgottenFromIO(ep.token) else { return .forgotten }
        if let transcriptionError, !mutedPeerRegistry.activeMutedPeers().isEmpty {
            return .failed(transcriptionError)
        }
        guard materializeIO(io, snapshot: plan.persist.snapshot, title: plan.title, dir: plan.dir) else {
            return .failed("could not create session folder")
        }
        guard io.materialized, fm.fileExists(atPath: plan.dir.path) else { return .forgotten }

        // Photos a paired iPhone sent while this episode had no identifier (its first slice was
        // still being heard) were kept with Ambient and no session. They are this episode's.
        // Once per episode, on the commit that gave it its identifier, or the first one after
        // it whose folder could be made. Never for a vault-sealed episode: no Ambient photo is
        // taken while the vault is on, and none is tied to a sealed session here.
        // An episode sealed once is sealed to its end, though the vault be switched off meanwhile.
        let vaulted = plan.encryptWithVault || io.vaultDEK != nil
        if !vaulted, plan.isFirstMaterializedCommit || !io.mediaBackfilled {
            io.mediaBackfilled = true
            let span = plan.episodeCreatedAt.addingTimeInterval(-AmbientTimelineStore.photoSlackSeconds)
                ... Date().addingTimeInterval(10)
            if PhoneSyncMediaFiles.assignSessionId(
                plan.sessionId, toUnattachedAmbientIn: span, root: storage.mediaRoot, homeCovers: storage.homeCoversDir) > 0
            {
                let mediaCb = onMediaUpdated
                DispatchQueue.main.async { mediaCb?() }
            }
        }

        let persisted = persistMergedIO(plan.persist, io: io)
        // Before any audio is spooled: that is only ever kept beside a transcript that was sealed.
        if let failure = persisted.sealFailure { return .failed(failure) }
        let (doc, enrolled) = (persisted.doc, persisted.enrolled)
        io.pendingVoiceIdMerges = persisted.voiceIdMerges
        spoolSliceIO(io, slice: job.slice, dir: plan.dir)
        if vaulted, let failure = resealIO(io, dir: plan.dir, doc: nil) { return .failed(failure) }
        MeetingRetentionManager.enforcePolicy(
            budgetBytes: plan.budgetBytes, maxAudioAgeDays: plan.maxAudioDays,
            root: storage.meetingsRoot, activeSessionId: plan.sessionId)

        if let transcriptionError {
            guard !io.audioDisabled, let spool = io.spool, spool.totalFrames > 0 else {
                return .failed(transcriptionError)
            }
            let cb = onEpisodeUpdated
            DispatchQueue.main.async { cb?(plan.sessionId) }
            return .audioOnly(sessionId: plan.sessionId, reason: transcriptionError)
        }

        let selfAliases = Set(
            enrolled.filter { $0.isSelf == true }
                .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let token = ep.token
        if plan.roomAlerts, !isForgotten(token) {
            let targetNames = Array(selfAliases) + plan.extraAlertNames
            let before = roomAwareness.nameCalloutCounters
            let nameAlerts = roomAwareness.nameCalls(
                in: doc, targetNames: targetNames,
                otherNames: Set(enrolled.filter { $0.isSelf != true }.map(\.name)),
                since: job.slice.episodeRelativeStartSeconds)
            if !nameAlerts.isEmpty {
                let sid = plan.sessionId
                workQueue.async { [self] in
                    // Re-checked on workQueue: a Forget may have landed since the commit began.
                    guard !isForgotten(token) else { return }
                    for alert in nameAlerts { emitAlertLocked(alert, sessionId: sid) }
                }
            }
            let counters = roomAwareness.nameCalloutCounters
            if counters != before { Log.info("ambient: name calls \(counters.summary)") }
        }
        if plan.extractOpenLoops, !vaulted {
            let updatedLoops = AmbientOpenLoopStore.ingestCommitments(
                from: doc, youAliases: selfAliases, in: storage.loopsURL)
            let loopsCb = onOpenLoopsUpdated
            let docCb = onOpenLoopsDocumentIngested
            DispatchQueue.main.async {
                loopsCb?(updatedLoops)
                docCb?(doc)
            }
        }
        if plan.agentContext, !vaulted {
            // `agentContext` is never set for a vault-sealed episode, so these are never sealed.
            AmbientAgentContextBridge.updateRecentContext(
                from: doc, photos: syncedPhotosIO(sessionId: plan.sessionId, since: plan.episodeCreatedAt),
                to: storage.agentContextURL, shouldWrite: { [self] in !isForgotten(token) })
        }
        let cb = onEpisodeUpdated
        let sid = plan.sessionId
        let titleCb = plan.requestEarlyTitle && !vaulted && !isForgotten(token) ? onEpisodeEarlyTitle : nil
        DispatchQueue.main.async {
            cb?(sid)
            titleCb?(doc)
        }
        return .committed(sessionId: plan.sessionId)
    }

    /// ioQueue: the photos a paired iPhone sent for one open, unsealed episode, oldest first.
    private func syncedPhotosIO(sessionId: String, since start: Date) -> [AmbientSyncedPhoto] {
        let span = start.addingTimeInterval(-AmbientTimelineStore.photoSlackSeconds)...Date().addingTimeInterval(10)
        return AmbientTimelineStore.loadSyncedPhotos(
            root: storage.mediaRoot, meetingsRoot: storage.meetingsRoot, ambientVaultLocked: false, within: span
        ).filter { $0.sessionId == sessionId }.sorted { $0.capturedAt < $1.capturedAt }
    }

    /// A photo from a paired iPhone was kept, replaced by a newer version, or taken back:
    /// `recent.md` does not go on telling of it as it was.
    ///
    /// - It is the open episode's (or no episode's), and that episode may be written from (Agent
    ///   Context on, not muted, not sealed, not standing aside): the file is written again from
    ///   the folder as it is now, or removed when nothing of the episode is left to tell.
    /// - Otherwise (its episode has closed, another is open, or nothing may be written now) and
    ///   the photo is gone: the file is removed if it was written for that photo's session and
    ///   tells of a photo. One that is still kept is only missing from the file, which stays.
    ///
    /// Asked here, not of a copy of the episode taken elsewhere: the write is refused under the
    /// bridge's lock once the episode has been forgotten, exactly as a commit's is, and while
    /// the app says the Ambient Vault is on (`AmbientAgentContextBridge.setAmbientVaultOn`).
    func refreshAgentContextForSyncedMedia(_ record: PhoneSyncMediaRecord) {
        let root = storage.mediaRoot
        refreshAgentContext(photosOf: record.ambientSession, stillKept: { PhoneSyncMediaFiles.isKept(record, in: root) })
    }

    /// Photos kept with the Ambient moment `sessionId` are gone (their meeting was deleted).
    func refreshAgentContextForRemovedMedia(ofSession sessionId: String) {
        refreshAgentContext(photosOf: sessionId, stillKept: { false })
    }

    private func refreshAgentContext(photosOf sessionId: String?, stillKept: @escaping @Sendable () -> Bool) {
        workQueue.async { [self] in
            let sealed = vaultRequired
            if isEnabled, config.ambientAgentContext, !privacyMuted, !sealed, !pausedForManualMeeting,
               let ep = activeEpisode, !isForgotten(ep.token), let doc = buildSnapshotLocked(ep),
               sessionId == nil || sessionId == doc.id
            {
                let token = ep.token
                let start = ep.createdAt
                ioQueue.async { [self] in
                    guard !isForgotten(token) else { return }
                    AmbientAgentContextBridge.updateRecentContext(
                        from: doc, photos: syncedPhotosIO(sessionId: doc.id, since: start),
                        to: storage.agentContextURL, shouldWrite: { [self] in !self.isForgotten(token) })
                }
                return
            }
            // A photo with no moment is in no `recent.md`.
            guard let sessionId else { return }
            // Behind the commits already waiting, so one of them cannot write the photo back.
            let url = storage.agentContextURL
            ioQueue.async {
                guard !stillKept() else { return }
                AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: sessionId, at: url)
            }
        }
    }

    /// ioQueue: append one slice to the cumulative spool (padding silence, skipping the overlap),
    /// refresh `waveform.json`, and rebuild `audio.m4a` (every commit up to 15 min of audio, then
    /// at most every 5 min; always at close).
    private func spoolSliceIO(_ io: EpisodeIO, slice: SealedAudioSlice, dir: URL) {
        guard let spool = io.spool, !io.audioDisabled, !slice.primarySamples.isEmpty else { return }
        if let free = AmbientEpisodeSpool.availableCapacity(at: dir), free < AmbientEpisodeSpool.minimumFreeBytes {
            io.audioDisabled = true
            Log.info("ambient: < 1 GB free; keeping transcript only for \(dir.lastPathComponent)")
            return
        }
        if !io.gainLocked {
            io.gain = MeetingBleedGate.normalizeQuietMicIfNeeded(slice.primarySamples).gain
            // One gain per episode, fixed by the first slice with enough speech to judge it.
            if slice.confirmedSpeechSeconds >= 10 { io.gainLocked = true }
        }
        do {
            try spool.append(
                primary: slice.primarySamples,
                secondary: slice.secondaryMicSamples,
                startSample: slice.episodeRelativeStartSample,
                overlapPrefixSamples: slice.resolvedOverlapPrefixSamples)
        } catch {
            io.audioDisabled = true
            Log.info("ambient: audio spool failed (\(error.localizedDescription)); keeping transcript only")
            return
        }
        if let wf = spool.waveformCache() { WaveformCache.save(wf, in: dir) }
        let now = Date()
        let due = spool.durationSeconds <= 15 * 60 || io.lastAACAt.map { now.timeIntervalSince($0) >= 300 } ?? true
        if due, MeetingStorageTier.writeCompactAAC(
            streamingFromWAVChunksIn: spool.micDirectory,
            mixingWith: spool.hasSystemChannel ? spool.sysDirectory : nil,
            to: dir.appendingPathComponent("audio.m4a"),
            gain: io.gain)
        {
            io.lastAACAt = now
        }
    }

    /// ioQueue: closes the spool, releases `recording.lock`, and wipes any in-RAM episode DEK.
    private func releaseEpisodeIO(_ ep: EpisodeState) {
        let io = ep.io
        io.spool?.close()
        io.vaultDEK = nil
        io.lastEncryptedDoc = nil
        io.lock?.release()
        io.lock = nil
    }

    // MARK: - Episode close

    /// Marks the open episode closed; it finalizes once its last slice has committed.
    private func closeActiveEpisodeLocked() {
        guard let ep = activeEpisode else {
            activeEpisodeIndex = nil
            return
        }
        ep.closed = true
        ep.closedAt = Date()
        activeEpisode = nil
        activeEpisodeIndex = nil
        screenCollector.clear()
        finalizeEpisodeIfDrained(ep.token)
    }

    /// Fires only when the episode is closed AND has no queued / in-flight slices: retroactively
    /// consolidates speakers, rebuilds the transcript (preserving renames / Saved / promote),
    /// re-saves embeddings, builds the final `audio.m4a`, deletes the spool, releases the lock,
    /// and fires the title / `ambient.episode_finalized` callback.
    private func finalizeEpisodeIfDrained(_ token: UUID) {
        guard let ep = episodes[token], ep.closed, ep.pendingJobs == 0 else { return }
        if ep.globalPass == .notStarted { startGlobalPassLocked(ep) }
        guard ep.globalPass == .done else { return } // Asked again once it is back.
        episodes.removeValue(forKey: token)
        guard ep.sessionId != nil, ep.dir != nil, !isForgotten(token) else {
            ioQueue.async { [self] in releaseEpisodeIO(ep) }
            return
        }
        let merges = consolidateForCloseLocked(ep)
        guard let plan = persistPlanLocked(ep, merges: merges), let sid = ep.sessionId else {
            ioQueue.async { [self] in releaseEpisodeIO(ep) }
            return
        }
        let budget = Int64(max(0.5, config.meetingStorageBudgetGB) * 1024 * 1024 * 1024)
        let maxDays: Int? = config.meetingAudioRetentionDays > 0 ? config.meetingAudioRetentionDays : nil
        let titleCb = onEpisodeClosedForTitle
        let updatedCb = onEpisodeUpdated
        let root = storage.meetingsRoot
        let heard = speakerObservationsLocked(ep)
        ioQueue.async { [self] in
            let io = ep.io
            retryUnsealedFolderIO(io, plan: plan, token: token)
            guard io.materialized, FileManager.default.fileExists(atPath: plan.dir.path),
                  !isForgottenFromIO(token)
            else {
                releaseEpisodeIO(ep)
                return
            }
            var persisted = persistMergedIO(plan, io: io)
            // Same You / `?`-guess duplicate cleanup as live commits, applied before the final write.
            if !persisted.voiceIdMerges.isEmpty {
                let pending = persisted.voiceIdMerges
                if let followUp = workQueue.sync(execute: { applyVoiceIdMergesLocked(to: ep, merges: pending) }) {
                    persisted = persistMergedIO(followUp, io: io)
                }
            }
            let doc = persisted.doc
            let vaulted = plan.encryptWithVault || io.vaultDEK != nil
            io.spool?.close()
            let waveform = io.spool?.waveformCache()
            if io.spool != nil {
                AmbientEpisodeArchiver.archiveSpool(in: plan.dir, gain: io.gain, waveform: waveform)
            }
            var sealFailure = persisted.sealFailure
            if vaulted, sealFailure == nil {
                sealFailure = resealIO(io, dir: plan.dir, doc: doc)
                // The archiver keeps the WAV chunks when it finds no readable transcript, which a
                // sealed episode never has.
                if sealFailure == nil { AmbientVault.removeSpool(in: plan.dir) }
            }
            releaseEpisodeIO(ep)
            // What an encrypted episode was about stays inside it.
            if !vaulted, !isForgottenFromIO(token) {
                SpeakerAdaptationStore(root: root).learn(
                    from: doc, heard: heard, userNamed: plan.userNamed, enrolled: persisted.enrolled)
            }
            MeetingRetentionManager.enforcePolicy(budgetBytes: budget, maxAudioAgeDays: maxDays, root: root)
            let notes = vaulted ? "" : MeetingStore.loadNotes(in: plan.dir)
            let seal = sealFailure != nil ? " [vault seal failed]" : (vaulted ? " [vault-encrypted]" : "")
            Log.info("ambient: episode \(sid) closed (\(MeetingFormatting.clock(doc.metrics.durationSeconds)))\(seal)")
            DispatchQueue.main.async {
                if !vaulted { titleCb?(doc, notes) }
                updatedCb?(sid)
            }
        }
    }

    /// workQueue: has the whole episode diarized in one piece before it is finished, when there is
    /// more than one speaker to put together and its audio is there to be read. Everything about
    /// it is optional: without an answer the episode closes on what the slices said.
    private func startGlobalPassLocked(_ ep: EpisodeState) {
        let speakers = Set(ep.stitcher.committedSegments.lazy.filter { !$0.isPeerMuted }.map(\.speakerId))
        guard hardwareEnabled || episodeDiarizerOverride != nil, let dir = ep.dir, !isForgotten(ep.token),
              !vaultRequired, speakers.count > 1, ep.durationSeconds >= AmbientEpisodeDiarizer.minEpisodeSeconds
        else {
            ep.globalPass = .done
            return
        }
        ep.globalPass = .running
        globalPassesInFlight += 1
        let queue = finalizeQueueOverride ?? DispatchQueue.global(qos: AmbientCadence.forTier(currentTier).qos)
        queue.async { [self] in
            // The last chunk has its length written when it is closed. Nothing more is coming.
            ioQueue.sync { ep.io.spool?.close() }
            Self.markSliceFinalizing(1)
            let result: AmbientEpisodeDiarization?
            if let episodeDiarizerOverride {
                result = episodeDiarizerOverride(dir)
            } else {
                result = sendToAmbientWorker(AmbientFinalizeWorker.Request(
                    sessionDir: dir.path, sliceIndex: -1, startSeconds: 0, endSeconds: ep.durationSeconds,
                    overlapPrefixSeconds: 0, micPath: "", sysPath: nil, isDualChannel: false, wholeEpisode: true
                ))?.episode
            }
            Self.markSliceFinalizing(-1)
            workQueue.async { [self] in
                globalPassesInFlight -= 1
                ep.globalPass = .done
                // Forgotten or taken by a quit meanwhile: there is nothing left to finish.
                if let result, episodes[ep.token] != nil { applyGlobalPassLocked(ep, result) }
                finalizeEpisodeIfDrained(ep.token)
                finishDrainIfStoppedLocked()
                publishSnapshotLocked()
            }
        }
    }

    /// workQueue: joins the speakers the whole-episode pass heard as one, under the same rules as
    /// any other consolidation. What it merges is written with the close.
    private func applyGlobalPassLocked(_ ep: EpisodeState, _ result: AmbientEpisodeDiarization) {
        let profile = SpeakerVoiceprintStore.selfEntry(in: resolveEnrolledVoiceprints())
        var carried = ep.stitcher.mergeLog.count
        let before = carried
        ep.closeMergesFrom = before
        let voices = ep.stitcher.canonical.compactMapValues(\.centroid)
        for (drop, keep) in AmbientEpisodeDiarizer.merges(
            segments: ep.stitcher.committedSegments, voices: voices, diarization: result)
        {
            carryMergesLocked(ep, from: &carried)
            guard mayConsolidateLocked(drop, keep, in: ep, profile: profile) else { continue }
            ep.stitcher.mergeSpeaker(drop: drop, into: keep)
        }
        carryMergesLocked(ep, from: &carried)
        let merges = ep.stitcher.mergeLog.count - before
        ep.diarizationSeconds += result.processingSeconds
        ep.globalPassResult = .init(
            windows: result.windows, clusters: result.clusters.count, merges: merges, seconds: result.processingSeconds,
            denoise: result.denoise)
        Log.info("ambient: whole-episode diarization heard \(result.clusters.count) voice(s) and joined \(merges) speaker(s)")
    }

    /// workQueue: what was measured about each speaker's voice, under the ids they ended up with.
    private func speakerObservationsLocked(_ ep: EpisodeState) -> SpeakerAdaptationStore.Heard {
        var fillers: [String: [String: Int]] = [:]
        for (id, counts) in ep.fillers {
            fillers[currentIds([id], in: ep).first ?? id, default: [:]].merge(counts, uniquingKeysWith: +)
        }
        return SpeakerAdaptationStore.Heard(
            turnLevels: ep.turnLevels, fillers: fillers, farField: ep.presence.farField)
    }

    /// workQueue: episode-close speaker consolidation (retroactive merges + `< 4 s` orphan folds),
    /// carrying renames / You / unknown decisions onto the surviving speaker. Returns the merges.
    private func consolidateForCloseLocked(_ ep: EpisodeState) -> [(drop: String, keep: String)] {
        // The whole-episode pass may have merged some already, and no write has said so yet.
        let before = ep.closeMergesFrom ?? ep.stitcher.mergeLog.count
        let profile = SpeakerVoiceprintStore.selfEntry(in: resolveEnrolledVoiceprints())
        var carried = ep.stitcher.mergeLog.count
        func mayFold(_ a: String, _ b: String) -> Bool {
            carryMergesLocked(ep, from: &carried)
            return mayConsolidateLocked(a, b, in: ep, profile: profile)
        }
        ep.stitcher.retroactiveConsolidate(canMerge: mayFold)
        carryMergesLocked(ep, from: &carried)
        // `< 4 s` embedding-less orphans fold into their unambiguous neighbor within 5 s.
        ep.stitcher.foldShortEmbeddinglessOrphans(
            protectedIds: Set(ep.speakerRenames.keys).union(ep.unknownSpeakerIds).union(ep.selfSpeakerIds),
            canFold: mayFold)
        carryMergesLocked(ep, from: &carried)
        // Fragments that sound like somebody join them for good. The rest stay `Unknown`.
        ep.stitcher.foldQuarantinedVoices(diarizationContextLocked(ep), canFold: mayFold)
        carryMergesLocked(ep, from: &carried)
        let merges = Array(ep.stitcher.mergeLog[before...])
        return merges
    }

    /// workQueue (app quit): closes every episode that can no longer drain (the worker was just
    /// terminated) so an update restart never leaves a locked, half-finished episode behind.
    /// Returns what `ioQueue` must persist and release; the spool is left for the next launch's
    /// crash sweep to archive (AAC encoding is too slow for quit).
    private func takeEpisodesForShutdownLocked() -> [(ep: EpisodeState, plan: PersistPlan?)] {
        if let ep = activeEpisode {
            ep.closed = true
            ep.closedAt = Date()
            activeEpisode = nil
            activeEpisodeIndex = nil
        }
        var out: [(ep: EpisodeState, plan: PersistPlan?)] = []
        for (token, ep) in episodes.sorted(by: { $0.value.createdAt < $1.value.createdAt }) {
            episodes.removeValue(forKey: token)
            guard ep.sessionId != nil, ep.dir != nil, !isForgotten(token) else {
                out.append((ep, nil))
                continue
            }
            let merges = consolidateForCloseLocked(ep)
            out.append((ep, persistPlanLocked(ep, merges: merges)))
        }
        return out
    }

    /// Max time quit waits for the final episode writes before letting the app exit.
    static let shutdownFlushTimeoutSeconds: Double = 2.0

    // MARK: - Warm-TTL Out-of-Process Worker Client

    /// Guards worker process state (short holds only — never across pipe I/O).
    private let workerLock = NSLock()
    /// Serializes requests: the worker answers one line per request, in order.
    private let requestLock = NSLock()

    private enum WorkerExchange {
        case response(AmbientFinalizeWorker.Response)
        case undecodable
        case broken(String)
    }

    /// Sends one slice; if the worker dies mid-request (crash / OOM / idle exit race), relaunches
    /// it and retries the slice once. A deliberate kill (Forget, quit) is never retried.
    private func sendToAmbientWorker(_ request: AmbientFinalizeWorker.Request) -> AmbientFinalizeWorker.Response? {
        requestLock.lock()
        defer { requestLock.unlock() }
        let activityToken = ResourceUsageMonitor.shared.beginActivity(.ambient)
        defer { ResourceUsageMonitor.shared.endActivity(activityToken, capturePeak: true) }
        guard var data = try? JSONEncoder().encode(request) else { return nil }
        data.append(0x0A)
        for attempt in 0..<2 {
            guard let channel = acquireWorkerChannel() else { return nil }
            switch exchange(data, stdin: channel.stdin, stdout: channel.stdout) {
            case .response(let resp):
                return resp
            case .undecodable:
                return nil
            case .broken(let reason):
                workerLock.lock()
                let killedOnPurpose = workerGeneration != channel.generation
                workerLock.unlock()
                if killedOnPurpose { return nil }
                terminateWorker(reason: reason, expectedGeneration: channel.generation)
                if attempt == 0 {
                    Log.info("ambient: finalizer worker \(reason) mid-slice; relaunching and retrying slice \(request.sliceIndex) once")
                }
            }
        }
        return nil
    }

    private func acquireWorkerChannel() -> (generation: Int, stdin: FileHandle, stdout: FileHandle)? {
        workerLock.lock()
        defer { workerLock.unlock() }
        if workerProcess == nil || workerProcess?.isRunning == false {
            if workerProcess != nil { clearWorkerStateLocked() }
            guard launchWorkerLocked() else { return nil }
        }
        guard let stdin = workerStdin, let stdout = workerStdout else { return nil }
        return (workerGeneration, stdin, stdout)
    }

    private func exchange(_ data: Data, stdin: FileHandle, stdout: FileHandle) -> WorkerExchange {
        do {
            try stdin.write(contentsOf: data)
        } catch {
            return .broken("write-failed")
        }
        let fd = stdout.fileDescriptor
        var lineData = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                return .broken("eof")
            }
            if n == 0 { return .broken("eof") }
            if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                lineData.append(contentsOf: buf[0..<nl])
                break
            }
            lineData.append(contentsOf: buf[0..<n])
            if lineData.count > 16 * 1024 * 1024 { return .broken("oversize") }
        }
        guard let resp = try? JSONDecoder().decode(AmbientFinalizeWorker.Response.self, from: lineData) else {
            return .undecodable
        }
        return .response(resp)
    }

    /// Caller holds `workerLock`.
    private func launchWorkerLocked() -> Bool {
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["ambient-finalize", "--idle-ttl", "\(Int(workerIdleTTLSeconds))"]
        proc.qualityOfService = workerQoS
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        PipeDrain.install(on: errPipe.fileHandleForReading)
        do {
            try proc.run()
            workerProcess = proc
            workerStdin = inPipe.fileHandleForWriting
            workerStdout = outPipe.fileHandleForReading
            workerStderr = errPipe.fileHandleForReading
            workerSuspended = false
            if isDictationOrTTSActive { suspendWorkerLocked() }
            return true
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            return false
        }
    }

    /// Caller holds `workerLock`. Forgets the process without signalling it.
    private func clearWorkerStateLocked() {
        suspendWatchdog?.cancel()
        suspendWatchdog = nil
        workerSuspended = false
        try? workerStdin?.close()
        workerStdin = nil
        PipeDrain.detach(workerStdout)
        workerStdout = nil
        PipeDrain.detach(workerStderr)
        workerStderr = nil
        workerProcess = nil
        workerGeneration += 1
    }

    /// `workQueue` callers (Forget, drained, quit). Thread-safe.
    private func terminateWorkerLocked(reason: String) {
        terminateWorker(reason: reason, expectedGeneration: nil)
    }

    private func terminateWorker(reason: String, expectedGeneration: Int?) {
        workerLock.lock()
        if let expectedGeneration, expectedGeneration != workerGeneration {
            workerLock.unlock()
            return
        }
        let proc = workerProcess
        let wasSuspended = workerSuspended
        clearWorkerStateLocked()
        workerLock.unlock()
        onWorkerTerminated?(reason)
        if let proc {
            Log.info("ambient: finalizer worker stopped (\(reason))")
            if proc.isRunning {
                // A stopped process can't act on SIGTERM until it is continued.
                if wasSuspended { kill(proc.processIdentifier, SIGCONT) }
                proc.terminate()
            }
        }
    }

    private func suspendWorkerForDictation() {
        workerLock.lock()
        suspendWorkerLocked()
        workerLock.unlock()
    }

    /// Caller holds `workerLock`.
    private func suspendWorkerLocked() {
        guard let proc = workerProcess, proc.isRunning, !workerSuspended else { return }
        guard kill(proc.processIdentifier, SIGSTOP) == 0 else { return }
        workerSuspended = true
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + Self.workerSuspendWatchdogSeconds)
        timer.setEventHandler { [weak self] in
            self?.resumeWorker(reason: "watchdog")
        }
        suspendWatchdog?.cancel()
        suspendWatchdog = timer
        timer.resume()
    }

    private func resumeWorker(reason: String) {
        workerLock.lock()
        defer { workerLock.unlock() }
        suspendWatchdog?.cancel()
        suspendWatchdog = nil
        guard workerSuspended else { return }
        workerSuspended = false
        if let proc = workerProcess, proc.isRunning {
            kill(proc.processIdentifier, SIGCONT)
            if reason == "watchdog" {
                Log.info("ambient: resumed finalizer worker after \(Int(Self.workerSuspendWatchdogSeconds)) s suspend watchdog")
            }
        }
    }

    /// Test seam: whether the worker is currently `SIGSTOP`ped for dictation.
    var isWorkerSuspendedForTesting: Bool {
        workerLock.lock(); defer { workerLock.unlock() }
        return workerSuspended
    }

    private func publishSnapshotLocked() {
        let phase: Phase
        let reason: String
        let remaining = inFlightSlicesCount
        if !isEnabled {
            if remaining > 0 {
                phase = .finalizing(remainingSlices: remaining)
                reason = "Mic off · transcribing what was already heard"
            } else {
                phase = .off
                reason = "Off"
            }
        } else if isSleeping {
            phase = .sleeping
            reason = "Mac is sleeping"
        } else if privacyMuted {
            phase = .privacyMuted(until: privacyMuteUntil)
            reason = "Microphone stopped"
        } else if pausedForManualMeeting {
            phase = .pausedForManualMeeting
            reason = "Paused while manual meeting is recording"
        } else if ghostHeld {
            phase = .pausedGhostNearby
            reason = "Microphone stopped"
        } else if case .pauseToProtectBluetooth(let r) = currentRoute {
            phase = .pausedClamshell
            reason = r
        } else if stateMachine.state == .active, let sid = activeEpisode?.sessionId ?? activeEpisode?.token.uuidString {
            phase = .capturingEpisode(sessionId: sid)
            if case .capture(_, let r) = currentRoute { reason = r } else { reason = "Capturing" }
        } else {
            phase = .idleListening
            if case .capture(_, let r) = currentRoute { reason = r } else { reason = "Listening quietly" }
        }

        let snap = Snapshot(
            isEnabled: isEnabled,
            phase: phase,
            routeReason: reason,
            activeEpisodeId: activeEpisode?.sessionId,
            activeEpisodeStartedAt: activeEpisode?.createdAt,
            isDeferredByThermalOrBattery: shouldDeferFinalization(),
            pendingSlicesCount: remaining,
            privacyMuteUntil: privacyMuteUntil,
            isPrivacyMuted: privacyMuted,
            capturingStartedAt: stateMachine.state == .active ? capturingStartedAt : nil,
            lastSealedSessionId: lastSealedSessionId,
            lastSealedAt: lastSealedAt,
            lastFinalizeError: lastFinalizeError,
            resourceTier: currentTier,
            activeMutedPeerNames: mutedPeerRegistry.activeMutedPeerNames(),
            activeMutedPeers: mutedPeerRegistry.activeMutedPeerSummaries()
        )
        guard snap != lastPublished else { return }
        lastPublished = snap
        snapshotLock.lock()
        currentSnapshot = snap
        snapshotLock.unlock()
        let cb = onSnapshotChange
        DispatchQueue.main.async { cb?(snap) }
    }
}

/// Hysteresis in front of the demand-gated system audio tap: another app's output must be seen
/// on two consecutive checks spanning at least `sustainSeconds` before a tap opens, so a chime or
/// a one-second UI sound no longer costs an ~8 s tap open/close cycle.
struct SystemTapDemandGate: Equatable {
    static let sustainSeconds: Double = 1.5

    private(set) var firstActiveAt: Date?

    /// Records one check; true when output has been continuously active long enough to open.
    mutating func observe(outputActive: Bool, now: Date, sustainSeconds: Double = SystemTapDemandGate.sustainSeconds) -> Bool {
        guard outputActive else {
            firstActiveAt = nil
            return false
        }
        guard let first = firstActiveAt else {
            firstActiveAt = now
            return false
        }
        return now.timeIntervalSince(first) >= sustainSeconds
    }

    mutating func reset() {
        firstActiveAt = nil
    }
}

// MARK: - Live level (for a deck's meters)

/// The loudness of the newest chunk of microphone audio, kept as one number. Written on the
/// controller's queue as audio is drained, read from the main thread by a meter. It holds no
/// audio: only how loud the room was a moment ago.
final class AmbientLevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var level: Float = 0
    private var notedAt: TimeInterval = 0
    /// A level older than this is silence: the microphone gate has closed.
    static let staleAfter: TimeInterval = 0.6

    /// Root mean square of `chunk`, scaled as the dictation meter scales it, in `0...1`.
    static func level(of chunk: [Float]) -> Float {
        guard !chunk.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in chunk { sum += sample * sample }
        let rms = (sum / Float(chunk.count)).squareRoot()
        return rms.isFinite ? min(1, max(0, rms * 8)) : 0
    }

    /// With `voice`, this person's ordinary speech reads near the middle however quiet it is.
    func note(
        _ chunk: [Float], voice: PersonalVoiceFloorTracker? = nil, noiseRMS: Float = 0,
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        var next = Self.level(of: chunk)
        if let voice, next < 1 {
            next = voice.meterLevel(rms: next / PersonalVoiceFloorTracker.meterScale, noiseRMS: noiseRMS)
        }
        lock.lock()
        // Rises at once, falls gently, so a meter does not flicker between syllables.
        level = max(next, level * 0.7)
        notedAt = now
        lock.unlock()
    }

    func current(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Float {
        lock.lock()
        defer { lock.unlock() }
        return now - notedAt > Self.staleAfter ? 0 : level
    }
}
