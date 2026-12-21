import Foundation

// Cuts a continuous microphone stream into utterances for Ambient Listening and meeting
// recordings. Pure Swift on float PCM, so it runs on the audio thread and in unit tests.

public struct YapUtteranceSegmenterConfig: Equatable, Sendable {
    public var sampleRate: Double
    /// Length of the window the level is measured over.
    public var frameDuration: TimeInterval
    /// RMS a frame has to exceed to count as speech, however quiet the room is (about -38 dBFS).
    public var speechThreshold: Float
    /// A frame also has to be this many times louder than the measured room noise.
    public var noiseFloorMultiplier: Float
    /// Quiet after speech that ends an utterance.
    public var silenceToFlush: TimeInterval
    /// Longest utterance handed out in one piece; someone talking without a pause is cut here.
    public var maxUtterance: TimeInterval
    /// Shorter bursts of sound (a door, a cough) are dropped.
    public var minSpeech: TimeInterval
    /// Audio kept from just before speech was detected, so first syllables are not lost.
    public var preRoll: TimeInterval
    /// Quiet kept after the last speech frame.
    public var trailingPad: TimeInterval
    /// When cutting at `maxUtterance`, how far back to look for the quietest place to cut.
    public var splitSearchWindow: TimeInterval

    public init(
        sampleRate: Double = 16_000,
        frameDuration: TimeInterval = 0.02,
        speechThreshold: Float = 0.012,
        noiseFloorMultiplier: Float = 3,
        silenceToFlush: TimeInterval = 1.2,
        maxUtterance: TimeInterval = 18,
        minSpeech: TimeInterval = 0.3,
        preRoll: TimeInterval = 0.3,
        trailingPad: TimeInterval = 0.25,
        splitSearchWindow: TimeInterval = 2
    ) {
        self.sampleRate = sampleRate
        self.frameDuration = frameDuration
        self.speechThreshold = speechThreshold
        self.noiseFloorMultiplier = noiseFloorMultiplier
        self.silenceToFlush = silenceToFlush
        self.maxUtterance = maxUtterance
        self.minSpeech = minSpeech
        self.preRoll = preRoll
        self.trailingPad = trailingPad
        self.splitSearchWindow = splitSearchWindow
    }

    var frameLength: Int {
        max(1, Int((sampleRate * frameDuration).rounded()))
    }

    func frames(in duration: TimeInterval) -> Int {
        max(0, Int((duration / frameDuration).rounded()))
    }
}

/// One stretch of speech, ready to transcribe.
public struct YapUtterance: Equatable, Sendable {
    public enum FlushReason: String, Sendable {
        /// The speaker paused.
        case silence
        /// The speaker kept going past the longest chunk.
        case maxDuration
        /// Capture stopped mid-sentence.
        case endOfStream
    }

    public var samples: [Float]
    public var sampleRate: Double
    /// Seconds into the stream at which this utterance's audio begins.
    public var startOffset: TimeInterval
    /// How much of it was above the speech threshold.
    public var speechDuration: TimeInterval
    public var reason: FlushReason

    public init(
        samples: [Float],
        sampleRate: Double = 16_000,
        startOffset: TimeInterval = 0,
        speechDuration: TimeInterval = 0,
        reason: FlushReason = .endOfStream
    ) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.startOffset = startOffset
        self.speechDuration = speechDuration
        self.reason = reason
    }

    public var duration: TimeInterval {
        Double(samples.count) / sampleRate
    }
}

/// Energy-based voice activity detection with utterance segmentation.
///
/// Feed it 16 kHz mono samples in buffers of any size. It hands back an utterance when the
/// speaker pauses for `silenceToFlush`, or when one has run for `maxUtterance`. Silence is
/// never stored beyond a short pre-roll, so memory stays flat however long it runs.
public struct YapUtteranceSegmenter: Sendable {
    public let config: YapUtteranceSegmenterConfig

    /// Samples waiting to fill the next frame.
    private var partialFrame: [Float] = []
    /// The most recent quiet audio, kept while idle. Trimmed now and then, not for every
    /// frame: only its last `preRollLimit` samples count (`keptPreRoll`).
    private var preRoll: [Float] = []
    /// The utterance being collected; empty while idle.
    private var current: [Float] = []
    /// Level and speech flag of every whole frame in `current` after its pre-roll.
    private var frameLevels: [Float] = []
    private var frameIsSpeech: [Bool] = []
    /// Samples of pre-roll at the front of `current`.
    private var currentLeadIn = 0
    private var trailingSilentFrames = 0
    private var currentStartSample = 0
    /// The piece before this one was cut at `maxUtterance`, so this one is mid-sentence.
    private var continuesPrevious = false
    private var noiseFloor: Float = 0
    private var processedSamples = 0

