import CoreML
import FluidAudio
import Foundation

// MARK: - Emotion vocabulary

/// The five moods Yap shows on the timeline. SenseVoice's nine emotion tags fold into these.
enum MeetingEmotion: String, CaseIterable, Codable, Sendable {
    case happy
    case surprised
    case angry
    case sad
    case neutral

    /// Maps a SenseVoice emotion tag (`HAPPY`, `FEARFUL`, …) to a Yap mood; nil for
    /// `OTHER` / `EMO_UNKNOWN` / anything unrecognized.
    init?(senseVoiceTag tag: String) {
        switch tag.uppercased() {
        case "HAPPY": self = .happy
        case "SURPRISED": self = .surprised
        case "ANGRY", "DISGUSTED": self = .angry
        case "SAD", "FEARFUL": self = .sad
        case "NEUTRAL": self = .neutral
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .happy: return "Upbeat"
        case .surprised: return "Excited"
        case .angry: return "Heated"
        case .sad: return "Reflective"
        case .neutral: return "Calm"
        }
    }

    var isExpressive: Bool { self != .neutral }
}

extension MeetingSegment {
    var parsedEmotion: MeetingEmotion? {
        guard !isPeerMuted else { return nil }
        return emotion.flatMap(MeetingEmotion.init(rawValue:))
    }
}

// MARK: - Pure tag → mood mapping

enum MeetingEmotionTagger {
    /// Whether audio comes from a live conversation or solo dictation to a cursor.
    /// Solo dictations carry a strong calm/neutral baseline, so genuine expressive inflections
    /// appear as smaller spikes over neutral than in live meetings.
    enum Context: Sendable {
        case meeting
        case dictation
    }

    struct Tag: Equatable, Sendable {
        let emotion: MeetingEmotion
        let score: Float
    }

    /// An expressive mood must carry at least this share of the *known* emotion probability mass
    /// (excluding `EMO_UNKNOWN` / `OTHER`, which often absorb 55–80% of raw SenseVoice mass on English).
    static let minExpressiveProbability: Float = 0.45
    /// Lower expressive threshold for solo dictations to account for calm-dictation register bias.
    static let minDictationExpressiveProbability: Float = 0.35
    /// Dictations are mostly short neutral commands; a negative mood (`sad`, `angry`) on one needs
    /// at least this share before it is shown (a calm "open the settings" read `sad` at 0.47).
    static let minDictationNegativeProbability: Float = 0.58
    /// When expressive moods jointly dominate neutral and the top expressive mood beats neutral,
    /// pick that expressive mood instead of mislabeling the clip as Calm.
    static let minCombinedExpressiveProbability: Float = 0.55
    /// Neutral must carry at least this share of known emotion mass to stamp a clip as Calm.
    static let minNeutralProbability: Float = 0.35
    /// When the model spends nearly all of its mass (> 92%) on OTHER / EMO_UNKNOWN, stay untagged.
    static let minMappedProbability: Float = 0.08

    /// Folds SenseVoice's per-slot emotion probabilities into one Yap mood, conditioning on the
    /// known emotion vocabulary (`{NEUTRAL, HAPPY, SURPRISED, ANGRY/DISGUSTED, SAD/FEARFUL}`).
    static func tag(from scores: [SenseVoiceTagScore], context: Context = .meeting) -> Tag? {
        var mass: [MeetingEmotion: Float] = [:]
        for s in scores where s.probability.isFinite && s.probability > 0 {
            guard let e = MeetingEmotion(senseVoiceTag: s.tag) else { continue }
            mass[e, default: 0] += s.probability
        }
        let mapped = mass.values.reduce(0, +)
        guard mapped >= minMappedProbability else { return nil }
        let neutralMass = mass[.neutral] ?? 0
        let expressiveTotal = mapped - neutralMass
        let threshold = (context == .dictation) ? minDictationExpressiveProbability : minExpressiveProbability
        let expressive = mass
            .filter { $0.key.isExpressive }
            .max { a, b in a.value == b.value ? a.key.rawValue > b.key.rawValue : a.value < b.value }
        if let expressive {
            let conditional = expressive.value / mapped
            let isNegative = expressive.key == .sad || expressive.key == .angry
            // A weak negative read on a dictation falls through to the Calm check instead of
            // labelling a plain command as sad.
            let belowDictationFloor = context == .dictation && isNegative
                && conditional < minDictationNegativeProbability
            if !belowDictationFloor {
                if conditional >= threshold {
                    return Tag(emotion: expressive.key, score: min(1, conditional))
                }
                if expressiveTotal / mapped >= minCombinedExpressiveProbability && expressive.value > neutralMass {
                    return Tag(emotion: expressive.key, score: min(1, conditional))
                }
            }
        }
        let calm = neutralMass / mapped
        guard calm >= minNeutralProbability else { return nil }
        return Tag(emotion: .neutral, score: min(1, calm))
    }

