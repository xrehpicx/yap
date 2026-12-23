import Accelerate
import AudioToolbox
import AVFoundation
import CoreAudio
import FluidAudio

/// Captures the default input device and hands back 16 kHz mono samples.
///
/// Prefers a low-latency CoreAudio AUHAL input unit (64 frames ≈ 1.33 ms @ 48 kHz, ~2.4 ms total
/// hardware+buffer latency) so end-of-speech VAD and key-up tail draining take milliseconds instead
/// of waiting for AVAudioEngine's 1024-frame (21.3 ms) tap buffer. Falls back automatically to
/// `AVAudioEngine` if AUHAL cannot open the active input device (e.g. unusual aggregate/virtual
/// devices or device reconfiguration).
final class Recorder {
    enum RecorderError: LocalizedError {
        case noInputDevice
        var errorDescription: String? { "No microphone input is available." }
    }

    static let targetSampleRate = 16_000.0
    /// Target AUHAL hardware I/O buffer size in frames (64 frames = 1.33 ms @ 48 kHz).
    static let lowLatencyTargetFrames: UInt32 = 64

    /// When true, attempts direct CoreAudio AUHAL 64-frame capture before falling back to
    /// `AVAudioEngine`. R&D opt-in (`YAP_LAB_AUHAL=1`): it changes the input device's global I/O
    /// buffer size while recording and has not yet been verified with live microphone takes.
    var prefersLowLatencyCapture = ProcessInfo.processInfo.environment["YAP_LAB_AUHAL"] == "1"

    private var halCapture: LowLatencyAudioUnit?
    private var engine: AVAudioEngine?
    private var prepared: AVAudioEngine?
    /// A take is under way and its microphone went. Main thread only, as the engines are.
    private var isRecovering = false
    /// How long after a failed try to reopen the microphone the next one is. A headset changing route
    /// has no usable format for a moment.
    private static let recoveryDelays: [TimeInterval] = [0.25, 0.5, 1, 2]
    private let retirementDrain = AudioEngineRetirementDrain()
    private var configObserver: NSObjectProtocol?
    /// Another default input device. Gone with the recorder.
    private var inputListeners: CallAudioListeners?
    private let lock = NSLock()
    /// Exact `mach_absolute_time()` boundary when recording ends so straddling hardware packets
    /// preserve the last phoneme without leaking post-stop audio.
    /// Adapted from FluidVoice (https://github.com/altic-dev/FluidVoice, ASRService.swift, MIT).
    private var recordingEndHostTime: UInt64?
    /// Prior segments recorded before a mid-take audio device/format change.
    private var segments: [(samples: [Float], sampleRate: Double)] = []
    private var samples: [Float] = []
    private var sampleRate = 48_000.0
    private var currentLevel: Float = 0
    private var waveformBuffer = AudioWaveformBuffer()
    /// Estimated hardware + I/O buffer capture latency in seconds for the active capture path.
    private var activeCaptureLatency: TimeInterval = 0.025
    /// Monotonic uptime seconds of the most recent speech frame above the dynamic floor (for adaptive tail).
    private var lastSpeechUptime: TimeInterval = 0
    private var heardSpeech = false
    /// Sample-accurate capture timeline for speculative pre-flush acceptance (never wall-clock).
    struct CaptureTimeline: Sendable {
        /// Total audio duration ingested by `Recorder` in this take (seconds).
        let totalSeconds: Double
        /// Sample-accurate end time (seconds from take start) of the latest audio exceeding the
        /// noise-floor acceptance threshold.
        let loudEndSeconds: Double
        /// True once speech above `speechThreshold` has been detected in this take.
        let heard: Bool
        /// True once enough initial frames have been observed to estimate the ambient noise floor.
        let noiseFloorReady: Bool
        /// Uptime at which the newest buffer reached the recorder; nil before the first one.
        /// Everything above describes the audio delivered by then, not the audio spoken by now.
        var lastBufferUptime: TimeInterval? = nil

        /// Whether the newest buffer arrived within `maxAge` of `now`. Audio newer than that
        /// buffer is in no field above, so a speaker who stopped and a buffer that has not
        /// arrived look the same. `maxAge` bounds how much of the take a decision that it is
        /// over may be blind to. An unknown arrival time is never current.
        func isCurrent(at now: TimeInterval, maxAge: TimeInterval) -> Bool {
            guard let lastBufferUptime else { return false }
            return now - lastBufferUptime <= maxAge + 1e-6
        }
    }

    /// Ambient noise floor and peak RMS observed during the current take (used to compute a
    /// relative speech threshold so quiet mics and soft trailing fricatives are not clipped).
    private var noiseFloorRMS: Float = .infinity
    private var peakRMS: Float = 0
    private var observedFrames = 0
    /// Sample-accurate cumulative audio duration ingested in this take (seconds).
    private var ingestedSeconds: Double = 0
    /// Sample-accurate end time (seconds) of the latest window above `acceptanceThreshold`.
    private var loudEndSeconds: Double = 0
    /// Uptime at which the newest buffer was ingested in this take (0 before the first).
    private var lastBufferUptime: TimeInterval = 0
    /// VAD integrates RMS over ~20 ms windows whatever the capture buffer size, so a 64-frame AUHAL
    /// callback behaves like the 1024-frame tap: clicks don't count as speech, and per-window peaks
    /// (which set the relative threshold) stay comparable.
    private var vadSumSq: Float = 0
    private var vadCount = 0
    /// What the click gate has made of the open window so far.
    private var vadHeardClick = false
    private var vadHeardSound = false
    private var clickGate = KeystrokeTransientGate()
    /// A loud window that could still be a key click. Counted as speech, at the time it was heard,
    /// once the gate says it was not (within 35 ms).
    private var undecidedLoud: (
        endSample: Int, endSeconds: Double, uptime: TimeInterval, rms: Float, click: Bool, sound: Bool)?
    /// Samples given to the click gate in this take.
    private var clickGateSamples = 0
    /// How loudly this person talks: what was remembered when the take began, and what the take has made
    /// of it so far. What is remembered is `voiceStore`'s alone and no copy is kept, because it can
    /// take levels back. Only a take that was finished, with no lock on at any point in it, adds to it.
    private var voice = PersonalVoiceFloorTracker()
    private var voiceGeneration = 0
    /// Whether this take may teach Yap anything: no lock was on when it began, and none came on since.
    private var isLearningVoice = false
    private let voiceStore: PersonalVoiceFloorStore?
    private let voicePolicy: VoiceLearningPolicy
    private var takeStartUptime: TimeInterval = 0
    /// Optional real-time chunk callback invoked on the audio tap thread `(monoSamples, sampleRate)`.
    private var chunkHandler: (([Float], Double) -> Void)?

