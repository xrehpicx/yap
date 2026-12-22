import AVFoundation
import Foundation
import Speech
import YapCore

// The audio-thread half of Ambient Listening and meeting recording on a real microphone.
// Nothing here is tied to the main actor: the tap calls in from the audio thread and the
// speech recognizer answers on its own queue.

/// One utterance cut out of the microphone stream.
struct YapCapturedUtterance: Sendable {
    var utterance: YapUtterance
    /// When it began being said.
    var startedAt: Date
    /// The meeting that was being recorded when it was said; `nil` for Ambient Listening.
    /// Stamped here, as the audio comes in, and never looked up afterwards.
    var meetingId: UUID?
}

/// Receives every microphone buffer while Ambient Listening or a meeting recording is on,
/// resamples it to 16 kHz and runs it through `YapAmbientCaptureCore`: the gate that says
/// whether audio is taken in, the segmenter, and the meeting each utterance is for. Only
/// speech is kept, and only until it has been handed over, so memory stays flat for hours.
final class YapAmbientCaptureBox: @unchecked Sendable {
    /// Utterances waiting to be transcribed. If recognition ever falls this far behind,
    /// the oldest is dropped instead of letting audio pile up.
    private static let pendingLimit = 6

    /// Utterances cut and not yet turned into a turn, per meeting. Whoever saves a
    /// meeting waits here for its last words.
    let drains = YapDrainTracker<UUID?>()

    private let config: YapUtteranceSegmenterConfig
    private let lock = NSLock()
    private var core: YapAmbientCaptureCore
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var inputSampleRate: Double = 48_000
    private var continuation: AsyncStream<YapCapturedUtterance>.Continuation?
    /// When the last few utterances were said. Under `lock`, like the core.
    private var trail = YapUtteranceTrail()

    /// The box that is capturing. Mark asks it what was just being said.
    private final class Live: @unchecked Sendable {
        private let lock = NSLock()
        private weak var stored: YapAmbientCaptureBox?

