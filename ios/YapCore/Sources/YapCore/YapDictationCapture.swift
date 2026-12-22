import Foundation

// The decisions behind one dictation's capture: when it stops, whether anyone spoke, how
// the live transcript of a long dictation is put together, and which recognizer gets the
// audio at the end. Pure logic, so it can be tested without a microphone.

// MARK: - Why A Capture Stopped

/// Why a dictation stopped taking in audio. Written to the diagnostic log as
/// `capture.stop_requested reason=<…>`, so every stop can be traced.
public enum YapCaptureStopReason: String, CaseIterable, Sendable {
    /// A second press, Done, the mic key, or releasing a hold.
    case user
    /// Quiet after real speech, for longer than the safety net allows.
    case silence
    /// Nobody spoke at all.
    case giveUp
    /// The microphone went away with the audio route and could not be brought back.
    case route
    /// The longest a single dictation may run.
    case maxDuration
    /// Left paused for longer than a forgotten dictation may hold the microphone.
    case pausedTooLong
    /// Cancel: nothing is kept.
    case cancel

    /// Whether the captured audio still goes to the recognizer. Only Cancel throws it away:
    /// a give-up may have been wrong about nobody speaking.
    public var transcribesCapturedAudio: Bool {
        self != .cancel
    }
}

/// Decides when a dictation ends by itself. The user ending it is not decided here.
public enum YapCaptureStopLogic {
    /// - Parameters:
    ///   - elapsed: seconds since capture started.
    ///   - heardSpeech: speech has been detected at some point.
    ///   - silence: seconds since speech was last detected.
    public static func reason(
        elapsed: TimeInterval,
        heardSpeech: Bool,
        silence: TimeInterval,
        autoStopAfterSilence: TimeInterval?,
        giveUpIfSilentFor: TimeInterval?,
        maximumDuration: TimeInterval
    ) -> YapCaptureStopReason? {
        if let limit = autoStopAfterSilence, heardSpeech, silence >= limit {
            return .silence
        }
        if let limit = giveUpIfSilentFor, !heardSpeech, elapsed >= limit {
            return .giveUp
        }
        if elapsed >= maximumDuration {
            return .maxDuration
        }
        return nil
    }
}

// MARK: - Was Anyone Speaking

/// A noise gate that follows the room: the fallback for the moments before the voice
/// activity model is loaded.
///
/// A fixed level cannot be right. Set for a quiet room it latches on a fan; set for a loud
/// one it misses someone speaking softly. This one keeps a running estimate of the level
/// when nobody is talking and asks for a clear margin above it, held for a moment so a
/// single click or tap never counts as speech.
public struct YapAdaptiveNoiseGate: Equatable, Sendable {
    /// Never taken for speech, however quiet the room (about -44 dBFS).
    public static let minimumThreshold: Double = 0.006
    /// The threshold stops rising here, so a loud room cannot mute the gate (about -22 dBFS).
    public static let maximumThreshold: Double = 0.08
    /// How far above the room speech has to be.
    public static let margin: Double = 3.2
    /// How long the level has to stay up before it counts.
    public static let minimumSpeechDuration: TimeInterval = 0.06

    public private(set) var noiseFloor: Double
    private var loudFor: TimeInterval = 0

    public init(initialNoiseFloor: Double = 0.003) {
        noiseFloor = initialNoiseFloor
    }

    public var threshold: Double {
        min(Self.maximumThreshold, max(Self.minimumThreshold, noiseFloor * Self.margin))
    }

    /// Takes one buffer's level. Returns whether speech is under way.
    ///
    /// The estimate of the room falls quickly to anything quieter and rises slowly toward
    /// anything louder. A voice has gaps in it, between words and syllables, and each one
    /// pulls the estimate back down; a fan has none, so the estimate climbs to it within a
    /// second or two and it stops counting as speech.
    public mutating func ingest(rms: Double, duration: TimeInterval) -> Bool {
        guard rms.isFinite, duration > 0 else { return false }
        let isLoud = rms > threshold
        if rms < noiseFloor {
            noiseFloor += (rms - noiseFloor) * min(1, duration * 4)
        } else {
            noiseFloor += (rms - noiseFloor) * min(1, duration * (isLoud ? 0.33 : 0.5))
        }
        guard isLoud else {
            loudFor = 0
            return false
        }
        loudFor += duration
        return loudFor >= Self.minimumSpeechDuration
    }
}

