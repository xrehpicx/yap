import AVFoundation
import FluidAudio
import Foundation

/// Streams spoken audio out of the speakers using Gradium Phonon 31M on Apple's Neural Engine,
/// optionally preceded by live clause-streamed rewording through `SpeechRewriter` (LFM2.5-1.2B).
final class Speaker: @unchecked Sendable {
    enum Mode {
        /// Fast-paths tiny/clean text (~10 ms) and streams messy/long text through LFM2.5-1.2B (~75–115 ms).
        case smart
        /// Always skips the LLM and reads cleaned verbatim text in ~10 ms.
        case verbatim
    }

    static let supportedRates: [Float] = [1.0, 1.25, 1.5, 1.75, 2.0]

    static func nextRate(after current: Float) -> Float {
        if let idx = supportedRates.firstIndex(where: { abs($0 - current) < 0.01 }) {
            return supportedRates[(idx + 1) % supportedRates.count]
        }
        return supportedRates.first { $0 > current + 0.01 } ?? supportedRates[0]
    }

    static func clampedRate(_ rate: Float) -> Float {
        min(max(rate, 0.5), 2.5)
    }

    /// Computes the residual `AVAudioUnitTimePitch.rate` needed on top of a chunk whose speech
    /// speed was already baked natively into the TTS model (`bakedSpeed`). When `bakedSpeed == targetRate`,
    /// returns `1.0` (zero time-stretch artifacts!).
    static func effectiveTimePitchRate(targetRate: Float, bakedSpeed: Float) -> Float {
        let safeBaked = max(0.5, bakedSpeed)
        return clampedRate(targetRate / safeBaked)
    }