    /// Computes a relative speech RMS threshold from the take's ambient noise floor and peak level.
    /// Bounded to `[0.004, 0.015]` so quiet/distant mics still register soft endings while loud
    /// room fans do not falsely count as speech.
    static func speechThreshold(noiseFloor: Float, peakRMS: Float) -> Float {
        let floorEstimate = noiseFloor.isFinite ? noiseFloor : 0.003
        let relative = max(floorEstimate * 2.5, peakRMS * 0.12)
        return min(0.015, max(0.004, relative))
    }

    /// Noise-floor-anchored acceptance threshold for speculative pre-flush validation.
    /// Deliberately independent of `peakRMS` so soft post-pause speech or quiet trailing consonants
    /// after a loud word are never invisible to the speculative acceptance gate.
    static func acceptanceThreshold(noiseFloor: Float) -> Float {
        let floorEstimate = noiseFloor.isFinite ? noiseFloor : 0.003
        return min(0.012, max(0.004, floorEstimate * 2.0))
    }

    /// `attachToAudioSystem: false` gives tests a recorder that takes audio from `ingestMono`
    /// alone: it restores no device buffer size and watches no input device, and remembers voice levels
    /// only in the `voiceStore` it is given. `learnsVoice: false` is for recording somebody else.
    init(
        attachToAudioSystem: Bool = true, learnsVoice: Bool = true, voiceStore: PersonalVoiceFloorStore? = nil,
        voicePolicy: VoiceLearningPolicy = .shared
    ) {
        self.voiceStore = learnsVoice ? voiceStore ?? (attachToAudioSystem ? .shared : nil) : nil
        self.voicePolicy = voicePolicy
        reloadVoice()
        if self.voiceStore != nil {
            voicePolicy.whenLocked(self) { [weak self] in self?.reloadVoice() }
        }
        guard attachToAudioSystem else { return }
        LowLatencyAudioUnit.recoverAfterCrashIfNeeded()
        // A prepared engine is bound to the input device it was built for.
        let listeners = CallAudioListeners(queue: .main) { [weak self] in
            guard let self else { return }
            self.discardPrepared()
            if self.isRecording {
                self.recoverFromDeviceChange()
            } else if self.keepsPrepared {
                self.prepare()
            }
        }
        inputListeners = listeners
        listeners.follow([
            .init(object: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice)
        ])
    }

    deinit {
        inputListeners?.follow([])
    }