/// Remembers whether anyone has spoken during a capture, and when they last did.
///
/// Fed from the voice activity model when it is loaded, and from `YapAdaptiveNoiseGate`
/// until then. Words appearing in the live transcript count as well: a recognizer that is
/// producing text is the best evidence there is. Times are seconds since capture started.
public struct YapSpeechActivityTracker: Equatable, Sendable {
    /// The first moments of a capture are ignored: the start haptic lands in them, and a
    /// tap on the phone must never be taken for a voice.
    public static let startMask: TimeInterval = 0.25
    /// The model's probability at which speech begins…
    public static let speechProbability: Float = 0.6
    /// …and below which it has ended. The gap keeps a wavering voice from flickering.
    public static let silenceProbability: Float = 0.35

    public private(set) var heardSpeech = false
    public private(set) var isSpeaking = false
    /// When speech was last detected. Zero until `heardSpeech`.
    public private(set) var lastVoiceAt: TimeInterval = 0
    private var gate = YapAdaptiveNoiseGate()
    /// Nothing before this is judged.
    private let maskedUntil: TimeInterval

    /// - Parameter recovered: seconds at the front of the capture that were recorded before
    ///   it began (`YapAudioPreRollRingBuffer`). The start haptic comes after them, so the
    ///   mask reaches that much further.
    public init(recovered: TimeInterval = 0) {
        maskedUntil = max(0, recovered) + Self.startMask
    }

    /// One chunk scored by the voice activity model.
    public mutating func ingest(vadProbability: Float, frameEnd: TimeInterval) {
        guard frameEnd > maskedUntil else { return }
        if vadProbability >= Self.speechProbability {
            isSpeaking = true
        } else if vadProbability < Self.silenceProbability {
            isSpeaking = false
        }
        if isSpeaking {
            noteVoice(at: frameEnd)
        }
    }

    /// One buffer's level, while there is no model to ask.
    public mutating func ingest(rms: Double, duration: TimeInterval, frameEnd: TimeInterval) {
        guard frameEnd > maskedUntil else { return }
        isSpeaking = gate.ingest(rms: rms, duration: duration)
        if isSpeaking {
            noteVoice(at: frameEnd)
        }
    }

    /// The live transcript got longer: somebody is talking, whatever the levels say.
    public mutating func notePartialTextGrew(at time: TimeInterval) {
        noteVoice(at: time)
    }

    /// The recording carries on after a pause. The quiet before the pause is not held
    /// against what comes now: the count toward the silence safety net starts again.
    public mutating func noteResumed(at time: TimeInterval) {
        isSpeaking = false
        if heardSpeech {
            lastVoiceAt = max(lastVoiceAt, time)
        }
    }

    /// Seconds since speech was last detected. Zero while nobody has spoken.
    public func silence(at time: TimeInterval) -> TimeInterval {
        heardSpeech ? max(0, time - lastVoiceAt) : 0
    }

    private mutating func noteVoice(at time: TimeInterval) {
        heardSpeech = true
        lastVoiceAt = max(lastVoiceAt, time)
    }
}

// MARK: - Starting The Microphone

/// How hard Yap tries to start the audio engine before giving up.
public enum YapEngineStartLadder {
    public static let attempts = 3
    /// The pause before the second attempt; each one after waits a little longer.
    public static let backoff: TimeInterval = 0.12

    /// The wait before `attempt` (1-based). The first attempt does not wait.
    public static func delay(beforeAttempt attempt: Int) -> TimeInterval {
        attempt <= 1 ? 0 : backoff * Double(attempt - 1)
    }

    public static func shouldRetry(afterAttempt attempt: Int) -> Bool {
        attempt < attempts
    }
}

// MARK: - Live Transcript Of A Long Dictation