    public private(set) var isInSpeech = false
    /// RMS of the last whole frame.
    public private(set) var lastFrameLevel: Float = 0

    public init(config: YapUtteranceSegmenterConfig = YapUtteranceSegmenterConfig()) {
        self.config = config
    }

    /// Samples currently held. Bounded by `maxUtterance` plus the pre-roll.
    public var bufferedSampleCount: Int {
        partialFrame.count + min(preRoll.count, preRollLimit) + current.count
    }

    private var preRollLimit: Int {
        max(0, Int(config.sampleRate * config.preRoll))
    }

    private var keptPreRoll: ArraySlice<Float> {
        preRoll.suffix(preRollLimit)
    }

    /// Seconds of audio seen since the start or the last `reset()`.
    public var streamTime: TimeInterval {
        Double(processedSamples) / config.sampleRate
    }

    /// The level a frame has to exceed right now.
    public var currentThreshold: Float {
        max(config.speechThreshold, noiseFloor * config.noiseFloorMultiplier)
    }

    public mutating func reset() {
        partialFrame.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        clearCurrent()
        noiseFloor = 0
        processedSamples = 0
        lastFrameLevel = 0
    }

    public mutating func append(_ samples: [Float]) -> [YapUtterance] {
        samples.withUnsafeBufferPointer { append($0) }
    }

    public mutating func append(_ samples: UnsafeBufferPointer<Float>) -> [YapUtterance] {
        guard !samples.isEmpty else { return [] }
        var finished: [YapUtterance] = []
        let frameLength = config.frameLength
        var index = 0

        while index < samples.count {
            // A whole frame is read where it is. This runs for every moment of silence of
            // a day of Ambient Listening, fifty times a second, and used to copy each
            // frame into an array of its own first.
            if partialFrame.isEmpty, samples.count - index >= frameLength {
                let frame = UnsafeBufferPointer(rebasing: samples[index..<(index + frameLength)])
                index += frameLength
                if let utterance = process(frame: frame) {
                    finished.append(utterance)
                }
                continue
            }
            let take = min(frameLength - partialFrame.count, samples.count - index)
            partialFrame.append(contentsOf: UnsafeBufferPointer(rebasing: samples[index..<(index + take)]))
            index += take
            guard partialFrame.count == frameLength else { break }

            // Taken out while it is read, and put back empty with its storage.
            var frame: [Float] = []
            swap(&frame, &partialFrame)
            let utterance = frame.withUnsafeBufferPointer { process(frame: $0) }
            frame.removeAll(keepingCapacity: true)
            swap(&frame, &partialFrame)
            if let utterance {
                finished.append(utterance)
            }
        }
        return finished
    }

    /// Call when capture stops: hands back what was being said, if it was long enough.
    public mutating func finish() -> YapUtterance? {
        defer {
            partialFrame.removeAll(keepingCapacity: true)
            preRoll.removeAll(keepingCapacity: true)
            clearCurrent()
        }
        guard isInSpeech else { return nil }
        current.append(contentsOf: partialFrame)
        processedSamples += partialFrame.count
        return makeUtterance(frameCount: frameLevels.count, includeRemainder: true, reason: .endOfStream)
    }

    // MARK: - Frames

    private mutating func process(frame: UnsafeBufferPointer<Float>) -> YapUtterance? {
        let level = Self.rms(frame)
        lastFrameLevel = level
        let speech = level > currentThreshold
        trackNoise(level)
        let frameStart = processedSamples
        processedSamples += frame.count

        guard isInSpeech else {
            if speech {
                isInSpeech = true
                let leadIn = keptPreRoll
                currentLeadIn = leadIn.count
                currentStartSample = frameStart - leadIn.count
                current.removeAll(keepingCapacity: true)
                current.append(contentsOf: leadIn)
                current.append(contentsOf: frame)
                preRoll.removeAll(keepingCapacity: true)
                frameLevels = [level]
                frameIsSpeech = [true]
                trailingSilentFrames = 0
                continuesPrevious = false
            } else {
                rememberPreRoll(frame)
            }
            return nil
        }

        current.append(contentsOf: frame)
        frameLevels.append(level)
        frameIsSpeech.append(speech)
        if speech {
            trailingSilentFrames = 0
        } else {
            trailingSilentFrames += 1
        }

        if trailingSilentFrames >= config.frames(in: config.silenceToFlush) {
            return endOnSilence()
        }
        if Double(current.count) / config.sampleRate >= config.maxUtterance {
            return splitAtMaxDuration()
        }
        return nil
    }