    /// Recent input loudness, 0...1. Safe to read from any thread.
    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentLevel
    }

    /// Rolling 9-bar live audio envelope (oldest at index 0, newest at index 8), noise-floor
    /// anchored and scaled logarithmically from real captured audio. Safe to read from any thread.
    var waveformLevels: [Float] {
        lock.lock()
        defer { lock.unlock() }
        return waveformBuffer.snapshot()
    }

    /// Seconds elapsed since the last audio buffer exceeded the speech floor, or `nil` if no
    /// speech has been detected yet in the current take. Safe to read from any thread.
    var silenceDuration: TimeInterval? {
        lock.lock()
        let heard = heardSpeech
        let last = lastSpeechUptime
        lock.unlock()
        guard heard else { return nil }
        return max(0, ProcessInfo.processInfo.systemUptime - last)
    }

    /// `(heard speech this take, uptime of the last speech frame)`. Identifies "the same silence"
    /// across calls: if `last` is unchanged, no new speech has arrived. Safe to read from any thread.
    var speechMarker: (heard: Bool, last: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        return (heardSpeech, lastSpeechUptime)
    }

    /// Sample-accurate timeline of ingested audio and last loud audio for speculative validation.
    var captureTimeline: CaptureTimeline {
        lock.lock()
        defer { lock.unlock() }
        return CaptureTimeline(
            totalSeconds: ingestedSeconds,
            loudEndSeconds: loudEndSeconds,
            heard: heardSpeech,
            noiseFloorReady: observedFrames >= 2 && noiseFloorRMS.isFinite,
            lastBufferUptime: lastBufferUptime > 0 ? lastBufferUptime : nil)
    }

    /// Non-destructive snapshot of audio captured so far plus its exact end time (seconds),
    /// allowing offline models like `fluid-speech-pro` to speculate during held silence without
    /// stopping capture. Rotates `samples` into `segments` and allocates a fresh `samples` buffer
    /// so the real-time audio callback never triggers a multi-MB copy-on-write on the next append.
    func snapshotRaw() -> (segments: [(samples: [Float], sampleRate: Double)], endSeconds: Double) {
        lock.lock()
        if !samples.isEmpty {
            segments.append((samples: samples, sampleRate: sampleRate))
            samples = []
            samples.reserveCapacity(4096)
        }
        let all = segments
        let endSec = ingestedSeconds
        lock.unlock()
        return (all, endSec)
    }

    /// Estimated hardware + I/O buffer capture latency in seconds for the active capture backend.
    /// ~2.4 ms on AUHAL 64-frame vs ~22.4 ms on `AVAudioEngine` 1024-frame tap.
    var captureLatencySeconds: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return activeCaptureLatency
    }

    /// True when recording is currently driven by the low-latency CoreAudio AUHAL path.
    var isLowLatencyActive: Bool { halCapture != nil }

    /// Duration in seconds of audio captured so far in the current take. Safe to read off the
    /// audio thread without stopping capture (lets speculative hits paste before HAL teardown).
    var recordedSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        let prior = segments.reduce(0.0) { $0 + Double($1.samples.count) / max(1, $1.sampleRate) }
        return prior + Double(samples.count) / max(1, sampleRate)
    }

    /// Sets or clears a live audio chunk callback for streaming ASR while recording.
    func setChunkHandler(_ handler: (([Float], Double) -> Void)?) {
        lock.lock()
        chunkHandler = handler
        lock.unlock()
    }

    /// Also between two tries at reopening the microphone in the middle of a take: what was said
    /// before is still there to be handed over.
    var isRecording: Bool { halCapture != nil || engine != nil || isRecovering }

    /// Whether to keep the next take's fallback engine ready. Off while Yap is switched off, so it
    /// holds nothing of the audio system.
    var keepsPrepared = true {
        didSet { if !keepsPrepared { discardPrepared() } }
    }

    /// Gets the fallback `AVAudioEngine` ready off the critical path.
    func prepare() {
        guard keepsPrepared, !isRecording, prepared == nil else { return }
        do {
            prepared = try makeEngine()
        } catch {
            Log.info("recorder: could not prepare the microphone: \(error.localizedDescription)")
        }
    }

    func start() throws {
        isRecovering = false
        resetTakeState()
        if prefersLowLatencyCapture {
            do {
                let hal = try LowLatencyAudioUnit(targetFrames: Self.lowLatencyTargetFrames) { [weak self] mono, rate in
                    self?.ingestMono(mono, sampleRate: rate)
                }
                lock.lock()
                sampleRate = hal.sampleRate
                activeCaptureLatency = hal.estimatedLatencySeconds
                lock.unlock()
                try hal.start()
                self.halCapture = hal
                return
            } catch {
                Log.info("recorder: AUHAL low-latency capture unavailable (\(error.localizedDescription)); falling back to AVAudioEngine")
            }
        }
        try startAVAudioEngine()
    }

    /// Stops capturing and immediately discards the audio buffer without resampling, and with it what
    /// the take said about the voice.
    func discard() {
        stopCapture()
        lock.lock()
        segments.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: false)
        currentLevel = 0
        waveformBuffer.reset()
        lock.unlock()
        reloadVoice()
    }

    /// Stops capturing and returns raw sample-rate segments so resampling can run off the main thread.
    func stopRaw() -> [(samples: [Float], sampleRate: Double)] {
        guard isRecording else { return [] }
        stopCapture()
        return finishTake()
    }

    /// Hands over the audio of a take whose capture has stopped, and settles what it said about the
    /// voice. Internal, not private, so tests can finish a take without a microphone.
    func finishTake() -> [(samples: [Float], sampleRate: Double)] {
        lock.lock()
        var all = segments
        if !samples.isEmpty {
            all.append((samples: samples, sampleRate: sampleRate))
        }
        // Release the recording buffer when idle so a long dictation does not pin multi-MB heap memory.
        segments.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: false)
        currentLevel = 0
        waveformBuffer.reset()
        let learned = voice
        let generation = voiceGeneration
        let heardSince = takeStartUptime
        let hasLearned = isLearningVoice
        lock.unlock()
        if hasLearned {
            voiceStore?.settle(learned, generation: generation, heardSince: heardSince, policy: voicePolicy)
        }
        reloadVoice()
        return all
    }

    /// Resamples raw segments to 16 kHz mono. Safe to call off the main thread.
    static func resample(_ rawSegments: [(samples: [Float], sampleRate: Double)]) -> [Float] {
        guard !rawSegments.isEmpty else { return [] }
        var out: [Float] = []
        let resampler = StreamingResampler(targetSampleRate: Recorder.targetSampleRate)
        for segment in rawSegments where !segment.samples.isEmpty {
            out.append(contentsOf: resampler.process(segment.samples, sampleRate: segment.sampleRate))
        }
        out.append(contentsOf: resampler.flush())
        return out
    }

    /// Stops capturing and returns what was recorded, resampled to 16 kHz mono.
    func stop() -> [Float] {
        Self.resample(stopRaw())
    }

    // MARK: - Capture Lifecycle

    /// Goes back to what is remembered, and learns nothing more until the next take begins. For the end
    /// of a take, and at once when a lock comes on.
    private func reloadVoice() {
        let base = voiceStore?.baseline() ?? .init()
        lock.lock()
        isLearningVoice = false
        voice = base.levels
        voiceGeneration = base.generation
        lock.unlock()
    }

    /// Internal, not private, so tests can begin a take without a microphone.
    func resetTakeState() {
        let now = ProcessInfo.processInfo.systemUptime
        // Whatever is left of a take that was never finished must not be settled with this one.
        reloadVoice()
        let mayLearn = voiceStore != nil && voicePolicy.mayPersist(heardSince: now)
        lock.lock()
        isLearningVoice = mayLearn
        segments.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: true)
        currentLevel = 0
        waveformBuffer.reset()
        takeStartUptime = now
        heardSpeech = false
        lastSpeechUptime = 0
        noiseFloorRMS = .infinity
        peakRMS = 0
        observedFrames = 0
        ingestedSeconds = 0
        loudEndSeconds = 0
        lastBufferUptime = 0
        vadSumSq = 0
        vadCount = 0
        vadHeardClick = false
        vadHeardSound = false
        undecidedLoud = nil
        clickGateSamples = 0
        clickGate.reset()
        recordingEndHostTime = nil
        lock.unlock()
    }

    /// Freezes an exact `mach_absolute_time()` boundary before hardware teardown so any final
    /// buffer straddling stop is trimmed cleanly to the last spoken frame.
    /// Adapted from FluidVoice (https://github.com/altic-dev/FluidVoice, ASRService.swift, MIT).
    func markRecordingEnd(atHostTime hostTime: UInt64 = mach_absolute_time()) {
        lock.lock()
        recordingEndHostTime = hostTime
        lock.unlock()
    }

    /// Pure helper for host-time packet boundary trimming (exposed for unit tests).
    static func trimFrameCount(
        bufferFrames: Int, bufferStartHostTime: UInt64, endHostTime: UInt64, sampleRate: Double,
        timebase: mach_timebase_info_data_t = hostTimebase
    ) -> Int {
        guard bufferFrames > 0, let sampleRate = AudioNumber.sampleRate(sampleRate) else { return 0 }
        guard bufferStartHostTime < endHostTime else { return 0 }
        let deltaTicks = endHostTime - bufferStartHostTime
        let deltaNs = Double(deltaTicks) * Double(timebase.numer) / Double(max(1, timebase.denom))
        return AudioNumber.frames((deltaNs * 1e-9 * sampleRate).rounded(.up), in: 0...bufferFrames)
    }

    private static let hostTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private func startAVAudioEngine() throws {
        var engine = try prepared ?? makeEngine()
        prepared = nil
        do {
            try beginEngine(engine)
        } catch {
            // The prepared engine may have gone stale (sleep, device reconfigured); retry fresh.
            retire(engine)
            engine = try makeEngine()
            do {
                try beginEngine(engine)
            } catch {
                retire(engine)
                throw error
            }
        }
        self.engine = engine
        observeConfigChanges(for: engine)
    }

    /// Detaches the tap synchronously so no further callbacks fire, then stops and releases
    /// AVAudioEngine off the main thread so Bluetooth A2DP recovers without stalling UI/paste.
    /// Adapted from FluidVoice (https://github.com/altic-dev/FluidVoice, AudioEngineRetirementDrain.swift, MIT).
    private func retire(_ engine: AVAudioEngine) {
        safeRemoveTap(on: engine.inputNode)
        retirementDrain.schedule(engine)
    }

    private func stopCapture() {
        markRecordingEnd()
        isRecovering = false
        if let hal = halCapture {
            hal.stop()
            halCapture = nil
        }
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let engine {
            self.engine = nil
            retire(engine)
        }
    }

    private func observeConfigChanges(for engine: AVAudioEngine) {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.recoverFromDeviceChange()
        }
    }

    /// - Parameter attempt: how many tries at this have failed.
    private func recoverFromDeviceChange(attempt: Int = 0) {
        guard isRecording else { return }
        stopCapture()
        lock.lock()
        if !samples.isEmpty {
            segments.append((samples: samples, sampleRate: sampleRate))
            samples.removeAll(keepingCapacity: false)
        }
        // Clear the stop host-time marker set by `stopCapture()` so post-recovery buffers aren't trimmed to zero.
        recordingEndHostTime = nil
        lock.unlock()
        if prefersLowLatencyCapture {
            do {
                let hal = try LowLatencyAudioUnit(targetFrames: Self.lowLatencyTargetFrames) { [weak self] mono, rate in
                    self?.ingestMono(mono, sampleRate: rate)
                }
                lock.lock()
                sampleRate = hal.sampleRate
                activeCaptureLatency = hal.estimatedLatencySeconds
                lock.unlock()
                try hal.start()
                self.halCapture = hal
                Log.info("recorder: recovered AUHAL capture after audio device change (\(AudioNumber.hertz(hal.sampleRate)) Hz)")
                return
            } catch {
                Log.info("recorder: AUHAL recovery failed (\(error.localizedDescription)); trying AVAudioEngine")
            }
        }
        do {
            let next = try makeEngine()
            do {
                try beginEngine(next)
            } catch {
                retire(next)
                throw error
            }
            self.engine = next
            observeConfigChanges(for: next)
            let sr = next.inputNode.outputFormat(forBus: 0).sampleRate
            Log.info("recorder: recovered capture after audio device change (\(AudioNumber.hertz(sr)) Hz)")
        } catch {
            Log.info("recorder: could not restart after audio device change: \(error.localizedDescription)")
            // The take goes on either way, so letting go of the key still hands over what was said.
            isRecovering = true
            guard attempt < Self.recoveryDelays.count else { return }
            let take = takeStartUptime
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.recoveryDelays[attempt]) { [weak self] in
                // Not when that take has ended meanwhile, or another one has begun.
                guard let self, self.isRecovering, self.takeStartUptime == take else { return }
                self.recoverFromDeviceChange(attempt: attempt + 1)
            }
        }
    }

    private func makeEngine() throws -> AVAudioEngine {
        // Ensure any off-main AVAudioEngine stop/dealloc finishes before opening a new audio graph.
        retirementDrain.waitForScheduledReleasesSync()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        do {
            let format = input.outputFormat(forBus: 0)
            guard AudioNumber.sampleRate(format.sampleRate) != nil, format.channelCount > 0 else { throw RecorderError.noInputDevice }
            try safeInstallTap(on: input, bufferSize: 1024, format: format) { [weak self] buffer, when in
                self?.append(buffer, when: when)
            }
            try catchingAudioException { engine.prepare() }
        } catch {
            retire(engine)
            throw error
        }
        return engine
    }

    private func beginEngine(_ engine: AVAudioEngine) throws {
        let sr = engine.inputNode.outputFormat(forBus: 0).sampleRate
        lock.lock()
        sampleRate = AudioNumber.sampleRate(sr) ?? AudioNumber.fallbackSampleRate
        activeCaptureLatency = (1024.0 / sampleRate) + 0.002
        lock.unlock()
        try safeStart(engine)
    }

    private func discardPrepared() {
        guard let prepared else { return }
        self.prepared = nil
        retire(prepared)
    }

    private func append(_ buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        guard let channels = buffer.floatChannelData else { return }
        var frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0 else { return }

        lock.lock()
        let endHostTime = recordingEndHostTime
        lock.unlock()
        if let endHostTime, when.isHostTimeValid {
            frames = Self.trimFrameCount(
                bufferFrames: frames, bufferStartHostTime: when.hostTime,
                endHostTime: endHostTime, sampleRate: buffer.format.sampleRate)
            guard frames > 0 else { return }
        }

        var mono = [Float](repeating: 0, count: frames)
        if channelCount == 1 {
            mono.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.update(from: channels[0], count: frames)
            }
        } else {
            for channel in 0..<channelCount {
                let data = channels[channel]
                mono.withUnsafeMutableBufferPointer { dst in
                    vDSP_vadd(dst.baseAddress!, 1, data, 1, dst.baseAddress!, 1, vDSP_Length(frames))
                }
            }
            var scale = 1.0 / Float(channelCount)
            mono.withUnsafeMutableBufferPointer { dst in
                vDSP_vsmul(dst.baseAddress!, 1, &scale, dst.baseAddress!, 1, vDSP_Length(frames))
            }
        }
        noteRate(buffer.format.sampleRate)
        ingestMono(mono, sampleRate: buffer.format.sampleRate)
    }

    /// A tap that went in while the route was changing hands over the hardware's rate, which may not be
    /// the one the engine gave before. What is kept is resampled by `sampleRate`, so it has to be the
    /// rate the audio really has. Internal, not private, so tests can change it without a microphone.
    func noteRate(_ reported: Double) {
        guard let rate = AudioNumber.sampleRate(reported) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard rate != sampleRate else { return }
        if !samples.isEmpty {
            segments.append((samples: samples, sampleRate: sampleRate))
            samples.removeAll(keepingCapacity: true)
        }
        sampleRate = rate
    }

    private func noteSpeechLocked(endSeconds: Double, uptime: TimeInterval, rms: Float) {
        // A click never gets here, so it cannot raise the bar for the words after it.
        peakRMS = max(peakRMS, rms)
        if isLearningVoice, observedFrames > 5 { voice.observe(speechRMS: rms, seconds: 0.02) }
        heardSpeech = true
        lastSpeechUptime = max(lastSpeechUptime, uptime)
        loudEndSeconds = max(loudEndSeconds, endSeconds)
    }

    /// Internal, not private, so tests can feed a take without a microphone.
    func ingestMono(_ mono: [Float], sampleRate reportedRate: Double) {
        guard !mono.isEmpty else { return }
        // The audio is kept whatever the device says about itself, but whoever is handed the chunk
        // divides or multiplies by its rate, and the level timing here needs a real one.
        let handedRate = AudioNumber.sampleRate(reportedRate) ?? AudioNumber.fallbackSampleRate
        let rate = SafeSampleIndex.isUsable(sampleRate: handedRate) ? handedRate : AudioNumber.fallbackSampleRate
        var rms: Float = 0
        mono.withUnsafeBufferPointer { ptr in
            vDSP_rmsqv(ptr.baseAddress!, 1, &rms, vDSP_Length(mono.count))
        }
        // One bad sample would otherwise stay in the noise floor for the rest of the take.
        if !rms.isFinite { rms = 0 }

        lock.lock()
        samples.append(contentsOf: mono)
        ingestedSeconds += Double(mono.count) / max(1, rate)
        lastBufferUptime = ProcessInfo.processInfo.systemUptime
        // This person's ordinary speech reads near the middle of the meter, however quiet it is.
        currentLevel = voice.meterLevel(rms: rms, noiseRMS: noiseFloorRMS)
        let activeNoiseFloor = noiseFloorRMS
        mono.withUnsafeBufferPointer { ptr in
            waveformBuffer.ingest(samples: ptr, sampleRate: rate, noiseFloor: activeNoiseFloor)
        }
        vadSumSq += rms * rms * Float(mono.count)
        vadCount += mono.count
        clickGateSamples += mono.count
        mono.withUnsafeBufferPointer { ptr in
            clickGate.push(ptr.baseAddress!, count: ptr.count, sampleRate: rate) { heard in
                if heard.kind == .click { vadHeardClick = true }
                if heard.kind == .sound { vadHeardSound = true }
                guard var loud = undecidedLoud else { return }
                if heard.kind == .click { loud.click = true }
                if heard.kind == .sound { loud.sound = true }
                // Settled only once the gate has ruled on every sample of that window.
                let settled = heard.start + heard.count >= loud.endSample
                undecidedLoud = settled ? nil : loud
                if settled, loud.sound || !loud.click {
                    noteSpeechLocked(endSeconds: loud.endSeconds, uptime: loud.uptime, rms: loud.rms)
                }
            }
        }
        // Check even the open partial window against the noise-floor acceptance threshold so
        // soft post-pause speech or trailing consonants advance `loudEndSeconds` immediately.
        let acceptFloor = Self.acceptanceThreshold(noiseFloor: noiseFloorRMS)
        if observedFrames >= 2 && rms >= acceptFloor {
            loudEndSeconds = ingestedSeconds
        }
        if vadCount >= AudioNumber.frames(rate * 0.02) {
            let windowRMS = (vadSumSq / Float(vadCount)).squareRoot()
            let hadSound = vadHeardSound
            let isClick = vadHeardClick && !hadSound
            // Most of what made this window loud arrived too late in it for a verdict.
            let isUndecided = clickGate.undecidedSumSquares > vadSumSq * 0.5
            vadSumSq = 0
            vadCount = 0
            vadHeardClick = false
            vadHeardSound = false
            observedFrames += 1
            if observedFrames <= 5 {
                noiseFloorRMS = min(noiseFloorRMS, windowRMS)
            } else if windowRMS < noiseFloorRMS * 2.0 {
                noiseFloorRMS = noiseFloorRMS * 0.9 + windowRMS * 0.1
            }
            // One loud word must not hide the quiet ones after it. Never under the standard minimum,
            // or room noise could hold a hands-free take open.
            let threshold = max(0.004, voice.onsetThreshold(
                standard: Self.speechThreshold(noiseFloor: noiseFloorRMS, peakRMS: peakRMS),
                noiseRMS: noiseFloorRMS))
            if windowRMS >= threshold {
                if isUndecided {
                    undecidedLoud = (
                        clickGateSamples, ingestedSeconds, ProcessInfo.processInfo.systemUptime, windowRMS,
                        isClick || undecidedLoud?.click == true, hadSound || undecidedLoud?.sound == true)
                } else if !isClick {
                    noteSpeechLocked(
                        endSeconds: ingestedSeconds, uptime: ProcessInfo.processInfo.systemUptime, rms: windowRMS)
                }
            } else if windowRMS >= Self.acceptanceThreshold(noiseFloor: noiseFloorRMS) {
                loudEndSeconds = ingestedSeconds
            }
        }
        let handler = chunkHandler
        lock.unlock()

        handler?(mono, handedRate)
    }
}