/// Keeps the live transcript of a long dictation whole.
///
/// Parakeet transcribes a buffer at once, so live words come from transcribing the recent
/// audio again and again. Doing that over everything gets slower with every second, and
/// doing it over the last half minute only loses the beginning. So the audio is cut at a
/// pause every so often: what is before the cut is transcribed once more and kept
/// ("committed"), and only what is after it is transcribed again from then on.
///
/// The live transcript is the committed text and the tail's text together. It covers the
/// whole dictation, so it can stand in if the final transcription fails.
public struct YapPartialTranscript: Equatable, Sendable {
    /// The tail is cut once it is longer than this.
    public static let maximumTail: TimeInterval = 18
    /// A cut is looked for between these two points of the tail…
    public static let cutSearchStart: TimeInterval = 8
    public static let cutSearchEnd: TimeInterval = 14
    /// …at the quietest stretch this long.
    public static let cutWindow: TimeInterval = 0.3

    /// Samples before this are covered by `committedText`.
    public private(set) var committedSamples = 0
    public private(set) var committedText = ""
    public private(set) var tailText = ""

    public init() {}

    /// Everything heard so far.
    public var text: String {
        Self.join(committedText, tailText)
    }

    /// Where to cut a tail of `tailSampleCount` samples, as an offset into it, or `nil`
    /// while it is short enough to be transcribed whole.
    public static func cutOffset(tail: [Float], sampleRate: Int = 16_000) -> Int? {
        guard sampleRate > 0, Double(tail.count) > maximumTail * Double(sampleRate) else { return nil }
        let window = max(1, Int(cutWindow * Double(sampleRate)))
        let start = Int(cutSearchStart * Double(sampleRate))
        let end = min(tail.count, Int(cutSearchEnd * Double(sampleRate)))
        guard end - start > window else { return nil }

        var quietest = start
        var quietestEnergy = Double.greatestFiniteMagnitude
        var position = start
        // Half-overlapping windows are fine-grained enough to find a pause between words.
        let step = max(1, window / 2)
        while position + window <= end {
            var energy = 0.0
            for index in position..<(position + window) {
                let value = Double(tail[index])
                energy += value * value
            }
            if energy < quietestEnergy {
                quietestEnergy = energy
                quietest = position
            }
            position += step
        }
        // In the middle of the pause, so neither side loses the edge of a word.
        return quietest + window / 2
    }

    /// The audio up to `offset` samples into the tail has been transcribed as `text`.
    public mutating func commit(text: String, upTo offset: Int) {
        guard offset > 0 else { return }
        committedSamples += offset
        committedText = Self.join(committedText, text)
        tailText = ""
    }

    /// The tail as it reads now.
    public mutating func setTail(_ text: String) {
        tailText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func join(_ first: String, _ second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }
}

// MARK: - The Final Transcription

/// One way of turning the captured audio into text.
public enum YapTranscriptionPath: String, Equatable, Sendable {
    /// Parakeet on the Neural Engine: the fast one.
    case neuralEngine
    /// Parakeet on the CPU. Slower, but iOS lets it run in the background.
    case cpu
    /// Apple's on-device recognizer, given the same audio.
    case system
    /// The live transcript, when no recognizer answered.
    case liveTranscript
}

/// The order in which the recognizers are tried when a dictation ends. Each one gets a
/// deadline; the next takes over when it passes, so a dictation can never hang.
public enum YapTranscriptionPlan {
    /// - Parameters:
    ///   - inBackground: Yap is not on screen, as in an Action Button dictation.
    ///   - neuralEngineStallsInBackground: an earlier background run on the Neural Engine
    ///     did not come back. iOS suspends it for an app without the background inference
    ///     entitlement, and waiting on it again would only cost the deadline.
    ///   - cpuAvailable: there is room to load Parakeet a second time, for the CPU.
    public static func paths(
        inBackground: Bool,
        neuralEngineStallsInBackground: Bool,
        cpuAvailable: Bool
    ) -> [YapTranscriptionPath] {
        var paths: [YapTranscriptionPath] = []
        if !(inBackground && neuralEngineStallsInBackground) {
            paths.append(.neuralEngine)
        }
        if cpuAvailable {
            paths.append(.cpu)
        }
        paths.append(.system)
        paths.append(.liveTranscript)
        return paths
    }

