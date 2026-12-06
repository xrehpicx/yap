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

    /// Called on the main thread when playback begins, shows a status flash, or ends.
    var onStateChange: ((Bool) -> Void)?
    var onStatusMessage: ((String, String, String?) -> Void)?

    private let lock = NSLock()
    private var _isSpeaking = false
    private var _level: Float = 0
    private var generation: UInt64 = 0

    var isSpeaking: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSpeaking
    }

    /// Live smoothed output RMS (0...1) for driving the HUD pill waveform while speaking.
    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return _level
    }

    private let rewriter = SpeechRewriter.shared
    private var activeTask: Task<Void, Never>?
    private var activeSession: AnyObject?

    // Playback engine (main-actor / playback-queue serialized)
    private let audioQueue = DispatchQueue(label: "yap.speaker.audio")
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var scheduledBuffers = 0
    private var streamFinished = false

    // Held via AnyObject so this class builds cleanly under macOS 14 deployment target while
    // running Phonon 31M (`PocketTtsSmallManager`) on macOS 15+.
    private var phononStorage: AnyObject?
    private var phononReady = false
    private var voiceWarmed = false

    /// Begins reading `text` aloud. Stops any currently playing speech first.
    func speak(_ text: String, mode: Mode = .smart) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async {
                self.onStatusMessage?("clipboard", "Clipboard is empty", nil)
            }
            return
        }

        guard #available(macOS 15.0, *) else {
            DispatchQueue.main.async {
                self.onStatusMessage?("exclamationmark.triangle", "Speech requires macOS 15+", nil)
            }
            return
        }

        stop(notify: false)
        let myGen = nextGeneration(speaking: true)
        DispatchQueue.main.async { self.onStateChange?(true) }

        activeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.runSpeakPipeline(text: trimmed, mode: mode, generation: myGen)
        }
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
        }

        if notify && wasSpeaking {
            DispatchQueue.main.async { self.onStateChange?(false) }
        }
    }

    /// Stops playback and terminates the local rewriter subprocess on app quit.
    func shutdown() {
        stop(notify: false)
        audioQueue.sync {
            playerNode?.stop()
            engine?.stop()
            engine = nil
            playerNode = nil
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
                rewriterReady = await rewriter.ensureReady { [weak self] status in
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

    private func prepareAudioEngine() throws {
        try audioQueue.sync {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
                throw NSError(domain: "Speaker", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"])
            }
            if engine == nil {
                let eng = AVAudioEngine()
                let node = AVAudioPlayerNode()
                eng.attach(node)
                eng.connect(node, to: eng.mainMixerNode, format: format)
                self.engine = eng
                self.playerNode = node
                self.playbackFormat = format
            }
            guard let eng = engine, let node = playerNode else { return }
            if !eng.isRunning {
                try eng.start()
            }
            node.stop()
            scheduledBuffers = 0
            streamFinished = false
            node.play()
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

            // Compute frame RMS for the HUD pill waveform.
            var sumSq: Float = 0
            for s in samples { sumSq += s * s }
            let rms = sqrt(sumSq / Float(samples.count))
            let scaled = min(1.0, rms * 5.5)

            self.scheduledBuffers += 1
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.audioQueue.async {
                    guard self.isCurrent(myGen) else { return }
                    self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                    if self.scheduledBuffers == 0 {
                        self.setLevel(0)
                        if self.streamFinished {
                            _ = self.setStopped()
                            DispatchQueue.main.async { self.onStateChange?(false) }
                        }
                    }
                }
            }
            if !node.isPlaying {
                node.play()
            }
            self.setLevel(scaled)
        }
    }

    private func markStreamFinished(generation myGen: UInt64) {
        audioQueue.async { [weak self] in
            guard let self, self.isCurrent(myGen) else { return }
            self.streamFinished = true
            if self.scheduledBuffers == 0 {
                self.setLevel(0)
                _ = self.setStopped()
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
        _level = 0
        return generation
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == gen && _isSpeaking
    }

    private func setStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let was = _isSpeaking
        generation &+= 1
        _isSpeaking = false
        _level = 0
        return was
    }

    private func setLevel(_ value: Float) {
        lock.lock()
        _level = value
        lock.unlock()
    }
}
