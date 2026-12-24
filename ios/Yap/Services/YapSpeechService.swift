import Foundation
import AVFoundation
import CoreML
import Speech
import FluidAudio
import UIKit
import YapCore
import os

/// Status of the local Parakeet Core ML model managed by FluidAudio 0.18.7.
enum ParakeetModelStatus: Equatable {
    case notDownloaded
    case downloading(progress: Double, message: String)
    case ready
    case failed(String)

    var label: String {
        switch self {
        case .notDownloaded:
            return "Not downloaded"
        case .downloading(let progress, let message):
            let pct = Int(max(0, min(100, progress * 100)))
            return "\(message) (\(pct)%)"
        case .ready:
            return "On this iPhone"
        case .failed(let reason):
            return reason
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// On-device Parakeet ASR actor backed by FluidAudio 0.18.7.
///
/// The model can be loaded twice: for the Neural Engine, which is what dictation normally
/// runs on, and for the CPU, which is slower but which iOS lets run while Yap is in the
/// background. Each has two managers sharing one set of weights, one for the live
/// transcript and one for the final transcription, so the final never waits behind a live
/// one that is still decoding.
actor ParakeetLocalEngine {
    enum Units: String {
        case neuralEngine = "ane"
        case cpu
    }

    enum Purpose {
        case final
        case partial
    }

    /// Core ML models and their managers are only ever used through the actors that own
    /// them, so the set can be handed from the task that loads it to whoever asked.
    private struct Loaded: @unchecked Sendable {
        var models: AsrModels
        var final: AsrManager
        var partial: AsrManager
    }

    enum EngineError: Error {
        /// The CPU fallback never downloads: it only exists once Parakeet is on this iPhone.
        case notDownloaded
    }

    private static let minimumSamples = 16_000
    /// Loads each copy once, and hands the loaded managers to everyone who was waiting
    /// for them. See `YapSharedLoader` for the race this replaces: a dictation stopped
    /// while the model was still loading used to find no manager and come back empty.
    private let loader = YapSharedLoader<Units, Loaded>()

    func isModelCached() -> Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3)
    }

    func isLoaded(_ units: Units) async -> Bool {
        await loader.isLoaded(units)
    }

    func prepare(
        _ units: Units = .neuralEngine,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws {
        _ = try await managers(units, progress: progress)
    }

    /// The loaded managers for `units`, loading them first if need be. They come back
    /// from the wait itself, so a caller that joined a load under way can never be
    /// resumed ahead of the model.
    private func managers(
        _ units: Units,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> Loaded {
        if let ready = await loader.loadedValue(units) {
            return ready
        }
        if units == .cpu, !isModelCached() {
            throw EngineError.notDownloaded
        }
        return try await loader.value(for: units) {
            try await Self.load(units, progress: progress)
        }
    }

    private static func load(
        _ units: Units,
        progress: (@Sendable (Double, String) -> Void)?
    ) async throws -> Loaded {
        let handler: ProgressHandler = { update in
            let message: String
            switch update.phase {
            case .listing: message = "Preparing Parakeet"
            case .downloading: message = "Downloading Parakeet"
            case .compiling: message = "Optimizing for Neural Engine"
            }
            progress?(update.fractionCompleted, message)
        }

        let models: AsrModels
        switch units {
        case .neuralEngine:
            models = try await AsrModels.downloadAndLoad(
                version: .v3,
                encoderComputeUnits: .cpuAndNeuralEngine,
                progressHandler: handler
            )
        case .cpu:
            let configuration = AsrModels.defaultConfiguration()
            configuration.computeUnits = .cpuOnly
            models = try await AsrModels.loadFromCache(
                configuration: configuration,
                version: .v3,
                encoderComputeUnits: .cpuOnly
            )
        }
        return Loaded(
            models: models,
            final: try await makeManager(models),
            partial: try await makeManager(models)
        )
    }

    private static func makeManager(_ models: AsrModels) async throws -> AsrManager {
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        return manager
    }

    /// Lets go of the loaded models, so their files can be deleted. With `units`, only that
    /// copy: the CPU one is dropped again when memory is short.
    func unload(_ units: Units? = nil) async {
        await loader.unload(units)
    }

    /// A prediction iOS has suspended keeps its manager busy until Yap comes forward again.
    /// New managers over the same weights are free straight away.
    func replaceManagers(_ units: Units) async {
        guard let current = await loader.loadedValue(units) else { return }
        guard let final = try? await Self.makeManager(current.models),
              let partial = try? await Self.makeManager(current.models) else { return }
        await loader.replace(units, with: Loaded(models: current.models, final: final, partial: partial))
    }

    /// Throws when the model cannot be loaded. It never answers with an empty string
    /// for that: an empty answer means "nothing was said" to everyone who asks, and
    /// would stop the CPU and Apple's recognizer from being tried at all.
    func transcribe(
        samples: [Float],
        units: Units = .neuralEngine,
        purpose: Purpose = .final
    ) async throws -> String {
        let set = try await managers(units)
        let manager = purpose == .final ? set.final : set.partial

        var padded = samples
        if padded.count < Self.minimumSamples {
            padded.append(contentsOf: [Float](repeating: 0, count: Self.minimumSamples - padded.count))
        }

        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(padded, decoderState: &state)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// FluidAudio's Silero voice activity model, pinned to the CPU so it runs the same in the
/// foreground and in the background. It says whether a 256 ms chunk of audio has a voice
/// in it, which a level meter cannot: a fan is loud and a quiet speaker is not.
actor YapVoiceActivityModel {
    private var manager: VadManager?
    private var loading: Task<VadManager?, Never>?

    /// Where FluidAudio keeps the model once it has been fetched.
    private static var modelURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(Repo.vad.folderName, isDirectory: true)
            .appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true)
    }

    static var isCached: Bool {
        guard let modelURL else { return false }
        return FileManager.default.fileExists(atPath: modelURL.path)
    }

    /// Loads the model. With `allowDownload` it is fetched first if it is not on this
    /// iPhone (about 2 MB); without, a missing model simply means there is none yet.
    @discardableResult
    func prepare(allowDownload: Bool) async -> Bool {
        if manager != nil { return true }
        guard allowDownload || Self.isCached else { return false }
        if let underway = loading {
            return await underway.value != nil
        }
        let task = Task<VadManager?, Never> {
            let config = VadConfig(
                defaultThreshold: YapSpeechActivityTracker.speechProbability,
                computeUnits: .cpuOnly
            )
            do {
                return try await VadManager(config: config)
            } catch {
                yapLog(.audio, "vad.load_failed", ["code": YapDiagnosticLog.code(for: error)])
                return nil
            }
        }
        loading = task
        let value = await task.value
        loading = nil
        if let value, manager == nil {
            manager = value
            yapLog(.audio, "vad.ready")
        }
        return manager != nil
    }

    func makeState() async -> VadStreamState? {
        await manager?.makeStreamState()
    }

    /// The probability that `chunk` (4096 samples at 16 kHz) has a voice in it.
    func score(_ chunk: [Float], state: VadStreamState) async -> (probability: Float, state: VadStreamState)? {
        guard let manager, let result = try? await manager.processStreamingChunk(chunk, state: state) else {
            return nil
        }
        return (result.probability, result.state)
    }
}

/// The microphone side of a dictation. While `mode` is `.idle` every buffer is dropped
/// untouched: nothing is copied, stored, measured or recognized. The one exception is
/// `preRoll`, while it is armed: the last 0.85 s, in memory, so that a dictation can begin
/// with the touch that asked for it.
///
/// The audio thread only ever writes to `feed`, which neither waits nor allocates.
/// Everything else here is under `lock`, which that thread never takes. Whoever changes
/// what is recorded first takes in what has already arrived (`drain`).
///
/// While a dictation runs, every buffer is resampled to 16 kHz and kept until the dictation
/// ends, whichever recognizer is listening. That is what lets the audio be transcribed a
/// second time when the first recognizer has nothing to say, and what lets a capture carry
/// on across a change of audio route: the converter is swapped, the samples stay.
private final class YapCaptureBox: @unchecked Sendable {
    enum Mode {
        case idle
        /// Recorded; Parakeet reads it, live or once it is stopped.
        case parakeet
        /// Recorded, and streamed to Apple's recognizer while the user talks.
        case apple
        /// Recorded and nothing else. Apple's recognizer reads it once it is stopped.
        case appleBuffered
    }

    struct Snapshot {
        var level: Double
        var heardSpeech: Bool
        /// Seconds of audio since speech was last detected.
        var silence: TimeInterval
        var sampleCount: Int
        /// Seconds of audio captured so far.
        var elapsed: TimeInterval
        var isPaused: Bool
    }

    static let sampleRate = YapMicrophoneFeed.sampleRate

    private let lock = NSLock()
    private let feed = YapMicrophoneFeed(label: "com.yap-dictate.ios.dictation-feed")
    private var mode: Mode = .idle
    /// The recording, behind the gate that says whether audio is being kept.
    private var capture = YapGatedSampleBuffer()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var level: Double = 0
    private var tracker = YapSpeechActivityTracker()
    /// The voice activity model is scoring this capture, so levels are no longer consulted.
    private var usesModel = false
    /// The last moment before a dictation.
    private let preRoll = YapAudioPreRollRingBuffer()
    /// The touch the capture began with: nothing from before it is kept.
    private var touchDownUptime: TimeInterval?
    /// Samples at the front of the recording that came out of `preRoll`.
    private var recoveredCount = 0
    private var silenceMeter = YapReleaseSilenceMeter()
    /// When the user ended the dictation, and how much may still be added. Has a lock of
    /// its own: the release is known before `lock` is to be had.
    private let cutoff = YapReleaseCutoff()
    private var tailTimer: DispatchSourceTimer?
    private var onTailOver: (@Sendable () -> Void)?
    /// The last word is in. Nothing more is recorded, though `end` has not been called yet.
    private var isShut = false

    init() {
        feed.start { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.drain()
        }
    }

    /// Called before the microphone is connected, so the converter matches the hardware
    /// format. Called again when the route changes mid-capture: what was captured so far is
    /// kept. Returns the number its audio is handed in with.
    func configure(inputFormat: AVAudioFormat) -> Int? {
        let latency = AVAudioSession.sharedInstance().inputLatency
        lock.lock()
        defer { lock.unlock() }
        drain()
        let source = feed.configure(inputFormat: inputFormat, latency: latency)
        updateFeed()
        return source
    }

    /// Starts a capture. Returns its generation.
    ///
    /// - Parameter paused: Pause is already on. It can be pressed while the microphone
    ///   is still coming up, and the capture then has to open paused: it is taken over
    ///   here, in the step that turns capture on.
    /// - Parameter touchDownUptime: when the key was touched. What `preRoll` has from then
    ///   on becomes the beginning of the recording; `nil` recovers nothing. Either way
    ///   `preRoll` is empty afterwards.
    @discardableResult
    func begin(
        mode: Mode,
        request: SFSpeechAudioBufferRecognitionRequest? = nil,
        paused: Bool,
        touchDownUptime: TimeInterval? = nil
    ) -> Int {
        lock.lock()
        defer { lock.unlock() }
        // Into `preRoll`, while there is no dictation yet.
        drain()
        releaseTail()
        self.mode = mode
        self.request = request
        level = 0
        usesModel = false
        let generation = capture.begin(paused: paused)

        let touchDown = YapPreRollPolicy.touchDown(touchDownUptime, now: ProcessInfo.processInfo.systemUptime)
        self.touchDownUptime = touchDown
        var recovered: [Float] = []
        // A dictation that opens paused records nothing before Resume.
        if let touchDown, !paused {
            recovered = preRoll.extractSamples(sinceUptime: touchDown)
        }
        preRoll.clear()
        capture.append(recovered, generation: generation)
        recoveredCount = recovered.count
        tracker = YapSpeechActivityTracker(recovered: Double(recovered.count) / Self.sampleRate)
        silenceMeter = YapReleaseSilenceMeter()
        silenceMeter.ingest(recovered)
        // Ahead of anything that arrives from here on.
        if mode == .apple, let buffer = Self.makeBuffer(recovered) {
            request?.append(buffer)
        }
        updateFeed()
        return generation
    }

    /// Whether the last moment of a warm microphone is kept. Switching it off wipes it
    /// before this returns.
    func setPreRollArmed(_ armed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if armed {
            preRoll.arm()
        } else {
            preRoll.disarm()
        }
        updateFeed()
    }

    /// Whether anything is copied at all, and how much of it may be waiting. Under the
    /// lock. When nothing is wanted, what is waiting is wiped as well.
    private func updateFeed() {
        if mode == .idle {
            if preRoll.isArmed {
                feed.open(waitingAtMost: YapAudioPreRollRingBuffer.maximumDuration)
            } else {
                feed.closeAndDiscard()
            }
        } else if capture.admitsAudio, !isShut {
            let tail = cutoff.tail
            feed.open(closesAt: tail?.closesAt ?? .infinity, isUrgent: tail != nil)
        } else {
            feed.closeAndDiscard()
        }
    }

    private static func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: samples.count)
            }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    /// How much of the recording was said before it began, in samples.
    var recoveredSampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recoveredCount
    }

    // MARK: The Last Word

    /// The dictation has been ended, now, for whatever reason. Returns when that was, by the
    /// clock of `YapAudioTapQueue.now()`. From here on no more than 300 ms of audio is added,
    /// all of it from the 300 ms that follow, whatever the thread this is called on does
    /// next and whenever `holdOpenForLastWord` or `end` is called.
    ///
    /// What has arrived by now is the dictation's own, looked at already or not.
    func release() -> TimeInterval {
        // Ahead of the lock, which may have to be waited for.
        let releasedAt = cutoff.release()
        lock.lock()
        defer { lock.unlock() }
        updateFeed()
        return releasedAt
    }

    /// The user ended the dictation with `release`. In the middle of a word it stays open
    /// until the word is over, and `onOver` is called then, on any thread; also when the
    /// capture is ended or replaced meanwhile. Returns `false`, and never calls it, when
    /// there is nothing to wait for.
    ///
    /// None of this waits for the main thread. Audio that arrives 300 ms after the release
    /// is not even copied, no more than 300 ms of it is added to the recording, and a timer
    /// shuts the recording, all wherever the main thread is.
    func holdOpenForLastWord(onOver: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        drain()
        guard mode != .idle, !capture.isPaused, !isShut, onTailOver == nil, let tail = cutoff.tail else { return false }
        let now = YapAudioTapQueue.now()
        guard now < tail.closesAt, !tail.isOver(silenceSeconds: silenceMeter.silenceSeconds) else { return false }
        onTailOver = onOver

        let generation = capture.generation
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: feed.queue)
        timer.schedule(deadline: .now() + max(0, tail.closesAt - now), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.shutTail(generation: generation)
        }
        tailTimer = timer
        timer.activate()
        return true
    }

    private func shutTail(generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard capture.generation == generation, onTailOver != nil else { return }
        // What the feed let in was in time, however late this is.
        drain()
        if onTailOver != nil {
            shut()
        }
    }

    /// The last word is in, or its time is up. Under the lock.
    private func shut() {
        isShut = true
        updateFeed()
        tailTimer?.cancel()
        tailTimer = nil
        onTailOver?()
        onTailOver = nil
    }

    /// Forgets the tail of the capture that was. Under the lock.
    private func releaseTail() {
        if onTailOver != nil {
            shut()
        }
        cutoff.reset()
        isShut = false
    }

    /// Stops adding to the recording, or carries on with it. Nothing captured so far is
    /// lost, and what comes after a pause is appended to what came before.
    func setPaused(_ paused: Bool) {
        lock.lock()
        defer { lock.unlock() }
        // What was said up to here is in the recording.
        drain()
        // Before `begin` there is no capture to pause: `begin` is told instead.
        guard capture.setPaused(paused) else { return }
        updateFeed()
        level = 0
        if !paused {
            tracker.noteResumed(at: Double(capture.samples.count) / Self.sampleRate)
        }
    }

    /// Stops collecting and returns everything that was captured.
    @discardableResult
    func end() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        drain()
        releaseTail()
        mode = .idle
        request = nil
        level = 0
        usesModel = false
        touchDownUptime = nil
        recoveredCount = 0
        silenceMeter = YapReleaseSilenceMeter()
        let captured = capture.end()
        updateFeed()
        return captured
    }

    var currentMode: Mode {
        lock.lock()
        defer { lock.unlock() }
        return mode
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return capture.gate.isCurrent(generation)
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let elapsed = Double(capture.samples.count) / Self.sampleRate
        return Snapshot(
            level: level,
            heardSpeech: tracker.heardSpeech,
            silence: tracker.silence(at: elapsed),
            sampleCount: capture.samples.count,
            elapsed: elapsed,
            isPaused: capture.isPaused
        )
    }

    /// Everything captured from `start` on, for the live transcript.
    func samples(from start: Int) -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let samples = capture.samples
        guard start < samples.count else { return [] }
        return Array(samples[max(0, start)...])
    }

    /// Exactly `count` samples from `start`, or `nil` while that much has not come in yet.
    func chunk(from start: Int, count: Int, generation: Int) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        guard capture.generation == generation, start >= 0, start + count <= capture.samples.count else {
            return nil
        }
        return Array(capture.samples[start..<(start + count)])
    }

    var sampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return capture.samples.count
    }

    /// The voice activity model takes over from the level meter, or hands back to it.
    func setUsesModel(_ uses: Bool, generation: Int) {
        lock.lock()
        if capture.generation == generation {
            usesModel = uses
        }
        lock.unlock()
    }

    func ingest(vadProbability: Float, endSample: Int, generation: Int) {
        lock.lock()
        if capture.generation == generation {
            tracker.ingest(vadProbability: vadProbability, frameEnd: Double(endSample) / Self.sampleRate)
        }
        lock.unlock()
    }

    /// The live transcript got longer: proof that somebody is talking.
    func notePartialTextGrew() {
        lock.lock()
        tracker.notePartialTextGrew(at: Double(capture.samples.count) / Self.sampleRate)
        lock.unlock()
    }

    /// Runs on the audio thread: see `YapMicrophoneFeed.write`.
    func write(
        _ data: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        at time: UnsafePointer<AudioTimeStamp>,
        source: Int
    ) {
        feed.write(data, frameCount: frameCount, at: time, source: source)
    }

    /// Takes in what the microphone has delivered. Under the lock.
    private func drain() {
        feed.drain(dividing: cutoff.divides) { audio in
            if mode == .idle {
                // Without a time there is no telling what came before a touch: not kept then.
                if let startUptime = audio.startUptime {
                    preRoll.append(audio.samples, startUptime: startUptime)
                }
            } else {
                record(audio)
            }
        }
        // Not from within: shutting empties the feed.
        if isShut, onTailOver != nil {
            shut()
        }
    }

    private func record(_ audio: YapMicrophoneFeed.Audio) {
        guard capture.admitsAudio, !isShut else { return }
        var samples = Array(audio.samples)
        // The microphone delivers a tenth of a second at once: the first buffer of a
        // capture can reach back to before the touch. With no time on it there is no
        // telling, and that one buffer is not kept.
        if let touchDownUptime {
            if let startUptime = audio.startUptime {
                samples = YapAudioPreRollRingBuffer.clip(
                    samples, startUptime: startUptime, sinceUptime: touchDownUptime
                )
            } else {
                samples = []
                // What comes after it was said after the capture began, and so after the touch.
                self.touchDownUptime = nil
            }
        }
        let admitted = cutoff.admit(samples.count, arrivedAt: audio.arrivedAt)
        if admitted < samples.count {
            samples.removeLast(samples.count - admitted)
        }
        // Apple's recognizer gets the 16 kHz audio too. Its format then never changes,
        // whatever the route does underneath.
        if mode == .apple, let buffer = Self.makeBuffer(samples) {
            request?.append(buffer)
        }
        capture.append(samples, generation: capture.generation)
        silenceMeter.ingest(samples)
        level = min(1.0, max(0.05, audio.rms * 6.0))
        if !usesModel {
            tracker.ingest(
                rms: audio.rms,
                duration: Double(samples.count) / Self.sampleRate,
                frameEnd: Double(capture.samples.count) / Self.sampleRate
            )
        }
        // What was said before the release is recorded to the end, quiet or not.
        if let tail = cutoff.tail, audio.arrivedAt >= tail.releasedAt,
           tail.isOver(silenceSeconds: silenceMeter.silenceSeconds) {
            isShut = true
        }
    }
}