    static func formatRate(_ rate: Float) -> String {
        let rounded = (rate * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.005 {
            return "\(Int(rounded.rounded()))×"
        }
        let tenths = (rounded * 10).rounded() / 10
        if abs(rounded - tenths) < 0.005 {
            return String(format: "%.1f×", tenths)
        }
        return String(format: "%.2f×", rounded)
    }

    struct MusicState: Equatable, Sendable {
        let isActive: Bool
        let fadeProgress: Float
        let isMuted: Bool

        static let inactive = MusicState(isActive: false, fadeProgress: 0, isMuted: false)
    }

    static let musicMuteRampDuration: TimeInterval = 0.15
    static let musicUnmuteRampDuration: TimeInterval = 0.20

    /// Called on the main thread when playback begins, pauses/resumes, changes speed, or ends.
    var onStateChange: ((Bool) -> Void)?
    /// Called on the main thread the moment the first synthesized audio frame begins playing.
    var onFirstAudio: (() -> Void)?
    /// Called on the main thread when background music activates, progresses its fade-in, mutes/unmutes, or stops.
    var onMusicStateChange: ((MusicState) -> Void)?
    var onStatusMessage: ((String, String, String?) -> Void)?

    private let lock = NSLock()
    private var _isSpeaking = false
    private var _isPaused = false
    private var _hasStartedAudio = false
    private var _playbackRate: Float = 1.0
    private var _narrationMusicEnabled = false
    private var _narrationMusicLevel: NarrationMusicLevel = .default
    private var _isMusicActive = false
    private var _musicFadeProgress: Float = 0
    private var _isMusicMuted = false
    private var _lastNotifiedMusicState = MusicState.inactive
    private var _level: Float = 0
    private var _voiceActiveSumSq: Double = 0
    private var _voiceActiveFrames: Int = 0
    private var _didFinishNaturally = false
    private var _lastSpokenText: String?
    private var _lastSpokenMode: Mode = .smart
    private var _lastSpokenVoice: SpeakOptions?
    private var waveformBuffer = AudioWaveformBuffer()
    private var generation: UInt64 = 0

    var narrationMusicEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _narrationMusicEnabled
        }
        set {
            let changed: Bool = {
                lock.lock()
                defer { lock.unlock() }
                guard _narrationMusicEnabled != newValue else { return false }
                _narrationMusicEnabled = newValue
                return true
            }()
            if changed && !newValue {
                updateMusicState(isActive: false, fadeProgress: 0, isMuted: false)
                audioQueue.async { [weak self] in
                    guard let self else { return }
                    self.musicGenerationTask?.cancel()
                    self.musicGenerationTask = nil
                    if self.musicBranchAttached && self.musicCurrentVolume > 0.0005 {
                        self.startMusicFadeOutLocked(duration: 0.25, action: .stop)
                    } else {
                        self.teardownMusicBranchLocked()
                    }
                }
            }
        }
    }

    var narrationMusicLevel: NarrationMusicLevel {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _narrationMusicLevel
        }
        set {
            let changed: Bool = {
                lock.lock()
                defer { lock.unlock() }
                guard _narrationMusicLevel != newValue else { return false }
                _narrationMusicLevel = newValue
                return true
            }()
            if changed {
                audioQueue.async { [weak self] in
                    self?.refreshMusicBaseGainLocked()
                }
            }
        }
    }

    var isMusicActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isMusicActive
    }

    var musicFadeProgress: Float {
        lock.lock()
        defer { lock.unlock() }
        return _musicFadeProgress
    }

    var isMusicMuted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isMusicMuted
    }

    var musicState: MusicState {
        lock.lock()
        defer { lock.unlock() }
        return MusicState(isActive: _isMusicActive, fadeProgress: _musicFadeProgress, isMuted: _isMusicMuted)
    }

    var isSpeaking: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSpeaking
    }

    var hasStartedAudio: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSpeaking && _hasStartedAudio
    }

    var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSpeaking && _isPaused
    }

    var isActivelyPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSpeaking && !_isPaused
    }

    var didFinishNaturally: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _didFinishNaturally
    }

    var canReplay: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _lastSpokenText != nil
    }

    var playbackRate: Float {
        lock.lock()
        defer { lock.unlock() }
        return _playbackRate
    }

    /// Live smoothed output RMS (0...1) for driving the HUD pill waveform while speaking.
    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return _isPaused ? 0 : _level
    }

    /// Rolling 9-bar live output envelope (oldest at index 0, newest at index 8) for the HUD pill.
    var waveformLevels: [Float] {
        lock.lock()
        defer { lock.unlock() }
        return (_isPaused || !_isSpeaking) ? AudioWaveformBuffer.zero : waveformBuffer.snapshot()
    }

    private let rewriter = SpeechRewriter.shared
    private var activeTask: Task<Void, Never>?
    private var activeSession: AnyObject?

    // Playback engine (main-actor / playback-queue serialized)
    private let audioQueue = DispatchQueue(label: "yap.speaker.audio")
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitchNode: AVAudioUnitTimePitch?
    private var playbackFormat: AVAudioFormat?
    private var tapInstalled = false
    private var scheduledBuffers = 0
    private var scheduledChunkSpeeds: [Float] = []
    private var currentChunkBakedSpeed: Float = 1.0
    private var streamFinished = false
    /// Delayed engine stop scheduled on `audioQueue` once playback goes idle so `coreaudiod`
    /// never keeps firing a 1024-frame tap while Read Aloud is silent.
    private var idleStopWorkItem: DispatchWorkItem?

    // Lazy secondary AVAudioEngine branch for >20 s background music (audioQueue-serialized).
    // Connects `musicPlayerNode → musicEQNode → musicMixerNode → engine.mainMixerNode`, completely
    // bypassing `timePitchNode` so 1.25×–2× playback speed never warps music pitch or tempo.
    private enum MusicFadeOutAction {
        case none
        case pause
        case stop
        case tailEnd
    }

    struct MusicScalarRamp: Sendable {
        let startUptime: TimeInterval
        let duration: TimeInterval
        let from: Float
        let to: Float

        func evaluate(at now: TimeInterval) -> (value: Float, finished: Bool) {
            guard duration > 0 else { return (to, true) }
            let t = min(1.0, max(0.0, (now - startUptime) / duration))
            if t >= 1.0 - 1e-9 {
                return (to, true)
            }
            let s = Float(0.5 - 0.5 * cos(Double.pi * t))
            return (from + (to - from) * s, false)
        }
    }

    private var musicPlayerNode: AVAudioPlayerNode?
    private var musicEQNode: AVAudioUnitEQ?
    private var musicMixerNode: AVAudioMixerNode?
    private var musicBranchAttached = false
    private var musicEnvelopeTimer: DispatchSourceTimer?
    private var musicGenerationTask: Task<Void, Never>?
    private var musicActiveGen: UInt64 = 0
    private var musicNarrationStartUptime: TimeInterval = 0
    private var musicPausedAccumulatedSeconds: TimeInterval = 0
    private var musicPauseStartedUptime: TimeInterval?
    private var musicResumeRampStartUptime: TimeInterval?
    private var musicFadeAnchorSeconds: TimeInterval?
    private var musicBedPostEQPerceptualRMS: Float = 0
    private var musicBaseGain: Float = 0
    private var musicDuckEnvelope: Float = 1.0
    private var musicMuteGain: Float = 1.0
    private var musicMuteRamp: MusicScalarRamp?
    private var musicCurrentVolume: Float = 0
    private var musicIsFadingOut = false
    private var musicFadeOutStartUptime: TimeInterval = 0
    private var musicFadeOutDuration: TimeInterval = 0
    private var musicFadeOutStartVolume: Float = 0
    private var musicFadeOutAction: MusicFadeOutAction = .none
    private var musicStartedPlaying = false
    private var musicActiveGenre: NarrationMusicGenre?

    // Held via AnyObject so this class builds cleanly under macOS 14 deployment target while
    // running Phonon 31M (`PocketTtsSmallManager`) on macOS 15+.
    private var phononStorage: AnyObject?
    private var phononReady = false
    private var warmedPhononVoice: String?

    /// Resolved on the main thread at the time MAKIMA is authorized to speak.
    var privateNarrationVoice: () -> SpeakOptions? = { nil }

    /// Begins reading `text` aloud. Stops any currently playing speech first.
    /// `voice` selects a non-default engine (Kokoro-ANE, NeuTTS-2E, Supertonic-3, Chatterbox Nano/Multilingual)
    /// or a specific Phonon voice (e.g. `en_us_Everly`, `characters_Morwenna of the Deep`).
    func speak(_ text: String, mode: Mode = .smart, voice: SpeakOptions? = nil, privateReading: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async {
                self.onStatusMessage?("clipboard", "Nothing selected or copied", nil)
            }
            return
        }

        if let voice, voice.engine != .phonon && voice.engine != .caramel {
            speakExpressive(trimmed, mode: mode, voice: voice)
            return
        }

        guard #available(macOS 15.0, *) else {
            DispatchQueue.main.async {
                self.onStatusMessage?("exclamationmark.triangle", "Speech requires macOS 15+", nil)
            }
            return
        }

        let phononVoice = voice?.engine == .phonon ? voice?.resolvedSpeaker ?? "en_us_Everly" : "en_us_Everly"

        lock.lock()
        _lastSpokenText = privateReading ? nil : trimmed
        _lastSpokenMode = mode
        _lastSpokenVoice = voice
        lock.unlock()

        stop(notify: false)
        let myGen = nextGeneration(speaking: true)
        DispatchQueue.main.async { self.onStateChange?(true) }

        activeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let caramel = voice?.engine == .caramel
            let preferMakima = !caramel && mode == .verbatim && ProcessInfo.processInfo.environment["YAP_MAKIMA_VOICE"] == "1"
            let worker = caramel ? try? CaramelNarration.worker() : (preferMakima ? MakimaVoice() : nil)
            if let worker {
                let requests: [String]
                if let voice, caramel {
                    // MAKIMA already formatted the screen or authorized a literal saved message.
                    var text = trimmed
                    if !privateReading {
                        let spoken = await self.textForVoice(trimmed, mode: mode, voice: voice, generation: myGen)
                        text = SpeechFormatter.cleanScreen(spoken)
                    }
                    guard self.isCurrent(myGen), !Task.isCancelled else { return }
                    requests = (try? CaramelNarration.requests(text, voice: voice)) ?? []
                } else {
                    requests = [trimmed]
                }
                let result = await worker.play(requests: requests, rate: { self.playbackRate }) { samples, first in
                    guard self.isCurrent(myGen) else { throw CancellationError() }
                    if first {
                        try self.prepareAudioEngine(sampleRate: 48000)
                        self.markFirstAudioStarted(generation: myGen)
                        if caramel && !privateReading { self.maybeStartNarrationMusic(for: trimmed, generation: myGen) }
                    }
                    self.schedulePCM(samples, generation: myGen)
                }
                guard self.isCurrent(myGen), !Task.isCancelled else { return }
                switch result {
                case .complete:
                    self.markStreamFinished(generation: myGen)
                    return
                case .cancelled: return
                case .interrupted:
                    DispatchQueue.main.async {
                        guard self.isCurrent(myGen) else { return }
                        self.stop()
                        self.onStatusMessage?("exclamationmark.triangle", caramel ? "Caramel narration interrupted" : "MAKIMA playback interrupted", nil)
                    }
                    return
                case .fallback:
                    Log.info("speak: local voice unavailable, trying Phonon")
                }
            }
            guard self.isCurrent(myGen), !Task.isCancelled else { return }
            if caramel {
                DispatchQueue.main.async {
                    if self.isCurrent(myGen) { self.onStatusMessage?("waveform", "Caramel unavailable. Trying Phonon.", nil) }
                }
            }
            await self.runSpeakPipeline(text: trimmed, mode: mode, voiceName: phononVoice,
                                        generation: myGen, privateReading: privateReading,
                                        offlineOnly: privateReading || preferMakima)
        }
    }

    private func speakExpressive(_ text: String, mode: Mode, voice: SpeakOptions) {
        do {
            try voice.checkAvailability()
        } catch {
            DispatchQueue.main.async {
                self.onStatusMessage?("exclamationmark.triangle", error.localizedDescription, nil)
            }
            return
        }

        lock.lock()
        _lastSpokenText = text
        _lastSpokenMode = mode
        _lastSpokenVoice = voice
        lock.unlock()

        stop(notify: false)
        let myGen = nextGeneration(speaking: true)
        DispatchQueue.main.async { self.onStateChange?(true) }

        activeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.runExpressivePipeline(text: text, mode: mode, voice: voice, generation: myGen)
        }
    }

    /// Replays the most recently spoken text using the same mode and current playback speed.
    @discardableResult
    func replayLast() -> Bool {
        lock.lock()
        let text = _lastSpokenText
        let mode = _lastSpokenMode
        let voice = _lastSpokenVoice
        lock.unlock()
        guard let text, !text.isEmpty else { return false }
        speak(text, mode: mode, voice: voice)
        return true
    }

    /// Pauses or resumes the current narration without losing buffered audio.
    func setPaused(_ paused: Bool, notify: Bool = true) {
        let changed: Bool = {
            lock.lock()
            defer { lock.unlock() }
            guard _isSpeaking, _isPaused != paused else { return false }
            _isPaused = paused
            if paused {
                _level = 0
                waveformBuffer.reset()
            }
            return true
        }()
        guard changed else { return }

        audioQueue.async { [weak self] in
            guard let self else { return }
            if paused {
                self.playerNode?.pause()
                self.handleMusicPauseLocked()
            } else {
                guard self.isSpeaking && !self.isPaused else { return }
                if let eng = self.engine, !eng.isRunning {
                    try? eng.start()
                }
                if self.scheduledBuffers == 0 && self.streamFinished {
                    self.setLevel(0)
                    _ = self.setStopped(finishedNaturally: true)
                    self.finishMusicAtNarrationEndLocked()
                    DispatchQueue.main.async { self.onStateChange?(false) }
                    return
                }
                self.playerNode?.play()
                self.handleMusicResumeLocked()
            }
        }
        if notify {
            DispatchQueue.main.async { self.onStateChange?(true) }
        }
    }

    func togglePause() {
        setPaused(!isPaused)
    }

    /// Toggles background music mute without interrupting voice narration.
    /// Smoothly ramps `musicMixerNode.outputVolume` to `0.0` over `150 ms` when muting,
    /// or back to the active target volume over `200 ms` when unmuting.
    @discardableResult
    func toggleMusicMute() -> Bool {
        let nextMuted: Bool = {
            lock.lock()
            defer { lock.unlock() }
            _isMusicMuted.toggle()
            return _isMusicMuted
        }()
        applyMusicMuteChange(muted: nextMuted)
        return nextMuted
    }

    /// Explicitly sets background music mute state without interrupting voice narration.
    func setMusicMuted(_ muted: Bool) {
        let changed: Bool = {
            lock.lock()
            defer { lock.unlock() }
            guard _isMusicMuted != muted else { return false }
            _isMusicMuted = muted
            return true
        }()
        guard changed else { return }
        applyMusicMuteChange(muted: muted)
    }

    private func applyMusicMuteChange(muted: Bool) {
        updateMusicState(isMuted: muted, forceNotify: true)
        audioQueue.async { [weak self] in
            guard let self else { return }
            let targetGain: Float = muted ? 0.0 : 1.0
            let duration = muted ? Self.musicMuteRampDuration : Self.musicUnmuteRampDuration
            guard self.musicBranchAttached else {
                self.musicMuteGain = targetGain
                self.musicMuteRamp = nil
                return
            }
            if self.isPaused {
                self.musicMuteGain = targetGain
                self.musicMuteRamp = nil
                if muted {
                    self.musicCurrentVolume = 0
                    self.musicMixerNode?.outputVolume = 0
                }
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            let startGain = self.musicMuteRamp?.evaluate(at: now).value ?? self.musicMuteGain
            self.musicMuteRamp = MusicScalarRamp(
                startUptime: now,
                duration: duration,
                from: startGain,
                to: targetGain)
            if self.musicEnvelopeTimer == nil && !self.musicIsFadingOut {
                self.startMusicEnvelopeTimerLocked()
            }
        }
    }

    /// Sets playback speed. Duration-scaled engines (`Kokoro-ANE`, `Supertonic-3`) switch natively on
    /// the next sentence chunk; the currently playing chunk adjusts immediately via `AVAudioUnitTimePitch`.
    func setPlaybackRate(_ rate: Float) {
        let clamped = Self.clampedRate(rate)
        lock.lock()
        _playbackRate = clamped
        let speaking = _isSpeaking
        lock.unlock()

        audioQueue.async { [weak self] in
            guard let self else { return }
            self.timePitchNode?.rate = Self.effectiveTimePitchRate(
                targetRate: clamped, bakedSpeed: self.currentChunkBakedSpeed)
        }
        if speaking {
            DispatchQueue.main.async { self.onStateChange?(true) }
        }
    }

    /// Cycles playback speed through `1× → 1.25× → 1.5× → 1.75× → 2× → 1×`.
    @discardableResult
    func cyclePlaybackRate() -> Float {
        let next = Self.nextRate(after: playbackRate)
        setPlaybackRate(next)
        return next
    }

    /// Stops current synthesis and audio playback immediately.
    func stop(notify: Bool = true) {
        let wasSpeaking = setStopped()
        activeTask?.cancel()
        activeTask = nil
        if #available(macOS 15.0, *), let session = activeSession as? PocketTtsSmallSession {
            activeSession = nil
            Task.detached { await session.cancel() }
        } else {
            activeSession = nil
        }

        audioQueue.async { [weak self] in
            guard let self else { return }
            self.musicGenerationTask?.cancel()
            self.musicGenerationTask = nil
            self.playerNode?.stop()
            self.scheduledBuffers = 0
            self.scheduledChunkSpeeds.removeAll()
            self.currentChunkBakedSpeed = 1.0
            self.streamFinished = false
            if self.musicBranchAttached && self.musicCurrentVolume > 0.0005 {
                self.startMusicFadeOutLocked(duration: 0.25, action: .stop)
            } else {
                self.teardownMusicBranchLocked()
                self.scheduleEngineIdleStopLocked()
            }
        }

        if notify && wasSpeaking {
            DispatchQueue.main.async { self.onStateChange?(false) }
        }
    }

    /// Stops playback and terminates the local rewriter subprocess on app quit.
    func shutdown() {
        stop(notify: false)
        MakimaVoice.releaseIdleWorker()
        audioQueue.sync {
            idleStopWorkItem?.cancel()
            idleStopWorkItem = nil
            musicGenerationTask?.cancel()
            musicGenerationTask = nil
            teardownMusicBranchLocked()
            if tapInstalled {
                timePitchNode.map { safeRemoveTap(on: $0) }
                tapInstalled = false
            }
            playerNode?.stop()
            if let engine {
                // Here and now, since Yap is quitting. Let go of by the drain.
                engine.stop()
                AudioEngineRetirementDrain.shared.schedule(engine)
            }
            engine = nil
            playerNode = nil
            timePitchNode = nil
        }
        rewriter.terminateProcessImmediately()
    }

    // MARK: - Core pipeline

    @available(macOS 15.0, *)
    private func runSpeakPipeline(text: String, mode: Mode, voiceName: String, generation myGen: UInt64,
                                  privateReading: Bool, offlineOnly: Bool) async {
        let started = Date()
        do {
            let manager = try await ensurePhononReady(voiceName: voiceName, generation: myGen, offlineOnly: offlineOnly)
            guard isCurrent(myGen) else { return }

            let useFastPath = (mode == .verbatim) || SpeechFormatter.shouldFastPath(text)
            let rewriterReady: Bool
            if useFastPath {
                rewriterReady = false
            } else {
                // Wait up to 2.5 s for llama-server if warming up; if it's still compiling Metal shaders,
                // fall back to deterministic SpeechFormatter without killing background warm-up.
                rewriterReady = await rewriter.ensureReady(maxWaitSeconds: 2.5) { [weak self] status in
                    guard let self, self.isCurrent(myGen) else { return }
                    DispatchQueue.main.async {
                        self.onStatusMessage?("arrow.down.circle", status, nil)
                    }
                }
                guard isCurrent(myGen) else { return }
            }

            let session = try await manager.makeSession(voice: voiceName)
            guard isCurrent(myGen) else {
                await session.cancel()
                return
            }
            activeSession = session
            DispatchQueue.main.async {
                if self.isCurrent(myGen) { self.onStateChange?(true) }
            }

            try prepareAudioEngine()
            let tSpeechStart = Date()

            // Consumer task: streams 80 ms 24 kHz Float32 frames straight to AVAudioPlayerNode.
            let consumer = Task<Void, Error> { [weak self] in
                guard let self else { return }
                var loggedFirstAudio = false
                for try await frame in session.frames {
                    guard self.isCurrent(myGen) else { break }
                    if !loggedFirstAudio {
                        loggedFirstAudio = true
                        self.markFirstAudioStarted(generation: myGen)
                        let ttfaMs = Int((Date().timeIntervalSince(tSpeechStart) * 1000).rounded())
                        let path = privateReading ? "private+Phonon" : (rewriterReady ? "LFM2.5+Phonon" : "fast-rules+Phonon")
                        Log.info("speak: \(path) first audio in \(ttfaMs) ms (\(text.count) chars)")
                        if !privateReading { self.maybeStartNarrationMusic(for: text, generation: myGen) }
                    }
                    self.schedulePCM(frame.samples, generation: myGen)
                }
                self.markStreamFinished(generation: myGen)
            }

            if rewriterReady {
                var pending = ""
                var flushedFirst = false
                var spokenLog: [String] = []

                func enqueuePiece(_ raw: String) {
                    let cleaned = SpeechFormatter.clean(raw)
                    guard !cleaned.isEmpty else { return }
                    for chunk in SpeechFormatter.chunkForTTS(cleaned) {
                        spokenLog.append(chunk)
                        session.enqueue(chunk)
                    }
                }

                do {
                    let tokenStream = await rewriter.streamRewrite(text)
                    for try await token in tokenStream {
                        guard self.isCurrent(myGen) else { break }
                        pending += token
                        if let splitIdx = SpeechFormatter.findSplitIndex(in: pending, isFirstChunk: !flushedFirst) {
                            let piece = String(pending[..<splitIdx])
                            pending = String(pending[splitIdx...]).trimmingCharacters(in: .whitespaces)
                            flushedFirst = true
                            enqueuePiece(piece)
                        }
                    }
                    if isCurrent(myGen), !pending.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        enqueuePiece(pending)
                    }
                } catch is CancellationError {
                    await session.cancel()
                    consumer.cancel()
                    return
                } catch {
                    // If the local rewriter errored before emitting anything, seamlessly fall back to rules.
                    Log.info("speak: rewriter error (\(error.localizedDescription)); falling back to rules")
                    if !flushedFirst {
                        let cleaned = SpeechFormatter.clean(text)
                        for chunk in SpeechFormatter.chunkForTTS(cleaned) {
                            session.enqueue(chunk)
                        }
                    }
                }
            } else {
                // MAKIMA supplies speech-ready screen text or an exact saved message.
                let cleaned = privateReading ? text : SpeechFormatter.clean(text)
                for chunk in SpeechFormatter.chunkForTTS(cleaned) {
                    session.enqueue(chunk)
                }
            }

            session.finish()
            try await consumer.value
            let totalMs = Int((Date().timeIntervalSince(started) * 1000).rounded())
            Log.info("speak: synthesis finished in \(totalMs) ms")
        } catch is CancellationError {
            return
        } catch {
            if !privateReading { Log.info("speak failed: \(error.localizedDescription)") }
            guard isCurrent(myGen) else { return }
            _ = setStopped()
            DispatchQueue.main.async {
                self.onStateChange?(false)
                let message = offlineOnly ? "Couldn’t speak with an installed voice" : "Could not speak text"
                self.onStatusMessage?("exclamationmark.triangle", message, nil)
            }
        }
    }

    private func textForVoice(_ text: String, mode: Mode, voice: SpeakOptions, generation myGen: UInt64) async -> String {
        // Reword dense English markdown/code for speech in `.smart` mode, matching Phonon Read Aloud.
        // For expressive engines (`Chatterbox Nano` / `NeuTTS-2E`), also allow tasteful inline tags.
        let isEnglish = voice.language == nil || voice.language?.lowercased().hasPrefix("en") == true
        let expressiveStyle: SpeechRewriter.ExpressiveStyle = {
            if voice.engine.supportsInlineParalinguistics { return .paralinguisticTags }
            if voice.engine.supportsEmotion && voice.emotion == nil { return .sentenceEmotions }
            return .none
        }()
        var spokenText = text
        let wantsRewrite = mode == .smart && isEnglish
            && (!SpeechFormatter.shouldFastPath(text) || expressiveStyle != .none)
        if wantsRewrite, await rewriter.ensureReady(maxWaitSeconds: 2.5) {
            guard isCurrent(myGen) else { return text }
            var rewritten = ""
            do {
                for try await piece in await rewriter.streamRewrite(text, expressiveStyle: expressiveStyle) {
                    guard isCurrent(myGen) else { return text }
                    rewritten += piece
                }
                let trimmedRewritten = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedRewritten.isEmpty {
                    spokenText = trimmedRewritten
                }
            } catch {
                Log.info("speak (\(voice.engine.rawValue)): LFM2.5 rewrite failed (\(error.localizedDescription)); using raw text")
            }
        }
        return spokenText
    }

    /// Non-default engines synthesize sentence-sized pieces and schedule each one as soon as it is
    /// ready, at the engine's own sample rate (24 kHz NeuTTS / Chatterbox, 44.1 kHz Supertonic-3).
    private func runExpressivePipeline(text: String, mode: Mode, voice: SpeakOptions, generation myGen: UInt64) async {
        let started = Date()
        let tts = ExpressiveTTS.shared
        do {
            DispatchQueue.main.async {
                if self.isCurrent(myGen) {
                    self.onStatusMessage?("waveform", "Loading voice…", voice.engine.displayName)
                }
            }
            try await tts.prepare(voice)
            guard isCurrent(myGen) else { return }

            let spokenText = await textForVoice(text, mode: mode, voice: voice, generation: myGen)
            guard isCurrent(myGen) else { return }

            try prepareAudioEngine(sampleRate: Double(voice.engine.sampleRate))
            DispatchQueue.main.async {
                if self.isCurrent(myGen) { self.onStateChange?(true) }
            }

            let firstAudio = OnceFlag()
            let finalSpokenText = spokenText
            let spokenCharCount = finalSpokenText.count
            try await tts.synthesize(
                finalSpokenText,
                options: voice,
                speedProvider: { [weak self] in self?.playbackRate ?? 1.0 }
            ) { [weak self] chunk in
                guard let self, self.isCurrent(myGen) else { return false }
                self.schedulePCM(chunk.samples, bakedSpeed: chunk.bakedSpeed, generation: myGen)
                if firstAudio.claim() {
                    self.markFirstAudioStarted(generation: myGen)
                    let ms = Int((Date().timeIntervalSince(started) * 1000).rounded())
                    Log.info("speak: \(voice.engine.rawValue) first audio in \(ms) ms (\(spokenCharCount) chars)")
                    self.maybeStartNarrationMusic(for: finalSpokenText, generation: myGen)
                }
                return true
            }
            markStreamFinished(generation: myGen)
            let totalMs = Int((Date().timeIntervalSince(started) * 1000).rounded())
            Log.info("speak: \(voice.engine.rawValue) synthesis finished in \(totalMs) ms")
        } catch is CancellationError {
            return
        } catch {
            Log.info("speak (\(voice.engine.rawValue)) failed: \(error.localizedDescription)")
            guard isCurrent(myGen) else { return }
            _ = setStopped()
            let message = (error as? SpeakError)?.errorDescription ?? "Could not speak text"
            DispatchQueue.main.async {
                self.onStateChange?(false)
                self.onStatusMessage?("exclamationmark.triangle", message, voice.engine.displayName)
            }
        }
    }

    @available(macOS 15.0, *)
    static func loadLocalPhonon(_ manager: PocketTtsSmallManager, roots: ModelStorageRoots) async throws {
        let pack = roots.ttsModelsRoot.appendingPathComponent(Repo.pocketTts.folderName)
            .appendingPathComponent(PocketTtsSmallModel.phonon31m.repoSubdirectory)
        // initialize() installs a missing pack. A hands-free request must never trigger that.
        try await manager.load(from: pack)
    }

    @available(macOS 15.0, *)
    private func ensurePhononReady(voiceName: String, generation myGen: UInt64,
                                   offlineOnly: Bool) async throws -> PocketTtsSmallManager {
        let defaultVoice = TTSEngineID.phonon.defaultSpeaker ?? "en_us_Everly"
        if let existing = phononStorage as? PocketTtsSmallManager, phononReady {
            if warmedPhononVoice != voiceName {
                _ = try? await existing.synthesizeSamples(text: "Hi.", voice: voiceName, seed: 42)
                warmedPhononVoice = voiceName
            }
            return existing
        }
        DispatchQueue.main.async {
            if self.isCurrent(myGen) {
                self.onStatusMessage?("waveform", "Loading voice…", "Phonon 31M")
            }
        }
        let manager = (phononStorage as? PocketTtsSmallManager)
            ?? PocketTtsSmallManager(model: .phonon31m, defaultVoice: defaultVoice)
        phononStorage = manager
        if offlineOnly {
            try await Self.loadLocalPhonon(manager, roots: .live)
        } else {
            try await manager.initialize()
        }
        if warmedPhononVoice != voiceName {
            // Prefill the selected voice KV snapshot once so every utterance starts in ~10 ms.
            _ = try await manager.synthesizeSamples(text: "Hi.", voice: voiceName, seed: 42)
            warmedPhononVoice = voiceName
        }
        phononReady = true
        return manager
    }

    // MARK: - AVAudioEngine streaming playback

    /// Phonon / NeuTTS / Chatterbox play at 24 kHz (the default); Supertonic-3 at 44.1 kHz. A rate
    /// change rewires the player → time-pitch → mixer graph; the same rate reuses it untouched.
    private func prepareAudioEngine(sampleRate: Double = 24_000) throws {
        try audioQueue.sync {
            idleStopWorkItem?.cancel()
            idleStopWorkItem = nil
            musicGenerationTask?.cancel()
            musicGenerationTask = nil
            teardownMusicBranchLocked()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
                throw NSError(domain: "Speaker", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"])
            }
            if engine == nil {
                let eng = AVAudioEngine()
                let node = AVAudioPlayerNode()
                let pitch = AVAudioUnitTimePitch()
                pitch.pitch = 0
                pitch.rate = playbackRate
                eng.attach(node)
                eng.attach(pitch)
                eng.connect(node, to: pitch, format: format)
                eng.connect(pitch, to: eng.mainMixerNode, format: format)
                self.tapInstalled = installLevelTap(on: pitch, format: format)
                self.engine = eng
                self.playerNode = node
                self.timePitchNode = pitch
                self.playbackFormat = format
            } else if let current = playbackFormat, current.sampleRate != sampleRate,
                let eng = engine, let node = playerNode, let pitch = timePitchNode
            {
                node.stop()
                eng.stop()
                if tapInstalled {
                    safeRemoveTap(on: pitch)
                    tapInstalled = false
                }
                eng.disconnectNodeOutput(node)
                eng.disconnectNodeOutput(pitch)
                eng.connect(node, to: pitch, format: format)
                eng.connect(pitch, to: eng.mainMixerNode, format: format)
                self.tapInstalled = installLevelTap(on: pitch, format: format)
                self.playbackFormat = format
            } else if !tapInstalled, let pitch = timePitchNode, let current = playbackFormat {
                self.tapInstalled = installLevelTap(on: pitch, format: current)
            }
            guard let eng = engine, let node = playerNode else { return }
            currentChunkBakedSpeed = 1.0
            scheduledChunkSpeeds.removeAll()
            timePitchNode?.rate = Self.effectiveTimePitchRate(targetRate: playbackRate, bakedSpeed: 1.0)
            if !eng.isRunning {
                try safeStart(eng)
            }
            node.stop()
            scheduledBuffers = 0
            streamFinished = false
            if !isPaused {
                node.play()
            }
        }
    }

    /// Runs on `audioQueue`: stops `AVAudioEngine` and removes the level tap after 2 s of idle
    /// silence so `coreaudiod` stops waking at ~47 Hz once Read Aloud finishes.
    private func scheduleEngineIdleStopLocked() {
        idleStopWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idleStopWorkItem = nil
            guard !self.isSpeaking, self.scheduledBuffers == 0, !self.musicIsFadingOut else { return }
            self.teardownMusicBranchLocked()
            if self.tapInstalled {
                self.timePitchNode.map { safeRemoveTap(on: $0) }
                self.tapInstalled = false
            }
            self.playerNode?.stop()
            if self.engine?.isRunning == true {
                self.engine?.stop()
            }
            self.setLevel(0)
        }
        idleStopWorkItem = item
        audioQueue.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    /// Only what the level meter shows depends on this, so Yap speaks without it.
    private func installLevelTap(on pitch: AVAudioUnitTimePitch, format: AVAudioFormat) -> Bool {
        let onBuffer: AVAudioNodeTapBlock = { [weak self] buffer, _ in
            guard let self else { return }
            if self.isPaused || !self.isSpeaking {
                self.setLevel(0)
                return
            }
            let count = Int(buffer.frameLength)
            guard count > 0, let channel = buffer.floatChannelData?[0] else {
                self.setLevel(0)
                return
            }
            var sumSq: Float = 0
            for i in 0..<count {
                let s = channel[i]
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Float(count))
            self.ingestPlaybackAudio(
                samples: UnsafeBufferPointer(start: channel, count: count),
                sampleRate: buffer.format.sampleRate,
                rawRMS: rms,
                level: min(1.0, rms * 5.5))
        }
        do {
            try safeInstallTap(on: pitch, bufferSize: 1024, format: format, block: onBuffer)
            return true
        } catch {
            Log.info("speak: no level meter (\(error.localizedDescription))")
            return false
        }
    }

    private func schedulePCM(_ samples: [Float], bakedSpeed: Float = 1.0, generation myGen: UInt64) {
        guard !samples.isEmpty else { return }
        audioQueue.async { [weak self] in
            guard let self, self.isCurrent(myGen),
                let format = self.playbackFormat, let node = self.playerNode
            else { return }

            let count = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
                let channel = buffer.floatChannelData?[0]
            else { return }
            buffer.frameLength = count
            samples.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                channel.update(from: base, count: samples.count)
            }

            if self.scheduledChunkSpeeds.isEmpty {
                self.currentChunkBakedSpeed = bakedSpeed
                self.timePitchNode?.rate = Self.effectiveTimePitchRate(
                    targetRate: self.playbackRate, bakedSpeed: bakedSpeed)
            }
            self.scheduledChunkSpeeds.append(bakedSpeed)
            self.scheduledBuffers += 1
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.audioQueue.async {
                    guard self.isCurrent(myGen) else { return }
                    self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                    if !self.scheduledChunkSpeeds.isEmpty {
                        self.scheduledChunkSpeeds.removeFirst()
                    }
                    if let nextBaked = self.scheduledChunkSpeeds.first {
                        self.currentChunkBakedSpeed = nextBaked
                        self.timePitchNode?.rate = Self.effectiveTimePitchRate(
                            targetRate: self.playbackRate, bakedSpeed: nextBaked)
                    } else {
                        self.currentChunkBakedSpeed = 1.0
                    }
                    if self.scheduledBuffers == 0 {
                        self.setLevel(0)
                        if self.streamFinished {
                            _ = self.setStopped(finishedNaturally: true)
                            self.finishMusicAtNarrationEndLocked()
                            DispatchQueue.main.async { self.onStateChange?(false) }
                        }
                    }
                }
            }
            if !node.isPlaying && !self.isPaused {
                node.play()
            }
        }
    }

    private func markStreamFinished(generation myGen: UInt64) {
        audioQueue.async { [weak self] in
            guard let self, self.isCurrent(myGen) else { return }
            self.streamFinished = true
            if self.scheduledBuffers == 0 {
                self.setLevel(0)
                _ = self.setStopped(finishedNaturally: true)
                self.finishMusicAtNarrationEndLocked()
                DispatchQueue.main.async { self.onStateChange?(false) }
            }
        }
    }

    // MARK: - Background music branch (>20 s narration, pause-anchored fade-in, ducking)

    private func maybeStartNarrationMusic(for text: String, generation myGen: UInt64) {
        guard narrationMusicEnabled,
            NarrationMusicClient.isModelCached(),
            NarrationMusicClient.isBinaryAvailable()
        else { return }

        let estimated = NarrationMusicMoodSelector.estimatedDurationSeconds(for: text, playbackRate: playbackRate)
        guard NarrationMusicMoodSelector.shouldEnableMusic(estimatedSeconds: estimated) else { return }

        let hour = Calendar.current.component(.hour, from: Date())
        let selection = NarrationMusicMoodSelector.select(for: text, hourOfDay: hour)
        let startUptime = ProcessInfo.processInfo.systemUptime

        audioQueue.async { [weak self] in
            guard let self, self.isCurrent(myGen) else { return }
            self.musicGenerationTask?.cancel()
            self.musicActiveGen = myGen
            self.musicNarrationStartUptime = startUptime
            self.musicPausedAccumulatedSeconds = 0
            self.musicPauseStartedUptime = nil
            self.musicResumeRampStartUptime = nil
            self.musicFadeAnchorSeconds = nil
            self.musicDuckEnvelope = 1.0
            self.musicMuteGain = self.isMusicMuted ? 0.0 : 1.0
            self.musicMuteRamp = nil
            self.musicActiveGenre = selection.genre

            // Launch asynchronously ~0.9 s after first voice audio so Phonon's ~10 ms TTFA is never delayed.
            self.musicGenerationTask = Task.detached(priority: .utility) { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(900))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.isCurrent(myGen) else { return }
                do {
                    let bed = try await NarrationMusicClient.shared.generateBed(
                        genre: selection.genre,
                        seed: selection.seed,
                        seconds: 22.0)
                    guard !Task.isCancelled, self.isCurrent(myGen) else { return }
                    self.audioQueue.async { [weak self] in
                        self?.attachAndStartMusicLocked(bed: bed, generation: myGen)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    Log.info("speak music: generation skipped (\(error.localizedDescription))")
                }
            }
        }
    }

    /// Runs on `audioQueue`: lazily attaches `musicPlayerNode → musicEQNode → musicMixerNode → mainMixerNode`
    /// (bypassing `timePitchNode`) and starts the 30 Hz fade-in & ducking envelope timer.
    private func attachAndStartMusicLocked(bed: NarrationMusicBed, generation myGen: UInt64) {
        guard isCurrent(myGen), musicActiveGen == myGen, let eng = engine else { return }
        guard let buffer = bed.makePCMBuffer() else { return }

        detachMusicNodesLocked()

        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 4)
        configureSpeechScoopEQ(eq)
        let mixer = AVAudioMixerNode()
        mixer.outputVolume = 0

        eng.attach(player)
        eng.attach(eq)
        eng.attach(mixer)

        let format = buffer.format
        eng.connect(player, to: eq, format: format)
        eng.connect(eq, to: mixer, format: format)
        eng.connect(mixer, to: eng.mainMixerNode, format: format)

        if !eng.isRunning {
            try? eng.start()
        }

        musicPlayerNode = player
        musicEQNode = eq
        musicMixerNode = mixer
        musicBranchAttached = true
        musicBedPostEQPerceptualRMS = bed.postEQPerceptualRMS
        musicCurrentVolume = 0
        musicIsFadingOut = false
        musicFadeOutAction = .none
        musicActiveGenre = bed.genre
        refreshMusicBaseGainLocked()

        player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
        if !isPaused {
            player.play()
            musicStartedPlaying = true
            startMusicEnvelopeTimerLocked()
        }
    }

    /// Configures Yap's speech-band EQ scoop so voice stays crystal-clear over music:
    /// HPF 85 Hz, `-2.5 dB` @ 500 Hz (Q=1.0), `-3.5 dB` @ 2.2 kHz (Q=0.8), LPF 10 kHz.
    private func configureSpeechScoopEQ(_ eq: AVAudioUnitEQ) {
        guard eq.bands.count >= 4 else { return }
        let hpf = eq.bands[0]
        hpf.filterType = .highPass
        hpf.frequency = 85
        hpf.bypass = false

        let scoopLow = eq.bands[1]
        scoopLow.filterType = .parametric
        scoopLow.frequency = 500
        scoopLow.gain = -2.5
        scoopLow.bandwidth = NarrationMusicMoodSelector.octaveBandwidth(forQ: 1.0)
        scoopLow.bypass = false

        let scoopPresence = eq.bands[2]
        scoopPresence.filterType = .parametric
        scoopPresence.frequency = 2_200
        scoopPresence.gain = -3.5
        scoopPresence.bandwidth = NarrationMusicMoodSelector.octaveBandwidth(forQ: 0.8)
        scoopPresence.bypass = false

        let lpf = eq.bands[3]
        lpf.filterType = .lowPass
        lpf.frequency = 10_000
        lpf.bypass = false
    }

    private func refreshMusicBaseGainLocked() {
        guard musicBedPostEQPerceptualRMS > 1e-6 else { return }
        let voiceRMS = measuredActiveVoiceRMS()
        musicBaseGain = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: musicBedPostEQPerceptualRMS,
            voiceRMS: voiceRMS,
            level: narrationMusicLevel)
    }

    private func startMusicEnvelopeTimerLocked() {
        musicEnvelopeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            self?.tickMusicEnvelopeLocked()
        }
        musicEnvelopeTimer = timer
        timer.resume()
    }

    private func tickMusicEnvelopeLocked() {
        guard musicBranchAttached, let mixer = musicMixerNode else {
            musicEnvelopeTimer?.cancel()
            musicEnvelopeTimer = nil
            return
        }

        let now = ProcessInfo.processInfo.systemUptime

        // 1. Handle pause / stop / natural tail fade-outs cleanly.
        if musicIsFadingOut {
            let elapsedFade = now - musicFadeOutStartUptime
            let dur = max(0.01, musicFadeOutDuration)
            let progress = min(1.0, max(0.0, elapsedFade / dur))
            // Smooth cosine fade-out to zero.
            let curve = Float(0.5 * (1.0 + cos(Double.pi * progress)))
            let vol = musicFadeOutStartVolume * curve
            musicCurrentVolume = vol
            mixer.outputVolume = vol
            if progress >= 1.0 {
                let action = musicFadeOutAction
                musicIsFadingOut = false
                musicFadeOutAction = .none
                musicCurrentVolume = 0
                mixer.outputVolume = 0
                switch action {
                case .pause:
                    musicPlayerNode?.pause()
                    musicEnvelopeTimer?.cancel()
                    musicEnvelopeTimer = nil
                case .stop, .tailEnd:
                    teardownMusicBranchLocked()
                    scheduleEngineIdleStopLocked()
                case .none:
                    break
                }
            }
            return
        }

        guard isCurrent(musicActiveGen), !isPaused else { return }

        // 2. Pause-anchored 8–10 s S-curve fade-in.
        let elapsed = max(0, now - musicNarrationStartUptime - musicPausedAccumulatedSeconds)
        let currentVoiceLevel = level

        if musicFadeAnchorSeconds == nil, elapsed >= NarrationMusicMoodSelector.fadeInWindowStartSeconds {
            let isVoiceDip = currentVoiceLevel < 0.08
            let reachedFallback = elapsed >= NarrationMusicMoodSelector.fadeInWindowFallbackSeconds
            if isVoiceDip || reachedFallback {
                musicFadeAnchorSeconds = elapsed
                refreshMusicBaseGainLocked()
                let genreName = musicActiveGenre?.rawValue ?? "unknown"
                Log.info(
                    "speak music: fade-in anchored at \(String(format: "%.2f", elapsed))s "
                        + "(genre=\(genreName), level=\(narrationMusicLevel.rawValue), baseGain=\(String(format: "%.3f", musicBaseGain)))"
                )
            }
        }

        let fadeGain: Float
        if let anchor = musicFadeAnchorSeconds {
            fadeGain = NarrationMusicMoodSelector.fadeInGain(
                elapsedSeconds: elapsed,
                anchorSeconds: anchor,
                rampDuration: NarrationMusicMoodSelector.defaultFadeInRampSeconds)
            let fadeProgress = NarrationMusicMoodSelector.fadeInProgress(
                elapsedSeconds: elapsed,
                anchorSeconds: anchor,
                rampDuration: NarrationMusicMoodSelector.defaultFadeInRampSeconds)
            updateMusicState(isActive: true, fadeProgress: fadeProgress)
        } else {
            fadeGain = 0
        }

        // 3. Phrase-aware ducking (120 ms attack to -2.5 dB under active speech; 700 ms release to +2.0 dB bloom in pauses).
        let dt = 1.0 / 30.0
        let speechActive = currentVoiceLevel >= 0.08
        let duckTarget: Float = speechActive
            ? pow(10.0, NarrationMusicLevel.speechDuckDB / 20.0)
            : pow(10.0, NarrationMusicLevel.pauseBloomDB / 20.0)
        let tau = speechActive ? 0.120 : 0.700
        let alpha = Float(1.0 - exp(-dt / tau))
        musicDuckEnvelope += alpha * (duckTarget - musicDuckEnvelope)

        // 4. Optional short 180 ms de-click ramp when resuming from pause.
        let resumeGain: Float
        if let resumeStart = musicResumeRampStartUptime {
            let t = min(1.0, max(0.0, (now - resumeStart) / 0.18))
            resumeGain = Float(t)
            if t >= 1.0 { musicResumeRampStartUptime = nil }
        } else {
            resumeGain = 1.0
        }

        // 5. Smooth click-to-mute / unmute ramp (150 ms fade down, 200 ms fade back up).
        if let ramp = musicMuteRamp {
            let eval = ramp.evaluate(at: now)
            musicMuteGain = eval.value
            if eval.finished {
                musicMuteRamp = nil
            }
        } else {
            musicMuteGain = isMusicMuted ? 0.0 : 1.0
        }

        let vol = min(2.0, max(0.0, musicBaseGain * fadeGain * musicDuckEnvelope * resumeGain * musicMuteGain))
        musicCurrentVolume = vol
        mixer.outputVolume = vol
    }

    private func startMusicFadeOutLocked(duration: TimeInterval, action: MusicFadeOutAction) {
        guard musicBranchAttached else {
            if action == .stop || action == .tailEnd {
                scheduleEngineIdleStopLocked()
            }
            return
        }
        idleStopWorkItem?.cancel()
        idleStopWorkItem = nil
        musicIsFadingOut = true
        musicFadeOutAction = action
        musicFadeOutStartUptime = ProcessInfo.processInfo.systemUptime
        musicFadeOutDuration = duration
        musicFadeOutStartVolume = musicCurrentVolume
        if musicEnvelopeTimer == nil {
            startMusicEnvelopeTimerLocked()
        }
    }

    private func handleMusicPauseLocked() {
        guard musicActiveGen != 0 else { return }
        if musicPauseStartedUptime == nil {
            musicPauseStartedUptime = ProcessInfo.processInfo.systemUptime
        }
        guard musicBranchAttached else { return }
        if musicCurrentVolume > 0.0005 {
            startMusicFadeOutLocked(duration: 0.15, action: .pause)
        } else {
            musicPlayerNode?.pause()
            musicEnvelopeTimer?.cancel()
            musicEnvelopeTimer = nil
        }
    }

    private func handleMusicResumeLocked() {
        if let pausedAt = musicPauseStartedUptime {
            musicPausedAccumulatedSeconds += max(0, ProcessInfo.processInfo.systemUptime - pausedAt)
            musicPauseStartedUptime = nil
        }
        guard musicBranchAttached, isCurrent(musicActiveGen), let player = musicPlayerNode else { return }
        if musicIsFadingOut && musicFadeOutAction == .pause {
            musicIsFadingOut = false
            musicFadeOutAction = .none
        }
        if !player.isPlaying {
            musicResumeRampStartUptime = ProcessInfo.processInfo.systemUptime
            player.play()
            musicStartedPlaying = true
        }
        if musicEnvelopeTimer == nil {
            startMusicEnvelopeTimerLocked()
        }
    }

    private func finishMusicAtNarrationEndLocked() {
        musicGenerationTask?.cancel()
        musicGenerationTask = nil
        if musicBranchAttached && musicCurrentVolume > 0.0005 {
            // Gentle 2.2 s music tail fade-out after the final spoken buffer finishes.
            startMusicFadeOutLocked(duration: 2.2, action: .tailEnd)
        } else {
            teardownMusicBranchLocked()
            scheduleEngineIdleStopLocked()
        }
    }

    private func detachMusicNodesLocked() {
        musicEnvelopeTimer?.cancel()
        musicEnvelopeTimer = nil
        musicIsFadingOut = false
        musicFadeOutAction = .none
        musicStartedPlaying = false
        musicCurrentVolume = 0
        if let player = musicPlayerNode {
            player.stop()
        }
        if let eng = engine {
            if let player = musicPlayerNode { eng.detach(player) }
            if let eq = musicEQNode { eng.detach(eq) }
            if let mixer = musicMixerNode { eng.detach(mixer) }
        }
        musicPlayerNode = nil
        musicEQNode = nil
        musicMixerNode = nil
        musicBranchAttached = false
    }

    private func teardownMusicBranchLocked() {
        detachMusicNodesLocked()
        musicFadeAnchorSeconds = nil
        musicPauseStartedUptime = nil
        musicResumeRampStartUptime = nil
        musicMuteRamp = nil
        musicMuteGain = 1.0
        musicBedPostEQPerceptualRMS = 0
        musicBaseGain = 0
        musicActiveGenre = nil
        updateMusicState(isActive: false, fadeProgress: 0)
    }

    private func measuredActiveVoiceRMS() -> Float {
        lock.lock()
        let sumSq = _voiceActiveSumSq
        let frames = _voiceActiveFrames
        lock.unlock()
        // Need at least ~1 s of active voice frames; otherwise fall back to typical Phonon speech RMS.
        guard frames >= 24_000, sumSq > 0 else { return 0.09 }
        let rms = Float(sqrt(sumSq / Double(frames)))
        return min(0.45, max(0.025, rms))
    }

    // MARK: - Thread-safe state helpers

    private func updateMusicState(
        isActive: Bool? = nil,
        fadeProgress: Float? = nil,
        isMuted: Bool? = nil,
        forceNotify: Bool = false
    ) {
        let stateToNotify: MusicState? = {
            lock.lock()
            defer { lock.unlock() }
            if let isActive { _isMusicActive = isActive }
            if let fadeProgress { _musicFadeProgress = min(1.0, max(0.0, fadeProgress)) }
            if let isMuted { _isMusicMuted = isMuted }
            let next = MusicState(
                isActive: _isMusicActive,
                fadeProgress: _musicFadeProgress,
                isMuted: _isMusicMuted)
            let prev = _lastNotifiedMusicState
            let progressChanged = abs(next.fadeProgress - prev.fadeProgress) >= 0.01
                || (next.fadeProgress != prev.fadeProgress && (next.fadeProgress <= 0 || next.fadeProgress >= 1))
            let shouldNotify = forceNotify
                || next.isActive != prev.isActive
                || next.isMuted != prev.isMuted
                || progressChanged
            guard shouldNotify else { return nil }
            _lastNotifiedMusicState = next
            return next
        }()
        if let stateToNotify {
            DispatchQueue.main.async { [weak self] in
                self?.onMusicStateChange?(stateToNotify)
            }
        }
    }

    private func nextGeneration(speaking: Bool) -> UInt64 {
        let notifyReset: MusicState?
        let gen: UInt64
        lock.lock()
        generation &+= 1
        gen = generation
        _isSpeaking = speaking
        _isPaused = false
        _hasStartedAudio = false
        _didFinishNaturally = false
        _isMusicActive = false
        _musicFadeProgress = 0
        _isMusicMuted = false
        _level = 0
        _voiceActiveSumSq = 0
        _voiceActiveFrames = 0
        waveformBuffer.reset()
        if _lastNotifiedMusicState != .inactive {
            _lastNotifiedMusicState = .inactive
            notifyReset = .inactive
        } else {
            notifyReset = nil
        }
        lock.unlock()
        if let notifyReset {
            DispatchQueue.main.async { [weak self] in
                self?.onMusicStateChange?(notifyReset)
            }
        }
        return gen
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == gen && _isSpeaking
    }

    private func setStopped(finishedNaturally: Bool = false) -> Bool {
        let notifyReset: MusicState?
        let was: Bool
        lock.lock()
        was = _isSpeaking
        generation &+= 1
        _isSpeaking = false
        _isPaused = false
        _hasStartedAudio = false
        _didFinishNaturally = finishedNaturally
        _isMusicActive = false
        _musicFadeProgress = 0
        _isMusicMuted = false
        _level = 0
        waveformBuffer.reset()
        if _lastNotifiedMusicState != .inactive {
            _lastNotifiedMusicState = .inactive
            notifyReset = .inactive
        } else {
            notifyReset = nil
        }
        lock.unlock()
        if let notifyReset {
            DispatchQueue.main.async { [weak self] in
                self?.onMusicStateChange?(notifyReset)
            }
        }
        return was
    }

    private func markFirstAudioStarted(generation myGen: UInt64) {
        let shouldNotify: Bool = {
            lock.lock()
            defer { lock.unlock() }
            guard generation == myGen, _isSpeaking, !_hasStartedAudio else { return false }
            _hasStartedAudio = true
            return true
        }()
        if shouldNotify {
            DispatchQueue.main.async { [weak self] in
                self?.onFirstAudio?()
            }
        }
    }

    private func setLevel(_ value: Float) {
        lock.lock()
        _level = _isPaused ? 0 : value
        if value <= 0 || _isPaused { waveformBuffer.reset() }
        lock.unlock()
    }

    private func ingestPlaybackAudio(
        samples: UnsafeBufferPointer<Float>,
        sampleRate: Double,
        rawRMS: Float,
        level: Float
    ) {
        lock.lock()
        if _isPaused || !_isSpeaking {
            _level = 0
            waveformBuffer.reset()
        } else {
            _level = level
            if rawRMS > 0.015 {
                _voiceActiveSumSq += Double(rawRMS * rawRMS) * Double(samples.count)
                _voiceActiveFrames += samples.count
            }
            waveformBuffer.ingest(samples: samples, sampleRate: sampleRate, noiseFloor: 0.002)
        }
        lock.unlock()
    }
}