        var box: YapAmbientCaptureBox? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return stored
            }
            set {
                lock.lock()
                stored = newValue
                lock.unlock()
            }
        }
    }

    private static let live = Live()

    /// When the last few utterances of the running capture were said, the one being said
    /// right now included. Times only; empty while nothing is captured.
    static func recentUtterances(at now: Date) -> [YapRecentUtterance] {
        live.box?.recentUtterances(at: now) ?? []
    }

    private func recentUtterances(at now: Date) -> [YapRecentUtterance] {
        lock.lock()
        defer { lock.unlock() }
        return core.gate.isOpen ? trail.recent(at: now, in: core) : []
    }

    init(config: YapUtteranceSegmenterConfig = YapUtteranceSegmenterConfig()) {
        self.config = config
        self.core = YapAmbientCaptureCore(config: config)
    }

    /// Called before the tap is installed, so the converter matches the hardware format.
    @discardableResult
    func configure(inputFormat: AVAudioFormat) -> Bool {
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: target) else {
            return false
        }
        lock.lock()
        self.converter = converter
        self.targetFormat = target
        self.inputSampleRate = max(1, inputFormat.sampleRate)
        lock.unlock()
        return true
    }

    /// Starts segmenting. The stream ends when `end()` is called.
    ///
    /// - Parameter reasons: the pauses that already hold: a meeting that was paused
    ///   before the microphone was up, a dictation that has the microphone right now.
    ///   They take effect in the same step that turns the capture on, under the lock the
    ///   audio thread takes, so not one buffer is taken in between the two.
    func begin(pausedFor reasons: Set<YapRecordingPauseReason>) -> AsyncStream<YapCapturedUtterance> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: YapCapturedUtterance.self,
            bufferingPolicy: .bufferingNewest(Self.pendingLimit)
        )
        lock.lock()
        let previous = self.continuation
        self.continuation = continuation
        core.begin(pausedFor: reasons)
        trail.reset()
        lock.unlock()
        Self.live.box = self
        previous?.finish()
        return stream
    }

    /// Stops segmenting and hands over whatever was being said.
    func end() {
        lock.lock()
        let last = core.end()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        deliver(last, to: continuation)
        continuation?.finish()
    }

    /// The microphone went away (a call, a route change): hand over what was being said
    /// and start clean when audio comes back.
    func flush() {
        lock.lock()
        let last = core.flush()
        let continuation = self.continuation
        lock.unlock()
        deliver(last, to: continuation)
    }

    /// Pauses the capture for `reason`, or lifts that pause: the Pause button of a
    /// meeting (`.user`), or a dictation taking the microphone (`.dictation`), whose words
    /// belong to the dictation and not to the conversation. What was being said when the
    /// capture stopped taking audio in is handed over first.
    ///
    /// Does nothing before `begin`: what the capture starts as is given to `begin`.
    func setPaused(_ paused: Bool, reason: YapRecordingPauseReason) {
        lock.lock()
        let last = core.setPaused(paused, reason: reason)
        let continuation = self.continuation
        lock.unlock()
        deliver(last, to: continuation)
    }

    /// A meeting recording started (`id`) or stopped (`nil`). What was being said is cut
    /// here and handed over under the meeting it was said in.
    func setMeeting(_ id: UUID?) {
        lock.lock()
        let last = core.setMeeting(id)
        let continuation = self.continuation
        lock.unlock()
        deliver(last, to: continuation)
    }

    /// The loudest the microphone has been since this was last asked, on the same 0...1
    /// scale as a dictation's level. Zero while nothing is being taken in.
    func takeLevel() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return core.takeLevel()
    }

    /// Runs on the audio thread.
    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let wanted = core.admitsAudio
        let converter = self.converter
        let targetFormat = self.targetFormat
        let ratio = 16_000.0 / inputSampleRate
        lock.unlock()

        guard wanted, let converter, let targetFormat else { return }

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var error: NSError?
        var consumed = false
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard let data = output.floatChannelData?[0], output.frameLength > 0 else { return }
        let samples = UnsafeBufferPointer(start: data, count: Int(output.frameLength))

        var sum: Double = 0
        for value in samples {
            sum += Double(value) * Double(value)
        }
        let level = min(1.0, max(0.05, (sum / Double(samples.count)).squareRoot() * 6.0))

        lock.lock()
        // Capture may have stopped, or been paused, while this buffer was being
        // converted: the core looks again and takes nothing in if so.
        let keptFor = core.admitsAudio ? core.meetingId : nil
        let finished = core.append(samples, level: level)
        let continuation = self.continuation
        lock.unlock()

        // What the capture took in for a meeting is that meeting's audio, when its audio
        // is being kept (`YapMeetingAudioRecorder`). Only copied here, never written.
        if let keptFor {
            YapMeetingAudioRecorder.shared.append(samples, meeting: keptFor)
        }

        for captured in finished {
            deliver(captured, to: continuation)
        }
    }

    /// Hands one utterance to whoever transcribes them, and counts it as on its way.
    private func deliver(
        _ captured: YapAmbientCaptureCore.Captured?,
        to continuation: AsyncStream<YapCapturedUtterance>.Continuation?
    ) {
        guard let captured, let continuation else { return }
        drains.begin(captured.meetingId)
        let stamped = Self.stamp(captured, config: config)
        lock.lock()
        trail.note(stamped.utterance, meetingId: stamped.meetingId, startedAt: stamped.startedAt)
        lock.unlock()
        switch continuation.yield(stamped) {
        case .enqueued:
            break
        case .dropped(let lost):
            // Recognition fell behind and this one fell off the end of the queue.
            drains.end(lost.meetingId)
        case .terminated:
            drains.end(captured.meetingId)
        @unknown default:
            drains.end(captured.meetingId)
        }
    }

    /// Works out when the utterance began from the moment it was handed over.
    private static func stamp(
        _ captured: YapAmbientCaptureCore.Captured,
        config: YapUtteranceSegmenterConfig
    ) -> YapCapturedUtterance {
        let utterance = captured.utterance
        // An utterance that ended on a pause is handed over once the pause has run its
        // length; the short pad of quiet kept at its end is already part of its duration.
        let waited = utterance.reason == .silence ? max(0, config.silenceToFlush - config.trailingPad) : 0
        return YapCapturedUtterance(
            utterance: utterance,
            startedAt: Date().addingTimeInterval(-(utterance.duration + waited)),
            meetingId: captured.meetingId
        )
    }
}