/// Why Ambient Listening or a meeting recording could not start taking in audio.
enum YapAmbientCaptureFailure: Equatable {
    case microphoneDenied
    /// Parakeet is not downloaded and Apple's on-device recognizer is not allowed or not available.
    case noRecognizer
    case microphoneUnavailable

    var message: String {
        switch self {
        case .microphoneDenied:
            return "Microphone access is off. Turn it on in Settings → Yap."
        case .noRecognizer:
            return "Download Parakeet in Settings, or allow Speech Recognition, so Yap can transcribe on this iPhone."
        case .microphoneUnavailable:
            return "The microphone isn't available right now."
        }
    }
}

/// Owns the `AVAudioEngine` and everything that is asked of the audio session, on a queue
/// of its own.
///
/// `AVAudioSession.setActive` and `AVAudioEngine.start` block the thread they are called
/// on until the audio hardware is ready: a moment on the built-in microphone, seconds while
/// a Bluetooth route comes up or another app lets go of the microphone. They used to be
/// called on the main thread. Coming back to the foreground with the keyboard's bridge or
/// Ambient Listening on, and the microphone taken meanwhile, did so in the very turn the
/// scene became active: for as long as they took, Yap was on screen and answered nothing.
///
/// Everything here runs on one serial queue, in the order it was asked for
/// (`YapEngineLane`): a stop that is asked for while a start is under way takes the engine
/// down after it, and a start asked for after that brings it up again. The same goes for
/// a microphone iOS takes away while a start is under way. `YapSpeechService` stays on
/// the main actor, keeps what the rest of the app reads (`isEngineHot`), and decides what
/// a start is worth by the time it comes back (`YapEngineStartLedger`).
private final class YapAudioEngineHost: @unchecked Sendable {
    enum EngineError: LocalizedError {
        case noInput
        case converter

        var errorDescription: String? {
            switch self {
            case .noInput: return "No microphone is available right now."
            case .converter: return "Could not prepare 16 kHz audio capture."
            }
        }
    }

    /// What a failed start left to say: codes and port kinds, nothing private.
    struct Failure {
        var error: Error
        var route: String
        var isOtherAudioPlaying: Bool
        /// The error from deactivating the session afterwards, if there was one.
        var deactivateError: String?
    }

    enum Outcome {
        /// The engine is running with the sink in place: started just now, or already.
        case running
        /// It could not be started. What the attempt left behind has been taken down.
        case failed(Failure)
    }

    /// How a start ended, numbered in the order the starts were made on the queue. Two
    /// can be under way at once, and the main actor takes the later one's word.
    typealias StartResult = YapEngineLane.Start<Outcome>

    private let lane = YapEngineLane(label: "com.yap-dictate.ios.audio-engine")
    // Only ever touched on `lane`.
    /// Replaced by a new one every time the engine is started from cold: an engine that
    /// was stopped, interrupted or suspended does not reliably start again.
    private var engine = AVAudioEngine()
    private var engineHasRun = false
    /// What takes the microphone's audio in. There is one while it is connected to `engine`.
    private var sink: AVAudioSinkNode?

    /// "MicrophoneBuiltIn>Speaker": the kinds of port in use, never a device's name.
    static var routeDescription: String {
        let route = AVAudioSession.sharedInstance().currentRoute
        let inputs = route.inputs.map(\.portType.rawValue).joined(separator: "+")
        let outputs = route.outputs.map(\.portType.rawValue).joined(separator: "+")
        return "\(inputs.isEmpty ? "none" : inputs)>\(outputs.isEmpty ? "none" : outputs)"
    }

    // MARK: Asked From The Main Actor

    // None of these is `async`: each has put its work on the queue by the time it
    // returns, so what the main actor asks for in one order is done in that order.

    /// One attempt at getting the engine running with the sink in place. Does nothing when
    /// it already is. `answer` is called on the audio queue.
    func start(box: YapCaptureBox, ambient: YapAmbientCaptureBox, answer: @escaping (StartResult) -> Void) {
        lane.start({ self.startOnQueue(box: box, ambient: ambient) }, answer: answer)
    }

    /// Takes the engine down and lets go of the audio session. Not waited for.
    func stop() {
        lane.enqueue {
            self.takeDownOnQueue(releasesSession: .always)
        }
    }

    /// The camera wants the audio session for a clip's sound. Switched on in turn with the
    /// engine's own starts and stops and with `releaseSession`, and refused when the engine
    /// is running by then. Waited for: called on the camera's queue.
    func activateClipSession(_ claim: YapAudioSessionClaims.Claim, switchOn: () throws -> Void) throws {
        try YapAudioSessionClaims.shared.activate(
            claim, on: lane, isEngineRunning: { self.engine.isRunning }, switchOn: switchOn
        )
    }

    /// The camera, or a meeting played back, is done with the audio session. Switched off in
    /// turn with the engine's own starts, and left alone when one of them, or a later claim,
    /// has it by then. Not waited for.
    func releaseSession(_ claim: YapAudioSessionClaims.Claim) {
        YapAudioSessionClaims.shared.release(claim, on: lane, isEngineRunning: { self.engine.isRunning }) {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// Sound Pack Settings wants a `.playback` preview session when nothing else owns the audio
    /// session. Serialized on `lane` behind engine starts/stops, clip activations, and releases,
    /// and atomically refused if the engine is running or an exclusive owner holds the session.
    func activatePreviewSession(
        _ claim: YapAudioSessionClaims.Claim,
        switchOn: @escaping @Sendable () throws -> Void,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        YapAudioSessionClaims.shared.activatePreview(
            claim,
            on: lane,
            isEngineRunning: { self.engine.isRunning },
            switchOn: switchOn,
            completion: completion
        )
    }

    /// iOS took the microphone: takes down whatever is there of the engine, and whatever
    /// a start that is under way or waiting on the queue brings up. Not waited for.
    func takeDownAfterLoss() {
        lane.enqueue {
            self.takeDownOnQueue(releasesSession: .ifEngineWasRunning)
        }
    }

    /// The same, asked by the start numbered `order` when it comes back and finds that
    /// the microphone was taken while it was starting. Left alone when a later start has
    /// been made by then: that engine is somebody else's.
    func takeDownAfterLoss(duringStart order: UInt64) {
        lane.enqueue(unlessStartedAfter: order) {
            self.takeDownOnQueue(releasesSession: .ifEngineWasRunning)
        }
    }

    /// Media services were reset: the engine there was is of no use, and its sink is gone.
    func mediaServicesWereReset() {
        lane.enqueue {
            self.sink = nil
            self.engineHasRun = true
        }
    }

    /// Whether a configuration change posted by `source` means the engine in use has
    /// stopped: it is about that engine (or no engine in particular), and the engine is
    /// not running. An engine that has been replaced since still posts its own.
    func hasStopped(after source: ObjectIdentifier?) async -> Bool {
        await lane.value {
            guard source == nil || source == ObjectIdentifier(self.engine) else { return false }
            return !self.engine.isRunning
        }
    }

    // MARK: On The Queue

    /// `.default` mode, not `.measurement`: measurement switches off automatic gain, which
    /// crushed quiet speech, and it rules out high-quality Bluetooth input, which left
    /// AirPods on the narrowband phone-call microphone.
    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
        var isConfigured = false
        if #available(iOS 26.0, *) {
            // AirPods record in full bandwidth where they can; HFP stays as the fallback.
            do {
                try session.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: options.union(.bluetoothHighQualityRecording)
                )
                isConfigured = true
            } catch {
                yapLog(.audio, "session.hq_bluetooth_refused", ["code": YapDiagnosticLog.code(for: error)])
            }
        }
        if !isConfigured {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
        }
        // The microphone picked on the deck, when that is one iOS has. Before the session is
        // active, so that the engine starts on it and not once on each.
        YapLiveMicRoute.applyPick(to: session)
        // Without this iOS mutes haptics for as long as the microphone is open.
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true, options: [])
    }

    /// Called on the realtime thread of the audio hardware: it only copies. See
    /// `YapMicrophoneFeed.write`.
    ///
    /// A sink rather than a tap. A tap is handed an `AVAudioPCMBuffer` and an `AVAudioTime`,
    /// and there is no reading either without sending Objective-C messages. A sink is handed
    /// the C structures those are made from.
    private static func makeReceiver(
        for box: YapCaptureBox,
        source: Int,
        ambient: YapAmbientCaptureBox,
        ambientSource: Int
    ) -> AVAudioSinkNodeReceiverBlock {
        { time, frameCount, data in
            box.write(data, frameCount: frameCount, at: time, source: source)
            ambient.write(data, frameCount: frameCount, at: time, source: ambientSource)
            return noErr
        }
    }

    private enum SessionRelease {
        /// The engine was let go of: nobody wants the audio session.
        case always
        /// iOS took the microphone. When the engine is found stopped, iOS has taken the
        /// audio session too, and Yap is waiting to be told that it may have it back: the
        /// session is left to iOS. An engine that is found running came up after the
        /// microphone was taken, with a session that was activated for it, and both go.
        case ifEngineWasRunning
    }

    /// Takes down what is there: the engine, the sink, and the audio session with them.
    /// Nothing is left that takes audio in, whatever a start before this one brought up.
    private func takeDownOnQueue(releasesSession: SessionRelease) {
        let wasRunning = engine.isRunning
        if wasRunning {
            engine.stop()
            yapLog(.audio, "engine.stopped")
        }
        removeSink()
        guard wasRunning || releasesSession == .always else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// After the engine has been stopped: its input chain is not to change while it runs.
    private func removeSink() {
        guard let sink else { return }
        engine.detach(sink)
        self.sink = nil
    }

    /// Throws away the current engine and makes a new one.
    private func replaceEngine() {
        if engine.isRunning {
            engine.stop()
        }
        removeSink()
        engine = AVAudioEngine()
        engineHasRun = false
    }

    private func startOnQueue(box: YapCaptureBox, ambient: YapAmbientCaptureBox) -> Outcome {
        // Something else may have started it while this waited its turn.
        if engine.isRunning, sink != nil {
            return .running
        }
        let startedAt = Date()
        do {
            try configureSession()

            // Never start an engine that has run before: after a teardown, an interruption or
            // a suspension it can fail, or start and deliver nothing.
            if engineHasRun || sink != nil {
                replaceEngine()
            }

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            // The microphone's side of the node and ours are the same, or connecting them is
            // an exception nobody can catch. In the middle of a route change they may not be.
            guard format.sampleRate > 0, format.channelCount > 0,
                  input.inputFormat(forBus: 0).sampleRate == format.sampleRate else {
                throw EngineError.noInput
            }
            // Mid-capture this swaps the converters and keeps what was captured so far.
            guard let source = box.configure(inputFormat: format),
                  let ambientSource = ambient.configure(inputFormat: format) else {
                throw EngineError.converter
            }
            // A sink converts nothing, so the connection has the microphone's own format.
            // The engine stops when that changes, and the next start builds a new one.
            let sink = AVAudioSinkNode(
                receiverBlock: Self.makeReceiver(for: box, source: source, ambient: ambient, ambientSource: ambientSource)
            )
            engine.attach(sink)
            self.sink = sink
            engine.connect(input, to: sink, format: format)

            engine.prepare()
            engineHasRun = true
            try engine.start()
            yapLog(.audio, "engine.started", [
                "ms": Int(Date().timeIntervalSince(startedAt) * 1000),
                "rate": Int(format.sampleRate),
                "channels": Int(format.channelCount),
                "route": Self.routeDescription
            ])
            return .running
        } catch {
            // Takes down what the failed start left behind, so the next attempt begins clean.
            replaceEngine()
            let session = AVAudioSession.sharedInstance()
            var deactivateError: String?
            do {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            } catch let deactivation {
                deactivateError = YapDiagnosticLog.code(for: deactivation)
            }
            return .failed(Failure(
                error: error,
                route: Self.routeDescription,
                isOtherAudioPlaying: session.isOtherAudioPlaying,
                deactivateError: deactivateError
            ))
        }
    }
}

/// What was recorded of a dictation that was cancelled (`YapSpeechService.recordingToKeep`).
struct YapCancelledRecording: Sendable {
    fileprivate let samples: [Float]
    fileprivate let usesParakeet: Bool
    fileprivate let liveTranscript: String
    /// The Simulator's phrase, which stands in for a recording there.
    fileprivate let scripted: String?
    let seconds: TimeInterval
}

/// On-device dictation (FluidAudio Parakeet, or Apple's on-device recognizer), the warm
/// microphone engine behind the keyboard voice bridge, and the continuous capture behind
/// Ambient Listening and meeting recordings.
///
/// iOS refuses to *start* a mixable recording from the background, so a keyboard in another
/// app can only get audio from Yap if Yap's audio engine is already running. While the bridge
/// is kept warm the engine stays up (iOS shows the microphone indicator) and every buffer is
/// thrown away until a dictation begins. With Yap on screen and Privacy Lock off, the last
/// 0.85 s is thrown away that much later (`YapAudioPreRollRingBuffer`): a dictation can then
/// begin with the touch that asked for it, and never with anything said before.
@MainActor
final class YapSpeechService: NSObject, ObservableObject {
    @Published var parakeetStatus: ParakeetModelStatus = .notDownloaded
    @Published var isSpeakingCatchUp: Bool = false
    /// The audio engine is running and ready to capture immediately.
    @Published private(set) var isEngineHot: Bool = false {
        didSet {
            updatePreRoll()
            noteAmbientCapturePause()
            if isEngineHot, !oldValue, isAmbientCaptureInterrupted {
                settleInterruptionSoon()
            }
        }
    }

    /// Called when iOS takes the engine away (a call, another app recording, a media-services reset).
    var onEngineLost: (() -> Void)?
    /// Called when iOS takes the microphone from Ambient Listening or a meeting, and
    /// when it comes back. A meeting's clock stands still in between.
    var onAmbientCapturePausedChanged: ((Bool) -> Void)?
    private var reportedAmbientCapturePause = false
    /// Asked when an interruption of the running capture is over, before the microphone
    /// is brought back, with whether iOS said the audio may resume. Whoever owns Ambient
    /// Listening ends it here when it is not to be picked up again ("Resume After Calls &
    /// Interruptions"), and answers whether the engine is still to be started:
    /// `YapAmbientResumePolicy`. Asked once for an interruption, and never for one that
    /// was of an earlier capture (`YapAmbientInterruptions`).
    var onInterruptionEnded: ((_ systemAllowsResume: Bool) -> Bool)?
    /// Which capture is running, and which one an interruption is holding. Every capture
    /// has its own token: a notice from iOS that an interruption is over can arrive after
    /// Yap dealt with it, and after that capture was stopped and another started.
    private var ambientInterruptions = YapAmbientInterruptions()
    /// iOS interrupted the running capture (a call, Siri, another app recording), and that
    /// interruption has not been answered yet. iOS does not always say when one is over.
    ///
    /// For as long as this holds the capture takes nothing in (`.interruption` on its
    /// gate), whatever brings the engine back: nothing is heard again before
    /// `onInterruptionEnded` has had its say.
    var isAmbientCaptureInterrupted: Bool {
        ambientInterruptions.isCurrentCaptureInterrupted
    }

    /// Paired Mac Compute, when the app has it. See the extension at the end of this file.
    var pairedMacCompute: YapPairedMacComputeHook?
    /// The dictation a paired Mac just processed, until the app takes it.
    private var remoteComputeResult: YapRemoteComputeResult?
    /// The live stream of the dictation in progress to a paired Mac (Thin-Client
    /// Streaming). `nil` while nothing is streamed, and once the Mac has let go.
    private var dictationStream: YapThinClientStreamHandle?
    /// Feeds that stream from the capture while the user talks.
    private var streamFeedTask: Task<Void, Never>?
    /// How much of the recording has been handed to the stream, in samples.
    private var streamFedSamples = 0
    /// A stopped dictation being read, by a Mac, by this iPhone, or by both.
    private var readingTask: Task<Void, Never>?
    /// `takeMacMissSeconds`.
    private var macMissSeconds: TimeInterval?
    /// `keepMacRoutesKnown`.
    private var macRouteTask: Task<Void, Never>?
    /// How long the microphone stayed open for the last word of the dictation being stopped.
    private var releaseTailMs: Int?
    /// Who is reading a stopped dictation now. Told at every change.
    var onFinishStage: (@MainActor (YapFinishStage) -> Void)?
    /// Ambient Listening and meetings are being recognized on this Mac, or (`nil`) on this
    /// iPhone again. Told only when it changes.
    var onAmbientStreamTargetChanged: ((String?) -> Void)?
    private var ambientStreamTarget: String?