    /// The speaker paused: hand out the utterance without most of the trailing quiet.
    private mutating func endOnSilence() -> YapUtterance? {
        let keptSilence = min(trailingSilentFrames, config.frames(in: config.trailingPad))
        let frameCount = max(0, frameLevels.count - trailingSilentFrames + keptSilence)
        let utterance = makeUtterance(frameCount: frameCount, includeRemainder: false, reason: .silence)

        // The quiet that was cut off becomes the pre-roll for whatever is said next.
        let frameLength = config.frameLength
        let tailStart = currentLeadIn + frameCount * frameLength
        if tailStart < current.count {
            current.withUnsafeBufferPointer {
                rememberPreRoll(UnsafeBufferPointer(rebasing: $0[tailStart...]))
            }
        }
        clearCurrent()
        return utterance
    }

    /// Still talking at the limit: cut at the quietest recent frame and keep collecting.
    private mutating func splitAtMaxDuration() -> YapUtterance? {
        let total = frameLevels.count
        let window = max(1, min(total - 1, config.frames(in: config.splitSearchWindow)))
        var cut = total
        if total > 1 {
            var quietest = Float.greatestFiniteMagnitude
            for index in (total - window)..<total where frameLevels[index] < quietest {
                quietest = frameLevels[index]
                cut = index + 1
            }
        }

        let frameLength = config.frameLength
        let utterance = makeUtterance(frameCount: cut, includeRemainder: false, reason: .maxDuration)

        let carryStart = currentLeadIn + cut * frameLength
        let carried = carryStart < current.count ? Array(current[carryStart...]) : []
        let carriedLevels = Array(frameLevels[cut...])
        let carriedSpeech = Array(frameIsSpeech[cut...])

        currentStartSample += carryStart
        current = carried
        currentLeadIn = 0
        frameLevels = carriedLevels
        frameIsSpeech = carriedSpeech
        trailingSilentFrames = min(trailingSilentFrames, carriedLevels.count)
        continuesPrevious = true
        return utterance
    }

    /// Builds the utterance from the first `frameCount` frames of `current`. Returns `nil`
    /// when there was too little speech in them to be worth transcribing.
    private func makeUtterance(
        frameCount: Int,
        includeRemainder: Bool,
        reason: YapUtterance.FlushReason
    ) -> YapUtterance? {
        let frames = max(0, min(frameCount, frameLevels.count))
        let speechFrames = frameIsSpeech.prefix(frames).reduce(0) { $0 + ($1 ? 1 : 0) }
        let speechDuration = Double(speechFrames) * config.frameDuration

        // A piece that carries on from a forced cut is mid-sentence, so any speech in it counts.
        let minimum = continuesPrevious ? config.frameDuration : config.minSpeech
        guard speechDuration >= minimum else { return nil }

        let end = includeRemainder
            ? current.count
            : min(current.count, currentLeadIn + frames * config.frameLength)
        return YapUtterance(
            samples: Array(current[..<end]),
            sampleRate: config.sampleRate,
            startOffset: Double(max(0, currentStartSample)) / config.sampleRate,
            speechDuration: speechDuration,
            reason: reason
        )
    }

    private mutating func clearCurrent() {
        current.removeAll(keepingCapacity: true)
        frameLevels.removeAll(keepingCapacity: true)
        frameIsSpeech.removeAll(keepingCapacity: true)
        currentLeadIn = 0
        trailingSilentFrames = 0
        continuesPrevious = false
        isInSpeech = false
    }

    private mutating func rememberPreRoll(_ samples: UnsafeBufferPointer<Float>) {
        let limit = preRollLimit
        guard limit > 0 else {
            preRoll.removeAll(keepingCapacity: true)
            return
        }
        preRoll.append(contentsOf: samples)
        // Moving everything down for each frame cost more than measuring it did.
        if preRoll.count > limit * 2 {
            preRoll.removeFirst(preRoll.count - limit)
        }
    }

    /// Follows the room's noise level so a fan or traffic does not read as speech. The
    /// floor drops quickly to the quietest level heard (the gaps between words) and creeps
    /// up slowly, doubling in about seven seconds of sound that never lets up.
    private mutating func trackNoise(_ level: Float) {
        if noiseFloor == 0 {
            noiseFloor = min(level, config.speechThreshold)
        } else if level < noiseFloor {
            noiseFloor = noiseFloor * 0.7 + level * 0.3
        } else {
            noiseFloor = min(level, noiseFloor * 1.002, Self.maximumNoiseFloor)
        }
    }

    /// Keeps a loud room from raising the threshold past what close speech reaches.
    private static let maximumNoiseFloor: Float = 0.05

    static func rms(_ frame: UnsafeBufferPointer<Float>) -> Float {
        guard !frame.isEmpty else { return 0 }
        var sum: Float = 0
        for value in frame {
            sum += value * value
        }
        return (sum / Float(frame.count)).squareRoot()
    }
}