/// Conversions of the numbers audio hardware and drivers report. `Int(_:)` and `UInt32(_:)` trap
/// on NaN, an infinity or anything out of range, and a device that is just being unplugged or
/// reconfigured can report any of them.
enum AudioNumber {
    /// Far above any real device (768 kHz).
    static let maxSampleRate = 1_536_000.0
    /// What is assumed of audio that did arrive but with a rate that cannot be right.
    static let fallbackSampleRate = 48_000.0
    /// Hours of audio at any real rate, and well inside `AVAudioFrameCount`.
    static let maxFrames = 1 << 28
    static let maxBufferFrames: UInt32 = 65_536

    /// `rate` when it is one a device could have, or nil: NaN, infinite, below 1 Hz or absurd.
    static func sampleRate(_ rate: Double) -> Double? {
        rate.isFinite && rate >= 1 && rate <= maxSampleRate ? rate : nil
    }

    /// Whole frames, rounded toward zero and held to `bounds`. NaN counts as the lower bound.
    static func frames(_ value: Double, in bounds: ClosedRange<Int> = 1...maxFrames) -> Int {
        guard !value.isNaN, value > Double(bounds.lowerBound) else { return bounds.lowerBound }
        guard value < Double(bounds.upperBound) else { return bounds.upperBound }
        return Int(value)
    }

