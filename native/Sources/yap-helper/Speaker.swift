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

    /// Called on the main thread when playback begins, pauses/resumes, changes speed, or ends.
    var onStateChange: ((Bool) -> Void)?
    var onStatusMessage: ((String, String, String?) -> Void)?

    private let lock = NSLock()
    private var _isSpeaking = false
    private var _isPaused = false
    private var _playbackRate: Float = 1.0
    private var _level: Float = 0
    private var _didFinishNaturally = false
    private var _lastSpokenText: String?
    private var _lastSpokenMode: Mode = .smart
    private var _lastSpokenVoice: SpeakOptions?
    private var waveformBuffer = AudioWaveformBuffer()
    private var generation: UInt64 = 0

    var isSpeaking: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSpeaking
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
    private var streamFinished = false
    /// Delayed engine stop scheduled on `audioQueue` once playback goes idle so `coreaudiod`
    /// never keeps firing a 1024-frame tap while Read Aloud is silent.
    private var idleStopWorkItem: DispatchWorkItem?

    // Held via AnyObject so this class builds cleanly under macOS 14 deployment target while
    // running Phonon 31M (`PocketTtsSmallManager`) on macOS 15+.
    private var phononStorage: AnyObject?
    private var phononReady = false
    private var voiceWarmed = false

    /// Begins reading `text` aloud. Stops any currently playing speech first.
    /// `voice` selects a non-default engine (NeuTTS-2E, Supertonic-3, Chatterbox); nil or Phonon
    /// keeps the streaming Phonon fast path exactly as before.
    func speak(_ text: String, mode: Mode = .smart, voice: SpeakOptions? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async {
                self.onStatusMessage?("clipboard", "Nothing selected or copied", nil)
            }
            return
        }

        if let voice, voice.engine != .phonon {
            speakExpressive(trimmed, mode: mode, voice: voice)
            return
        }

        guard #available(macOS 15.0, *) else {
            DispatchQueue.main.async {
                self.onStatusMessage?("exclamationmark.triangle", "Speech requires macOS 15+", nil)
            }
            return
        }

        lock.lock()
        _lastSpokenText = trimmed
        _lastSpokenMode = mode
        _lastSpokenVoice = nil
        lock.unlock()

        stop(notify: false)
        let myGen = nextGeneration(speaking: true)
        DispatchQueue.main.async { self.onStateChange?(true) }

        activeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.runSpeakPipeline(text: trimmed, mode: mode, generation: myGen)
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
            } else {
                guard self.isSpeaking && !self.isPaused else { return }
                if let eng = self.engine, !eng.isRunning {
                    try? eng.start()
                }
                if self.scheduledBuffers == 0 && self.streamFinished {
                    self.setLevel(0)
                    _ = self.setStopped(finishedNaturally: true)
                    DispatchQueue.main.async { self.onStateChange?(false) }
                    return
                }
                self.playerNode?.play()
            }
        }
        if notify {
            DispatchQueue.main.async { self.onStateChange?(true) }
        }
    }

    func togglePause() {
        setPaused(!isPaused)
    }

    /// Sets playback speed (pitch-preserved via `AVAudioUnitTimePitch`).
    func setPlaybackRate(_ rate: Float) {
        let clamped = Self.clampedRate(rate)
        lock.lock()
        _playbackRate = clamped
        let speaking = _isSpeaking
        lock.unlock()

        audioQueue.async { [weak self] in
            self?.timePitchNode?.rate = clamped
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
            self.playerNode?.stop()
            self.scheduledBuffers = 0
            self.streamFinished = false
            self.scheduleEngineIdleStopLocked()
        }

        if notify && wasSpeaking {
            DispatchQueue.main.async { self.onStateChange?(false) }
        }
    }

    /// Stops playback and terminates the local rewriter subprocess on app quit.
    func shutdown() {
        stop(notify: false)
        audioQueue.sync {
            idleStopWorkItem?.cancel()
            idleStopWorkItem = nil
            if tapInstalled {
                timePitchNode?.removeTap(onBus: 0)
                tapInstalled = false
            }
            playerNode?.stop()
            engine?.stop()
            engine = nil
            playerNode = nil
            timePitchNode = nil
        }
        rewriter.terminateProcessImmediately()
    }

    // MARK: - Core pipeline

    @available(macOS 15.0, *)
    private func runSpeakPipeline(text: String, mode: Mode, generation myGen: UInt64) async {
        let started = Date()
        do {
            let manager = try await ensurePhononReady(generation: myGen)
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

            let session = try await manager.makeSession(voice: "en_us_Zoey")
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
                        let ttfaMs = Int((Date().timeIntervalSince(tSpeechStart) * 1000).rounded())
                        let path = rewriterReady ? "LFM2.5+Phonon" : "fast-rules+Phonon"
                        Log.info("speak: \(path) first audio in \(ttfaMs) ms (\(text.count) chars)")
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
                let cleaned = SpeechFormatter.clean(text)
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
            Log.info("speak failed: \(error.localizedDescription)")
            guard isCurrent(myGen) else { return }
            _ = setStopped()
            DispatchQueue.main.async {
                self.onStateChange?(false)
                self.onStatusMessage?("exclamationmark.triangle", "Could not speak text", nil)
            }
        }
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

            // Reword dense English markdown/code for speech in `.smart` mode, matching Phonon Read Aloud.
            let isEnglish = voice.language == nil || voice.language?.lowercased().hasPrefix("en") == true
            var spokenText = text
            if mode == .smart && isEnglish && !SpeechFormatter.shouldFastPath(text),
                await rewriter.ensureReady(maxWaitSeconds: 2.5)
            {
                guard isCurrent(myGen) else { return }
                var rewritten = ""
                do {
                    for try await piece in await rewriter.streamRewrite(text) {
                        guard isCurrent(myGen) else { return }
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
            guard isCurrent(myGen) else { return }

            try prepareAudioEngine(sampleRate: Double(voice.engine.sampleRate))
            DispatchQueue.main.async {
                if self.isCurrent(myGen) { self.onStateChange?(true) }
            }

            let firstAudio = OnceFlag()
            let spokenCharCount = spokenText.count
            try await tts.synthesize(spokenText, options: voice) { [weak self] chunk in
                guard let self, self.isCurrent(myGen) else { return false }
                self.schedulePCM(chunk.samples, generation: myGen)
                if firstAudio.claim() {
                    let ms = Int((Date().timeIntervalSince(started) * 1000).rounded())
                    Log.info("speak: \(voice.engine.rawValue) first audio in \(ms) ms (\(spokenCharCount) chars)")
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
    private func ensurePhononReady(generation myGen: UInt64) async throws -> PocketTtsSmallManager {
        if let existing = phononStorage as? PocketTtsSmallManager, phononReady {
            return existing
        }
        DispatchQueue.main.async {
            if self.isCurrent(myGen) {
                self.onStatusMessage?("waveform", "Loading voice…", "Phonon 31M")
            }
        }
        let manager = (phononStorage as? PocketTtsSmallManager)
            ?? PocketTtsSmallManager(model: .phonon31m, defaultVoice: "en_us_Zoey")
        phononStorage = manager
        try await manager.initialize()
        if !voiceWarmed {
            // Prefill the default voice KV snapshot once so every utterance starts in ~10 ms.
            _ = try await manager.synthesizeSamples(text: "Hi.", voice: "en_us_Zoey", seed: 42)
            voiceWarmed = true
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
                installLevelTap(on: pitch, format: format)
                self.engine = eng
                self.playerNode = node
                self.timePitchNode = pitch
                self.playbackFormat = format
                self.tapInstalled = true
            } else if let current = playbackFormat, current.sampleRate != sampleRate,
                let eng = engine, let node = playerNode, let pitch = timePitchNode
            {
                node.stop()
                eng.stop()
                if tapInstalled {
                    pitch.removeTap(onBus: 0)
                    tapInstalled = false
                }
                eng.disconnectNodeOutput(node)
                eng.disconnectNodeOutput(pitch)
                eng.connect(node, to: pitch, format: format)
                eng.connect(pitch, to: eng.mainMixerNode, format: format)
                installLevelTap(on: pitch, format: format)
                self.playbackFormat = format
                self.tapInstalled = true
            } else if !tapInstalled, let pitch = timePitchNode, let current = playbackFormat {
                installLevelTap(on: pitch, format: current)
                self.tapInstalled = true
            }
            guard let eng = engine, let node = playerNode else { return }
            timePitchNode?.rate = playbackRate
            if !eng.isRunning {
                try eng.start()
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
            guard !self.isSpeaking, self.scheduledBuffers == 0 else { return }
            if self.tapInstalled {
                self.timePitchNode?.removeTap(onBus: 0)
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

    private func installLevelTap(on pitch: AVAudioUnitTimePitch, format: AVAudioFormat) {
        pitch.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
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
                sampleRate: format.sampleRate,
                level: min(1.0, rms * 5.5))
        }
    }

    private func schedulePCM(_ samples: [Float], generation myGen: UInt64) {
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

            self.scheduledBuffers += 1
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.audioQueue.async {
                    guard self.isCurrent(myGen) else { return }
                    self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                    if self.scheduledBuffers == 0 {
                        self.setLevel(0)
                        if self.streamFinished {
                            _ = self.setStopped(finishedNaturally: true)
                            self.scheduleEngineIdleStopLocked()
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
                self.scheduleEngineIdleStopLocked()
                DispatchQueue.main.async { self.onStateChange?(false) }
            }
        }
    }

    // MARK: - Thread-safe state helpers

    private func nextGeneration(speaking: Bool) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        _isSpeaking = speaking
        _isPaused = false
        _didFinishNaturally = false
        _level = 0
        waveformBuffer.reset()
        return generation
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == gen && _isSpeaking
    }

    private func setStopped(finishedNaturally: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let was = _isSpeaking
        generation &+= 1
        _isSpeaking = false
        _isPaused = false
        _didFinishNaturally = finishedNaturally
        _level = 0
        waveformBuffer.reset()
        return was
    }

    private func setLevel(_ value: Float) {
        lock.lock()
        _level = _isPaused ? 0 : value
        if value <= 0 || _isPaused { waveformBuffer.reset() }
        lock.unlock()
    }

    private func ingestPlaybackAudio(samples: UnsafeBufferPointer<Float>, sampleRate: Double, level: Float) {
        lock.lock()
        if _isPaused || !_isSpeaking {
            _level = 0
            waveformBuffer.reset()
        } else {
            _level = level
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