/// Apple's speech recognizer for one finished utterance, strictly on-device. Used when
/// Parakeet is not on this iPhone, or fails.
enum YapUtteranceRecognizer {
    /// Resumes a continuation once, whichever of the recognizer and the timeout gets there first.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String?, Never>?
        private var task: SFSpeechRecognitionTask?

        init(_ continuation: CheckedContinuation<String?, Never>) {
            self.continuation = continuation
        }

        func track(_ task: SFSpeechRecognitionTask) {
            lock.lock()
            self.task = task
            lock.unlock()
        }

        func give(_ text: String?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            task = nil
            lock.unlock()
            continuation?.resume(returning: text)
        }

        /// The recognizer took too long: stop it and answer with nothing.
        func giveUp() {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
            give(nil)
        }
    }

    /// Whether utterances can be recognized without anything leaving the iPhone.
    static var isAvailable: Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return false }
        guard let recognizer = makeRecognizer() else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    /// Whether a dictation that was only recorded can be read once it is stopped: Apple's
    /// recognizer is allowed and there, on this iPhone or not.
    static var canReadDictation: Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return false }
        return makeRecognizer()?.isAvailable == true
    }

    private static func makeRecognizer() -> SFSpeechRecognizer? {
        SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    }

    /// The newer on-device dictation model (iOS 26 and later), seeded with the user's
    /// vocabulary. `nil` on an older iOS, when its assets are not on this iPhone, or when
    /// it recognized nothing.
    static func transcribeModern(_ utterance: YapUtterance) async -> String? {
        guard !utterance.samples.isEmpty else { return nil }
        if #available(iOS 26.0, *) {
            return await YapModernDictationRecognizer.transcribe(
                samples: utterance.samples,
                sampleRate: utterance.sampleRate,
                contextualStrings: YapSpeechVocabulary.shared.strings
            )
        }
        return nil
    }

    /// Which of two readings of the same audio to use. The newer model's is preferred,
    /// unless it is much shorter than what the classic recognizer heard: then it missed
    /// part of the audio, and the longer one is the safer answer. `nil` when both are empty.
    static func preferred(modern: String?, classic: String) -> (text: String, isModern: Bool)? {
        let modernText = modern?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let classicText = classic.trimmingCharacters(in: .whitespacesAndNewlines)
        if modernText.isEmpty {
            return classicText.isEmpty ? nil : (classicText, false)
        }
        let modernWords = YapLiveActivityFormat.wordCount(modernText)
        let classicWords = YapLiveActivityFormat.wordCount(classicText)
        if Double(modernWords) < Double(classicWords) * 0.6 {
            return (classicText, false)
        }
        return (modernText, true)
    }

    /// Returns `nil` when on-device recognition is not available or nothing was recognized.
    ///
    /// - Parameters:
    ///   - prefersModern: try the newer dictation model first. Dictations do; Ambient
    ///     and meeting turns stay with the recognizer they have always used.
    ///   - requiresOnDevice: skip the audio if this iPhone cannot recognize it itself.
    ///     Always so for Ambient and meetings. A dictation that only records passes
    ///     `false`: it is read here once it is stopped, by the recognizer a live
    ///     dictation would have streamed to, which is on-device wherever iOS has it.
    static func transcribe(
        _ utterance: YapUtterance,
        timeout: TimeInterval = 20,
        prefersModern: Bool = false,
        requiresOnDevice: Bool = true
    ) async -> String? {
        if prefersModern, let text = await transcribeModern(utterance) {
            return text
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = makeRecognizer(),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition || !requiresOnDevice,
              !utterance.samples.isEmpty,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: utterance.sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(utterance.samples.count)
              ),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        utterance.samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: source.count)
            }
        }
        buffer.frameLength = AVAudioFrameCount(utterance.samples.count)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        // Recognized on this iPhone wherever it can be. Ambient and meeting audio is
        // skipped where it cannot (`requiresOnDevice`), and never leaves the iPhone.
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = YapSpeechVocabulary.shared.strings
        request.append(buffer)
        request.endAudio()

        let text = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let answer = Answer(continuation)
            answer.track(recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    answer.give(result.bestTranscription.formattedString)
                } else if error != nil {
                    // "No speech detected" lands here too.
                    answer.give(nil)
                }
            })
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                answer.giveUp()
            }
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The words the user taught Yap (vocabulary and learned corrections), handed to Apple's
/// recognizers as hints. Set by the app model whenever they change; read from wherever a
/// recognizer is started.
final class YapSpeechVocabulary: @unchecked Sendable {
    static let shared = YapSpeechVocabulary()
    /// Apple's recognizers take a modest list; the most recently added come first.
    static let limit = 100