    /// `target` held to the range a device says it takes, or `target` itself when what it says
    /// makes no sense.
    static func bufferFrames(_ target: UInt32, minimum: Double, maximum: Double) -> UInt32 {
        guard minimum.isFinite, maximum.isFinite, maximum >= 1, minimum <= maximum else { return target }
        return UInt32(frames(min(max(Double(target), minimum), maximum), in: 1...Int(maxBufferFrames)))
    }

    /// For a log line; 0 when the rate is not a real one.
    static func hertz(_ rate: Double) -> Int { sampleRate(rate).map { Int($0) } ?? 0 }
}

/// Fixed-width rolling audio level buffer (oldest at index 0, newest at index `barCount - 1`)
/// that maps real microphone or playback PCM frames into noise-floor-anchored perceptual bar
/// heights (`0...1`) at a fixed time resolution (~35 ms per bar), independent of audio buffer size.
struct AudioWaveformBuffer {
    static let barCount = 9
    static let windowSeconds = 0.035
    static let zero: [Float] = Array(repeating: 0, count: barCount)

    private var ring: [Float] = Array(repeating: 0, count: barCount)
    private var head = 0  // index of oldest slot (next slot to overwrite)
    private var accumSumSq: Double = 0
    private var accumCount = 0
    private var currentSliceLevel: Float = 0