    /// The audio a turn's mood is read from: the channel that carried it, clipped to the turn and
    /// capped at `maxSeconds` around its middle. Nil when the turn is too short to judge.
    static func audioWindow(
        for segment: MeetingSegment,
        mic: [Float],
        sys: [Float],
        audioStartOffset: Double = 0
    ) -> [Float]? {
        audioWindow(
            for: segment, mic: MeetingAudioTrack(samples: mic), sys: MeetingAudioTrack(samples: sys),
            audioStartOffset: audioStartOffset)
    }

    /// The same from tracks that may be on disk. Reads that window and nothing else.
    static func audioWindow(
        for segment: MeetingSegment,
        mic: MeetingAudioTrack,
        sys: MeetingAudioTrack,
        sampleRate: Double = 16_000,
        minSeconds: Double = 0.8,
        maxSeconds: Double = 25,
        audioStartOffset: Double = 0
    ) -> [Float]? {
        let source: MeetingAudioTrack
        switch segment.channel {
        case .system: source = sys.isEmpty ? mic : sys
        case .mic: source = mic.isEmpty ? sys : mic
        default: source = mic.isEmpty ? sys : mic
        }
        guard !source.isEmpty else { return nil }
        var start = max(0, segment.start - audioStartOffset)
        var end = min(Double(source.count) / sampleRate, segment.end - audioStartOffset)
        guard end - start >= minSeconds else { return nil }
        if end - start > maxSeconds {
            let mid = 0.5 * (start + end)
            start = mid - maxSeconds / 2
            end = mid + maxSeconds / 2
        }
        let s0 = max(0, Int((start * sampleRate).rounded()))
        let s1 = min(source.count, Int((end * sampleRate).rounded()))
        guard s1 > s0 else { return nil }
        return try? source.read(s0..<s1)
    }
}

// MARK: - SenseVoice runner