    /// Keep the engine running between dictations. Set by the voice bridge.
    private(set) var keepsEngineWarm = false {
        didSet { updatePreRoll() }
    }
    /// Until the app says otherwise, and until Yap is known to be on screen, nothing is
    /// kept ahead of a dictation.
    private var isPrivacyLocked = true
    private var isInForeground = false

    /// Ambient Listening or a meeting recording is taking in the microphone.
    @Published private(set) var isAmbientCapturing = false {
        didSet { noteAmbientCapturePause() }
    }

    private struct ActiveDictation {
        let id = UUID()
        var engine: YapSpeechEngine
        var onPartial: @MainActor (String, Double) -> Void
        /// The text, the engine that read it, and the seconds of audio recorded.
        var onComplete: @MainActor (String, YapSpeechEngine, TimeInterval) -> Void
        var onError: @MainActor (String) -> Void
        var onCaptureStarted: (@MainActor () -> Void)?
        var onFinishing: (@MainActor () -> Void)?
        /// Somebody has spoken. Said once.
        var onSpeechHeard: (@MainActor () -> Void)?
        var hasReportedSpeech = false
        /// Nothing more is recorded: a sound played from here on is not in the dictation.
        var onCaptureStopped: (@MainActor () -> Void)?
        /// The recording itself, for a voice note: in memory, and before it is read.
        var onRecorded: (@MainActor ([Float]) -> Void)?
        /// Another dictation has the microphone now, and this recording is gone. Not told of `cancelDictation`.
        var onTaken: (@MainActor () -> Void)?
        var onCountdown: (@MainActor (Int?) -> Void)?
        var autoStopAfterSilence: TimeInterval?
        var giveUpIfSilentFor: TimeInterval?
        /// Live words while the user talks. Off for a dictation nobody is watching: it
        /// only records, and is transcribed once, when it is stopped.
        var livePartials = true
        /// Whether a paired Mac may be offered the audio. Off for a recording that is said
        /// to stay on this iPhone, whatever Settings → Compute says.
        var usesPairedMac = true
        /// When Pause was pressed; `nil` while the dictation is recording.
        var pausedAt: Date?
        /// The pauses that are over, added up.
        var pausedTotal: TimeInterval = 0
        /// The seconds of audio in the recording, set when it is stopped. Pauses are not
        /// in it, and neither is the time the transcription takes afterwards.
        var recordedSeconds: TimeInterval?
        var levelTicks = 0
        var startedAt = Date()
        var latestText = ""
        var simulatedLevel: Double = 0.3
        var simulatedRaw: String?
        var isStopping = false
        /// What "Finishing in 3…" last said, so it is only reported when it changes.
        var countdown: Int?
        /// Apple's recognizer has given its last answer, or given up.
        var recognizerFinished = false
        /// It did so during a pause, with the dictation still open. What it heard is only
        /// the part before the pause, so the whole recording is read again at the end.
        var recognizerEndedEarly = false
    }

    /// What this iPhone made of a recording.
    private struct OnDeviceReading: Sendable {
        var text: String
        var engine: YapSpeechEngine
        var path: YapTranscriptionPath?
        var hasWords: Bool { text.contains(where: { !$0.isWhitespace }) }
    }

    /// Longest single dictation; keeps a forgotten hands-free session from running for hours.
    private static let maximumDuration: TimeInterval = 10 * 60

    /// The least memory that has to be free before Parakeet is loaded a second time, for
    /// the CPU. Short of it, Apple's recognizer is the fallback instead.
    private static let cpuFallbackHeadroom: UInt64 = 900 * 1024 * 1024
    /// The CPU copy is dropped again this long after it was last needed.
    private static let cpuFallbackIdleTime: TimeInterval = 180

    private let parakeetEngine = ParakeetLocalEngine()
    private let voiceActivity = YapVoiceActivityModel()
    private let synthesizer = AVSpeechSynthesizer()
    /// The audio engine and the audio session, on a queue of their own: nothing that
    /// waits on the audio hardware is called on the main thread.
    private let engineHost = YapAudioEngineHost()
    /// What happened on the main actor while a start was under way on that queue.
    private var engineStarts = YapEngineStartLedger()
    /// The latest start whose answer has been taken (`YapAudioEngineHost.StartResult`).
    private var lastEngineStart: UInt64 = 0
    private let box = YapCaptureBox()
    private let ambientBox = YapAmbientCaptureBox()
    private var ambientTask: Task<Void, Never>?
    /// Shut while it is being found out whether somebody in Ghost Mode is near.
    let ambientWindow = YapGhostGate()
    /// Whether anybody is listened for: only then is what was read a moment ago held on to.
    var keepsAmbientAudioForGhost = false {
        didSet { if !keepsAmbientAudioForGhost { recentlyRead.clear() } }
    }
    /// What has just been written down, and as which turn: one that goes on past a cutoff is read
    /// again up to there. In memory only, never more than a minute of it, and no audio at all while
    /// Privacy Lock is on.
    private var recentlyRead = YapGhostRecentReads<YapCapturedUtterance>() {
        didSet { scheduleRecentExpiry() }
    }
    private var recentExpiry: Task<Void, Never>?
    /// Brings Ambient and meeting capture up step by step, each step a wait on the
    /// system. Its generation goes up with every start and every stop: a start that
    /// was stopped while it was waiting finds that out after the wait, lets go of the
    /// engine again and never opens the microphone.
    private let ambientStartup = YapStartCoordinator<YapAmbientCaptureFailure>()
    /// The number of the latest start or stop of Ambient and meeting capture. A start
    /// only goes through with what it began while this is still the number it was given.
    private var ambientStartGeneration: UInt64 {
        ambientStartup.generation
    }
    /// The Pause button of a meeting recording. Remembered here so that a capture which
    /// begins later starts out paused.
    private var isAmbientCaptureHeld = false
    private var vadTask: Task<Void, Never>?
    private var cpuFallbackRelease: Task<Void, Never>?

    private var active: ActiveDictation?
    /// A dictation or a voice caption has the microphone from here on, or has let go of it:
    /// the last of its audio is in.
    var onDictationHoldsMicrophone: ((Bool) -> Void)?
    private var levelTimer: Timer?
    private var partialTask: Task<Void, Never>?
    private var demoTask: Task<Void, Never>?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var demoCounter: Int = 0

    private let simulatorPhrases: [(raw: String, partials: [String])] = [
        (
            raw: "um let's ship the fluid audio keyboard build at 3 pm wait no 4 pm today",
            partials: [
                "um let's ship",
                "um let's ship the fluid audio keyboard",
                "um let's ship the fluid audio keyboard build at 3 pm",
                "um let's ship the fluid audio keyboard build at 3 pm wait no 4 pm today"
            ]
        ),
        (
            raw: "uh quick update, you know, Parakeet is running locally and the Quick Catch-Up strip feels super fast",
            partials: [
                "uh quick update",
                "uh quick update, you know, Parakeet is running locally",
                "uh quick update, you know, Parakeet is running locally and the Quick Catch-Up strip feels super fast"
            ]
        ),
        (
            raw: "can i test tail scale sync with mac studio scratch that can i verify the 10 minute catch up in the keyboard",
            partials: [
                "can i test tail scale sync",
                "can i test tail scale sync with mac studio scratch that",
                "can i test tail scale sync with mac studio scratch that can i verify the 10 minute catch up in the keyboard"
            ]
        )
    ]

    override init() {
        super.init()
        synthesizer.delegate = self
        YapAudiblePlayback.shared.register(self) { [weak self] in
            self.map { $0.isSpeakingCatchUp || $0.synthesizer.isSpeaking } ?? false
        }
        observeAudioSystem()
        Task {
            await refreshParakeetStatus()
            // Someone who already has Parakeet gets the small voice activity model too,
            // quietly. Until it is there, dictation uses the level-based detector.
            if parakeetStatus.isReady, !YapVoiceActivityModel.isCached {
                await voiceActivity.prepare(allowDownload: true)
            }
        }
    }

    var isDictating: Bool {
        active != nil
    }

    var isRunningOnSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    // MARK: - Parakeet Model

    func refreshParakeetStatus() async {
        let cached = await parakeetEngine.isModelCached()
        parakeetStatus = cached ? .ready : .notDownloaded
    }

    /// Downloads Parakeet if needed and loads it. Returns `false` when it failed or the
    /// surrounding task was cancelled; a cancelled download can be resumed later.
    @discardableResult
    func warmUpParakeet(onProgress: (@MainActor (Double, String) -> Void)? = nil) async -> Bool {
        parakeetStatus = .downloading(progress: 0.02, message: "Preparing Parakeet")
        do {
            try await parakeetEngine.prepare { [weak self] progress, message in
                Task { @MainActor [weak self] in
                    // Ignore a callback that arrives after the download finished or was cancelled.
                    guard let self, case .downloading = self.parakeetStatus else { return }
                    self.parakeetStatus = .downloading(progress: progress, message: message)
                    onProgress?(progress, message)
                }
            }
            try Task.checkCancellation()
            parakeetStatus = .ready
            yapLog(.audio, "parakeet.ready")
            // The voice activity model rides along with the download. Not waited for.
            Task { [voiceActivity] in
                await voiceActivity.prepare(allowDownload: true)
            }
            return true
        } catch {
            if Task.isCancelled || error is CancellationError {
                yapLog(.audio, "parakeet.cancelled")
                await parakeetEngine.unload()
                await refreshParakeetStatus()
            } else {
                yapLog(.audio, "parakeet.failed", ["code": YapDiagnosticLog.code(for: error)])
                parakeetStatus = .failed("Couldn't download Parakeet")
            }
            return false
        }
    }

    /// Unloads Parakeet before its cached weights are deleted.
    func releaseParakeet() async {
        await parakeetEngine.unload()
        parakeetStatus = .notDownloaded
    }

    // MARK: - Permissions

    private func requestMicrophoneAccess() async -> Bool {
        if isRunningOnSimulator { return true }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }

    private nonisolated static func requestSpeechAuthorization() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        default:
            return false
        }
    }

    // MARK: - Audio Session & Warm Engine

    private typealias EngineError = YapAudioEngineHost.EngineError

    /// "MicrophoneBuiltIn>Speaker": the kinds of port in use, never a device's name.
    private static var routeDescription: String {
        YapAudioEngineHost.routeDescription
    }

    private static var appStateDescription: String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    private var isInBackground: Bool {
        UIApplication.shared.applicationState == .background
    }

    /// Something needs the engine: the keyboard's bridge, a capture that runs or is
    /// coming up, or a dictation.
    var isEngineWanted: Bool {
        keepsEngineWarm || isAmbientCapturing || ambientStartup.isStarting || active != nil
    }

    /// How one attempt at starting the engine ended, as seen from the main actor once it
    /// is back from the audio queue.
    private enum EngineAttempt {
        /// Running, with the sink in place.
        case running
        case failed(YapAudioEngineHost.Failure)
        /// The engine was let go of while it was starting: it has been taken down again.
        case stopped
        /// iOS took the microphone while it was starting, or a later start has answered
        /// before this one: what this one found says nothing about the engine now.
        case overtaken
    }

    /// One attempt at getting the engine running with the sink in place.
    ///
    /// The work is done on the audio queue (`YapAudioEngineHost`), and the main thread
    /// is free while it is: the engine can be let go of meanwhile, or the microphone
    /// taken. Only a start that nothing happened to marks the engine as running.
    private func startEngineOnce() async -> EngineAttempt {
        let ticket = engineStarts.begin()
        // On the audio queue before this turn of the main actor is over: a stop or a
        // lost microphone that comes after the ticket is behind this start there.
        let result = await withCheckedContinuation { continuation in
            engineHost.start(box: box, ambient: ambientBox) { result in
                continuation.resume(returning: result)
            }
        }
        switch engineStarts.verdict(for: ticket) {
        case .stopped:
            return .stopped
        case .lost:
            // What this start brought up was taken down behind it (`engineWasLost`).
            // Asked for once more from here, so that an engine nobody answers for is
            // never left running, unless a later start has made it its own.
            yapLog(.audio, "engine.start_overtaken")
            engineHost.takeDownAfterLoss(duringStart: result.order)
            return .overtaken
        case .stands:
            break
        }
        // A later start has answered already: what this one found is out of date.
        guard result.order > lastEngineStart else { return .overtaken }
        lastEngineStart = result.order
        switch result.outcome {
        case .running:
            isEngineHot = true
            return .running
        case .failed(let failure):
            isEngineHot = false
            return .failed(failure)
        }
    }

    /// What went wrong and in what circumstances: codes and port kinds, nothing private.
    private func logStartFailure(_ failure: YapAudioEngineHost.Failure, attempt: Int) {
        let nsError = failure.error as NSError
        yapLog(.audio, "engine.start_failed", [
            "attempt": attempt,
            "domain": nsError.domain,
            "code": nsError.code,
            "route": failure.route,
            "app_state": Self.appStateDescription,
            "other_audio": failure.isOtherAudioPlaying,
            "deactivate_err": failure.deactivateError
        ])
    }

    /// Gets the engine running, trying up to three times. Between attempts the audio
    /// session is cycled and a new engine is built: the first start after another app let
    /// go of the microphone, or from the background, often fails once and then works.
    ///
    /// Each attempt is made on the audio queue and waited for here without holding the
    /// main thread. Whoever asked may have changed their mind in that time, so what is
    /// wanted is looked at again after every wait.
    ///
    /// - Parameter stillWanted: asked again after every wait. A start that was called
    ///   off in the meantime stops here instead of starting an engine nobody wants.
    private func ensureEngineRunning(stillWanted: (@MainActor () -> Bool)? = nil) async throws {
        if isRunningOnSimulator {
            isEngineHot = true
            return
        }

        var lastError: Error = EngineError.noInput
        var attempt = 1
        // Starts that something else got in the way of. They are made again without
        // counting as a failed attempt, but not for ever.
        var interrupted = 0
        while attempt <= YapEngineStartLadder.attempts, interrupted <= YapEngineStartLadder.attempts {
            let delay = YapEngineStartLadder.delay(beforeAttempt: attempt)
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
                if let stillWanted, !stillWanted() {
                    throw CancellationError()
                }
            }
            // Does nothing when the engine is running already: something else may have
            // started it while this waited.
            let outcome = await startEngineOnce()
            // The main thread was free while that ran.
            if let stillWanted, !stillWanted() {
                throw CancellationError()
            }
            switch outcome {
            case .running:
                if attempt > 1 {
                    yapLog(.audio, "engine.recovered", ["attempt": attempt])
                }
                return
            case .stopped:
                // Let go of while it was starting, and taken down again. Whoever stopped
                // it found nothing that wanted it; if that is still so, this start is
                // called off. If something has asked for it again since, it is started
                // once more, for both.
                guard isEngineWanted else {
                    throw CancellationError()
                }
                interrupted += 1
            case .overtaken:
                // iOS took the microphone meanwhile (a call began), or another start
                // answered first. The next one finds out what is left of the engine.
                interrupted += 1
            case .failed(let failure):
                lastError = failure.error
                logStartFailure(failure, attempt: attempt)
                attempt += 1
            }
        }
        yapLog(.audio, "engine.start_gave_up", ["attempts": YapEngineStartLadder.attempts])
        throw lastError
    }

    /// Lets go of the engine. It reads as stopped from here on; the engine itself is
    /// taken down on the audio queue, after any start that is still under way there.
    private func stopEngine() {
        if isRunningOnSimulator {
            isEngineHot = false
            return
        }
        // A start that is under way finds out that it was stopped.
        engineStarts.engineStopped()
        isEngineHot = false
        engineHost.stop()
    }

    /// The camera's audio session for a clip's sound, switched on by `switchOn` on the audio
    /// queue. Waits for its turn there, so it is called on the camera's queue and never on the
    /// main thread.
    nonisolated func activateClipAudioSession(
        _ claim: YapAudioSessionClaims.Claim, switchOn: () throws -> Void
    ) throws {
        try engineHost.activateClipSession(claim, switchOn: switchOn)
    }

    /// The camera, or a meeting played back, is done with the audio session it had as `claim`,
    /// or failed to switch on. It is switched off on the audio queue, unless the engine or a
    /// later claim has it by the time its turn comes.
    nonisolated func releaseAudioSession(_ claim: YapAudioSessionClaims.Claim) {
        engineHost.releaseSession(claim)
    }

    /// Sound Pack Settings preview activation, serialized on the audio queue behind engine and
    /// camera clip work so it never reconfigures the audio session under a recording or clip.
    nonisolated func activatePreviewAudioSession(
        _ claim: YapAudioSessionClaims.Claim,
        switchOn: @escaping @Sendable () throws -> Void,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        engineHost.activatePreviewSession(claim, switchOn: switchOn, completion: completion)
    }

    private func releaseEngineIfIdle() {
        // A capture that is still coming up needs the engine as much as one that runs.
        guard !keepsEngineWarm, !isAmbientCapturing, !ambientStartup.isStarting, active == nil else { return }
        // The sound that says Yap has stopped listening is still playing through this audio
        // session. In a moment it is over, and everything above is asked again.
        let sound = YapSoundEffects.shared.remaining
        guard sound == 0 else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(sound))
                self?.releaseEngineIfIdle()
            }
            return
        }
        stopEngine()
    }

    /// Starts the engine and keeps it running between dictations. Must be called while Yap is
    /// in the foreground. Returns `false` when the microphone is unavailable or not allowed.
    @discardableResult
    func beginKeepingWarm() async -> Bool {
        guard await requestMicrophoneAccess() else {
            yapLog(.audio, "microphone.denied", ["for": "bridge"])
            return false
        }
        keepsEngineWarm = true
        do {
            try await ensureEngineRunning()
            return true
        } catch {
            keepsEngineWarm = false
            return false
        }
    }

    /// Tries to bring a lost engine back, for example when Yap returns to the foreground.
    /// One attempt. It is made on the audio queue and never holds the main thread: Yap
    /// coming forward is drawn and takes touches while the microphone comes up.
    @discardableResult
    func reviveEngineIfNeeded() async -> Bool {
        guard keepsEngineWarm || isAmbientCapturing else { return false }
        if isRunningOnSimulator {
            isEngineHot = true
            return true
        }
        switch await startEngineOnce() {
        case .running:
            return true
        case .failed(let failure):
            logStartFailure(failure, attempt: 1)
            return false
        case .stopped, .overtaken:
            return false
        }
    }

    /// An interruption is over: a call ended, Siri is done, another app stopped recording.
    /// Called for iOS's own notice of it, and by the app when Yap comes back to the
    /// foreground with a capture still interrupted, since that notice is not always sent.
    ///
    /// The owner of Ambient Listening is asked first (`onInterruptionEnded`), when the
    /// interruption is one of the capture that is running and has not been answered yet.
    /// With "Resume After Calls & Interruptions" off it ends Ambient Listening there, so
    /// the engine is only brought back for what is left: a meeting being recorded, or the
    /// keyboard's bridge. Returns whether the engine is running again.
    @discardableResult
    func interruptionEnded(systemAllowsResume: Bool) async -> Bool {
        guard answerInterruption(systemAllowsResume: systemAllowsResume) else { return false }
        return await reviveEngineIfNeeded()
    }

    /// An interruption began while Ambient Listening or a meeting was being captured.
    /// The capture is held from here until the interruption is answered.
    private func ambientCaptureWasInterrupted() {
        guard isAmbientCapturing, ambientInterruptions.interruptionBegan() else { return }
        ambientBox.setPaused(true, reason: .interruption)
    }

    /// Asks the owner of Ambient Listening what happens now, and lets the capture take
    /// audio in again if it is still there. Returns whether the engine may be started.
    ///
    /// The owner is asked only about an interruption of the capture that is running, and
    /// only once. A notice that it is over can come late: after Yap came back to the
    /// foreground and answered it, after the capture it held was stopped, after a new one
    /// was started. That notice is about nothing that is still there, and the capture
    /// running now is left alone; the engine is brought back if something needs it.
    private func answerInterruption(systemAllowsResume: Bool) -> Bool {
        // Settled before the owner is asked: it may stop the capture in its answer.
        let isOfRunningCapture = ambientInterruptions.interruptionEnded()
        guard isOfRunningCapture else {
            yapLog(.audio, "interruption.nothing_held", ["ambient": isAmbientCapturing])
            return systemAllowsResume
        }
        let mayRevive = onInterruptionEnded?(systemAllowsResume) ?? systemAllowsResume
        // Does nothing when the capture was ended just now.
        ambientBox.setPaused(false, reason: .interruption)
        return mayRevive
    }

    /// The engine is running again with an interruption still unanswered: something else
    /// brought it back (a dictation, the keyboard's bridge) before iOS said the
    /// interruption was over. Answered a moment later, outside whatever started the
    /// engine; the capture is held until then.
    private func settleInterruptionSoon() {
        Task { @MainActor [weak self] in
            guard let self, self.isAmbientCaptureInterrupted, self.isEngineHot else { return }
            let wasCapturing = self.isAmbientCapturing
            let mayRevive = self.answerInterruption(systemAllowsResume: true)
            yapLog(.audio, "interruption.settled", [
                "ambient_ended": wasCapturing && !self.isAmbientCapturing
            ])
            if !mayRevive {
                // Nothing is left that wants the engine.
                self.releaseEngineIfIdle()
            }
        }
    }

    func stopKeepingWarm() {
        keepsEngineWarm = false
        releaseEngineIfIdle()
    }

    // MARK: The Last Moment Before A Dictation

    /// Privacy Lock was switched, or is being read at launch. Switched on, what is in
    /// memory of the time before a dictation is wiped before this returns.
    func setPrivacyLocked(_ locked: Bool) {
        isPrivacyLocked = locked
        if locked { recentlyRead.lock() }
        updatePreRoll()
    }

    private func updatePreRoll() {
        box.setPreRollArmed(YapPreRollPolicy.isArmed(
            keepsEngineWarm: keepsEngineWarm,
            isEngineRunning: isEngineHot,
            isPrivacyLocked: isPrivacyLocked,
            isInForeground: isInForeground
        ))
    }

    // Both are posted on the main thread, and are dealt with before they return: a turn
    // later is too late for something that has to be gone by the time Yap is off screen.

    @objc private nonisolated func handleDidBecomeActive() {
        MainActor.assumeIsolated {
            isInForeground = true
            updatePreRoll()
        }
    }

    @objc private nonisolated func handleDidEnterBackground() {
        MainActor.assumeIsolated {
            isInForeground = false
            updatePreRoll()
        }
    }

    private func observeAudioSystem() {
        isInForeground = UIApplication.shared.applicationState == .active
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        // For any engine: the one in use is replaced from time to time.
        center.addObserver(
            self,
            selector: #selector(handleEngineConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleMemoryWarning(_:)),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
    }

    @objc private nonisolated func handleInterruption(_ notification: Notification) {
        let info = notification.userInfo
        let rawType = info?[AVAudioSessionInterruptionTypeKey] as? UInt
        let rawOptions = info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        Task { @MainActor in
            guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            switch type {
            case .began:
                yapLog(.audio, "interruption.began", ["engine_hot": self.isEngineHot])
                self.ambientCaptureWasInterrupted()
                self.engineWasLost()
            case .ended:
                let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                let wasCapturing = self.isAmbientCapturing
                let revived = await self.interruptionEnded(systemAllowsResume: options.contains(.shouldResume))
                yapLog(.audio, "interruption.ended", [
                    "should_resume": options.contains(.shouldResume),
                    "revived": revived,
                    // "Resume After Calls & Interruptions" is off: the capture ended instead.
                    "ambient_ended": wasCapturing && !self.isAmbientCapturing
                ])
            @unknown default:
                break
            }
        }
    }

    @objc private nonisolated func handleEngineConfigurationChange(_ notification: Notification) {
        let source = (notification.object as? AVAudioEngine).map(ObjectIdentifier.init)
        Task { @MainActor in
            // The route changed (AirPods, CarPlay…): the engine stopped and its format may differ.
            guard self.keepsEngineWarm || self.isAmbientCapturing || self.active != nil else { return }
            // Asked on the audio queue, behind a start that may be under way there: a
            // route that changed because of that start is no reason for another.
            guard await self.engineHost.hasStopped(after: source) else { return }
            guard self.keepsEngineWarm || self.isAmbientCapturing || self.active != nil else { return }
            let dictating = self.active != nil
            yapLog(.audio, "route.changed", ["dictating": dictating, "route": Self.routeDescription])
            // A capture that a call interrupted is not picked up here against "Resume
            // After Calls & Interruptions": the route changing is answered like the call
            // ending.
            if self.isAmbientCaptureInterrupted,
               !self.answerInterruption(systemAllowsResume: true), !dictating {
                return
            }
            do {
                // A new engine on the new route. A dictation in progress carries on into
                // the same buffer: connecting AirPods no longer ends it.
                try await self.ensureEngineRunning()
                if dictating {
                    yapLog(.audio, "route.capture_continued", ["samples": self.box.sampleCount])
                }
            } catch {
                if self.active != nil {
                    self.stopDictation(reason: .route)
                }
                self.engineWasLost()
            }
        }
    }

    @objc private nonisolated func handleMediaServicesReset(_ notification: Notification) {
        Task { @MainActor in
            yapLog(.audio, "media_services.reset")
            self.engineHost.mediaServicesWereReset()
            self.engineWasLost()
        }
    }

    @objc private nonisolated func handleMemoryWarning(_ notification: Notification) {
        Task { @MainActor in
            // The second copy of Parakeet is the first thing to go.
            guard await self.parakeetEngine.isLoaded(.cpu), self.active == nil else { return }
            await self.parakeetEngine.unload(.cpu)
            yapLog(.audio, "parakeet.cpu_released", ["why": "memory"])
        }
    }

    private func engineWasLost() {
        guard !isRunningOnSimulator else { return }
        // A start that is under way on the audio queue is not taken at its word, and
        // what it brings up is taken down again: queued here, behind every start asked
        // for before now. The engine reads as stopped from here on, and it is. A start
        // asked for after this builds a new one and never finds one left running.
        engineStarts.engineLost()
        engineHost.takeDownAfterLoss()
        let wasHot = isEngineHot
        // Deliver whatever was captured before the microphone went away.
        if active != nil {
            stopDictation(reason: .route)
        }
        // The same goes for a sentence Ambient or a meeting was in the middle of.
        ambientBox.flush()
        isEngineHot = false
        if wasHot {
            yapLog(.audio, "engine.lost", ["warm": keepsEngineWarm, "ambient": isAmbientCapturing])
            onEngineLost?()
        }
    }

    // MARK: - Ambient & Meeting Capture

    /// Ambient or a meeting is on, but iOS has taken the microphone (a call, another app).
    var isAmbientCapturePaused: Bool {
        isAmbientCapturing && !isEngineHot
    }

    /// Tells whoever is listening when iOS takes the microphone from a running capture,
    /// and when it gives it back.
    private func noteAmbientCapturePause() {
        let paused = isAmbientCapturePaused
        guard paused != reportedAmbientCapturePause else { return }
        reportedAmbientCapturePause = paused
        onAmbientCapturePausedChanged?(paused)
    }

    /// The Pause button of a meeting recording: nothing is taken in until Resume. The
    /// engine keeps running, as it does for a paused dictation, so Resume works from the
    /// Lock Screen.
    ///
    /// Pressed before the microphone is up, it is remembered: the capture then begins
    /// paused instead of recording behind a Live Activity that says it is not.
    func setAmbientCaptureHeld(_ held: Bool) {
        guard isAmbientCaptureHeld != held else { return }
        isAmbientCaptureHeld = held
        ambientBox.setPaused(held, reason: .user)
        yapLog(.audio, held ? "ambient.capture_paused" : "ambient.capture_resumed")
    }

    /// Flip to Pause, for Ambient Listening. Apart from the hold above, so that turning the
    /// iPhone back over never lifts it. The engine keeps running here as well: it is what
    /// keeps Yap awake to notice.
    func setAmbientFlipPaused(_ paused: Bool) {
        ambientBox.setFlipPaused(paused)
        yapLog(.audio, paused ? "ambient.flip_paused" : "ambient.flip_resumed")
    }

    /// Somebody nearby is in Ghost Mode, or no longer. Only what Ambient Listening and a meeting
    /// take in: a dictation is what the user says to their own iPhone. Not in the log, which a
    /// paired Mac gets.
    ///
    /// Returns the turns that go on past `cutoff`, which are to be deleted. What was said before it
    /// in one that began earlier is read again, and handed over as a turn of its own, unless Privacy
    /// Lock has had its audio go already.
    func dropAmbientWindow(from cutoff: Date) -> [UUID] {
        ambientBox.dropWindow(from: cutoff)
        ambientWindow.set(false)
        let gone = recentlyRead.take(from: cutoff)
        gone.again.forEach(ambientBox.readAgain)
        return gone.turns
    }

    func endAmbientWindow() {
        ambientBox.endWindow()
    }

    /// Whether what began being said to Ambient Listening or a meeting at `date` is not to be kept.
    func isQuarantined(_ date: Date) -> Bool {
        ambientBox.isQuarantined(date)
    }

    /// Somebody has spoken in the dictation that is running.
    var hasDictationHeardSpeech: Bool {
        active != nil && box.snapshot().heardSpeech
    }

    /// A meeting recording started (`id`) or stopped (`nil`). Every utterance cut from
    /// here on is for that meeting; the one being said right now is cut and handed over
    /// under the meeting it was said in.
    func setCaptureMeeting(_ id: UUID?) {
        ambientBox.setMeeting(id)
    }

    /// Waits for the last words of `meetingId` to be transcribed and recorded: every
    /// utterance cut for it that has not become a turn yet. Returns `false` if that
    /// takes longer than `timeout`; what arrives later still goes to that meeting.
    func awaitAmbientDrain(
        meetingId: UUID,
        timeout: TimeInterval = YapMeetingTiming.drainTimeout
    ) async -> Bool {
        let startedAt = Date()
        let drained = await ambientBox.drains.waitUntilDrained(meetingId, timeout: timeout)
        yapLog(.audio, "ambient.drained", [
            "drained": drained,
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])
        return drained
    }

    /// The loudest the microphone has been since this was last asked, for the meeting's
    /// waveform. Zero while nothing is being taken in.
    func takeAmbientLevel() -> Double {
        ambientBox.takeLevel()
    }

    private func canUseParakeet(_ preferred: YapSpeechEngine) -> Bool {
        preferred == .parakeetLocal && parakeetStatus.isReady
    }

    /// The pauses a capture that begins now starts out with.
    private var ambientPauseReasons: Set<YapRecordingPauseReason> {
        var reasons: Set<YapRecordingPauseReason> = []
        if isAmbientCaptureHeld {
            reasons.insert(.user)
        }
        // These words are a dictation, not part of the conversation being captured.
        if active != nil {
            reasons.insert(.dictation)
        }
        return reasons
    }

    /// Starts the continuous capture behind Ambient Listening and meeting recordings: the
    /// microphone runs through an energy-based voice activity detector, and each finished
    /// utterance is transcribed on this iPhone and handed to `onTurn` in the order it was said.
    ///
    /// Has to be called while Yap is in the foreground; after that the `audio` background
    /// mode keeps it going with the screen locked. Returns `nil` once audio is being taken
    /// in, and also when the capture was stopped again while it was coming up: that is
    /// not a failure, and nothing is recording.
    ///
    /// Coming up takes three waits (the microphone prompt, speech recognition, the audio
    /// engine with its retries). `stopAmbientCapture()` can arrive during any of them, so
    /// the start is asked whether it is still wanted after each one, and inside the
    /// engine's retry loop; only a start that still is goes on to connect the microphone, open
    /// the capture and start the consumer. See `YapStartCoordinator`.
    func startAmbientCapture(
        preferredEngine: @escaping @MainActor () -> YapSpeechEngine,
        onTurn: @escaping @MainActor (
            _ text: String,
            _ saidAt: Date,
            _ acoustics: YapTurnAcoustics,
            _ meetingId: UUID?
        ) -> UUID?,
        onSound: @escaping @MainActor (_ sounds: [YapDetectedSound], _ heardAt: Date) -> Void
    ) async -> YapAmbientCaptureFailure? {
        typealias Step = YapStartCoordinator<YapAmbientCaptureFailure>.Step
        let microphone: Step = { [weak self] _ in
            guard let self else { return .microphoneUnavailable }
            guard await self.requestMicrophoneAccess() else {
                yapLog(.audio, "microphone.denied", ["for": "ambient"])
                return .microphoneDenied
            }
            return nil
        }
        // Apple's recognizer is the fallback, so ask for it now: iOS cannot show the
        // prompt later, when an utterance needs it in the background.
        let recognizer: Step = { [weak self] _ in
            guard let self else { return .microphoneUnavailable }
            guard !self.canUseParakeet(preferredEngine()) else { return nil }
            _ = await Self.requestSpeechAuthorization()
            guard YapUtteranceRecognizer.isAvailable || self.canUseParakeet(preferredEngine()) else {
                yapLog(.audio, "ambient.no_recognizer")
                return .noRecognizer
            }
            return nil
        }
        let engine: Step = { [weak self] isWanted in
            guard let self else { return .microphoneUnavailable }
            do {
                try await self.ensureEngineRunning(stillWanted: isWanted)
                return nil
            } catch {
                return .microphoneUnavailable
            }
        }

        let outcome = await ambientStartup.start(
            steps: [microphone, recognizer, engine],
            rollback: { [weak self] in
                // Failed, or stopped while it was coming up: an engine one of the steps
                // started is let go of again, unless something else is using it.
                yapLog(.audio, "ambient.start_abandoned", ["generation": self?.ambientStartGeneration])
                self?.releaseEngineIfIdle()
            },
            commit: { [weak self] in
                self?.beginAmbientCapture(preferredEngine: preferredEngine, onTurn: onTurn, onSound: onSound)
            }
        )
        switch outcome {
        case .started, .cancelled:
            return nil
        case .failed(let failure):
            return failure
        }
    }

    /// The start is still wanted and the engine is running: open the capture and start
    /// transcribing what it hands over. Runs in the same turn as the last check, so
    /// nothing can call the start off in between.
    private func beginAmbientCapture(
        preferredEngine: @escaping @MainActor () -> YapSpeechEngine,
        onTurn: @escaping @MainActor (String, Date, YapTurnAcoustics, UUID?) -> UUID?,
        onSound: @escaping @MainActor ([YapDetectedSound], Date) -> Void
    ) {
        isAmbientCapturing = true
        // A new capture, with a token of its own: an interruption of the one before it is
        // not this one's, and a late notice that it is over does not end this one.
        ambientInterruptions.captureBegan()
        yapLog(.audio, "ambient.capture_started", [
            "parakeet": canUseParakeet(preferredEngine()),
            "sound_tagger": YapSoundEventDetector.shared.isAvailable,
            "generation": ambientStartGeneration
        ])
        YapNeuralPipeline.prewarmForConversation()
        // Where what is heard will be recognized, said before the first word is: on a
        // paired Mac that takes streams, or here.
        pairedMacCompute?.refreshReadiness()
        noteAmbientStreamTarget(pairedMacCompute?.streamTargetName())

        // Paused from the first buffer if it is meant to be: a meeting paused while the
        // microphone was coming up, or a dictation that has it.
        let utterances = ambientBox.begin(pausedFor: ambientPauseReasons)
        let drains = ambientBox.drains
        ambientTask = Task { @MainActor [weak self] in
            // One at a time, so turns reach the timeline in the order they were said. The
            // loop ends by itself after `stopAmbientCapture()`, once the last words are in.
            for await captured in utterances {
                guard let self else {
                    drains.end(captured.meetingId)
                    return
                }
                await self.read(captured, preferredEngine: preferredEngine, onTurn: onTurn, onSound: onSound)
            }
        }
    }

    /// Reads one utterance and hands over what was in it.
    ///
    /// Not while it is being found out whose Ghost Mode beacon is near: until then it goes to no
    /// Mac and no voice is measured. What turns out not to be kept is never read, and what turns out
    /// so while it was being read is read again without it.
    private func read(
        _ first: YapCapturedUtterance,
        preferredEngine: @MainActor () -> YapSpeechEngine,
        onTurn: @MainActor (String, Date, YapTurnAcoustics, UUID?) -> UUID?,
        onSound: @MainActor ([YapDetectedSound], Date) -> Void
    ) async {
        // Only when it is done with: whoever is saving its meeting has been waiting for exactly this.
        defer { ambientBox.drains.end(first.meetingId) }
        var captured = first
        while true {
            await ambientWindow.settled()
            guard let kept = ambientBox.kept(of: captured) else { return }
            captured = kept
            // The sound tagger listens to the same audio while the words are recognized.
            // A task, not an `async let`: what it heard can also settle whether the words
            // are looked for a second time.
            let listening = Task { [captured] in await Self.detectSounds(in: captured.utterance) }
            // So does whatever tells the speakers of a meeting apart. Only what the
            // voice sounded like leaves this loop; the audio goes no further.
            async let voice = kept.meetingId == nil ? Self.measureAmbientVoice(of: kept) : Self.measureVoice(of: kept)
            let text = await transcribe(
                captured.utterance,
                preferred: preferredEngine(),
                isMeeting: captured.meetingId != nil,
                listening: listening
            )
            let sounds = await listening.value.sounds
            let voiceprint = await voice
            var prosody: YapProsody?
            if let text, !text.isEmpty { prosody = await Self.measureProsody(of: captured.utterance, text: text) }

            await ambientWindow.settled()
            guard let still = ambientBox.kept(of: captured) else { return }
            guard still.utterance.samples.count == captured.utterance.samples.count else {
                captured = still
                continue
            }
            if let text, !text.isEmpty {
                let turn = onTurn(
                    text,
                    captured.startedAt,
                    YapTurnAcoustics(sounds: sounds, prosody: prosody, voiceprint: voiceprint),
                    captured.meetingId
                )
                if let turn, keepsAmbientAudioForGhost { remember(captured, as: turn) }
            } else if !sounds.isEmpty {
                // A doorbell with nobody talking is still worth knowing about.
                onSound(sounds, captured.startedAt)
            }
            return
        }
    }

    /// Keeps the audio of a turn, in memory, for as long as a window can still cut into it. Whether
    /// Privacy Lock is on is read anew: when that cannot be told, it is.
    private func remember(_ captured: YapCapturedUtterance, as turn: UUID) {
        guard isAmbientCapturing else { return }
        recentlyRead.add(
            captured, as: turn, startedAt: captured.startedAt, duration: captured.utterance.duration,
            isLocked: isPrivacyLocked || YapSharedStore.shared.loadPrivacyLockEnabled(), at: Date())
    }

    /// It goes when its time is up, also when nobody says anything more.
    private func scheduleRecentExpiry() {
        recentExpiry?.cancel()
        recentExpiry = nil
        guard let next = recentlyRead.nextExpiry else { return }
        recentExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, next.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.recentlyRead.expire(at: Date())
        }
    }

    /// Runs the sound tagger on one utterance, off the main thread. No sounds, and speech not
    /// ruled out, when the model is not in this build.
    private nonisolated static func detectSounds(in utterance: YapUtterance) async -> YapSoundReading {
        guard YapSoundEventDetector.shared.isAvailable else { return YapSoundReading() }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let reading = YapSoundEventDetector.shared.listen(samples16k: utterance.samples)
        let sounds = reading.sounds
        if !sounds.isEmpty {
            // Which sounds and how long it took. Never the audio.
            yapLog(.audio, "sound_tagger.heard", [
                "count": sounds.count,
                "top": sounds.first?.tag.rawValue,
                "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            ])
        }
        return reading
    }

    /// What the voice of an utterance said in a meeting sounded like, measured off the
    /// main thread. `nil` for Ambient Listening, which has a way of its own.
    private nonisolated static func measureVoice(of captured: YapCapturedUtterance) async -> YapVoiceprint? {
        guard let meeting = captured.meetingId else { return nil }
        return await YapMobileDiarizer.shared.voiceprint(
            samples: captured.utterance.samples,
            speechSeconds: captured.utterance.speechDuration,
            meeting: meeting
        )
    }

    /// The same in Ambient Listening, for telling its speakers apart in Quick Catch-Up. With
    /// Privacy Lock on no voice is measured.
    private nonisolated static func measureAmbientVoice(of captured: YapCapturedUtterance) async -> YapVoiceprint? {
        guard captured.meetingId == nil, !YapSharedStore.shared.loadPrivacyLockEnabled() else { return nil }
        return await YapMobileDiarizer.shared.voiceprint(
            samples: captured.utterance.samples,
            speechSeconds: captured.utterance.speechDuration,
            meeting: YapMobileDiarizer.ambientSession
        )
    }

    /// How loud, how even and how fast the utterance was, for the mood analyzer.
    private nonisolated static func measureProsody(of utterance: YapUtterance, text: String) async -> YapProsody? {
        YapProsody.measure(
            samples: utterance.samples,
            sampleRate: utterance.sampleRate,
            speechDuration: utterance.speechDuration,
            wordCount: text.split(whereSeparator: { $0.isWhitespace }).count
        )
    }

    func stopAmbientCapture() {
        // First of all, call off a start that is still on its way. It may be waiting on
        // the microphone prompt or on the engine: when it comes back it finds this out,
        // lets go of the engine and opens nothing. Without this the capture was
        // "stopped" before it existed, and then started with nobody left to stop it.
        let wasRunning = ambientStartup.stop()
        guard wasRunning || isAmbientCapturing else { return }
        isAmbientCapturing = false
        ambientInterruptions.captureEnded()
        recentlyRead.clear()
        yapLog(.audio, "ambient.capture_stopped")
        // Hands over whatever was being said and ends the stream `ambientTask` is
        // reading. The task is not cancelled: it reads the stream to its end, and
        // `awaitAmbientDrain` is how the last words are waited for.
        ambientBox.end()
        ambientTask = nil
        releaseEngineIfIdle()
        YapNeuralPipeline.releaseConversationModels()
        noteAmbientStreamTarget(nil)
    }

    /// A paired Mac that takes streams first, when Thin-Client Streaming is on and one is
    /// in reach. Otherwise, and whenever that Mac lets go, this iPhone: Parakeet when its
    /// model is here, or (if it fails) Apple's recognizer, on-device only.
    ///
    /// The utterance is in hand the whole time, so a Mac that is busy, slow or gone costs
    /// a moment and never a word: the same audio is read here. So is one the Mac read and
    /// found no words in, unless `listening` says it was traffic and nobody
    /// (`YapMacHearing.needsLocalRead`).
    private func transcribe(
        _ utterance: YapUtterance,
        preferred: YapSpeechEngine,
        isMeeting: Bool,
        listening: Task<YapSoundReading, Never>
    ) async -> String? {
        let onMac = await transcribeOnPairedMac(utterance, isMeeting: isMeeting)
        if case .words(let heardByMac) = onMac {
            return heardByMac
        }
        // The sounds are waited for only when they can settle it: a Mac that did not read the
        // utterance holds nothing up here.
        if onMac == .nothing {
            let sounds = await listening.value
            guard onMac.needsLocalRead(isMeeting: isMeeting, sounds: sounds) else {
                yapLog(.audio, "stream.second_read_skipped", [
                    "why": "traffic",
                    "audio_s": YapComputeAudio.seconds(sampleCount: utterance.samples.count)
                ])
                return nil
            }
        }
        if canUseParakeet(preferred) {
            // The same deadlines and fallbacks as a dictation: Ambient runs for hours in
            // the background, and one stalled utterance would hold up every one after it.
            let result = await transcribeWithParakeet(utterance.samples, liveTranscript: "", allowsSystem: false)
            if !result.text.isEmpty {
                return result.text
            }
        }
        return await YapUtteranceRecognizer.transcribe(utterance)
    }

    // MARK: - Thin-Client Streaming: Ambient & Meetings

    /// Sends one finished utterance (what the voice activity detector cut out of Ambient
    /// Listening or a meeting) to a paired Mac as a stream, and returns what it heard.
    ///
    /// The Mac reads an Ambient or meeting stream a piece at a time and answers each piece
    /// with its words; its `finish` then carries none (macOS 0.1.85: `rawText: ""`). The
    /// stream keeps what the pieces said, and that is what comes back here.
    ///
    /// `.unread` means this iPhone reads it: no stream is wanted or possible, or the Mac
    /// answered `503 busy` (its owner started dictating there, and that comes first), took
    /// too long, went out of reach, or gave an answer that could not be read. In each of
    /// those the stream is cancelled on the Mac and that Mac is left alone for a moment.
    /// `.nothing` is a Mac that answered every request without a word in any answer: it did
    /// nothing wrong and is not held back, and `transcribe` decides whether to read the
    /// utterance here as well.
    private func transcribeOnPairedMac(_ utterance: YapUtterance, isMeeting: Bool) async -> YapMacHearing {
        guard let compute = pairedMacCompute, utterance.samples.count >= 1_600 else { return .unread }
        // What is known of the Macs is kept fresh while Ambient Listening runs.
        compute.refreshReadiness()
        guard let handle = compute.openStream(isMeeting ? .meeting : .ambient) else {
            noteAmbientStreamTarget(nil)
            return .unread
        }
        noteAmbientStreamTarget(handle.macName)
        let stream = handle.stream
        let samples = utterance.samples
        let startedAt = CFAbsoluteTimeGetCurrent()
        let seconds = YapComputeAudio.seconds(sampleCount: samples.count)
        let outcome = await yapWithDeadline(YapComputeTiming.budget(audioSeconds: seconds)) {
            await stream.append(samples)
            return await stream.finish(applyPolish: false)
        }
        let failure: YapComputeFailure
        switch outcome {
        case .text(let answer)?:
            compute.streamEnded(handle.macID, nil)
            noteAmbientStreamTarget(handle.macName)
            // The words of every piece, or of `finish` when it has its own.
            let heard = YapThinClientStream.Outcome.text(answer).hearing
            // How long and over what. Never the words.
            yapLog(.audio, heard == .nothing ? "stream.utterance_empty" : "stream.utterance", [
                "mode": isMeeting ? "meeting" : "ambient",
                "transport": handle.transport()?.rawValue,
                "audio_s": seconds,
                "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            ])
            return heard
        case .fallBack(_, let why)?:
            failure = why
        case .cancelled?, nil:
            // Out of time: the Mac is told to drop it, and it is read here.
            _ = await stream.abandon(.timeout)
            failure = .timeout
        }
        compute.streamEnded(handle.macID, failure)
        noteAmbientStreamTarget(nil)
        yapLog(.audio, "stream.utterance_fallback", [
            "mode": isMeeting ? "meeting" : "ambient",
            "why": failure.logValue,
            "audio_s": seconds
        ])
        return .unread
    }

    private func noteAmbientStreamTarget(_ macName: String?) {
        guard macName != ambientStreamTarget else { return }
        ambientStreamTarget = macName
        onAmbientStreamTargetChanged?(macName)
    }

    // MARK: - Thin-Client Streaming: Dictation

    /// Starts feeding the dictation's audio to a paired Mac while the user talks: PCM16 in
    /// pieces of about a second, each answered with the words so far.
    ///
    /// The capture keeps everything all the while (`box`), so the stream is an addition:
    /// when it is lost, nothing has to be said again.
    private func beginDictationStream(_ handle: YapThinClientStreamHandle, id: UUID, captureMode: YapDictationCaptureMode) {
        dictationStream = handle
        streamFedSamples = 0
        streamFeedTask?.cancel()
        let stream = handle.stream
        streamFeedTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.active?.id == id, self.active?.isStopping == false else { return }
                let fresh = self.box.samples(from: self.streamFedSamples)
                if !fresh.isEmpty {
                    // Counted before the wait: what is handed over is never handed over twice.
                    self.streamFedSamples += fresh.count
                    await stream.append(fresh)
                }
                if let failure = await stream.failure {
                    guard !Task.isCancelled, self.active?.id == id, self.active?.isStopping == false else { return }
                    self.dictationStreamFailed(handle, failure: failure, id: id, captureMode: captureMode)
                    return
                }
                // With this iPhone's own recognizer left unloaded, the Mac's words are the
                // live transcript. Otherwise the local partials are, as they always were.
                guard handle.skipsEagerLocalModelLoad, self.active?.livePartials == true else { continue }
                let words = await stream.liveText
                guard !Task.isCancelled, self.active?.id == id, self.active?.isStopping == false else { return }
                if !words.isEmpty, words != self.active?.latestText {
                    self.active?.latestText = words
                    self.box.notePartialTextGrew()
                }
            }
        }
        yapLog(.audio, "stream.dictation_started", ["skips_load": handle.skipsEagerLocalModelLoad])
    }

    /// The Mac let go while the user is still talking: `503 busy`, a timeout, the network.
    /// It has been told to drop the stream. This iPhone carries on by itself from here,
    /// starting with the speech model it had left unloaded; the recording is whole.
    private func dictationStreamFailed(
        _ handle: YapThinClientStreamHandle,
        failure: YapComputeFailure,
        id: UUID,
        captureMode: YapDictationCaptureMode
    ) {
        guard dictationStream?.stream === handle.stream else { return }
        dictationStream = nil
        streamFeedTask = nil
        // Longer than that Mac takes as a stream: it is offered the whole recording at the end.
        pairedMacCompute?.streamEnded(handle.macID, failure == .tooLong ? nil : failure)
        yapLog(.audio, "stream.dictation_fallback", [
            "why": failure.logValue,
            "audio_ms": Int(box.snapshot().elapsed * 1000),
            "loads_model": handle.skipsEagerLocalModelLoad
        ])
        if handle.skipsEagerLocalModelLoad {
            startLocalRecognition(id: id, captureMode: captureMode)
        }
    }

    /// What a Parakeet dictation does on this iPhone while the user talks: live words, or
    /// (record first) a warm-up of the model, and the CPU copy where it will be needed.
    /// Run when the dictation starts, or later, when a paired Mac that was to do the work
    /// has let go.
    private func startLocalRecognition(id: UUID, captureMode: YapDictationCaptureMode) {
        switch captureMode {
        case .liveParakeet:
            startParakeetPartials(id: id)
            prepareCPUFallbackIfLikelyNeeded()
        case .bufferedParakeet:
            // Record first, transcribe afterwards: no decoding while the user talks.
            startRecordFirstWarmUp(id: id)
            prepareCPUFallbackIfLikelyNeeded()
        case .bufferedSystem, .liveSystem:
            // Apple's recognizer has no model of Yap's to load.
            break
        }
    }

    /// What a paired Mac made of a stopped dictation.
    private enum MacReading: Sendable {
        case read(YapRemoteComputeResult)
        /// It did not take it, and "Fall back to this iPhone" is off: what the user is told.
        case refused(String)
    }

    /// The dictation was stopped with its stream alive: the rest of the audio goes over and the
    /// Mac is asked for the text. `nil` when it has none, for whatever reason. This iPhone then
    /// reads the whole recording.
    private func finishDictationStream(
        _ handle: YapThinClientStreamHandle,
        feeder: Task<Void, Never>?,
        samples: [Float],
        compute: YapPairedMacComputeHook,
        deadline: TimeInterval
    ) async -> MacReading? {
        let stream = handle.stream
        let startedAt = CFAbsoluteTimeGetCurrent()
        func elapsed() -> TimeInterval { CFAbsoluteTimeGetCurrent() - startedAt }
        // The piece that was on its way when Stop was pressed goes first.
        await feeder?.value
        let rest = Array(samples.dropFirst(streamFedSamples))
        let outcome = await yapWithDeadline(deadline) {
            await stream.finish(appending: rest, applyPolish: true, within: deadline)
        }
        // Thrown away, or this iPhone was first. That says nothing about the Mac.
        guard !Task.isCancelled else { return nil }
        // Counts and times. Never the words.
        yapLog(.audio, "stream.stages", await stream.finishReport.logFields)
        let failure: YapComputeFailure
        switch outcome {
        case .text(let answer)? where !answer.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            compute.streamEnded(handle.macID, nil)
            let seconds = YapComputeAudio.seconds(sampleCount: samples.count)
            let roundTrip = Int(elapsed() * 1000)
            let transport = handle.transport() ?? .wifi
            // What was sent and how long the Mac took over the end of it. Never the words.
            yapLog(.audio, "stream.dictation_finished", [
                "transport": transport.rawValue,
                "polished": answer.polishApplied,
                "audio_s": seconds,
                "finish_ms": roundTrip
            ])
            return .read(YapRemoteComputeResult(
                rawText: answer.rawText,
                formattedText: answer.finalText,
                macID: handle.macID,
                macName: handle.macName,
                llmModel: answer.polishApplied ? answer.modelUsed : nil,
                polishApplied: answer.polishApplied,
                audioSeconds: seconds,
                timings: answer.timingsMs,
                transport: transport,
                roundTripMs: roundTrip,
                processedBy: [handle.macName, answer.polishApplied ? answer.modelUsed : nil]
                    .compactMap { $0 }
                    .joined(separator: " · ")
            ))
        case .text?:
            // The Mac heard nothing in it. This iPhone has the recording and listens too,
            // rather than telling the user nothing was said on one machine's word.
            compute.streamEnded(handle.macID, nil)
            yapLog(.audio, "stream.dictation_empty")
            return nil
        case .fallBack(_, let why)?:
            failure = why
        case .cancelled?, nil:
            _ = await stream.abandon(.timeout)
            failure = .timeout
        }
        // One that is too long for a stream is not the Mac's failure.
        compute.streamEnded(handle.macID, failure == .tooLong ? nil : failure)
        yapLog(.audio, "stream.dictation_fallback", ["why": failure.logValue, "at": "finish"])
        if failure == .tooLong {
            return await offerRecordingToPairedMac(samples, compute: compute, deadline: deadline - elapsed())
        }
        // "Fall back to this iPhone" is off: the one-shot offload has the say, and tells the
        // user when the Mac could not take it.
        guard !handle.fallsBackToDevice else { return nil }
        return await offerRecordingToPairedMac(samples, compute: compute, deadline: deadline)
    }

    // MARK: - Dictation Lifecycle

    /// - Parameters:
    ///   - autoStopAfterSilence: finish on its own after this much quiet following speech.
    ///   - giveUpIfSilentFor: stop listening if nobody speaks at all for this long. What
    ///     was captured is still transcribed: the detector may have been wrong.
    ///   - onCountdown: the seconds left before a quiet dictation finishes by itself, for
    ///     its last few seconds; `nil` when it is not about to.
    ///   - livePartials: transcribe again and again while the user talks, to show the
    ///     words so far. `false` records first and transcribes afterwards: the microphone
    ///     is captured and metered and nothing else, whichever engine is in use, and the
    ///     whole recording is read once, when the dictation is stopped: by Parakeet, or
    ///     by Apple's recognizer where Parakeet is not on this iPhone. Nothing is
    ///     streamed to a recognizer while the user talks. `onPartial` then only ever
    ///     carries the level.
    ///   - usesPairedMac: offer the finished recording to a paired Mac first, when Settings
    ///     → Compute asks for one. `false` keeps the audio on this iPhone: it is read by
    ///     Parakeet or Apple's recognizer here and goes nowhere.
    ///   - touchDownUptime: when the finger touched the key, as `ProcessInfo.systemUptime`.
    ///     What a warm microphone heard from then on is the beginning of the recording, up
    ///     to 0.85 s of it, and nothing from before then is. `nil` begins with the capture.
    ///   - onComplete: the text, the engine that read it, and the seconds of audio that
    ///     were recorded (without pauses, and without the time the reading took).
    func startDictation(
        preferredEngine: YapSpeechEngine,
        autoStopAfterSilence: TimeInterval? = nil,
        giveUpIfSilentFor: TimeInterval? = nil,
        livePartials: Bool = true,
        usesPairedMac: Bool = true,
        touchDownUptime: TimeInterval? = nil,
        onCaptureStarted: (@MainActor () -> Void)? = nil,
        onFinishing: (@MainActor () -> Void)? = nil,
        onSpeechHeard: (@MainActor () -> Void)? = nil,
        onCaptureStopped: (@MainActor () -> Void)? = nil,
        onRecorded: (@MainActor ([Float]) -> Void)? = nil,
        onTaken: (@MainActor () -> Void)? = nil,
        onCountdown: (@MainActor (Int?) -> Void)? = nil,
        onPartial: @escaping @MainActor (String, Double) -> Void,
        onComplete: @escaping @MainActor (String, YapSpeechEngine, TimeInterval) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        let taken = active?.onTaken
        discardActiveDictation()
        taken?()

        let dictation = ActiveDictation(
            engine: preferredEngine,
            onPartial: onPartial,
            onComplete: onComplete,
            onError: onError,
            onCaptureStarted: onCaptureStarted,
            onFinishing: onFinishing,
            onSpeechHeard: onSpeechHeard,
            onCaptureStopped: onCaptureStopped,
            onRecorded: onRecorded,
            onTaken: onTaken,
            onCountdown: onCountdown,
            autoStopAfterSilence: autoStopAfterSilence,
            giveUpIfSilentFor: giveUpIfSilentFor,
            livePartials: livePartials,
            usesPairedMac: usesPairedMac
        )
        active = dictation
        // Before the engine is up: a paused meeting may have the whole app's input muted.
        onDictationHoldsMicrophone?(true)
        let id = dictation.id
        // From this moment the dictation has the microphone: what is said belongs to it
        // and not to the conversation being captured. Ambient and meeting capture is
        // paused for it here, at once, and not only when the engine is up, so it stops
        // taking audio in at the same moment the meeting's clock stops.
        ambientBox.setPaused(true, reason: .dictation)
        remoteComputeResult = nil
        if usesPairedMac {
            pairedMacCompute?.prewarm()
        }
        macMissSeconds = nil
        releaseTailMs = nil
        if usesPairedMac, pairedMacCompute != nil {
            keepMacRoutesKnown(id: id)
        }

        if isRunningOnSimulator {
            isEngineHot = true
            // The scripted phrase stands in for whichever engine a real dictation would use.
            active?.engine = canUseParakeet(preferredEngine) ? .parakeetLocal : .appleOnDevice
            // The Simulator has no microphone to feed a stream from while "talking". One
            // is opened all the same, and the stand-in audio goes over it when the
            // dictation is stopped: the same chunk, finish and cancel requests, and the
            // same fallback, as on an iPhone.
            if usesPairedMac, let stream = pairedMacCompute?.openStream(.dictation) {
                dictationStream = stream
                streamFedSamples = 0
            }
            startSimulatorDemoStream(id: id)
            startLevelTimer()
            onCaptureStarted?()
            return
        }

        Task { @MainActor in
            guard await self.requestMicrophoneAccess() else {
                yapLog(.audio, "microphone.denied", ["for": "dictation"])
                self.fail(id: id, message: "Microphone access is off. Turn it on in Settings → Yap.")
                return
            }
            guard self.active?.id == id, self.active?.isStopping == false else { return }

            let useParakeet = preferredEngine == .parakeetLocal && self.parakeetStatus.isReady
            // Whether anything is recognized while the user talks is decided by
            // `livePartials` alone, not by which engine is in use.
            let captureMode = YapDictationCaptureMode.resolve(livePartials: livePartials, usesParakeet: useParakeet)
            if !useParakeet {
                guard await Self.requestSpeechAuthorization() else {
                    yapLog(.audio, "speech_recognition.denied")
                    self.fail(id: id, message: "Speech Recognition is off. Turn it on in Settings → Yap, or download Parakeet.")
                    return
                }
                guard self.active?.id == id, self.active?.isStopping == false else { return }
            }

            do {
                try await self.ensureEngineRunning()
            } catch {
                self.fail(id: id, message: "Open Yap to turn the microphone on.")
                return
            }
            // Stopped or replaced while the engine was coming up.
            guard self.active?.id == id, self.active?.isStopping == false else {
                self.releaseEngineIfIdle()
                return
            }

            // Pause may have been pressed while the microphone was coming up. The capture
            // then opens paused: it must not record a word until Resume.
            let startsPaused = self.active?.pausedAt != nil
            // Thin-Client Streaming: a paired Mac that takes streams hears the dictation
            // as it is spoken. With "Skip Eager iPhone Model Load" this iPhone's Core ML
            // speech model is then not loaded now. It is loaded the moment that Mac lets
            // go, or when the dictation ends without it.
            let stream = usesPairedMac ? self.pairedMacCompute?.openStream(.dictation) : nil
            let loadsLocalModelNow = !(stream?.skipsEagerLocalModelLoad ?? false)
            let generation: Int
            switch captureMode {
            case .liveParakeet, .bufferedParakeet:
                self.active?.engine = .parakeetLocal
                generation = self.box.begin(mode: .parakeet, paused: startsPaused, touchDownUptime: touchDownUptime)
                if loadsLocalModelNow {
                    self.startLocalRecognition(id: id, captureMode: captureMode)
                }
            case .bufferedSystem:
                // The same for Apple's recognizer: the audio is only recorded, and read
                // from the buffer once the dictation is stopped. No recognition request
                // is open while the user talks.
                self.active?.engine = .appleOnDevice
                guard YapUtteranceRecognizer.canReadDictation else {
                    yapLog(.audio, "speech_recognition.unavailable")
                    self.fail(id: id, message: "On-device speech recognition isn't available right now.")
                    return
                }
                generation = self.box.begin(mode: .appleBuffered, paused: startsPaused, touchDownUptime: touchDownUptime)
            case .liveSystem:
                self.active?.engine = .appleOnDevice
                guard let begun = self.startAppleRecognition(
                    id: id,
                    paused: startsPaused,
                    touchDownUptime: touchDownUptime
                ) else { return }
                generation = begun
            }
            if let stream {
                self.beginDictationStream(stream, id: id, captureMode: captureMode)
                // It was made a draft while the microphone was coming up.
                if self.active?.usesPairedMac == false { self.leaveMacOutOfDictation() }
            }
            self.startVoiceActivityLoop(generation: generation)
            self.startLevelTimer()
            yapLog(.audio, "capture.started", [
                "engine": useParakeet ? "parakeet" : "apple",
                "live_partials": livePartials,
                "to_mac": stream != nil,
                "local_model": loadsLocalModelNow,
                "streams": captureMode.streamsLiveRecognition,
                "paused": startsPaused,
                "recovered_ms": self.box.recoveredSampleCount * 1000 / Int(YapCaptureBox.sampleRate),
                "app_state": Self.appStateDescription,
                "route": Self.routeDescription,
                "vad": YapVoiceActivityModel.isCached
            ])
            onCaptureStarted?()
        }
    }

    /// Finishes the current dictation; the text arrives through its `onComplete`.
    ///
    /// Whatever the reason, the audio captured so far goes to the recognizer. Only
    /// `cancelDictation()` throws it away.
    ///
    /// Ended by the user in the middle of a word, the microphone stays open until the word
    /// is over: 120 ms of quiet, and never more than 300 ms (`YapReleaseTailPolicy`). After
    /// a pause there is nothing to wait for and it closes at once.
    func stopDictation(reason: YapCaptureStopReason = .user) {
        // Before anything else: whatever holds this thread up from here on, no more than
        // 300 ms of audio is added. Nothing happens when there is no dictation.
        let releasedAt = box.release()
        guard let dictation = active, !dictation.isStopping else { return }
        active?.isStopping = true
        let id = dictation.id
        stopLevelTimer()
        // Nothing may still be decoding live words when the final transcription starts.
        partialTask?.cancel()
        partialTask = nil
        vadTask?.cancel()
        vadTask = nil

        let snapshot = box.snapshot()
        yapLog(.audio, "capture.stop_requested", [
            "reason": reason.rawValue,
            "ms": Int(Date().timeIntervalSince(dictation.startedAt) * 1000),
            "heard_speech": snapshot.heardSpeech,
            "audio_ms": Int(snapshot.elapsed * 1000),
            "app_state": Self.appStateDescription
        ])
        if dictation.countdown != nil {
            active?.countdown = nil
            dictation.onCountdown?(nil)
        }
        dictation.onFinishing?()

        if isRunningOnSimulator {
            demoTask?.cancel()
            demoTask = nil
            dictation.onCaptureStopped?()
            // No samples to count here: the time from the start to now, without the pauses.
            active?.recordedSeconds = YapDictationDuration.recorded(
                startedAt: dictation.startedAt,
                stoppedAt: Date(),
                pausedTotal: dictation.pausedTotal,
                pausedAt: dictation.pausedAt
            )
            dictation.onRecorded?(Self.simulatorSamples(since: dictation.startedAt))
            // The Simulator has no microphone: a quiet stand-in goes to the Mac instead.
            offerToPairedMac(id: id, samples: Self.simulatorSamples(since: dictation.startedAt)) {
                OnDeviceReading(text: dictation.simulatedRaw ?? dictation.latestText, engine: dictation.engine)
            }
            return
        }

        // The box decides when it is over, and shuts the recording itself. What waits here
        // for the main actor is only the reading of it.
        let over = YapOneAnswer<Void>()
        guard reason == .user, box.holdOpenForLastWord(onOver: { over.give(()) }) else {
            finishCapture(id: id)
            return
        }
        Task { @MainActor in
            await over.wait()
            // Cancelled, or replaced by another dictation.
            guard self.active?.id == id else { return }
            let tail = Int((YapAudioTapQueue.now() - releasedAt) * 1000)
            self.releaseTailMs = tail
            yapLog(.audio, "capture.release_tail", ["ms": tail])
            self.finishCapture(id: id)
        }
    }

    /// Closes the recording of a dictation that has been stopped, and has it read.
    private func finishCapture(id: UUID) {
        guard let dictation = active, dictation.id == id else { return }
        let mode = box.currentMode
        let samples = box.end()
        dictation.onCaptureStopped?()
        dictation.onRecorded?(samples)
        // What was recorded is what is in the buffer: nothing is added to it while the
        // dictation is paused, and the reading that follows takes no part in it.
        active?.recordedSeconds = YapDictationDuration.recorded(
            capturedSamples: samples.count,
            sampleRate: YapCaptureBox.sampleRate
        )
        // A paired Mac gets the audio first. Without one that takes it, this iPhone goes on
        // exactly as it always has.
        offerToPairedMac(id: id, samples: mode == .idle ? [] : samples) {
            await self.readOnDevice(id: id, mode: mode, samples: samples, dictation: dictation)
        }
    }

    /// The on-device end of a dictation: Parakeet or Apple's recognizer, on this iPhone. `nil`
    /// when the dictation is not there any more.
    private func readOnDevice(
        id: UUID, mode: YapCaptureBox.Mode, samples: [Float], dictation: ActiveDictation
    ) async -> OnDeviceReading? {
        switch mode {
        case .apple:
            recognitionRequest?.endAudio()
            return await readAppleRecognition(id: id, samples: samples)
        case .appleBuffered:
            guard samples.count >= 1_600 else { return OnDeviceReading(text: "", engine: .appleOnDevice) }
            // Record first is the Dynamic Island's dictation: nobody is watching Yap.
            let recordsFirst = !dictation.livePartials
            let text = await transcribeBufferWithSystem(samples, isIsland: recordsFirst)
            return OnDeviceReading(text: text, engine: .appleOnDevice, path: .system)
        case .parakeet:
            guard samples.count >= 1_600 else { return OnDeviceReading(text: "", engine: .parakeetLocal) }
            let result = await transcribeWithParakeet(
                samples, liveTranscript: dictation.latestText, allowsSystem: true)
            return OnDeviceReading(text: result.text, engine: result.engine, path: result.path)
        case .idle:
            // Stopped before capture began (still waiting on a permission prompt).
            return OnDeviceReading(text: "", engine: dictation.engine)
        }
    }

    /// Pauses the dictation, or carries on with it. While it is paused nothing is added to
    /// the recording and the silence safety net stands still; the session, the engine and
    /// everything recorded so far stay as they are, so Resume appends to the same
    /// recording and stopping transcribes all of it together.
    ///
    /// The engine is left running on purpose. One that was stopped could not be started
    /// again from the Lock Screen: iOS refuses to start recording from the background.
    ///
    /// Returns whether anything changed.
    @discardableResult
    func setDictationPaused(_ paused: Bool) -> Bool {
        guard let dictation = active, !dictation.isStopping, (dictation.pausedAt != nil) != paused else {
            return false
        }
        let now = Date()
        if paused {
            active?.pausedAt = now
            if dictation.countdown != nil {
                active?.countdown = nil
                dictation.onCountdown?(nil)
            }
        } else {
            active?.pausedTotal += now.timeIntervalSince(dictation.pausedAt ?? now)
            active?.pausedAt = nil
        }
        box.setPaused(paused)
        yapLog(.audio, paused ? "capture.paused" : "capture.resumed", [
            "audio_ms": Int(box.snapshot().elapsed * 1000),
            "app_state": Self.appStateDescription
        ])
        dictation.onPartial(dictation.livePartials ? dictation.latestText : "", 0)
        return true
    }

    /// What was recorded so far of the dictation that is about to be cancelled, for as long as Undo
    /// may ask for it. It is in memory and nowhere else, and nobody has read all of it yet. `nil`
    /// when nothing was recorded, or it is being read already.
    func recordingToKeep() -> YapCancelledRecording? {
        guard let dictation = active, !dictation.isStopping else { return nil }
        if isRunningOnSimulator {
            return YapCancelledRecording(
                samples: [], usesParakeet: false, liveTranscript: dictation.latestText, scripted: dictation.simulatedRaw,
                seconds: Date().timeIntervalSince(dictation.startedAt))
        }
        let samples = box.samples(from: 0)
        guard samples.count >= 1_600 else { return nil }
        return YapCancelledRecording(
            samples: samples, usesParakeet: box.currentMode == .parakeet, liveTranscript: dictation.latestText, scripted: nil,
            seconds: Double(samples.count) / YapCaptureBox.sampleRate)
    }

    /// Reads a cancelled dictation after all. On this iPhone, whatever Settings → Compute says: what
    /// was thrown away once is not sent anywhere.
    func read(_ recording: YapCancelledRecording) async -> String {
        if let scripted = recording.scripted { return scripted }
        guard recording.usesParakeet else {
            let text = await transcribeBufferWithSystem(recording.samples, isIsland: false)
            return text.isEmpty ? recording.liveTranscript : text
        }
        return await transcribeWithParakeet(
            recording.samples, liveTranscript: recording.liveTranscript, allowsSystem: true).text
    }

    /// The dictation is for a note from here on, and what is said into one stays on this iPhone. A
    /// Mac that was hearing it is told to drop what it has.
    func keepDictationOnThisIPhone() {
        guard let dictation = active, !dictation.isStopping, dictation.usesPairedMac else { return }
        active?.usesPairedMac = false
        leaveMacOutOfDictation()
    }

    private func leaveMacOutOfDictation() {
        guard let dictation = active, let handle = dictationStream else { return }
        dropDictationStream()
        yapLog(.audio, "stream.dictation_dropped", ["why": "note", "loads_model": handle.skipsEagerLocalModelLoad])
        // The speech model here was left unloaded for that Mac.
        guard handle.skipsEagerLocalModelLoad, box.currentMode == .parakeet else { return }
        startLocalRecognition(id: dictation.id, captureMode: dictation.livePartials ? .liveParakeet : .bufferedParakeet)
    }

    /// Stops listening and throws the audio away. No callback fires.
    func cancelDictation() {
        if let dictation = active {
            yapLog(.audio, "capture.stop_requested", [
                "reason": YapCaptureStopReason.cancel.rawValue,
                "ms": Int(Date().timeIntervalSince(dictation.startedAt) * 1000)
            ])
        }
        discardActiveDictation()
        releaseEngineIfIdle()
    }

    private func discardActiveDictation() {
        stopLevelTimer()
        partialTask?.cancel()
        partialTask = nil
        // Thrown away, or replaced by another dictation: the Mac drops what it holds.
        dropDictationStream()
        // And whoever is reading it stops.
        readingTask?.cancel()
        readingTask = nil
        macRouteTask?.cancel()
        macRouteTask = nil
        vadTask?.cancel()
        vadTask = nil
        demoTask?.cancel()
        demoTask = nil
        box.end()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        active = nil
        onDictationHoldsMicrophone?(false)
        // The microphone is the conversation's again.
        ambientBox.setPaused(false, reason: .dictation)
    }

    private func complete(
        id: UUID,
        text: String,
        engine: YapSpeechEngine,
        path: YapTranscriptionPath? = nil
    ) {
        guard let dictation = active, dictation.id == id else { return }
        discardActiveDictation()
        releaseEngineIfIdle()
        // How long and whether anything was heard. Never the words.
        yapLog(.audio, "capture.finished", [
            "engine": engine == .parakeetLocal ? "parakeet" : "apple",
            "path": path?.rawValue,
            "processor": remoteComputeResult == nil ? "iphone" : "mac",
            "ms": Int(Date().timeIntervalSince(dictation.startedAt) * 1000),
            "empty": text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ])
        let recorded = dictation.recordedSeconds ?? YapDictationDuration.recorded(
            startedAt: dictation.startedAt,
            stoppedAt: Date(),
            pausedTotal: dictation.pausedTotal,
            pausedAt: dictation.pausedAt
        )
        dictation.onComplete(text.trimmingCharacters(in: .whitespacesAndNewlines), engine, recorded)
    }

    private func fail(id: UUID, message: String) {
        guard let dictation = active, dictation.id == id else { return }
        discardActiveDictation()
        releaseEngineIfIdle()
        dictation.onError(message)
    }

    // MARK: - Final Transcription

    /// Whether an earlier background run on the Neural Engine failed to come back. iOS
    /// suspends Neural Engine work for an app in the background that does not hold the
    /// background inference entitlement; the CPU carries on. Remembered for a week per
    /// iOS version, then tried again: an update may have changed it.
    private static var neuralEngineStallsInBackground: Bool {
        get {
            let stamp = UserDefaults.standard.double(forKey: stallKey)
            return stamp > 0 && Date().timeIntervalSince1970 - stamp < 7 * 24 * 3600
        }
        set {
            if newValue {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: stallKey)
            } else {
                UserDefaults.standard.removeObject(forKey: stallKey)
            }
        }
    }

    private static var stallKey: String {
        "yap.parakeet.aneBackgroundStall.\(UIDevice.current.systemVersion)"
    }

    /// The Neural Engine answered in the background not long ago, so a dictation that
    /// only records does not have to ask again. Remembered for a day per iOS version.
    private static var neuralEngineAnswersInBackground: Bool {
        get {
            let stamp = UserDefaults.standard.double(forKey: answersKey)
            return stamp > 0 && Date().timeIntervalSince1970 - stamp < 24 * 3600
        }
        set {
            if newValue {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: answersKey)
            } else {
                UserDefaults.standard.removeObject(forKey: answersKey)
            }
        }
    }

    private static var answersKey: String {
        "yap.parakeet.aneBackgroundAnswers.\(UIDevice.current.systemVersion)"
    }

    /// There is room to load Parakeet a second time, or it already is.
    private func canUseCPUFallback() async -> Bool {
        if await parakeetEngine.isLoaded(.cpu) { return true }
        guard await parakeetEngine.isModelCached() else { return false }
        return UInt64(os_proc_available_memory()) >= Self.cpuFallbackHeadroom
    }

    /// Starts loading the CPU copy while the user is still talking, when experience says
    /// it will be needed: Yap is in the background and the Neural Engine stalls there.
    private func prepareCPUFallbackIfLikelyNeeded() {
        guard isInBackground, Self.neuralEngineStallsInBackground else { return }
        Task { @MainActor in
            guard await self.canUseCPUFallback(), !(await self.parakeetEngine.isLoaded(.cpu)) else { return }
            let startedAt = CFAbsoluteTimeGetCurrent()
            do {
                try await self.parakeetEngine.prepare(.cpu)
                yapLog(.audio, "parakeet.cpu_ready", ["ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)])
            } catch {
                yapLog(.audio, "parakeet.cpu_failed", ["code": YapDiagnosticLog.code(for: error)])
            }
        }
    }

    /// Lets go of the CPU copy once nothing has needed it for a while.
    private func scheduleCPUFallbackRelease() {
        cpuFallbackRelease?.cancel()
        cpuFallbackRelease = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.cpuFallbackIdleTime))
            guard !Task.isCancelled, let self, self.active == nil, !self.isAmbientCapturing else { return }
            guard await self.parakeetEngine.isLoaded(.cpu) else { return }
            await self.parakeetEngine.unload(.cpu)
            yapLog(.audio, "parakeet.cpu_released", ["why": "idle"])
        }
    }

    /// The Neural Engine did not answer in time. In the background that is remembered, so
    /// the next dictation there goes to the CPU without waiting; its managers are replaced
    /// either way, because the one that is stuck stays stuck.
    private func neuralEngineTimedOut(inBackground: Bool, during what: String) async {
        yapLog(.audio, "parakeet.ane_timeout", ["background": inBackground, "during": what])
        if inBackground {
            Self.neuralEngineStallsInBackground = true
            Self.neuralEngineAnswersInBackground = false
        }
        await parakeetEngine.replaceManagers(.neuralEngine)
    }

    /// Turns captured audio into text with Parakeet, never waiting indefinitely.
    ///
    /// The recognizers are tried in the order `YapTranscriptionPlan` gives, each against a
    /// deadline: the Neural Engine, then the CPU, then Apple's recognizer on the same
    /// audio, and last the live transcript. A recognizer that answers, even with nothing,
    /// settles it; one that fails, cannot be loaded or runs out of time hands on to the
    /// next (`YapTranscriptionChain`), so a model that is not there yet can never turn a
    /// dictation into "nothing heard".
    /// What the owner of this iPhone said at a table: read by their own Mac when they use one for that, and here
    /// otherwise.
    func readAtTable(_ samples: [Float], preferred: YapSpeechEngine) async -> String? {
        // Not while it is being found out whose beacon is near.
        await ambientWindow.settled()
        let seconds = Double(samples.count) / YapCaptureBox.sampleRate
        if case .words(let words) = await transcribeOnPairedMac(YapUtterance(samples: samples, speechDuration: seconds), isMeeting: true) {
            return words
        }
        return await readNote(samples, preferred: preferred)?.text
    }

    /// A voice note that somebody sent, read on this iPhone and nowhere else. Nil when nothing was made out.
    func readNote(_ samples: [Float], preferred: YapSpeechEngine) async -> (text: String, engine: YapSpeechEngine)? {
        guard samples.count >= 1_600 else { return nil }
        if canUseParakeet(preferred) {
            let read = await transcribeWithParakeet(samples, liveTranscript: "", allowsSystem: true)
            return read.text.isEmpty ? nil : (read.text, read.engine)
        }
        guard await Self.requestSpeechAuthorization() else { return nil }
        let text = await transcribeBufferWithSystem(samples, isIsland: false)
        return text.isEmpty ? nil : (text, .appleOnDevice)
    }

    private func transcribeWithParakeet(
        _ samples: [Float],
        liveTranscript: String,
        allowsSystem: Bool
    ) async -> (text: String, path: YapTranscriptionPath, engine: YapSpeechEngine) {
        let audioSeconds = Double(samples.count) / YapCaptureBox.sampleRate
        let inBackground = isInBackground
        let paths = YapTranscriptionPlan.paths(
            inBackground: inBackground,
            neuralEngineStallsInBackground: Self.neuralEngineStallsInBackground,
            cpuAvailable: await canUseCPUFallback()
        )
        let result = await YapTranscriptionChain.run(paths: paths, liveTranscript: liveTranscript) { path in
            let startedAt = CFAbsoluteTimeGetCurrent()
            let attempt = await self.attemptTranscription(
                path,
                samples: samples,
                audioSeconds: audioSeconds,
                inBackground: inBackground,
                allowsSystem: allowsSystem
            )
            if attempt != .skipped {
                // Which recognizer answered and how fast. Never what it heard.
                yapLog(.audio, "transcribe.path", [
                    "path": path.rawValue,
                    "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000),
                    "audio_ms": Int(audioSeconds * 1000),
                    "answered": attempt.answer != nil,
                    "timed_out": attempt == .timedOut,
                    "background": inBackground
                ])
            }
            return attempt
        }
        if result.path == .liveTranscript {
            yapLog(.audio, "transcribe.path", [
                "path": YapTranscriptionPath.liveTranscript.rawValue,
                "audio_ms": Int(audioSeconds * 1000),
                "empty": result.text.isEmpty,
                "background": inBackground
            ])
        }
        return (result.text, result.path, result.path == .system ? .appleOnDevice : .parakeetLocal)
    }

    /// One recognizer's go at the audio.
    private func attemptTranscription(
        _ path: YapTranscriptionPath,
        samples: [Float],
        audioSeconds: TimeInterval,
        inBackground: Bool,
        allowsSystem: Bool
    ) async -> YapTranscriptionAttempt {
        let engine = parakeetEngine
        // The Mac was first, or the dictation was thrown away. Nothing more is begun.
        guard !Task.isCancelled else { return .skipped }
        switch path {
        case .neuralEngine:
            // The model first. A dictation can be stopped while it is still loading
            // (the first one after a launch); the load is waited for, with a limit of
            // its own, and only then is the recognizer put on the clock. A load that
            // takes too long is not a Neural Engine that has stalled.
            switch await awaitParakeet(.neuralEngine, inBackground: inBackground) {
            case .ready:
                break
            case .failed:
                return .failed
            case .timedOut:
                return .timedOut
            }
            let deadline = YapTranscriptionPlan.neuralEngineDeadline(
                audioSeconds: audioSeconds,
                inBackground: inBackground
            )
            let result = await yapWithDeadline(deadline) {
                try? await engine.transcribe(samples: samples, units: .neuralEngine, purpose: .final)
            }
            guard let result else {
                // Called off is not stalled: that would keep the next dictations off it.
                guard !Task.isCancelled else { return .skipped }
                await neuralEngineTimedOut(inBackground: isInBackground, during: "final")
                return .timedOut
            }
            // It threw: the model could not be used. That is a failure, not silence.
            return result.map(YapTranscriptionAttempt.answered) ?? .failed
        case .cpu:
            let result = await yapWithDeadline(YapTranscriptionPlan.cpuDeadline(audioSeconds: audioSeconds)) {
                try? await engine.transcribe(samples: samples, units: .cpu, purpose: .final)
            }
            scheduleCPUFallbackRelease()
            guard let result else {
                guard !Task.isCancelled else { return .skipped }
                await engine.replaceManagers(.cpu)
                return .timedOut
            }
            return result.map(YapTranscriptionAttempt.answered) ?? .failed
        case .system:
            guard allowsSystem else { return .skipped }
            let utterance = YapUtterance(samples: samples, sampleRate: YapCaptureBox.sampleRate)
            let deadline = YapTranscriptionPlan.systemDeadline(audioSeconds: audioSeconds)
            let result = await yapWithDeadline(deadline) {
                await YapUtteranceRecognizer.transcribe(utterance, timeout: deadline, prefersModern: true)
            }
            guard let result else { return .timedOut }
            return result.map(YapTranscriptionAttempt.answered) ?? .failed
        case .liveTranscript:
            return .skipped
        }
    }

    private enum ModelReadiness {
        case ready
        case failed
        case timedOut
    }

    /// Waits for Parakeet to be loaded, for at most as long as a stopped dictation can
    /// afford. The load itself is not stopped when the wait runs out: it finishes, and
    /// the next dictation finds the model there.
    private func awaitParakeet(_ units: ParakeetLocalEngine.Units, inBackground: Bool) async -> ModelReadiness {
        let engine = parakeetEngine
        if await engine.isLoaded(units) {
            return .ready
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let loaded = await yapWithDeadline(YapTranscriptionPlan.modelLoadDeadline(inBackground: inBackground)) {
            (try? await engine.prepare(units)) != nil
        }
        yapLog(.audio, "parakeet.load_awaited", [
            "units": units.rawValue,
            "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000),
            "loaded": loaded == true,
            "timed_out": loaded == nil,
            "background": inBackground
        ])
        switch loaded {
        case true?: return .ready
        case false?: return .failed
        case nil: return .timedOut
        }
    }

    /// Apple's recognizer reads a whole recording, once the dictation has been stopped.
    ///
    /// This is how a dictation that only records is transcribed on an iPhone without
    /// Parakeet. Nothing was streamed to a recognizer while the user was talking: the
    /// audio was buffered like any other, and is handed over here in one piece, to the
    /// newer dictation model where iOS has it and to the classic recognizer otherwise.
    ///
    /// - Parameter isIsland: the dictation is running in the Dynamic Island. It is being
    ///   finished inside an App Intent, which iOS only keeps awake for so long, so the
    ///   reading gets the short limit there, as it does whenever Yap is not on screen.
    private func transcribeBufferWithSystem(_ samples: [Float], isIsland: Bool) async -> String {
        let audioSeconds = Double(samples.count) / YapCaptureBox.sampleRate
        let utterance = YapUtterance(samples: samples, sampleRate: YapCaptureBox.sampleRate)
        let inBackground = isIsland || isInBackground
        let deadline = YapTranscriptionPlan.bufferedSystemDeadline(
            audioSeconds: audioSeconds,
            inBackground: inBackground
        )
        let startedAt = CFAbsoluteTimeGetCurrent()
        let reading = await yapWithDeadline(deadline) {
            await YapUtteranceRecognizer.transcribe(
                utterance,
                timeout: deadline,
                prefersModern: true,
                requiresOnDevice: false
            )
        }
        let text = (reading ?? nil) ?? ""
        yapLog(.audio, "transcribe.path", [
            "path": "system_buffered",
            "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000),
            "audio_ms": Int(audioSeconds * 1000),
            "answered": !text.isEmpty,
            "timed_out": reading == nil,
            "deadline_ms": Int(deadline * 1000),
            "island": isIsland,
            "background": isInBackground
        ])
        return text
    }

    /// Apple's recognizer has been told the audio is over. Its final answer is used when
    /// it comes; on iOS 26 and later the buffered audio is also read by the newer
    /// on-device dictation model, seeded with the user's vocabulary, and that answer is
    /// preferred when it is there in time. If neither has anything, nothing was said.
    private func readAppleRecognition(id: UUID, samples: [Float]) async -> OnDeviceReading? {
        let audioSeconds = Double(samples.count) / YapCaptureBox.sampleRate
        let utterance = YapUtterance(samples: samples, sampleRate: YapCaptureBox.sampleRate)
        let hasAudio = samples.count >= 1_600

        // Both read the same audio at once. Neither is waited for longer than it takes.
        async let modern = Self.modernReading(of: utterance, hasAudio: hasAudio)

        // The classic recognizer normally answers with a final result well inside this. Once this
        // is called off there is nothing to wait for, and a sleep does not wait either.
        let waitUntil = Date().addingTimeInterval(1.5)
        while !Task.isCancelled, Date() < waitUntil, let current = active, current.id == id, !current.recognizerFinished {
            try? await Task.sleep(for: .milliseconds(40))
        }
        let modernText = await modern
        guard !Task.isCancelled, let current = active, current.id == id else { return nil }

        let heard = current.latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        // A recognizer that stopped during a pause only heard what came before it.
        let classic = current.recognizerEndedEarly ? "" : heard
        if let chosen = YapUtteranceRecognizer.preferred(modern: modernText, classic: classic) {
            yapLog(.audio, "transcribe.path", [
                "path": chosen.isModern ? "speech_analyzer" : "sf_speech",
                "audio_ms": Int(audioSeconds * 1000)
            ])
            return OnDeviceReading(text: chosen.text, engine: .appleOnDevice, path: .system)
        }

        // Nothing from either. The audio is still here: one more, unhurried, reading
        // before this is called silence.
        var text = ""
        if hasAudio {
            let deadline = YapTranscriptionPlan.systemDeadline(audioSeconds: audioSeconds)
            let reading = await yapWithDeadline(deadline) {
                await YapUtteranceRecognizer.transcribe(utterance, timeout: deadline, prefersModern: true)
            }
            text = (reading ?? nil) ?? ""
            guard active?.id == id else { return nil }
        }
        if text.isEmpty {
            // Part of a dictation is better than none of it.
            text = heard
        }
        return OnDeviceReading(text: text, engine: .appleOnDevice, path: .system)
    }

    /// The newer dictation model's reading of the audio, if it has one soon enough to be
    /// worth waiting for.
    private nonisolated static func modernReading(of utterance: YapUtterance, hasAudio: Bool) async -> String? {
        guard hasAudio else { return nil }
        let deadline = min(2.5, YapTranscriptionPlan.systemDeadline(audioSeconds: utterance.duration))
        let reading = await yapWithDeadline(deadline) {
            await YapUtteranceRecognizer.transcribeModern(utterance)
        }
        return reading ?? nil
    }

    // MARK: - Level Updates, Silence Detection

    private func startLevelTimer() {
        stopLevelTimer()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.levelTick()
            }
        }
    }

    private func stopLevelTimer() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    private func levelTick() {
        guard let dictation = active, !dictation.isStopping else { return }

        if let pausedAt = dictation.pausedAt {
            // Nothing is being recorded, so nothing is measured and nothing counts down.
            // A dictation forgotten in a pause is finished with what it has.
            if Date().timeIntervalSince(pausedAt) >= YapIslandDictationTiming.pauseLimit {
                stopDictation(reason: .pausedTooLong)
            }
            return
        }
        // A dictation that only records reports its level and never any words.
        let text = dictation.livePartials ? dictation.latestText : ""

        if isRunningOnSimulator {
            // The scripted level, made to move like a voice so the waveform has a shape.
            active?.levelTicks += 1
            let phase = Double(dictation.levelTicks)
            // Slow enough that neighboring bars differ: words, and the gaps between them.
            let wobble = 0.12 + 0.88 * abs(sin(phase * 0.21) * sin(phase * 0.057 + 1))
            dictation.onPartial(text, dictation.simulatedLevel * wobble)
            return
        }

        let snapshot = box.snapshot()
        dictation.onPartial(text, snapshot.level)
        if snapshot.heardSpeech, !dictation.hasReportedSpeech {
            active?.hasReportedSpeech = true
            dictation.onSpeechHeard?()
        }

        let countdown = YapIslandDictationTiming.countdown(
            heardSpeech: snapshot.heardSpeech,
            silence: snapshot.silence,
            autoStopAfterSilence: dictation.autoStopAfterSilence
        )
        if countdown != dictation.countdown {
            active?.countdown = countdown
            dictation.onCountdown?(countdown)
        }

        // Quiet is measured in audio that actually arrived, so a route change that pauses
        // the microphone for a moment is not counted as silence.
        let reason = YapCaptureStopLogic.reason(
            elapsed: snapshot.elapsed,
            heardSpeech: snapshot.heardSpeech,
            silence: snapshot.silence,
            autoStopAfterSilence: dictation.autoStopAfterSilence,
            giveUpIfSilentFor: dictation.giveUpIfSilentFor,
            maximumDuration: Self.maximumDuration
        )
        if let reason {
            stopDictation(reason: reason)
        } else if Date().timeIntervalSince(dictation.startedAt) - dictation.pausedTotal >= Self.maximumDuration {
            stopDictation(reason: .maxDuration)
        }
    }

    // MARK: - Voice Activity

    /// Scores the capture with the voice activity model, 256 ms at a time, off the audio
    /// thread. Until the model is loaded (and if it never is) the capture box goes by
    /// levels instead.
    private func startVoiceActivityLoop(generation: Int) {
        vadTask?.cancel()
        let box = self.box
        let model = voiceActivity
        vadTask = Task.detached(priority: .userInitiated) {
            guard await model.prepare(allowDownload: false), var state = await model.makeState() else { return }
            // From here on: audio that came in before the model was ready was already
            // judged by level. Never from the very start, though: the start haptic lands
            // in the first quarter second, and no chunk the model scores may contain it.
            // What was recovered from before the capture comes ahead of that.
            let masked = box.recoveredSampleCount + Int(YapSpeechActivityTracker.startMask * YapCaptureBox.sampleRate)
            var cursor = max(box.sampleCount, masked)
            box.setUsesModel(true, generation: generation)
            while !Task.isCancelled, box.isCurrent(generation) {
                guard let chunk = box.chunk(from: cursor, count: VadManager.chunkSize, generation: generation) else {
                    try? await Task.sleep(for: .milliseconds(60))
                    continue
                }
                guard let scored = await model.score(chunk, state: state) else {
                    // The model failed mid-capture: levels take over again.
                    box.setUsesModel(false, generation: generation)
                    return
                }
                cursor += chunk.count
                state = scored.state
                box.ingest(vadProbability: scored.probability, endSample: cursor, generation: generation)
            }
        }
    }

    // MARK: - Simulator Harness

    /// The Simulator has no usable microphone, so dictation there replays a scripted phrase
    /// word group by word group. A session with silence auto-stop ends on its own, like the
    /// real thing, counting down its last seconds; any other session keeps "listening"
    /// until it is stopped.
    private func startSimulatorDemoStream(id: UUID) {
        let phrase = simulatorPhrases[demoCounter % simulatorPhrases.count]
        demoCounter += 1
        active?.simulatedRaw = phrase.raw

        demoTask = Task { @MainActor [weak self] in
            let levels: [Double] = [0.42, 0.78, 0.64, 0.88]
            for (index, partial) in phrase.partials.enumerated() {
                try? await Task.sleep(for: .milliseconds(index == 0 ? 350 : 550))
                guard !Task.isCancelled, let self, self.active?.id == id else { return }
                self.active?.latestText = partial
                self.active?.simulatedLevel = levels[index % levels.count]
            }
            guard let self, self.active?.id == id else { return }
            guard let silence = self.active?.autoStopAfterSilence else {
                // Held open until Done: the voice carries on, so the waveform keeps moving.
                var index = phrase.partials.count
                while !Task.isCancelled, self.active?.id == id {
                    self.active?.simulatedLevel = levels[index % levels.count]
                    index += 1
                    try? await Task.sleep(for: .milliseconds(700))
                }
                return
            }
            self.active?.simulatedLevel = 0.08
            // The quiet is counted in short steps, and the dictation is looked at again
            // after each one. A pause that began during the wait stops the count there
            // and then (the last second used to run out regardless and finish a paused
            // dictation), and carrying on starts it from the beginning, as it does on a
            // real microphone.
            var quiet = YapSimulatedSilence(limit: silence)
            let tick = 0.2
            while true {
                try? await Task.sleep(for: .milliseconds(Int(tick * 1000)))
                guard !Task.isCancelled, let current = self.active, current.id == id, !current.isStopping else { return }
                switch quiet.advance(by: tick, isPaused: current.pausedAt != nil) {
                case .waiting(let countdown):
                    if countdown != current.countdown {
                        self.active?.countdown = countdown
                        current.onCountdown?(countdown)
                    }
                case .finished:
                    self.stopDictation(reason: .silence)
                    return
                }
            }
        }
    }

    // MARK: - Parakeet Live Partials

    /// One live transcription of `samples`, or `nil` when there is none this time.
    ///
    /// In the background the first Neural Engine run is also a test: if it does not come
    /// back, the Neural Engine is suspended there, and the live words and the final
    /// transcription both move to the CPU before the user has finished talking.
    private func partialText(_ samples: [Float]) async -> String? {
        let engine = parakeetEngine
        let inBackground = isInBackground
        if inBackground, Self.neuralEngineStallsInBackground {
            guard await engine.isLoaded(.cpu) else {
                // Still loading (or no room for it): no live words, the final still works.
                prepareCPUFallbackIfLikelyNeeded()
                return nil
            }
            return try? await engine.transcribe(samples: samples, units: .cpu, purpose: .partial)
        }
        guard inBackground else {
            return try? await engine.transcribe(samples: samples, units: .neuralEngine, purpose: .partial)
        }
        // Loading is not what is being timed.
        guard (try? await engine.prepare(.neuralEngine)) != nil else { return nil }
        let result = await yapWithDeadline(YapTranscriptionPlan.backgroundCanaryDeadline) {
            try? await engine.transcribe(samples: samples, units: .neuralEngine, purpose: .partial)
        }
        if let result {
            return result
        }
        // It only counts as a stall if Yap was in the background the whole time, and the
        // wait was not simply called off because the dictation was stopped.
        if isInBackground, !Task.isCancelled {
            await neuralEngineTimedOut(inBackground: true, during: "partial")
            prepareCPUFallbackIfLikelyNeeded()
        }
        return nil
    }

    /// For a dictation that only records: gets Parakeet ready while the user talks, so
    /// the one transcription at the end starts at once.
    ///
    /// With live words, the first of them did this as a side effect. Without them nothing
    /// would touch the model until the dictation was stopped, and loading it would then
    /// count against the transcription's deadline, with the user watching.
    ///
    /// Nothing is decoded for its words. In the background there is one short run, at
    /// most once a day, to learn whether the Neural Engine answers there at all: where iOS
    /// suspends it, the final transcription would otherwise be the one to find out, by
    /// waiting out its deadline. If it does not come back, the CPU copy is loaded in time
    /// and the final goes straight to it.
    private func startRecordFirstWarmUp(id: UUID) {
        partialTask?.cancel()
        // Known to stall here: the CPU copy is being loaded instead, and nothing is asked
        // of the Neural Engine.
        guard !(isInBackground && Self.neuralEngineStallsInBackground) else { return }
        let engine = parakeetEngine
        partialTask = Task { @MainActor [weak self] in
            let startedAt = CFAbsoluteTimeGetCurrent()
            guard (try? await engine.prepare(.neuralEngine)) != nil else { return }
            yapLog(.audio, "parakeet.warm", ["ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)])

            // About a second of audio is enough to run the model once.
            while !Task.isCancelled {
                guard let self, self.active?.id == id, self.active?.isStopping == false else { return }
                guard self.isInBackground, !Self.neuralEngineAnswersInBackground else { return }
                guard self.box.sampleCount >= 16_000 else {
                    try? await Task.sleep(for: .milliseconds(300))
                    continue
                }
                let checkStartedAt = CFAbsoluteTimeGetCurrent()
                let answered = await self.partialText(Array(self.box.samples(from: 0).prefix(24_000))) != nil
                if answered, self.isInBackground {
                    Self.neuralEngineAnswersInBackground = true
                }
                yapLog(.audio, "parakeet.background_check", [
                    "answered": answered,
                    "ms": Int((CFAbsoluteTimeGetCurrent() - checkStartedAt) * 1000)
                ])
                return
            }
        }
    }

    /// Parakeet transcribes a whole buffer at once, so live words come from transcribing
    /// the recent audio again about once a second while the dictation runs.
    ///
    /// The audio is cut at a pause every so often (`YapPartialTranscript`): what is before
    /// the cut is transcribed once and kept, and only the rest is transcribed again. So
    /// each run stays short however long the dictation gets, and the live transcript
    /// covers all of it, not just the last half minute.
    ///
    /// It runs on its own manager and stops the moment the dictation is stopped, so the
    /// final transcription never waits for it.
    private func startParakeetPartials(id: UUID) {
        partialTask?.cancel()
        partialTask = Task { @MainActor [weak self] in
            var transcript = YapPartialTranscript()
            var lastCount = 0
            var lastWordCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, let self, self.active?.id == id, self.active?.isStopping == false else { return }
                let count = self.box.sampleCount
                guard count >= 12_800, count != lastCount else { continue }
                lastCount = count

                var tail = self.box.samples(from: transcript.committedSamples)
                if let cut = YapPartialTranscript.cutOffset(tail: tail) {
                    guard let committed = await self.partialText(Array(tail[..<cut])) else { continue }
                    guard !Task.isCancelled, self.active?.id == id, self.active?.isStopping == false else { return }
                    transcript.commit(text: committed, upTo: cut)
                    tail = Array(tail[cut...])
                }
                guard let text = await self.partialText(tail) else { continue }
                guard !Task.isCancelled, self.active?.id == id, self.active?.isStopping == false else { return }
                transcript.setTail(text)

                let full = transcript.text
                guard !full.isEmpty else { continue }
                let wordCount = YapLiveActivityFormat.wordCount(full)
                if wordCount > lastWordCount {
                    // New words are the best evidence there is that somebody is talking.
                    self.box.notePartialTextGrew()
                }
                lastWordCount = wordCount
                self.active?.latestText = full
            }
        }
    }

    // MARK: - Apple On-Device Speech Recognizer

    private nonisolated static func makeRecognitionHandler(
        _ deliver: @escaping @MainActor (String?, Bool, String?) -> Void
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let message = error?.localizedDescription
            Task { @MainActor in
                deliver(transcript, isFinal, message)
            }
        }
    }

    /// Returns the capture's generation, or `nil` when the recognizer could not be started.
    private func startAppleRecognition(id: UUID, paused: Bool, touchDownUptime: TimeInterval?) -> Int? {
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            yapLog(.audio, "speech_recognition.unavailable")
            fail(id: id, message: "On-device speech recognition isn't available right now.")
            return nil
        }
        speechRecognizer = recognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Punctuated like Parakeet's output, which is what the formatting stages expect.
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        // The words the user taught Yap, so the recognizer leans toward them.
        request.contextualStrings = YapSpeechVocabulary.shared.strings
        recognitionRequest = request
        let generation = box.begin(
            mode: .apple,
            request: request,
            paused: paused,
            touchDownUptime: touchDownUptime
        )

        recognitionTask = recognizer.recognitionTask(
            with: request,
            resultHandler: Self.makeRecognitionHandler { [weak self] transcript, isFinal, errorMessage in
                guard let self, let current = self.active, current.id == id else { return }
                if let transcript {
                    if YapLiveActivityFormat.wordCount(transcript) > YapLiveActivityFormat.wordCount(current.latestText) {
                        self.box.notePartialTextGrew()
                    }
                    self.active?.latestText = transcript
                }
                guard isFinal || errorMessage != nil else { return }
                // Its last word, or it gave up ("No speech detected" and the one-minute
                // limit both land here). Either way the buffered audio is finished off
                // by `stopDictation`, which never ends on an empty answer without a
                // second reading.
                self.active?.recognizerFinished = true
                if current.pausedAt != nil, !current.isStopping {
                    // Given nothing to listen to for a while, it has called it a day. The
                    // dictation is only paused: it stays open, and keeps recording.
                    self.active?.recognizerEndedEarly = true
                    yapLog(.audio, "speech_recognition.ended_in_pause")
                    return
                }
                if !current.isStopping {
                    self.stopDictation(reason: isFinal ? .silence : .giveUp)
                }
            }
        )
        return generation
    }

    // MARK: - Read Aloud (Quick Catch-Up)

    func toggleReadAloud(text: String) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
            isSpeakingCatchUp = false
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.03
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        isSpeakingCatchUp = true
        synthesizer.speak(utterance)
        yapLog(.audio, "read_aloud.start")
    }

    /// Stops a summary that is being read out. Called when Privacy Lock is turned on.
    func stopReadAloud() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
            yapLog(.audio, "read_aloud.stop")
        }
        isSpeakingCatchUp = false
    }
}