    mutating func reset() {
        for i in 0..<Self.barCount { ring[i] = 0 }
        head = 0
        accumSumSq = 0
        accumCount = 0
        currentSliceLevel = 0
    }

    /// Maps an RMS amplitude against the ambient noise floor onto a perceptually even `0...1`
    /// bar height. Ambient room noise stays at `0`; whispers lift softly (~0.25); normal speech
    /// preserves clear syllable contrast (`0.35...0.85`); loud emphasis reaches `1.0`.
    static func normalizedLevel(rms: Float, noiseFloor: Float) -> Float {
        let floor = max(0.0025, noiseFloor.isFinite ? noiseFloor * 1.45 : 0.0035)
        guard rms > floor else { return 0 }
        let ceiling = max(floor * 50.0, 0.28)
        let db = 20.0 * log10(Double(rms / floor))
        let maxDb = 20.0 * log10(Double(ceiling / floor))
        guard maxDb > 0 else { return 0 }
        return min(1, max(0, Float(db / maxDb)))
    }

    mutating func ingest(samples: UnsafeBufferPointer<Float>, sampleRate: Double, noiseFloor: Float) {
        guard let base = samples.baseAddress, !samples.isEmpty, SafeSampleIndex.isUsable(sampleRate: sampleRate)
        else { return }
        let targetSamples = max(1, Int((sampleRate * Self.windowSeconds).rounded()))
        var offset = 0
        while offset < samples.count {
            let remaining = targetSamples - accumCount
            let take = min(remaining, samples.count - offset)
            var sumSq: Float = 0
            vDSP_svesq(base + offset, 1, &sumSq, vDSP_Length(take))
            accumSumSq += Double(sumSq)
            accumCount += take
            offset += take

            let sliceRMS = Float((accumSumSq / Double(max(1, accumCount))).squareRoot())
            currentSliceLevel = Self.normalizedLevel(rms: sliceRMS, noiseFloor: noiseFloor)

            if accumCount >= targetSamples {
                ring[head] = currentSliceLevel
                head = (head + 1) % Self.barCount
                accumSumSq = 0
                accumCount = 0
            }
        }
    }

    /// Returns the `barCount` levels ordered oldest (`[0]`) to newest (`[barCount - 1]`).
    /// Reflects sharper transients from the in-progress slice immediately in the newest bar
    /// so speech onset registers on the next frame (< 20 ms) without waiting for the slice to close.
    func snapshot() -> [Float] {
        var out = [Float](repeating: 0, count: Self.barCount)
        for i in 0..<Self.barCount {
            out[i] = ring[(head + i) % Self.barCount]
        }
        if accumCount > 0 {
            out[Self.barCount - 1] = max(out[Self.barCount - 1], currentSliceLevel)
        }
        return out
    }
}

// MARK: - Low-Latency CoreAudio AUHAL Input Unit