/// Tags each finalized meeting turn with a mood using SenseVoice-Small (int8, Neural Engine).
/// Runs only when the user turned on the Mood ribbon and the model is already on disk, after the
/// transcript is built, so it never delays dictation or the transcript itself.
actor MeetingEmotionAnalyzer {
    static let shared = MeetingEmotionAnalyzer()
    /// Off-ANE (`.cpuOnly` encoder) instance for the Always-On Ambient worker and main-process
    /// Vibes mood scans while dictation/meetings hold the ANE. Strictly CPU/BNNS so the long-lived
    /// main `Yap` process never allocates `MPSGraph` / `IOAccelerator (graphics)` Metal heaps.
    static let offANE = MeetingEmotionAnalyzer(encoderComputeUnits: .cpuOnly)
    static let precision: SenseVoiceEncoderPrecision = .int8

    private var manager: SenseVoiceManager?
    private var evictTask: Task<Void, Never>?
    static let idleEvictSeconds: UInt64 = 60
    /// nil = FluidAudio's default (Neural Engine for the int8 encoder).
    nonisolated let encoderComputeUnits: MLComputeUnits?

    init(encoderComputeUnits: MLComputeUnits? = nil) {
        self.encoderComputeUnits = encoderComputeUnits
    }

    static var isModelCached: Bool { MeetingEnhancementModel.senseVoice.isCached }

    /// Immediately releases the cached SenseVoice Core ML model to return its RAM to the OS.
    func evictNow() {
        evictTask?.cancel()
        evictTask = nil
        if manager != nil {
            manager = nil
            Log.info("meeting-emotion: evicted idle SenseVoice model")
        }
    }

    private func touchIdleEviction() {
        evictTask?.cancel()
        evictTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleEvictSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.evictNow()
        }
    }

    /// Classifies a single 16 kHz mono audio clip (e.g. a dictation take from ANY ASR model) using
    /// the cached SenseVoice-Small Core ML model. Returns nil when the clip is too short (< 0.8 s)
    /// or the model is not yet on disk.
    func classifyClip(_ samples16k: [Float], sampleRate: Double = 16_000) async -> MeetingEmotionTagger.Tag? {
        guard Self.isModelCached else { return nil }
        let minSamples = Int(0.8 * sampleRate)
        guard samples16k.count >= minSamples else { return nil }
        let maxSamples = Int(25.0 * sampleRate)
        let window: [Float]
        if samples16k.count > maxSamples {
            let start = (samples16k.count - maxSamples) / 2
            window = Array(samples16k[start..<(start + maxSamples)])
        } else {
            window = samples16k
        }
        guard let mgr = try? loadManager() else { return nil }
        defer { touchIdleEviction() }
        guard let result = try? await mgr.transcribeDetailed(audio: window) else { return nil }
        return MeetingEmotionTagger.tag(from: result.scores.emotion, context: .dictation)
    }

    /// Returns `segments` with `emotion` / `emotionScore` filled where the model was confident.
    /// Any failure leaves the transcript exactly as it was.
    func annotate(
        segments: [MeetingSegment],
        mic: [Float],
        sys: [Float],
        audioStartOffset: Double = 0,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> [MeetingSegment] {
        await annotate(
            segments: segments, mic: MeetingAudioTrack(samples: mic), sys: MeetingAudioTrack(samples: sys),
            audioStartOffset: audioStartOffset, progress: progress)
    }

    func annotate(
        segments: [MeetingSegment],
        mic: MeetingAudioTrack,
        sys: MeetingAudioTrack,
        audioStartOffset: Double = 0,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> [MeetingSegment] {
        guard !segments.isEmpty, Self.isModelCached else { return segments }
        let started = Date()
        let mgr: SenseVoiceManager
        do {
            mgr = try loadManager()
        } catch {
            Log.info("meeting-emotion: SenseVoice unavailable (\(error.localizedDescription)); skipping mood tags")
            return segments
        }
        defer { touchIdleEviction() }
        var out = segments
        var tagged = 0
        for i in out.indices {
            if i % 25 == 0 { progress?("Reading the room… \(i)/\(out.count) turns") }
            guard !out[i].isProvisional,
                  let audio = MeetingEmotionTagger.audioWindow(
                    for: out[i], mic: mic, sys: sys, audioStartOffset: audioStartOffset)
            else { continue }
            guard let result = try? await mgr.transcribeDetailed(audio: audio),
                  let tag = MeetingEmotionTagger.tag(from: result.scores.emotion)
            else { continue }
            out[i].emotion = tag.emotion.rawValue
            out[i].emotionScore = (tag.score * 1000).rounded() / 1000
            tagged += 1
        }
        Log.info(String(
            format: "meeting-emotion: tagged %d/%d turns in %.2fs", tagged, out.count, Date().timeIntervalSince(started)))
        return out
    }

    private func loadManager() throws -> SenseVoiceManager {
        evictTask?.cancel()
        evictTask = nil
        if let manager { return manager }
        let models: SenseVoiceModels
        if let units = encoderComputeUnits {
            models = try Self.loadModels(encoderComputeUnits: units)
        } else {
            models = try SenseVoiceModels.load(
                from: MeetingEnhancementModel.senseVoice.directory, precision: Self.precision)
        }
        let mgr = SenseVoiceManager(models: models)
        manager = mgr
        return mgr
    }
}

extension MeetingEmotionAnalyzer {
    /// Loads SenseVoice with the preprocessor on CPU and the int8 encoder on `encoderComputeUnits`.
    static func loadModels(encoderComputeUnits: MLComputeUnits) throws -> SenseVoiceModels {
        let dir = MeetingEnhancementModel.senseVoice.directory
        let cpu = MLModelConfiguration()
        cpu.computeUnits = .cpuOnly
        let enc = MLModelConfiguration()
        enc.computeUnits = encoderComputeUnits
        let pre = try MLModel(
            contentsOf: dir.appendingPathComponent(ModelNames.SenseVoice.preprocessorFile), configuration: cpu)
        let encoder = try MLModel(
            contentsOf: dir.appendingPathComponent(ModelNames.SenseVoice.encoderInt8File), configuration: enc)
        let data = try Data(contentsOf: dir.appendingPathComponent(ModelNames.SenseVoice.vocabularyFile))
        var vocab: [Int: String] = [:]
        if let arr = try JSONSerialization.jsonObject(with: data) as? [String] {
            for (i, tok) in arr.enumerated() { vocab[i] = tok }
        } else if let dict = try JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (k, tok) in dict { if let i = Int(k) { vocab[i] = tok } }
        }
        return SenseVoiceModels(preprocessor: pre, encoder: encoder, vocabulary: vocab)
    }
}