extension YapSpeechService: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeakingCatchUp = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeakingCatchUp = false
        }
    }
}

// MARK: - Paired Mac Compute

extension YapSpeechService {
    /// Has a stopped dictation read: by a paired Mac before anything runs on this iPhone, when
    /// there is one to ask, and by `onDevice` otherwise. Completes it with what came of that.
    ///
    /// With "This iPhone Only", no Mac paired, or nothing worth sending, `onDevice` runs
    /// straight away and nothing is different. Otherwise the Macs are asked in order; the
    /// one that answers has done the recognition and the cleaning up, and the local models
    /// are not run at all. When none takes it (switched off, busy, out of reach, too
    /// slow), `onDevice` runs then, and the user never sees that a Mac was tried.
    ///
    /// All of the Macs together get one deadline, however many there are. A dictation that
    /// finishes inside an App Intent (the Action Button, the Dynamic Island) has
    /// `YapIslandDictationTiming.finishSafetyCap` for everything: there the Macs get half of it,
    /// so this iPhone's own recognizer and clean-up still fit in the rest when no Mac answers.
    ///
    /// One from Yap Keyboard gets longer the longer it is, and is not left to the Mac alone for
    /// all of that: after `YapComputeTiming.hedgeDelay` this iPhone reads it as well, and the
    /// first to have the words gives them. There is one place where the dictation is completed,
    /// and it is passed once (`YapHedgedRead`), so the other's words go nowhere.
    private func offerToPairedMac(
        id: UUID, samples: [Float], onDevice: @escaping @MainActor () async -> OnDeviceReading?
    ) {
        // A recording that stays on this iPhone is never offered, whatever Compute says.
        guard active?.usesPairedMac != false,
              let compute = pairedMacCompute, samples.count >= 1_600,
              dictationStream != nil || compute.isWanted() else {
            // Nothing worth sending: a stream that was opened for it is dropped on the Mac.
            dropDictationStream()
            onFinishStage?(.local)
            readingTask = Task { @MainActor in
                guard let reading = await onDevice(), self.active?.id == id else { return }
                self.readingTask = nil
                self.complete(id: id, text: reading.text, engine: reading.engine, path: reading.path)
            }
            return
        }
        // A paired Mac may have been hearing this dictation as it was spoken: it then gets the
        // rest and is asked for the text. Only if that fails does anything else happen.
        let handle = dictationStream
        let feeder = streamFeedTask
        feeder?.cancel()
        streamFeedTask = nil
        dictationStream = nil

        let isForKeyboard = compute.isForKeyboard()
        let deadline = YapComputeTiming.deadline(
            insideIntent: compute.finishesInsideIntent(),
            forKeyboard: isForKeyboard,
            inBackground: UIApplication.shared.applicationState != .active,
            audioSeconds: YapComputeAudio.seconds(sampleCount: samples.count)
        )
        let fallsBack = handle?.fallsBackToDevice ?? compute.fallsBackToDevice()
        let startedAt = CFAbsoluteTimeGetCurrent()
        onFinishStage?(.mac)
        readingTask = Task { @MainActor in
            // No recognizer here could read it, and these are the live words: part of what was
            // said. They do not beat a Mac that is still at all of it.
            var liveWords: OnDeviceReading?
            let first = await YapHedgedRead.run(
                hedgeAfter: isForKeyboard && fallsBack ? YapComputeTiming.hedgeDelay : nil,
                primary: { @MainActor () async -> MacReading? in
                    guard let handle else {
                        return await self.offerRecordingToPairedMac(samples, compute: compute, deadline: deadline)
                    }
                    return await self.finishDictationStream(
                        handle, feeder: feeder, samples: samples, compute: compute, deadline: deadline)
                },
                backup: { @MainActor () async -> OnDeviceReading? in
                    guard self.active?.id == id else { return nil }
                    self.macMissSeconds = CFAbsoluteTimeGetCurrent() - startedAt
                    self.onFinishStage?(.local)
                    // Nothing heard here: the Mac may still have something.
                    guard let reading = await onDevice(), reading.hasWords else { return nil }
                    guard reading.path != .liveTranscript else {
                        liveWords = reading
                        return nil
                    }
                    return reading
                }
            )
            // Cancelled or replaced while they were working: no answer is wanted.
            guard let dictation = self.active, dictation.id == id else {
                await handle?.stream.cancel()
                return
            }
            self.readingTask = nil
            yapLog(.audio, "dictation.read", [
                "processor": first.isPrimary ? "mac" : "iphone",
                "local_ran": self.macMissSeconds != nil,
                "waited_ms": self.macMissSeconds.map { Int($0 * 1000) },
                "tail_ms": self.releaseTailMs,
                "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000),
                "deadline_ms": Int(deadline * 1000)
            ])
            switch first {
            case .primary(.read(let result)):
                self.macMissSeconds = nil
                self.remoteComputeResult = result
                self.complete(id: id, text: result.rawText, engine: dictation.engine)
            case .primary(.refused(let message)):
                self.fail(id: id, message: message)
            case .backup(let reading):
                self.complete(id: id, text: reading.text, engine: reading.engine, path: reading.path)
                // The Mac may still be at it: it drops what it holds. It was only slower, so
                // nothing is held against it.
                _ = await handle?.stream.abandon(.timeout)
            case .neither:
                self.complete(
                    id: id, text: liveWords?.text ?? "", engine: liveWords?.engine ?? dictation.engine,
                    path: liveWords?.path)
            }
        }
    }