/// Direct `kAudioUnitSubType_HALOutput` microphone capture with a configurable hardware I/O buffer
/// size (default 64 frames = 1.33 ms @ 48 kHz). Restores the device's prior buffer frame size on stop.
final class LowLatencyAudioUnit {
    enum HALError: LocalizedError {
        case noInputDevice
        case bluetoothTransport
        case componentNotFound
        case osStatus(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case .noInputDevice: return "No default CoreAudio input device"
            case .bluetoothTransport: return "Bluetooth input uses AVAudioEngine fallback"
            case .componentNotFound: return "HALOutput AudioComponent not found"
            case .osStatus(let op, let st): return "\(op) failed (OSStatus \(st))"
            }
        }
    }

    struct CrashRecoveryRecord: Codable, Equatable {
        let deviceUID: String
        let originalBufferFrames: UInt32
    }

    static let crashMarkerURL = Paths.support.appendingPathComponent("hal-buffer-restore.json")

    /// If a previous run was killed (`SIGKILL`) while AUHAL held a lowered HAL buffer size,
    /// restore that device's original buffer size on next launch and remove the marker.
    static func recoverAfterCrashIfNeeded(markerURL: URL = crashMarkerURL) {
        guard let data = try? Data(contentsOf: markerURL),
            let record = try? JSONDecoder().decode(CrashRecoveryRecord.self, from: data)
        else {
            try? FileManager.default.removeItem(at: markerURL)
            return
        }
        defer { try? FileManager.default.removeItem(at: markerURL) }
        guard record.originalBufferFrames > 0,
            let devID = deviceID(forUID: record.deviceUID)
        else { return }
        restoreBufferSize(deviceID: devID, frames: record.originalBufferFrames, modified: true)
        Log.info("recorder: restored HAL buffer size (\(record.originalBufferFrames) frames) after unclean exit")
    }

    static func isBluetoothTransport(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    let deviceID: AudioDeviceID
    let sampleRate: Double
    let actualBufferFrames: UInt32
    let estimatedLatencySeconds: TimeInterval

    private var audioUnit: AudioComponentInstance?
    private let originalBufferFrames: UInt32
    private let modifiedBufferFrames: Bool
    private var renderBuffer: [Float]
    private let onSamples: ([Float], Double) -> Void
    private var started = false

    init(targetFrames: UInt32 = 64, onSamples: @escaping ([Float], Double) -> Void) throws {
        self.onSamples = onSamples

        var devID = AudioDeviceID(0)
        var devSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let stDev = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &devSize, &devID)
        guard stDev == noErr, devID != 0 else { throw HALError.noInputDevice }
        self.deviceID = devID

        // Skip AUHAL on Bluetooth headsets (HFP/A2DP): mutating their HAL I/O buffer size
        // can trigger SCO renegotiation or dropouts; AVAudioEngine handles them cleanly.
        var transport: UInt32 = 0
        var u32Size = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(devID, &transportAddr, 0, nil, &u32Size, &transport) == noErr,
            Self.isBluetoothTransport(transport)
        {
            throw HALError.bluetoothTransport
        }

        // Query supported hardware buffer frame range & lower buffer size if beneficial.
        var bufAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var origFrames: UInt32 = 512
        AudioObjectGetPropertyData(devID, &bufAddr, 0, nil, &u32Size, &origFrames)
        self.originalBufferFrames = origFrames

        var range = AudioValueRange(mMinimum: Double(targetFrames), mMaximum: 4096)
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        var rangeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(devID, &rangeAddr, 0, nil, &rangeSize, &range)

        let clamped = AudioNumber.bufferFrames(targetFrames, minimum: range.mMinimum, maximum: range.mMaximum)
        var didModify = false
        if clamped < origFrames {
            if let uid = Self.deviceUID(for: devID) {
                Self.writeCrashMarker(CrashRecoveryRecord(deviceUID: uid, originalBufferFrames: origFrames))
            }
            var req = clamped
            if AudioObjectSetPropertyData(devID, &bufAddr, 0, nil, u32Size, &req) == noErr {
                didModify = true
            } else {
                Self.clearCrashMarker()
            }
        }
        self.modifiedBufferFrames = didModify

        var actual: UInt32 = origFrames
        AudioObjectGetPropertyData(devID, &bufAddr, 0, nil, &u32Size, &actual)
        self.actualBufferFrames = max(16, actual)

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            Self.restoreBufferSize(deviceID: devID, frames: origFrames, modified: didModify)
            throw HALError.componentNotFound
        }
        var au: AudioComponentInstance?
        let stNew = AudioComponentInstanceNew(comp, &au)
        guard stNew == noErr, let unit = au else {
            Self.restoreBufferSize(deviceID: devID, frames: origFrames, modified: didModify)
            throw HALError.osStatus("AudioComponentInstanceNew", stNew)
        }
        self.audioUnit = unit

        do {
            var enableIO: UInt32 = 1
            var disableIO: UInt32 = 0
            try Self.check("EnableIO input", AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIO, u32Size))
            try Self.check("DisableIO output", AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableIO, u32Size))

            var devProp = devID
            try Self.check("Set CurrentDevice", AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devProp, UInt32(MemoryLayout<AudioDeviceID>.size)))

            var hwFmt = AudioStreamBasicDescription()
            var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check("Get HW StreamFormat", AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwFmt, &fmtSize))
            guard AudioNumber.sampleRate(hwFmt.mSampleRate) != nil else { throw HALError.noInputDevice }
            self.sampleRate = hwFmt.mSampleRate

            // Query hardware + safety latency for accurate adaptive tail sizing.
            var hwLatency: UInt32 = 0
            var latAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyLatency, mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(devID, &latAddr, 0, nil, &u32Size, &hwLatency)
            var safety: UInt32 = 0
            var safAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertySafetyOffset, mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(devID, &safAddr, 0, nil, &u32Size, &safety)
            self.estimatedLatencySeconds = (Double(actualBufferFrames) + Double(hwLatency) + Double(safety)) / hwFmt.mSampleRate

            // Client format on bus 1 output: mono Float32 at native device sample rate (no OS resampling).
            var clientFmt = AudioStreamBasicDescription(
                mSampleRate: hwFmt.mSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 32,
                mReserved: 0)
            try Self.check("Set Client StreamFormat", AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &clientFmt, fmtSize))

            var maxFrames = max(min(actualBufferFrames, AudioNumber.maxBufferFrames) * 4, 4096)
            _ = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, u32Size)
            self.renderBuffer = [Float](repeating: 0, count: Int(maxFrames))

            var cb = AURenderCallbackStruct(
                inputProc: { refCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
                    let me = Unmanaged<LowLatencyAudioUnit>.fromOpaque(refCon).takeUnretainedValue()
                    let count = Int(inNumberFrames)
                    guard count > 0, let au = me.audioUnit, count <= me.renderBuffer.count else { return noErr }
                    let status: OSStatus = me.renderBuffer.withUnsafeMutableBufferPointer { buf in
                        var abl = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(
                                mNumberChannels: 1,
                                mDataByteSize: inNumberFrames * 4,
                                mData: buf.baseAddress))
                        return AudioUnitRender(au, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl)
                    }
                    if status == noErr {
                        let chunk = Array(me.renderBuffer[0..<count])
                        me.onSamples(chunk, me.sampleRate)
                    }
                    return status
                },
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try Self.check("SetInputCallback", AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
            try Self.check("AudioUnitInitialize", AudioUnitInitialize(unit))
        } catch {
            AudioComponentInstanceDispose(unit)
            self.audioUnit = nil
            Self.restoreBufferSize(deviceID: devID, frames: origFrames, modified: didModify)
            throw error
        }
    }

    func start() throws {
        guard let unit = audioUnit, !started else { return }
        try Self.check("AudioOutputUnitStart", AudioOutputUnitStart(unit))
        started = true
    }

    func stop() {
        if let unit = audioUnit {
            if started {
                AudioOutputUnitStop(unit)
                started = false
            }
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            audioUnit = nil
        }
        Self.restoreBufferSize(deviceID: deviceID, frames: originalBufferFrames, modified: modifiedBufferFrames)
    }

    deinit {
        stop()
    }

    private static func check(_ op: String, _ status: OSStatus) throws {
        if status != noErr { throw HALError.osStatus(op, status) }
    }

    private static func restoreBufferSize(deviceID: AudioDeviceID, frames: UInt32, modified: Bool) {
        guard modified else { return }
        var restore = frames
        var bufAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(deviceID, &bufAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &restore)
        clearCrashMarker()
    }

    static func writeCrashMarker(_ record: CrashRecoveryRecord, to url: URL = crashMarkerURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func clearCrashMarker(at url: URL = crashMarkerURL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &uid) == noErr,
            let cf = uid?.takeRetainedValue()
        else { return nil }
        return cf as String
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
            size > 0
        else { return nil }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr
        else { return nil }
        return devices.first { deviceUID(for: $0) == uid }
    }
}

// MARK: - SIMD 3:1 FIR Decimator (48 kHz → 16 kHz)

/// Linear-phase 45-tap Kaiser-windowed anti-aliasing FIR decimator (`fc = 0.305`, `beta = 7.0`,
/// >70 dB stopband attenuation) using Accelerate `vDSP_desamp`. Runs in ~0.2–0.6 µs per chunk
/// (5–14× faster than `AVAudioConverter`) with exact sample-rate continuity across arbitrary
/// chunk sizes (including non-multiples of 3 such as 64, 128, or 1024 frames).
final class VDSPDecimator3to1 {
    private let taps: [Float]
    private let filterLen: Int
    private let halfLen: Int
    /// Sliding input window seeded with `halfLen` leading zeros so output[0] aligns cleanly with input[0].
    private var pending: [Float] = []
    private var hasReceivedInput = false