    /// How long the Neural Engine gets for `audioSeconds` of audio before the next path is
    /// tried. It normally answers in a fraction of this; in the background the wait is
    /// kept short, because a stall there is the expected failure.
    public static func neuralEngineDeadline(audioSeconds: TimeInterval, inBackground: Bool) -> TimeInterval {
        let scaled = 2.0 + max(0, audioSeconds) * 0.08
        return inBackground ? min(4.0, max(2.5, scaled)) : min(10.0, max(4.0, scaled))
    }

    /// The CPU is several times slower, and is the last Parakeet there is.
    public static func cpuDeadline(audioSeconds: TimeInterval) -> TimeInterval {
        min(30.0, max(6.0, 4.0 + max(0, audioSeconds) * 0.5))
    }

    /// Apple's recognizer runs in a system service and reads the audio at about real time
    /// or faster.
    public static func systemDeadline(audioSeconds: TimeInterval) -> TimeInterval {
        min(20.0, max(4.0, 3.0 + max(0, audioSeconds) * 0.4))
    }

    /// A live Neural Engine transcript that takes longer than this, in the background,
    /// means the Neural Engine is suspended there.
    public static let backgroundCanaryDeadline: TimeInterval = 2.5
}

// MARK: - Stage 5 Timing & Errors

/// How long the on-device language model gets to polish a dictation.
public enum YapRewriteTimeout {
    public static let minimum: TimeInterval = 2.8
    public static let maximum: TimeInterval = 5.0

    /// Longer dictations take the model longer, so the wait grows with the words: a fixed
    /// cut-off was either too tight for a paragraph or too slow for a sentence.
    public static func seconds(wordCount: Int) -> TimeInterval {
        min(maximum, max(minimum, 2.0 + Double(max(0, wordCount)) * 0.05))
    }

    public static func seconds(for text: String) -> TimeInterval {
        seconds(wordCount: text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count)
    }
}

/// What went wrong when the language model did not answer, as far as it matters to Yap.
///
/// Told apart by the error's name instead of its type: the SDKs Yap is built with spell
/// these errors differently, and the name is the same in all of them.
public enum YapRewriteFailure: String, Equatable, Sendable {
    /// iOS is holding the model back: too many requests, or Yap is in the background.
    /// Not an error. The dictation goes out as the earlier stages left it.
    case throttled
    /// The session's transcript no longer fits. A fresh session fixes it.
    case contextLimit
    case other

    /// - Parameter description: `String(reflecting:)` of the error.
    public static func classify(_ description: String) -> YapRewriteFailure {
        let name = description.lowercased()
        if name.contains("ratelimited") || name.contains("rate limited") || name.contains("concurrentrequests") {
            return .throttled
        }
        if name.contains("contextsizeexceeded") || name.contains("exceededcontextwindowsize") {
            return .contextLimit
        }
        return .other
    }
}

// MARK: - Deadlines

/// Runs `operation` and returns its result, or `nil` if it has not finished after
/// `seconds`. The operation is not stopped: a Core ML prediction that iOS has suspended
/// cannot be, so it is left behind and whatever it returns later is dropped.
public func yapWithDeadline<Value: Sendable>(
    _ seconds: TimeInterval,
    _ operation: @escaping @Sendable () async -> Value
) async -> Value? {
    let answer = YapOneAnswer<Value?>()
    let work = Task.detached(priority: .userInitiated) {
        answer.give(await operation())
    }
    let timer = Task.detached {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        guard !Task.isCancelled else { return }
        answer.give(nil)
    }
    let value = await withTaskCancellationHandler {
        await answer.wait()
    } onCancel: {
        work.cancel()
        answer.give(nil)
    }
    timer.cancel()
    return value
}

/// Hands over the first answer it is given and ignores the rest, so the work and its
/// deadline can both try to finish the same wait.
public final class YapOneAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var answered = false
    private var continuation: CheckedContinuation<Value, Never>?

    public init() {}

    public var isAnswered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return answered
    }

    public func give(_ answer: Value) {
        lock.lock()
        guard !answered else {
            lock.unlock()
            return
        }
        answered = true
        value = answer
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: answer)
    }

    public func wait() async -> Value {
        await withCheckedContinuation { continuation in
            lock.lock()
            if answered, let value {
                lock.unlock()
                continuation.resume(returning: value)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}