/// Conservatively verifies whether a dictation clip (>= 1.5 s) was spoken by the user's enrolled
/// `isSelf` Voice ID or by another person, running off the dictation hot path.
actor DictationSpeakerVerifier {
    static let shared = DictationSpeakerVerifier()

    struct Result: Equatable, Sendable {
        let isYou: Bool
        let speakerName: String?
    }

    private var diarizerManager: OfflineDiarizerManager?
    private var evictTask: Task<Void, Never>?
    private static let idleEvictSeconds: UInt64 = 120

    func evictNow() {
        evictTask?.cancel()
        evictTask = nil
        if diarizerManager != nil {
            diarizerManager = nil
            Log.info("dictation-speaker: evicted idle WeSpeaker model")
        }
    }

    private func touchIdleEviction() {
        evictTask?.cancel()
        evictTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleEvictSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.evictNow()
        }
    }

    func verify(samples16k: [Float]) async -> Result? {
        let profiles = SpeakerVoiceprintStore.load().filter(\.hasVoiceprint)
        guard let selfProfile = profiles.first(where: { $0.isSelf == true }) else { return nil }
        guard samples16k.count >= 24_000 else { return nil } // >= 1.5 s

        evictTask?.cancel()
        evictTask = nil
        let mgr: OfflineDiarizerManager
        if let diarizerManager {
            mgr = diarizerManager
        } else {
            let created = OfflineDiarizerManager(config: .default)
            // Keep WeSpeaker on CPU: ~28 ms, avoids ANE/GPU contention during dictation,
            // ~9× lower RAM, and immune to CoreML Metal 512-d output padding.
            let cpuCfg = MLModelConfiguration()
            cpuCfg.computeUnits = .cpuOnly
            guard (try? await created.prepareModels(configuration: cpuCfg)) != nil else { return nil }
            diarizerManager = created
            mgr = created
        }
        defer { touchIdleEviction() }

        guard let emb = try? await MeetingFinalizer.extractVoiceprintEmbedding(
            fromSamples: samples16k, manager: mgr)
        else { return nil }

        func bestScore(against entry: SpeakerVoiceprintStore.Entry) -> Float {
            var best: Float = -1
            if entry.centroid.count == emb.count {
                best = max(best, SpeakerVoiceprintStore.cosine(emb, entry.centroid))
            }
            for s in entry.samples where s.embedding.count == emb.count {
                best = max(best, SpeakerVoiceprintStore.cosine(emb, s.embedding))
            }
            return best
        }

        let selfScore = bestScore(against: selfProfile)
        guard selfScore > -1 else { return nil }

        // Check if another enrolled speaker clearly matches better than You.
        var bestOther: (name: String, score: Float)?
        for p in profiles where p.isSelf != true {
            let s = bestScore(against: p)
            if s > (bestOther?.score ?? -1) {
                bestOther = (p.name, s)
            }
        }
        if let other = bestOther, other.score >= 0.62, other.score >= selfScore + 0.08 {
            return Result(isYou: false, speakerName: other.name)
        }
        // Only flag as "Someone else" on >= 2.0 s clips with clearly low similarity to your Voice ID.
        if samples16k.count >= 32_000 && selfScore < 0.36 {
            return Result(isYou: false, speakerName: "Someone else")
        }
        return Result(isYou: true, speakerName: nil)
    }
}

/// Merges SenseVoice mood tags onto the latest on-disk transcript without touching any other
/// field (speaker renames, pins, titles, bookmarks stay exactly as the newest writer left them).
/// Picks how (and whether) the background "Reading the room" mood scan runs right now.
/// - Yield while FLUX album art or an Ambient slice finalization holds the GPU / worker: the
///   off-ANE encoder sharing the GPU with them ran ~28× slower (56–137 s stalls).
/// - Idle Mac (no dictation, no live meeting): the Neural Engine instance (~0.05 s/turn).
/// - Dictating / recording: the `.cpuOnly` off-ANE instance, so the ANE stays free for hold-to-talk
///   and the main process never allocates Metal/MPSGraph `IOAccelerator` heaps.
enum MoodScanScheduler {
    enum Decision: Equatable, Sendable {
        case yield
        case neuralEngine
        case offANE
    }

    static func decide(imageGenerating: Bool, ambientFinalizing: Bool, recordingOrDictating: Bool) -> Decision {
        if imageGenerating || ambientFinalizing { return .yield }
        return recordingOrDictating ? .offANE : .neuralEngine
    }

    /// Live inputs for `decide`.
    static func currentDecision() -> Decision {
        decide(
            imageGenerating: LocalImageGenerator.isGeneratingNow,
            ambientFinalizing: AmbientRecordingController.isFinalizingSliceNow,
            recordingOrDictating: LocalImageGenerator.isRecordingOrDictating())
    }

    /// Turns per SenseVoice call, so the scan re-decides (and leaves the ANE) within ~1 s of
    /// dictation starting.
    static let turnsPerChunk = 16
    /// Longest the scan waits for the GPU / worker before giving up until the next scan.
    static let maxYieldSeconds: Double = 600
}

enum MeetingEmotionMerge {
    static func mergeMood(from annotated: [MeetingSegment], into latest: MeetingTranscriptDocument) -> MeetingTranscriptDocument {
        var out = latest
        var byId: [String: MeetingSegment] = [:]
        for seg in annotated { byId[seg.id] = seg }
        for i in out.segments.indices {
            let cur = out.segments[i]
            let source = byId[cur.id] ?? annotated.first {
                abs($0.start - cur.start) < 0.05 && abs($0.end - cur.end) < 0.05
            }
            guard let source, source.emotion != nil else { continue }
            out.segments[i].emotion = source.emotion
            out.segments[i].emotionScore = source.emotionScore
        }
        return out
    }
}