    init(numTaps: Int = 45, cutoffNorm: Double = 0.305, beta: Double = 7.0) {
        let n = numTaps | 1
        self.filterLen = n
        self.halfLen = (n - 1) / 2
        let m = Double(n - 1) / 2.0
        var h = [Double](repeating: 0, count: n)
        let denom = Self.besselI0(beta)
        var sum = 0.0
        for i in 0..<n {
            let k = Double(i) - m
            let sinc = abs(k) < 1e-12 ? cutoffNorm : sin(.pi * cutoffNorm * k) / (.pi * k)
            let x = k / m
            let w = Self.besselI0(beta * sqrt(max(0.0, 1.0 - x * x))) / denom
            h[i] = sinc * w
            sum += h[i]
        }
        self.taps = h.map { Float($0 / sum) }
        reset()
    }

    private static func besselI0(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        let half = x / 2.0
        for k in 1...25 {
            term *= (half / Double(k)) * (half / Double(k))
            sum += term
            if term < 1e-12 * sum { break }
        }
        return sum
    }

    func reset() {
        pending.removeAll(keepingCapacity: true)
        hasReceivedInput = false
    }

    func process(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return [] }
        if !hasReceivedInput {
            pending.append(contentsOf: [Float](repeating: 0, count: halfLen))
            hasReceivedInput = true
        }
        pending.append(contentsOf: input)
        return drainAvailable()
    }

    func flush() -> [Float] {
        guard hasReceivedInput else { return [] }
        pending.append(contentsOf: [Float](repeating: 0, count: halfLen))
        let tail = drainAvailable()
        reset()
        return tail
    }

    private func drainAvailable() -> [Float] {
        guard pending.count >= filterLen else { return [] }
        let outCount = (pending.count - filterLen) / 3 + 1
        var out = [Float](repeating: 0, count: outCount)
        pending.withUnsafeBufferPointer { src in
            taps.withUnsafeBufferPointer { filt in
                out.withUnsafeMutableBufferPointer { dst in
                    vDSP_desamp(
                        src.baseAddress!, 3, filt.baseAddress!, dst.baseAddress!,
                        vDSP_Length(outCount), vDSP_Length(filterLen))
                }
            }
        }
        pending.removeFirst(outCount * 3)
        return out
    }
}

/// Stateful per-take resampler to 16 kHz mono float32.
///
/// Uses the zero-overhead SIMD `VDSPDecimator3to1` fast path for the common 3:1 rate ratio
/// (48 kHz → 16 kHz) and falls back to a single persistent `AVAudioConverter` for all other
/// sample rates (e.g. 44.1 kHz, 24 kHz, 96 kHz), preserving continuous filter phase across chunks.
final class StreamingResampler {
    private var decimator3to1: VDSPDecimator3to1?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var inputRate: Double = 0
    private let outputFormat: AVAudioFormat

    init(targetSampleRate: Double = Recorder.targetSampleRate) {
        self.outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false)!
    }

    func process(_ samples: [Float], sampleRate: Double) -> [Float] {
        guard !samples.isEmpty, let sampleRate = AudioNumber.sampleRate(sampleRate) else { return [] }
        let target = outputFormat.sampleRate

        // Exact passthrough (16 kHz → 16 kHz)
        if abs(sampleRate - target) < 0.5 {
            var out = (converter != nil || decimator3to1 != nil) ? flush() : []
            out.append(contentsOf: samples)
            return out
        }

        // Exact 3:1 SIMD FIR fast path (48 kHz → 16 kHz)
        if abs(sampleRate - target * 3.0) < 0.5 {
            var out: [Float] = []
            if converter != nil {
                out.append(contentsOf: flushConverter())
            }
            let decim = decimator3to1 ?? VDSPDecimator3to1()
            decimator3to1 = decim
            inputRate = sampleRate
            out.append(contentsOf: decim.process(samples))
            return out
        }

        // General polyphase AVAudioConverter fallback (44.1 kHz, 24 kHz, 96 kHz, etc.)
        var output: [Float] = []
        if decimator3to1 != nil {
            output.append(contentsOf: flushDecimator())
        }
        if converter == nil || inputRate != sampleRate {
            if converter != nil {
                output.append(contentsOf: flushConverter())
            }
            guard let inFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                let conv = AVAudioConverter(from: inFmt, to: outputFormat)
            else { return output }
            converter = conv
            inputFormat = inFmt
            inputRate = sampleRate
        }

        guard let converter, let inputFormat,
            let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return output }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                inBuf.floatChannelData![0].update(from: base, count: samples.count)
            }
        }

        let ratio = outputFormat.sampleRate / sampleRate
        let outCap = AVAudioFrameCount(AudioNumber.frames(ceil(Double(samples.count) * ratio) + 64, in: 256...AudioNumber.maxFrames))
        var consumed = false

        while true {
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCap) else { break }
            var error: NSError?
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                if !consumed {
                    consumed = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                outStatus.pointee = .noDataNow
                return nil
            }
            let produced = Int(outBuf.frameLength)
            if produced > 0, let channel = outBuf.floatChannelData?[0] {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }
            if status != .haveData || produced == 0 { break }
        }
        return output
    }

    func flush() -> [Float] {
        var out: [Float] = []
        if decimator3to1 != nil { out.append(contentsOf: flushDecimator()) }
        if converter != nil { out.append(contentsOf: flushConverter()) }
        inputRate = 0
        return out
    }

    private func flushDecimator() -> [Float] {
        guard let decim = decimator3to1 else { return [] }
        defer { decimator3to1 = nil }
        return decim.flush()
    }

    private func flushConverter() -> [Float] {
        guard let converter else { return [] }
        defer {
            self.converter = nil
            self.inputFormat = nil
        }
        var output: [Float] = []
        let outCap: AVAudioFrameCount = 512
        while true {
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCap) else { break }
            var error: NSError?
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            let produced = Int(outBuf.frameLength)
            if produced > 0, let channel = outBuf.floatChannelData?[0] {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }
            if status == .endOfStream || status == .error || produced == 0 { break }
        }
        return output
    }

    func reset() {
        decimator3to1?.reset()
        decimator3to1 = nil
        converter = nil
        inputFormat = nil
        inputRate = 0
    }
}
