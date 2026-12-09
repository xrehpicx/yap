import AppKit
import CoreAudio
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
        case pausedClamshell
        case pausedForManualMeeting
        case sleeping
        /// Ambient was switched off (mic already closed) but sealed slices are still transcribing.
        case finalizing(remainingSlices: Int)

        var isEffectivelyIdleForUpdate: Bool {
            switch self {
            case .off, .idleListening, .privacyMuted, .pausedClamshell, .sleeping: return true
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
            case .pausedClamshell: return "Paused (clamshell Bluetooth protection)"
            case .pausedForManualMeeting: return "Paused during meeting"
            case .sleeping: return "Sleeping"
            case .finalizing(let n):
                return n == 1 ? "Finalizing last clip…" : "Finalizing \(n) clips…"
            }
        }
    }

    /// Result of finalizing one sealed slice (surfaced in logs and `Snapshot` diagnostics).
    enum SliceOutcome: Equatable, Sendable {
        case committed(sessionId: String)
        case discarded(words: Int)
        case failed(String)
        case forgotten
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

        var isCapturing: Bool {
            if case .capturingEpisode = phase { return true }
            return false
        }

        /// True while any sealed slice is still being transcribed, whatever the mic state.
        var isFinalizing: Bool { pendingSlicesCount > 0 }

        /// Ambient is on, or still finishing work after being switched off.
        var isRunningOrFinalizing: Bool { isEnabled || isFinalizing }
    }

    private let workQueue = DispatchQueue(label: "yap.ambient.controller", qos: .utility)
    private let router = AmbientAudioRouter()
    private let micRing = SPSCFloatRingBuffer(minCapacity: 16_000 * 16)
    private let sysRing = SPSCFloatRingBuffer(minCapacity: 16_000 * 16)
    private let micResampler = StreamingResampler(targetSampleRate: 16_000)
    private let sysResampler = StreamingResampler(targetSampleRate: 16_000)

    private var micCapture: MeetingMicCapture?
    private var tapCaptureStorage: AnyObject?
    private var drainTimer: DispatchSourceTimer?
    private var snoozeTimer: DispatchSourceTimer?

    private let gateMic = TwoStageSpeechGate()
    private let gateSys = TwoStageSpeechGate()
    private var sileroManager: VadManager?
    private var sileroLoading = false
    private var stateMachine = AmbientSliceStateMachine(config: .default, isDualChannel: false)

    private var config = Config()
    private var isEnabled = false
    private var privacyMuted = false
    private var privacyMuteUntil: Date?
    private var pausedForManualMeeting = false
    private var isSleeping = false
    private var currentRoute: AmbientAudioRouter.RouteDecision = .unavailable(reason: "")
    private var sysSilentSeconds: Double = 0

    private struct PendingSliceJob {
        let episodeToken: UUID
        let episodeCreatedAt: Date
        let captureMode: MeetingCaptureMode
        let slice: SealedAudioSlice
        let isEpisodeStart: Bool
        /// Set by "Pin last 2m": the committed session is protected from LRU audio eviction.
        var pinOnCommit: Bool = false
    }

    // Open episode tracking (lazily materialized on disk only after a slice produces >= 2 words)
    private var activeEpisodeIndex: Int?
    private var activeEpisodeToken: UUID?
    private var activeEpisodeSessionId: String?
    private var activeEpisodeDir: URL?
    private var activeEpisodeCreatedAt: Date?
    private var activeEpisodeStitcher: CrossSliceSpeakerStitcher?
    private var activeEpisodeMicSamplesCount: Int = 0
    private var episodeMaterializedSessions: [UUID: (id: String, dir: URL, createdAt: Date, stitcher: CrossSliceSpeakerStitcher)] = [:]
    private var forgottenEpisodeTokens: Set<UUID> = []
    private var recentAmbientEpisodeIds: [(id: String, createdAt: Date)] = []

    // Out-of-process warm-TTL off-ANE worker
    private var workerProcess: Process?
    private var workerStdin: FileHandle?
    private var workerStdout: FileHandle?
    private var pendingFinalizeSlices: [PendingSliceJob] = []
    private var isDrainingFinalizeQueue = false
    private var scratchDrain: [Float] = []
    private var scratchMic16: [Float] = []
    private var scratchSys16: [Float] = []
    private var tapCheckTicks: Int = 0
    private var lastPublished = Snapshot()
    private let roomAwareness = AmbientRoomAwareness()
    private var capturingStartedAt: Date?
    private var lastSealedSessionId: String?
    private var lastSealedAt: Date?
    private var lastFinalizeError: String?
    /// False in unit tests: never touches the router, mic, or system tap.
    private let hardwareEnabled: Bool
    /// Where heavy slice finalization runs (`.background` in the app so it never competes with dictation).
    private let finalizeQueue: DispatchQueue

    /// Test seam: replaces the out-of-process finalizer (called on a background queue).
    var sliceFinalizerOverride: ((SealedAudioSlice) -> SliceOutcome)?
    /// Test seam: observes worker terminations with a reason (`drained`, `quit`, `forget`, …).
    var onWorkerTerminated: ((String) -> Void)?

    /// Checked before VAD onset so hold-to-talk dictation / TTS never wakes Ambient.
    var isDictationOrTTSActive: () -> Bool = { false }
    var onSnapshotChange: ((Snapshot) -> Void)?
    var onEpisodeUpdated: ((String) -> Void)?
    var onEpisodeClosedForTitle: ((MeetingTranscriptDocument, String) -> Void)?
    var onAmbientAlert: ((AmbientAlertEvent) -> Void)?
    var onOpenLoopsUpdated: (([AmbientOpenLoop]) -> Void)?
    var onCuesUpdated: (([AmbientTimelineCue]) -> Void)?

    private let snapshotLock = NSLock()
    private var currentSnapshot = Snapshot()

    var snapshot: Snapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return currentSnapshot
    }

    var allowsAutoUpdateNow: Bool {
        snapshot.phase.isEffectivelyIdleForUpdate && snapshot.pendingSlicesCount == 0
    }

    init(hardwareEnabled: Bool = true, finalizeQueue: DispatchQueue = .global(qos: .background)) {
        self.hardwareEnabled = hardwareEnabled
        self.finalizeQueue = finalizeQueue
        router.onRouteChange = { [weak self] decision in
            self?.workQueue.async {
                self?.handleRouteChangeLocked(decision)
            }
        }
    }

    deinit {
        stop()
    }

    func applyConfig(_ newConfig: Config) {
        workQueue.async { [self] in
            let wasEnabled = isEnabled
            config = newConfig
            isEnabled = newConfig.ambientEnabled && !newConfig.paused
            if !newConfig.ambientAgentContext || !isEnabled {
                AmbientAgentContextBridge.clear()
            }
            if !newConfig.ambientRoomAlerts || !isEnabled {
                roomAwareness.reset()
            }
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
        workQueue.sync { [self] in
            isEnabled = false
            stopLocked(flushOpenEpisode: true, terminateWorkerImmediately: true)
        }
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
                let id = activeEpisodeSessionId
                DispatchQueue.main.async { completion?(id) }
                return
            }
            let recentId: String? = {
                guard let id = lastSealedSessionId, let at = lastSealedAt,
                      Date().timeIntervalSince(at) <= 120 else { return nil }
                return id
            }()
            if let recentId {
                MeetingRetentionManager.setPinned(true, id: recentId)
                let cb = onEpisodeUpdated
                DispatchQueue.main.async { cb?(recentId) }
            }
            DispatchQueue.main.async { completion?(recentId) }
        }
    }

    /// Permanently forgets one ambient moment: its folder, open loops, and room cues heard during it.
    func forgetSession(id: String, completion: ((Bool) -> Void)? = nil) {
        workQueue.async { [self] in
            var span: ClosedRange<Date>? = nil
            if let rec = MeetingStore.listSessions().first(where: { $0.id == id }) {
                span = AmbientTimelineStore.span(of: rec)
            }
            if activeEpisodeSessionId == id, let token = activeEpisodeToken {
                forgottenEpisodeTokens.insert(token)
                stateMachine.scrubInMemoryBuffers()
                capturingStartedAt = nil
                activeEpisodeToken = nil
                activeEpisodeSessionId = nil
                activeEpisodeDir = nil
                activeEpisodeIndex = nil
                activeEpisodeCreatedAt = nil
                activeEpisodeStitcher = nil
                activeEpisodeMicSamplesCount = 0
            }
            for (tok, mat) in episodeMaterializedSessions where mat.id == id {
                forgottenEpisodeTokens.insert(tok)
                episodeMaterializedSessions.removeValue(forKey: tok)
            }
            pendingFinalizeSlices.removeAll { forgottenEpisodeTokens.contains($0.episodeToken) }
            recentAmbientEpisodeIds.removeAll { $0.id == id }
            if lastSealedSessionId == id {
                lastSealedSessionId = nil
                lastSealedAt = nil
            }
            let result = AmbientTimelineStore.forgetMoment(id: id, span: span)
            AmbientAgentContextBridge.clear()
            publishSnapshotLocked()
            Log.info("ambient: forgot moment \(id) (\(result.cues.count) cue(s), \(result.loops.count) open loop(s) remain)")
            let loopsCb = onOpenLoopsUpdated
            let cuesCb = onCuesUpdated
            DispatchQueue.main.async {
                loopsCb?(result.loops)
                cuesCb?(result.cues)
                completion?(true)
            }
        }
    }

    /// 1-click Privacy Mute (with optional snooze duration in seconds, nil = indefinite).
    /// Immediately stops all audio units so macOS's orange mic dot disappears.
    func setPrivacyMuted(_ muted: Bool, durationSeconds: TimeInterval? = nil) {
        workQueue.async { [self] in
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
                        self?.setPrivacyMuted(false)
                    }
                    snoozeTimer = timer
                    timer.resume()
                } else {
                    privacyMuteUntil = nil
                }
                teardownCaptureLocked(flushOpenSlice: true)
                roomAwareness.reset()
                AmbientAgentContextBridge.clear()
            } else {
                privacyMuteUntil = nil
                if isEnabled && !pausedForManualMeeting && !isSleeping {
                    applyCurrentRouteLocked()
                }
            }
            publishSnapshotLocked()
        }
    }

    /// Pauses Ambient cleanly while a manual meeting or Nearby Room is active.
    func setPausedForManualMeeting(_ paused: Bool) {
        workQueue.async { [self] in
            guard pausedForManualMeeting != paused else { return }
            pausedForManualMeeting = paused
            if paused {
                teardownCaptureLocked(flushOpenSlice: true)
                roomAwareness.reset()
                AmbientAgentContextBridge.clear()
            } else if isEnabled && !privacyMuted && !isSleeping {
                applyCurrentRouteLocked()
            }
            publishSnapshotLocked()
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
            guard isEnabled && !privacyMuted && !pausedForManualMeeting else {
                publishSnapshotLocked()
                return
            }
            workQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.isEnabled, !self.privacyMuted, !self.pausedForManualMeeting, !self.isSleeping else { return }
                self.applyCurrentRouteLocked()
                self.publishSnapshotLocked()
            }
        }
    }

    /// Instant atomic privacy scrub: clears Tier 0 RAM pre-roll, cancels in-flight finalization,
    /// permanently unlinks affected ambient episodes (never `trashItem`), and cleans FTS5 index.
    func forget(_ window: ForgetWindow, completion: ((Int) -> Void)? = nil) {
        workQueue.async { [self] in
            // 1. Scrub RAM pre-roll & active buffers immediately.
            stateMachine.scrubInMemoryBuffers()
            roomAwareness.reset()
            AmbientAgentContextBridge.clear()
            scratchMic16.removeAll()
            scratchSys16.removeAll()
            _ = micRing.drain(into: &scratchDrain)
            _ = sysRing.drain(into: &scratchDrain)

            // 2. Kill any in-flight ambient finalizer worker so nothing writes back to scrubbed folders.
            terminateWorkerLocked(reason: "forget")
            let episodeStart = activeEpisodeCreatedAt
            capturingStartedAt = nil

            var idsToScrub: Set<String> = []
            if let token = activeEpisodeToken {
                forgottenEpisodeTokens.insert(token)
                if let mat = episodeMaterializedSessions.removeValue(forKey: token) {
                    idsToScrub.insert(mat.id)
                }
            }
            if let activeId = activeEpisodeSessionId {
                idsToScrub.insert(activeId)
            }
            activeEpisodeToken = nil
            activeEpisodeSessionId = nil
            activeEpisodeDir = nil
            activeEpisodeIndex = nil
            activeEpisodeCreatedAt = nil
            activeEpisodeStitcher = nil
            activeEpisodeMicSamplesCount = 0

            if let windowSec = window.seconds {
                let cutoff = Date().addingTimeInterval(-windowSec)
                // Mark any queued in-flight draft episodes within the window as forgotten too.
                for job in pendingFinalizeSlices where job.episodeCreatedAt >= cutoff {
                    forgottenEpisodeTokens.insert(job.episodeToken)
                }
                for (tok, mat) in episodeMaterializedSessions where mat.createdAt >= cutoff {
                    forgottenEpisodeTokens.insert(tok)
                    idsToScrub.insert(mat.id)
                    episodeMaterializedSessions.removeValue(forKey: tok)
                }
                // Scrub in-memory tracked ambient episodes + scan disk for any recent ambient episodes.
                for item in recentAmbientEpisodeIds where item.createdAt >= cutoff {
                    idsToScrub.insert(item.id)
                }
                let iso = ISO8601DateFormatter()
                for rec in MeetingStore.listSessions() where rec.isAmbient {
                    if let dt = iso.date(from: rec.createdAt), dt >= cutoff {
                        idsToScrub.insert(rec.id)
                    }
                }
            }

            pendingFinalizeSlices.removeAll { forgottenEpisodeTokens.contains($0.episodeToken) }
            recentAmbientEpisodeIds.removeAll { idsToScrub.contains($0.id) }

            for id in idsToScrub {
                MeetingRetentionManager.permanentlyDeleteSession(id: id)
            }
            let cutoffDate: Date? = window.seconds.map { Date().addingTimeInterval(-$0) }
            let updatedLoops = AmbientOpenLoopStore.prune(sessionIds: idsToScrub, since: cutoffDate)
            let updatedCues = AmbientTimelineStore.pruneCues(sessionIds: idsToScrub, since: cutoffDate ?? episodeStart)
            if let last = lastSealedSessionId, idsToScrub.contains(last) {
                lastSealedSessionId = nil
                lastSealedAt = nil
            }
            let loopsCb = onOpenLoopsUpdated
            let cuesCb = onCuesUpdated
            publishSnapshotLocked()
            let scrubbedCount = idsToScrub.count
            Log.info("ambient: privacy forget (\(window.rawValue)) permanently scrubbed \(scrubbedCount) episode(s)")
            DispatchQueue.main.async {
                loopsCb?(updatedLoops)
                cuesCb?(updatedCues)
                completion?(scrubbedCount)
            }
        }
    }

    // MARK: - Lifecycle Internals

    private func startLocked() {
        guard hardwareEnabled else {
            publishSnapshotLocked()
            return
        }
        router.startMonitoring()
        loadSileroIfNeededLocked()
        if !privacyMuted && !pausedForManualMeeting && !isSleeping {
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
        snoozeTimer?.cancel()
        snoozeTimer = nil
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

    /// After a toggle-off, once every slice has committed: close the episode (title + hooks)
    /// and release the warm worker instead of waiting for its idle TTL.
    private func finishDrainIfStoppedLocked() {
        guard !isEnabled, inFlightSlicesCount == 0 else { return }
        if activeEpisodeToken != nil {
            closeCurrentEpisodeLocked()
        }
        if workerProcess != nil || sliceFinalizerOverride != nil {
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
        currentRoute = decision
        guard isEnabled, !privacyMuted, !pausedForManualMeeting, !isSleeping else {
            publishSnapshotLocked()
            return
        }
        applyCurrentRouteLocked()
        publishSnapshotLocked()
    }

    private func applyCurrentRouteLocked() {
        switch currentRoute {
        case .capture(let devID, _):
            if let existing = micCapture {
                existing.setPreferredInputDevice(devID)
            } else {
                startMicCaptureLocked(deviceID: devID)
            }
            startDrainTimerLocked()
        case .pauseToProtectBluetooth, .unavailable:
            teardownCaptureLocked(flushOpenSlice: true)
        }
    }

    private func startMicCaptureLocked(deviceID: AudioDeviceID?) {
        let cap = MeetingMicCapture(ringBuffer: micRing, preferredInputDeviceID: deviceID, tapBufferSize: 4096)
        do {
            try cap.start()
            micCapture = cap
        } catch {
            Log.info("ambient: failed to start mic capture: \(error.localizedDescription)")
        }
    }

    private func teardownCaptureLocked(flushOpenSlice: Bool) {
        drainTimer?.cancel()
        drainTimer = nil
        micCapture?.stop()
        micCapture = nil
        stopSystemTapLocked()
        if flushOpenSlice, let tail = stateMachine.finish(trigger: .manualFlush) {
            Log.info("ambient: sealed open slice \(tail.index) on capture stop")
            handleSealedSliceLocked(tail)
        }
        capturingStartedAt = nil
        stateMachine.scrubInMemoryBuffers()
        scratchMic16.removeAll()
        scratchSys16.removeAll()
    }

    private func startDrainTimerLocked() {
        guard drainTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        // 256 ms coalesced drain with 50 ms leeway -> minimal E-core wakeups while idle.
        timer.schedule(deadline: .now() + .milliseconds(256), repeating: .milliseconds(256), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.drainTickLocked()
        }
        drainTimer = timer
        timer.resume()
    }

    private func drainTickLocked() {
        guard isEnabled, !privacyMuted, !pausedForManualMeeting, !isSleeping else { return }

        // Demand-gated system audio tap check every ~2 s (8 ticks).
        tapCheckTicks += 1
        if tapCheckTicks % 8 == 0 {
            updateDemandGatedSystemTapLocked()
        }

        let (_, micSR, _) = micRing.drain(into: &scratchDrain)
        if !scratchDrain.isEmpty {
            let s16 = micResampler.process(scratchDrain, sampleRate: micSR)
            scratchMic16.append(contentsOf: s16)
        }
        if tapCaptureStorage != nil {
            let (_, sysSR, _) = sysRing.drain(into: &scratchDrain)
            if !scratchDrain.isEmpty {
                let s16 = sysResampler.process(scratchDrain, sampleRate: sysSR)
                scratchSys16.append(contentsOf: s16)
            }
        }

        let chunkN = TwoStageSpeechGate.chunkSamples
        let suppressOnset = isDictationOrTTSActive()

        while scratchMic16.count >= chunkN {
            let micChunk = Array(scratchMic16.prefix(chunkN))
            scratchMic16.removeFirst(chunkN)

            if config.ambientRoomAlerts && !suppressOnset,
               let alert = roomAwareness.ingestLiveMicChunk(micChunk)
            {
                emitAlertLocked(alert)
            }

            let sysChunk: [Float]?
            if tapCaptureStorage != nil, scratchSys16.count >= chunkN {
                sysChunk = Array(scratchSys16.prefix(chunkN))
                scratchSys16.removeFirst(chunkN)
            } else {
                sysChunk = nil
            }

            let dMic = gateMic.analyzeDSP(micChunk)
            let dSys = sysChunk.map { gateSys.analyzeDSP($0) }
            if let dSys {
                if dSys.isSpeech {
                    sysSilentSeconds = 0
                } else {
                    sysSilentSeconds += Double(chunkN) / 16_000.0
                    if sysSilentSeconds >= AmbientSliceConfig.default.silenceSliceSeconds {
                        stopSystemTapLocked()
                    }
                }
            }

            let awake = dMic.stage1Awake || (dSys?.stage1Awake ?? false)
            var speech = dMic.isSpeech || (dSys?.isSpeech ?? false)
            if suppressOnset && stateMachine.state == .idle {
                speech = false
            }

            let wasIdle = stateMachine.state == .idle
            let sealed = stateMachine.ingest(
                primary: micChunk,
                secondaryMic: sysChunk,
                stage1Awake: awake,
                isSpeech: speech
            )
            if wasIdle && stateMachine.state == .active {
                ensureActiveEpisodeLocked()
                capturingStartedAt = Date()
                publishSnapshotLocked()
            }
            if let sealed {
                if stateMachine.state == .idle { capturingStartedAt = nil }
                Log.info("ambient: sealed slice \(sealed.index) (\(sealed.trigger.rawValue), \(String(format: "%.1f", sealed.endSeconds - sealed.startSeconds)) s)")
                handleSealedSliceLocked(sealed)
                publishSnapshotLocked()
            }
        }
    }

    private func updateDemandGatedSystemTapLocked() {
        guard #available(macOS 14.2, *) else { return }
        var excluded = CoreAudioProcessTapCapture.excludedMediaBundleIDs
        for appId in config.ambientExcludedApps where !appId.isEmpty {
            excluded.insert(appId)
        }
        let otherAudioActive = CoreAudioProcessTapCapture.isAnyOtherProcessOutputtingAudio(excludingBundleIDs: excluded)
        if otherAudioActive && tapCaptureStorage == nil {
            let tap = CoreAudioProcessTapCapture(ringBuffer: sysRing, excludeMediaApps: true)
            if (try? tap.start()) != nil {
                tapCaptureStorage = tap
                sysSilentSeconds = 0
                Log.info("ambient: opened demand-gated system audio tap")
            }
        }
    }

    private func stopSystemTapLocked() {
        if #available(macOS 14.2, *), let tap = tapCaptureStorage as? CoreAudioProcessTapCapture {
            tap.stop()
            tapCaptureStorage = nil
            scratchSys16.removeAll()
            sysSilentSeconds = 0
            Log.info("ambient: closed idle system audio tap")
        }
    }

    /// Starts an in-memory draft episode without creating any folder in `Meetings/`.
    /// A real session folder is materialized lazily in `processSliceJob` only after a slice
    /// produces at least 2 real transcribed words — preventing empty `[Recover]` rows.
    private func ensureActiveEpisodeLocked() {
        if activeEpisodeToken != nil { return }
        activeEpisodeToken = UUID()
        activeEpisodeCreatedAt = Date()
        activeEpisodeStitcher = CrossSliceSpeakerStitcher()
        activeEpisodeMicSamplesCount = 0
    }

    /// Fires the live HUD alert and persists a lightweight cue on the Ambient Timeline.
    private func emitAlertLocked(_ alert: AmbientAlertEvent) {
        let cues = AmbientTimelineStore.recordCue(alert, sessionId: activeEpisodeSessionId)
        let alertCb = onAmbientAlert
        let cuesCb = onCuesUpdated
        DispatchQueue.main.async {
            alertCb?(alert)
            cuesCb?(cues)
        }
    }

    /// Test seam: feeds a sealed slice as if the VAD had just closed it.
    func ingestSealedSliceForTesting(_ slice: SealedAudioSlice) {
        workQueue.async { [self] in
            handleSealedSliceLocked(slice)
            publishSnapshotLocked()
        }
    }

    private func handleSealedSliceLocked(_ slice: SealedAudioSlice, pinOnCommit: Bool = false) {
        let isNewEpisode = (activeEpisodeIndex != nil && activeEpisodeIndex != slice.episodeIndex)
        if isNewEpisode {
            closeCurrentEpisodeLocked()
        }
        ensureActiveEpisodeLocked()
        activeEpisodeIndex = slice.episodeIndex

        guard let token = activeEpisodeToken else { return }
        let job = PendingSliceJob(
            episodeToken: token,
            episodeCreatedAt: activeEpisodeCreatedAt ?? Date(),
            captureMode: tapCaptureStorage != nil ? .dualChannel : .singleMic,
            slice: slice,
            isEpisodeStart: activeEpisodeMicSamplesCount == 0,
            pinOnCommit: pinOnCommit
        )
        pendingFinalizeSlices.append(job)
        activeEpisodeMicSamplesCount += slice.primarySamples.count

        // Respect battery/thermal governor before dispatching heavy off-ANE work.
        if shouldDeferFinalization() {
            Log.info("ambient: deferring slice \(slice.index) finalization due to thermal/low-power state")
            publishSnapshotLocked()
            return
        }
        drainFinalizeQueueLocked()
    }

    private func shouldDeferFinalization() -> Bool {
        guard config.ambientDeferOnBatteryThermal else { return false }
        let thermal = ProcessInfo.processInfo.thermalState
        return thermal == .serious || thermal == .critical || ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private func drainFinalizeQueueLocked() {
        guard !isDrainingFinalizeQueue, !pendingFinalizeSlices.isEmpty else { return }
        guard !shouldDeferFinalization() else { return }
        isDrainingFinalizeQueue = true
        let job = pendingFinalizeSlices.removeFirst()
        publishSnapshotLocked()

        finalizeQueue.async { [weak self] in
            guard let self else { return }
            let outcome = self.processSliceJob(job)
            self.workQueue.async {
                self.isDrainingFinalizeQueue = false
                // A Forget that killed the worker mid-slice is not a transcription failure.
                let resolved = self.forgottenEpisodeTokens.contains(job.episodeToken) ? .forgotten : outcome
                self.recordOutcomeLocked(resolved, slice: job.slice)
                self.drainFinalizeQueueLocked()
                self.finishDrainIfStoppedLocked()
                self.publishSnapshotLocked()
            }
        }
    }

    private func recordOutcomeLocked(_ outcome: SliceOutcome, slice: SealedAudioSlice) {
        switch outcome {
        case .committed(let sid):
            lastSealedSessionId = sid
            lastSealedAt = Date()
            lastFinalizeError = nil
            Log.info("ambient: committed slice \(slice.index) to \(sid) (\(inFlightSlicesCount) remaining)")
        case .discarded(let words):
            Log.info("ambient: discarded slice \(slice.index) (\(words) word(s) < 2)")
        case .failed(let reason):
            lastFinalizeError = reason
            Log.info("ambient: slice \(slice.index) finalize failed: \(reason)")
        case .forgotten:
            Log.info("ambient: dropped slice \(slice.index) (privacy forget)")
        }
    }

    private func processSliceJob(_ job: PendingSliceJob) -> SliceOutcome {
        if let override = sliceFinalizerOverride {
            return override(job.slice)
        }
        // Stage temporary slice WAVs in /tmp so noise / <2-word slices never create a
        // phantom `Meetings/<id>/` directory that shows up as `[Recover] 00:00 · 0 speakers`.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-ambient-\(job.episodeToken.uuidString)-\(job.slice.index)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let micURL = tmpDir.appendingPathComponent("mic.wav")
        guard let micWav = try? PCM16WAVFile(creating: micURL, sampleRate: 16_000) else {
            return .failed("could not stage slice audio")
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

        let req = AmbientFinalizeWorker.Request(
            sessionDir: tmpDir.path,
            sliceIndex: job.slice.index,
            startSeconds: job.slice.startSeconds,
            endSeconds: job.slice.endSeconds,
            overlapPrefixSeconds: job.slice.overlapPrefixSeconds,
            micPath: micURL.path,
            sysPath: sysPath,
            isDualChannel: sysPath != nil
        )
        guard let resp = sendToAmbientWorker(req) else {
            return .failed("finalizer worker unavailable")
        }
        guard resp.ok, let sliceDoc = resp.document else {
            return .failed(resp.error ?? "finalizer returned no transcript")
        }

        // Discard near-empty noise slices (< 2 words) before ever touching Meetings/.
        let sliceWords = sliceDoc.segments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        guard sliceWords >= 2 else { return .discarded(words: sliceWords) }

        return workQueue.sync { () -> SliceOutcome in
            // Respect privacy Forget if scrubbed while the slice was finalizing.
            guard !forgottenEpisodeTokens.contains(job.episodeToken) else { return .forgotten }

            let sessionId: String
            let sDir: URL
            let createdAt: Date
            let stitcher: CrossSliceSpeakerStitcher

            if let existing = episodeMaterializedSessions[job.episodeToken] {
                guard FileManager.default.fileExists(atPath: existing.dir.path) else { return .forgotten }
                sessionId = existing.id
                sDir = existing.dir
                createdAt = existing.createdAt
                stitcher = existing.stitcher
            } else {
                let f = DateFormatter()
                f.dateFormat = "MMM d, h:mm a"
                let title = "Ambient — \(f.string(from: job.episodeCreatedAt))"
                guard let created = try? MeetingStore.createSession(
                    title: title,
                    captureMode: sysPath != nil ? .dualChannel : job.captureMode,
                    languageMode: config.meetingLanguage
                ) else { return .failed("could not create session folder") }
                let st = (activeEpisodeToken == job.episodeToken ? activeEpisodeStitcher : nil) ?? CrossSliceSpeakerStitcher()
                sessionId = created.id
                sDir = created.directory
                createdAt = job.episodeCreatedAt
                stitcher = st
                episodeMaterializedSessions[job.episodeToken] = (id: sessionId, dir: sDir, createdAt: createdAt, stitcher: stitcher)
                recentAmbientEpisodeIds.append((sessionId, createdAt))
                if activeEpisodeToken == job.episodeToken {
                    activeEpisodeSessionId = sessionId
                    activeEpisodeDir = sDir
                    activeEpisodeStitcher = stitcher
                }
            }

            stitcher.ingestSlice(
                sliceIndex: job.slice.index,
                sliceStartSeconds: job.slice.startSeconds,
                sliceEndSeconds: job.slice.endSeconds,
                overlapPrefixSeconds: job.slice.overlapPrefixSeconds,
                doc: sliceDoc
            )
            let createdISO = ISO8601DateFormatter().string(from: createdAt)
            let nowISO = ISO8601DateFormatter().string(from: Date())
            // Carry user decisions across slices: a promoted moment stays a meeting, a pinned one stays pinned.
            let prior = MeetingStore.loadTranscript(in: sDir)
            var doc = stitcher.buildDocument(
                id: sessionId,
                title: prior?.title ?? "Ambient — \(MeetingFormatting.shortDateTime(createdISO))",
                createdAt: createdISO,
                endedAt: nowISO,
                captureMode: sysPath != nil ? .dualChannel : .singleMic,
                languageMode: config.meetingLanguage,
                durationSeconds: job.slice.endSeconds,
                asrEngine: sliceDoc.metrics.asrEngine,
                diarizerEngine: sliceDoc.metrics.diarizerEngine,
                processingSeconds: sliceDoc.metrics.processingSeconds,
                isAmbient: prior?.isAmbient ?? true
            )
            doc.isPinned = (prior?.isPinned ?? false) || job.pinOnCommit
            // Match known enrolled voiceprints automatically.
            let enrolled = SpeakerVoiceprintStore.load()
            var embs: [String: [Float]] = [:]
            for spk in doc.speakers where !spk.isYou {
                if let e = spk.embedding, !e.isEmpty { embs[spk.id] = e }
            }
            if !embs.isEmpty {
                let matches = SpeakerVoiceprintStore.match(embeddings: embs, against: enrolled)
                for (spkId, name) in matches {
                    doc.speakerRenames[spkId] = name
                }
                for i in doc.speakers.indices {
                    if let r = doc.speakerRenames[doc.speakers[i].id] { doc.speakers[i].displayName = r }
                }
                for i in doc.segments.indices {
                    if let r = doc.speakerRenames[doc.segments[i].speakerId] { doc.segments[i].speakerLabel = r }
                }
                MeetingStore.saveSpeakerEmbeddings(embs, in: sDir)
            }
            try? MeetingStore.saveTranscript(doc, in: sDir)
            let selfAliases = Set(
                enrolled.filter { $0.isSelf == true }
                    .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )
            if config.ambientRoomAlerts {
                var targetNames = Array(selfAliases)
                let fallbackName = config.resolvedCollabDisplayName
                if !fallbackName.isEmpty { targetNames.append(fallbackName) }
                if !config.ambientAlertNames.isEmpty { targetNames.append(config.ambientAlertNames) }
                if let nameAlert = roomAwareness.checkNameCalls(in: doc, targetNames: targetNames) {
                    let cues = AmbientTimelineStore.recordCue(nameAlert, sessionId: sessionId)
                    let alertCb = onAmbientAlert
                    let cuesCb = onCuesUpdated
                    DispatchQueue.main.async {
                        alertCb?(nameAlert)
                        cuesCb?(cues)
                    }
                }
            }
            if config.ambientExtractOpenLoops {
                let updatedLoops = AmbientOpenLoopStore.ingest(document: doc, youAliases: selfAliases)
                let loopsCb = onOpenLoopsUpdated
                DispatchQueue.main.async { loopsCb?(updatedLoops) }
            }
            if config.ambientAgentContext {
                AmbientAgentContextBridge.updateRecentContext(from: doc)
            }
            MeetingStorageTier.archiveToCompactTier(
                in: sDir,
                micSamples: job.slice.primarySamples,
                sysSamples: job.slice.secondaryMicSamples ?? [],
                deleteRawWAVs: true
            )
            // Enforce configured disk budget cap after each slice commit.
            let budgetBytes = Int64(max(0.5, config.meetingStorageBudgetGB) * 1024 * 1024 * 1024)
            let maxDays: Int? = config.meetingAudioRetentionDays > 0 ? config.meetingAudioRetentionDays : nil
            MeetingRetentionManager.enforcePolicy(
                budgetBytes: budgetBytes,
                maxAudioAgeDays: maxDays,
                activeSessionId: sessionId
            )

            let cb = onEpisodeUpdated
            DispatchQueue.main.async { cb?(sessionId) }
            return .committed(sessionId: sessionId)
        }
    }

    private func closeCurrentEpisodeLocked() {
        let token = activeEpisodeToken
        let dir = activeEpisodeDir
        let stitcher = activeEpisodeStitcher
        if let stitcher {
            _ = stitcher.retroactiveConsolidate()
        }
        if let dir, let doc = MeetingStore.loadTranscript(in: dir) {
            let notes = MeetingStore.loadNotes(in: dir)
            let cb = onEpisodeClosedForTitle
            DispatchQueue.main.async { cb?(doc, notes) }
        }
        if let token, !pendingFinalizeSlices.contains(where: { $0.episodeToken == token }), !isDrainingFinalizeQueue {
            episodeMaterializedSessions.removeValue(forKey: token)
        }
        activeEpisodeToken = nil
        activeEpisodeSessionId = nil
        activeEpisodeDir = nil
        activeEpisodeIndex = nil
        activeEpisodeCreatedAt = nil
        activeEpisodeStitcher = nil
        activeEpisodeMicSamplesCount = 0
    }

    // MARK: - Warm-TTL Out-of-Process Worker Client

    private let workerLock = NSLock()

    private func sendToAmbientWorker(_ request: AmbientFinalizeWorker.Request) -> AmbientFinalizeWorker.Response? {
        workerLock.lock()
        defer { workerLock.unlock() }
        if workerProcess == nil || workerProcess?.isRunning == false {
            guard launchWorkerLocked() else { return nil }
        }
        guard let stdin = workerStdin, let stdout = workerStdout else { return nil }
        guard var data = try? JSONEncoder().encode(request) else { return nil }
        data.append(0x0A)
        do {
            try stdin.write(contentsOf: data)
        } catch {
            terminateWorkerLocked(reason: "write-failed")
            return nil
        }

        var lineData = Data()
        while true {
            let chunk = (try? stdout.read(upToCount: 1)) ?? Data()
            if chunk.isEmpty {
                terminateWorkerLocked(reason: "eof")
                return nil
            }
            if chunk[0] == 0x0A { break }
            lineData.append(chunk)
            if lineData.count > 16 * 1024 * 1024 {
                terminateWorkerLocked(reason: "oversize")
                return nil
            }
        }
        return try? JSONDecoder().decode(AmbientFinalizeWorker.Response.self, from: lineData)
    }

    private func launchWorkerLocked() -> Bool {
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["ambient-finalize", "--idle-ttl", "120"]
        proc.qualityOfService = .background
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
        do {
            try proc.run()
            workerProcess = proc
            workerStdin = inPipe.fileHandleForWriting
            workerStdout = outPipe.fileHandleForReading
            return true
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            return false
        }
    }

    private func terminateWorkerLocked(reason: String) {
        onWorkerTerminated?(reason)
        if workerProcess != nil {
            Log.info("ambient: finalizer worker stopped (\(reason))")
        }
        try? workerStdin?.close()
        workerStdin = nil
        workerStdout = nil
        if let proc = workerProcess {
            if proc.isRunning { proc.terminate() }
            workerProcess = nil
        }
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
        } else if case .pauseToProtectBluetooth(let r) = currentRoute {
            phase = .pausedClamshell
            reason = r
        } else if stateMachine.state == .active, let sid = activeEpisodeSessionId ?? activeEpisodeToken?.uuidString {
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
            activeEpisodeId: activeEpisodeSessionId,
            isDeferredByThermalOrBattery: shouldDeferFinalization(),
            pendingSlicesCount: remaining,
            privacyMuteUntil: privacyMuteUntil,
            isPrivacyMuted: privacyMuted,
            capturingStartedAt: stateMachine.state == .active ? capturingStartedAt : nil,
            lastSealedSessionId: lastSealedSessionId,
            lastSealedAt: lastSealedAt,
            lastFinalizeError: lastFinalizeError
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