/// Tracks narration state across a dictation take so starting dictation auto-pauses active narration
/// and restores either active playback or the previously-paused HUD state once dictation finishes.
struct NarrationInterruptionTracker: Equatable {
    enum PriorState: Equatable {
        case none
        case wasPlaying
        case wasPaused
    }

    enum RestoreAction: Equatable {
        case none
        case resumePlaying
        case showPaused
    }

    private(set) var priorState: PriorState = .none

    /// Records the pre-dictation narration state. Returns `true` when active playback should be paused.
    mutating func beginDictation(isSpeaking: Bool, isPaused: Bool) -> Bool {
        guard isSpeaking else {
            priorState = .none
            return false
        }
        if isPaused {
            priorState = .wasPaused
            return false
        } else {
            priorState = .wasPlaying
            return true
        }
    }

    /// Computes how narration should be restored when dictation finishes or cancels.
    mutating func endDictation(isSpeaking: Bool) -> RestoreAction {
        let saved = priorState
        priorState = .none
        guard isSpeaking else { return .none }
        switch saved {
        case .none: return .none
        case .wasPlaying: return .resumePlaying
        case .wasPaused: return .showPaused
        }
    }

    /// Demotes an active auto-pause into a kept-paused state (e.g. when hands-free dictation is
    /// promoted into a live meeting recording, where auto-resuming TTS would bleed into the mic).
    mutating func keepPausedAfterDictation() {
        if priorState == .wasPlaying {
            priorState = .wasPaused
        }
    }

    mutating func reset() {
        priorState = .none
    }
}

extension Speaker: MakimaPlayback {
    /// FluidAudio 0.18.4 logs normalized TTS chunks at info level. Its logging
    /// threshold is process-wide. Set it before any opt-in ASR or TTS can start.
    static func configureMakimaLogging(environment: [String: String], enabled: Bool = false) {
        guard enabled || environment["YAP_MAKIMA_HANDSFREE"] == "1" || environment["YAP_MAKIMA_VOICE"] == "1" else { return }
        AppLogger.minimumLevel = max(AppLogger.minimumLevel, .warning)
    }

    var playbackID: UInt64? {
        lock.withLock { _isSpeaking ? generation : nil }
    }

    func readPrivately(_ text: String) {
        let voice = privateNarrationVoice()
        speak(text, mode: .verbatim, voice: voice?.engine == .caramel ? voice : nil, privateReading: true)
    }
    func stopReading() { stop() }
}