    /// Lets go of the dictation's live stream, if there is one, and has the Mac drop it.
    private func dropDictationStream() {
        streamFeedTask?.cancel()
        streamFeedTask = nil
        guard let abandoned = dictationStream else { return }
        dictationStream = nil
        Task { await abandoned.stream.cancel() }
    }

    /// The finished recording, offered to the paired Macs in one piece. `nil` when this iPhone is
    /// to read it.
    private func offerRecordingToPairedMac(
        _ samples: [Float], compute: YapPairedMacComputeHook, deadline: TimeInterval
    ) async -> MacReading? {
        guard compute.isWanted() else { return nil }
        switch await compute.run(samples, deadline) {
        case .processed(let result):
            // A Mac that heard nothing is not taken at its word, as with a stream.
            return result.rawText.contains(where: { !$0.isWhitespace }) ? .read(result) : nil
        case .runOnDevice:
            return nil
        case .unavailable(let macName):
            return .refused(
                "\(macName) couldn't take this dictation. Turn on “Fall back to this iPhone if offline” in Settings → Compute & Streaming to dictate without it."
            )
        }
    }

    /// Keeps it known where the Macs are while the user talks. What was found when the dictation
    /// began is not trusted any more by the time a long one is stopped, and finding a Mac then
    /// takes up to a second.
    private func keepMacRoutesKnown(id: UUID) {
        macRouteTask?.cancel()
        macRouteTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(YapComputeTiming.routeRefreshInterval))
                guard !Task.isCancelled, let self, self.active?.id == id, self.active?.isStopping == false else { return }
                self.pairedMacCompute?.refreshRoutes()
            }
        }
    }

    /// How long a paired Mac kept the dictation that has just completed waiting before this
    /// iPhone began to read it, once. `nil` when none was asked, or one did the work.
    func takeMacMissSeconds() -> TimeInterval? {
        defer { macMissSeconds = nil }
        return macMissSeconds
    }

    /// What a paired Mac made of the dictation that has just completed, once. `nil` when
    /// this iPhone did the work.
    func takeRemoteComputeResult() -> YapRemoteComputeResult? {
        defer { remoteComputeResult = nil }
        return remoteComputeResult
    }

    /// A quiet tone as long as the Simulator's scripted dictation ran, for the Mac to read.
    private static func simulatorSamples(since startedAt: Date) -> [Float] {
        let seconds = min(20, max(1, Date().timeIntervalSince(startedAt)))
        let count = Int(seconds * YapCaptureBox.sampleRate)
        return (0..<count).map { index in
            0.02 * Float(sin(2 * Double.pi * 220 * Double(index) / YapCaptureBox.sampleRate))
        }
    }
}