    private let lock = NSLock()
    private var stored: [String] = []

    private init() {}

    var strings: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ strings: [String]) {
        var seen = Set<String>()
        let unique = strings
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        lock.lock()
        stored = Array(unique.prefix(Self.limit))
        lock.unlock()
    }
}

/// `SpeechAnalyzer` with `DictationTranscriber`: the on-device dictation model iOS 26
/// introduced, reading a finished recording in one go.
///
/// Used for the final reading of a Core-tier dictation and as the fallback when Parakeet
/// cannot answer. Live words while the user talks still come from `SFSpeechRecognizer`,
/// which is also what is used on an older iOS or when this model's assets are not installed.
@available(iOS 26.0, *)
enum YapModernDictationRecognizer {
    /// What stands in the way of using it, for the diagnostic log. `nil` when nothing does.
    static func unavailableReason() async -> String? {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            return "locale"
        }
        let transcriber = DictationTranscriber(locale: locale, preset: .longDictation)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return nil
        case .supported: return "assets_not_installed"
        case .downloading: return "assets_downloading"
        case .unsupported: return "unsupported"
        @unknown default: return "unknown"
        }
    }

    static func transcribe(samples: [Float], sampleRate: Double, contextualStrings: [String]) async -> String? {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            return nil
        }
        let transcriber = DictationTranscriber(locale: locale, preset: .longDictation)
        // Nothing is downloaded on the way to an answer: without the assets, the classic
        // recognizer takes it.
        guard await AssetInventory.status(forModules: [transcriber]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let buffer = makeBuffer(samples: samples, sampleRate: sampleRate, format: format) else {
            return nil
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }

        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        feed.yield(AnalyzerInput(buffer: buffer))
        feed.finish()

        async let heard = collect(transcriber)
        do {
            if let end = try await analyzer.analyzeSequence(input) {
                try await analyzer.finalizeAndFinish(through: end)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            _ = await heard
            return nil
        }
        let text = await heard.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Every finalized piece of the transcript, in order.
    private static func collect(_ transcriber: DictationTranscriber) async -> String {
        var text = ""
        do {
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
        } catch {
            // What was finalized before the failure still counts.
        }
        return text
    }

    /// The samples in the format the analyzer asked for.
    private static func makeBuffer(samples: [Float], sampleRate: Double, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let sourceFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = source.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { pointer in
            if let base = pointer.baseAddress {
                channel.update(from: base, count: pointer.count)
            }
        }
        source.frameLength = AVAudioFrameCount(samples.count)
        if format == sourceFormat {
            return source
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: format) else { return nil }
        let ratio = format.sampleRate / sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return source
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }
}
