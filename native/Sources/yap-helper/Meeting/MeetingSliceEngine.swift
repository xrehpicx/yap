import Accelerate
import CoreML
import FluidAudio
import Foundation

// MARK: - Two-Stage Streaming Speech Gate (Stage 1 vDSP + Stage 2 Silero / DSP)

/// Low-overhead two-stage streaming VAD operating in 4096-sample (`256 ms` @ 16 kHz) ticks:
/// - **Stage 1 (always-on, < 0.2% E-core CPU):** 300–3400 Hz biquad bandpass (`CollabVoiceBand`),
///   20 ms subframe RMS, voice-band ratio, and asymmetric adaptive noise floor with 5 s cooldown.
/// - **Stage 2 (woken only when Stage 1 fires):** `FluidAudio.VadManager` (Silero VAD, `.cpuOnly`,
///   0% ANE) when available, with a deterministic spectral-flatness + harmonicity DSP fallback for
///   offline/unit-test environments without Silero weights.
final class TwoStageSpeechGate: @unchecked Sendable {
    static let chunkSamples = 4096      // 256 ms @ 16 kHz (matches FluidAudio.VadManager.chunkSize)
    static let subFrameSamples = 320    // 20 ms @ 16 kHz
    static let sampleRate = 16_000.0

    struct Decision: Equatable, Sendable {
        let stage1Awake: Bool
        let isSpeech: Bool
        let score: Float
    }

    private let filter = CollabVoiceBand.makeFilter()
    private var noiseFloor: Float = 0.0025
    private var stage1CooldownSeconds: Double = 0
    private var vadStreamState: VadStreamState = VadStreamState.initial()
    /// How loudly people talk at this microphone, learned as they do and only for as long as it is open:
    /// they need not be the user. Nil for audio that is not a microphone.
    var voice: PersonalVoiceFloorTracker?
    private var clicks = KeystrokeTransientGate()
    private var clickPosition = 0
    /// Room noise in the voice band.
    var noiseRMS: Float { noiseFloor }

    init(voice: PersonalVoiceFloorTracker? = nil) {
        self.voice = voice
    }

    func reset() {
        clicks.reset()
        clickPosition = 0
        noiseFloor = 0.0025
        stage1CooldownSeconds = 0
        vadStreamState = VadStreamState.initial()
    }

    /// Synchronous Stage 1 + pure-DSP Stage 2 evaluation (used in tests and fallback when Silero isn't loaded).
    func analyzeDSP(_ chunk: [Float]) -> Decision {
        let s1 = evaluateStage1(chunk)
        guard s1.awake else { return Decision(stage1Awake: false, isSpeech: false, score: 0) }
        let (speech, score) = evaluateDSPStage2(chunk, bp: s1.bp, subBpRMS: s1.subBpRMS)
        if speech { learnVoice(s1.subBpRMS) }
        return Decision(stage1Awake: true, isSpeech: speech, score: score)
    }

    private func learnVoice(_ subBpRMS: [Float]) {
        guard var learned = voice else { return }
        let floor = activeThreshold
        for rms in subBpRMS where rms >= floor {
            learned.observe(speechRMS: rms, seconds: Float(Self.subFrameSamples) / Float(Self.sampleRate))
        }
        voice = learned
    }

    private var activeThreshold: Float {
        let standard = max(noiseFloor * 2.2, 0.005)
        return voice?.onsetThreshold(standard: standard, noiseRMS: noiseFloor) ?? standard
    }

    /// Marks the 20 ms steps of `chunk` that are nothing but a key click.
    private func markClicks(in chunk: [Float], steps: inout [Float]) {
        let base = clickPosition
        clickPosition += chunk.count
        let quiet = noiseFloor
        chunk.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            clicks.push(ptr, count: buf.count, sampleRate: Self.sampleRate) { r in
                guard r.kind == .click else { return }
                let lo = max(0, r.start - base), hi = min(chunk.count, r.start + r.count - base)
                guard hi > lo else { return }
                for i in (lo / Self.subFrameSamples)...((hi - 1) / Self.subFrameSamples) where i < steps.count {
                    steps[i] = min(steps[i], quiet)
                }
            }
        }
    }

    /// Full two-stage evaluation: Stage 1 vDSP pre-gate wakes Silero (`VadManager` `.cpuOnly`) only
    /// when voice-band energy rises above the adaptive floor (or during its 5 s cooldown).
    func analyze(_ chunk: [Float], silero: VadManager?) async -> Decision {
        let s1 = evaluateStage1(chunk)
        guard s1.awake else { return Decision(stage1Awake: false, isSpeech: false, score: 0) }
        if let silero {
            do {
                let padded: [Float]
                if chunk.count == Self.chunkSamples {
                    padded = chunk
                } else if chunk.count > Self.chunkSamples {
                    padded = Array(chunk.prefix(Self.chunkSamples))
                } else {
                    padded = chunk + [Float](repeating: 0, count: Self.chunkSamples - chunk.count)
                }
                let res = try await silero.processStreamingChunk(padded, state: vadStreamState)
                vadStreamState = res.state
                let prob = res.probability
                return Decision(stage1Awake: true, isSpeech: prob >= 0.48, score: prob)
            } catch {
                // Fall back to deterministic DSP Stage 2 if CoreML fails transiently.
            }
        }
        let (speech, score) = evaluateDSPStage2(chunk, bp: s1.bp, subBpRMS: s1.subBpRMS)
        return Decision(stage1Awake: true, isSpeech: speech, score: score)
    }

    private func evaluateStage1(_ chunk: [Float]) -> (awake: Bool, bp: [Float], subBpRMS: [Float]) {
        guard chunk.count >= Self.subFrameSamples else { return (false, [], []) }
        let bp = filter?.process(chunk) ?? chunk
        let nSub = chunk.count / Self.subFrameSamples
        var subBpRMS = [Float](repeating: 0, count: nSub)

        bp.withUnsafeBufferPointer { bpBuf in
            guard let base = bpBuf.baseAddress else { return }
            for i in 0..<nSub {
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: i * Self.subFrameSamples), 1, &rms, vDSP_Length(Self.subFrameSamples))
                subBpRMS[i] = rms
            }
        }
        markClicks(in: chunk, steps: &subBpRMS)
        let maxSubBp = subBpRMS.max() ?? 0

        var chunkFullRMS: Float = 0
        var chunkBpRMS: Float = 0
        chunk.withUnsafeBufferPointer {
            vDSP_rmsqv($0.baseAddress!, 1, &chunkFullRMS, vDSP_Length(chunk.count))
        }
        bp.withUnsafeBufferPointer {
            vDSP_rmsqv($0.baseAddress!, 1, &chunkBpRMS, vDSP_Length(bp.count))
        }
        let voiceRatio = chunkBpRMS / max(chunkFullRMS, 1e-6)

        // Asymmetric adaptive noise floor update on lower-quartile subframes.
        let sortedSub = subBpRMS.sorted()
        let p25 = sortedSub[min(sortedSub.count - 1, max(0, sortedSub.count / 4))]
        if p25 < noiseFloor * 1.8 {
            noiseFloor = noiseFloor * 0.94 + p25 * 0.06
        } else {
            noiseFloor = min(0.012, noiseFloor * 1.002)
        }
        noiseFloor = max(0.0012, min(0.012, noiseFloor))

        let standard = max(noiseFloor * 2.4, 0.0055)
        let threshold = voice?.onsetThreshold(standard: standard, noiseRMS: noiseFloor) ?? standard
        let hit = maxSubBp >= threshold && voiceRatio >= 0.42
        let dur = Double(chunk.count) / Self.sampleRate
        if hit {
            stage1CooldownSeconds = 5.0
        } else {
            stage1CooldownSeconds = max(0, stage1CooldownSeconds - dur)
        }
        return (hit || stage1CooldownSeconds > 0, bp, subBpRMS)
    }

    private func evaluateDSPStage2(_ chunk: [Float], bp: [Float], subBpRMS: [Float]) -> (Bool, Float) {
        guard !subBpRMS.isEmpty else { return (false, 0) }
        let activeThr = activeThreshold
        let activeCount = subBpRMS.filter { $0 >= activeThr }.count
        let activeFrac = Float(activeCount) / Float(subBpRMS.count)
        guard activeFrac >= 0.25 else { return (false, 0.1) }

        // Speech-band envelope modulation & ZCR check (rejects steady fans, hiss, rain, and clicks).
        var mean: Float = 0
        for v in subBpRMS { mean += v }
        mean /= Float(subBpRMS.count)
        var variance: Float = 0
        for v in subBpRMS {
            let d = v - mean
            variance += d * d
        }
        let cv = sqrtf(variance / Float(subBpRMS.count)) / max(mean, 1e-5)

        // Zero-crossing rate on voice-band signal (speech sits roughly 0.03...0.30 at 16 kHz).
        var zc = 0
        for i in 1..<bp.count {
            if (bp[i] >= 0) != (bp[i - 1] >= 0) { zc += 1 }
        }
        let zcr = Float(zc) / Float(max(1, bp.count - 1))

        // Speech has syllable-scale modulation (cv >= 0.18) or strong SNR (>= 4.5x floor) within voice ZCR.
        let peakSub = subBpRMS.max() ?? 0
        let strongSNR = peakSub >= max(noiseFloor * 4.5, 0.014)
        let isSpeech = (zcr >= 0.025 && zcr <= 0.34) && (cv >= 0.16 || strongSNR)
        let score: Float = isSpeech ? min(1.0, activeFrac * 0.6 + min(0.4, cv)) : 0.2
        return (isSpeech, score)
    }
}

// MARK: - Streaming Episode & Bounded Slice State Machine

struct AmbientSliceConfig: Sendable {
    var preRollSeconds: Double = 3.0
    var onsetMinChunks: Int = 2           // >= 512 ms confirmed speech onset
    var minSliceSpeechSeconds: Double = 1.2
    var silenceSliceSeconds: Double = 35.0
    var episodeGapSeconds: Double = 240.0 // 4 minutes separates distinct episodes
    var softMaxSliceSeconds: Double = 600.0
    var hardMaxSliceSeconds: Double = 720.0
    var rollingPauseSeconds: Double = 1.5
    var rollingOverlapSeconds: Double = 25.0
    /// Soft / hard cut for the first slice of an episode (defaults match the later-slice caps).
    var firstSliceSoftMaxSeconds: Double = 600.0
    var firstSliceHardMaxSeconds: Double = 720.0
    /// Short-slice guard: a silence seal before `longSilenceSealSeconds` requires this much
    /// confirmed speech in the slice (0 = any silence run of `silenceSliceSeconds` seals).
    var minSpeechForShortSilenceSealSeconds: Double = 0
    /// Silence that always seals, whatever the slice's speech content.
    var longSilenceSealSeconds: Double = 35.0

    static let `default` = AmbientSliceConfig()

    /// This config with a resource tier's cadence applied (pre-roll, onset, episode gap kept).
    func applying(_ cadence: AmbientCadence) -> AmbientSliceConfig {
        var c = self
        c.firstSliceSoftMaxSeconds = cadence.firstSliceSoftMaxSeconds
        c.firstSliceHardMaxSeconds = cadence.firstSliceHardMaxSeconds
        c.softMaxSliceSeconds = cadence.softMaxSliceSeconds
        c.hardMaxSliceSeconds = cadence.hardMaxSliceSeconds
        c.rollingOverlapSeconds = cadence.overlapSeconds
        c.silenceSliceSeconds = cadence.silenceSliceSeconds
        c.minSpeechForShortSilenceSealSeconds = cadence.minSpeechForShortSilenceSealSeconds
        c.longSilenceSealSeconds = cadence.longSilenceSealSeconds
        return c
    }
}

struct SealedAudioSlice: Sendable {
    enum Trigger: String, Codable, Sendable {
        case silence
        case rollingPause = "rolling_pause"
        case rollingHard = "rolling_hard"
        case eof
        case manualFlush = "manual_flush"
    }

    let index: Int
    let episodeIndex: Int
    let startSeconds: Double
    let endSeconds: Double
    let overlapPrefixSeconds: Double
    let trigger: Trigger
    let confirmedSpeechSeconds: Double
    let primarySamples: [Float]
    let secondaryMicSamples: [Float]?
    /// Absolute machine-clock second at which this slice's episode began (`startSeconds` and
    /// `endSeconds` stay on the absolute clock so `MeetingReplayRunner` keeps its file clock).
    var episodeStartSeconds: Double = 0
    /// Episode-relative sample offsets at 16 kHz (0 = first pre-roll sample of the episode).
    /// Both 0 means "not provided" (hand-built slices); use the `episodeRelative*` accessors.
    var startSample: Int64 = 0
    var endSample: Int64 = 0
    /// Leading samples already committed by the previous rolling slice (the 25 s overlap tail).
    var overlapPrefixSamples: Int64 = 0
    /// Optional explicit wall-clock UNIX timestamp (seconds) corresponding to sample 0 of this slice
    /// (used for deterministic VAD-span alignment in tests; nil falls back to episode clock).
    var wallClockStart: Double? = nil

    static let sampleRate: Double = 16_000

    /// Returns a copy of this slice with replaced PCM sample buffers (e.g. after muted-peer audio scrubbing).
    func withAudio(primary: [Float], secondary: [Float]?) -> SealedAudioSlice {
        SealedAudioSlice(
            index: index,
            episodeIndex: episodeIndex,
            startSeconds: startSeconds,
            endSeconds: endSeconds,
            overlapPrefixSeconds: overlapPrefixSeconds,
            trigger: trigger,
            confirmedSpeechSeconds: confirmedSpeechSeconds,
            primarySamples: primary,
            secondaryMicSamples: secondary,
            episodeStartSeconds: episodeStartSeconds,
            startSample: startSample,
            endSample: endSample,
            overlapPrefixSamples: overlapPrefixSamples,
            wallClockStart: wallClockStart
        )
    }

    /// This slice without anything after `seconds` of it. Nil when that leaves nothing the slice
    /// before it does not already have.
    func cut(atSeconds seconds: Double) -> SealedAudioSlice? {
        let count = min(primarySamples.count, max(0, Int((seconds * Self.sampleRate).rounded(.down))))
        guard count > 0, Int64(count) > resolvedOverlapPrefixSamples else { return nil }
        guard count < primarySamples.count else { return self }
        let length = Double(count) / Self.sampleRate
        return SealedAudioSlice(
            index: index, episodeIndex: episodeIndex, startSeconds: startSeconds, endSeconds: startSeconds + length,
            overlapPrefixSeconds: overlapPrefixSeconds, trigger: trigger,
            confirmedSpeechSeconds: min(confirmedSpeechSeconds, length),
            primarySamples: Array(primarySamples.prefix(count)),
            secondaryMicSamples: secondaryMicSamples.map { Array($0.prefix(count)) },
            episodeStartSeconds: episodeStartSeconds, startSample: startSample,
            endSample: hasSampleClock ? startSample + Int64(count) : 0,
            overlapPrefixSamples: overlapPrefixSamples, wallClockStart: wallClockStart)
    }

    private var hasSampleClock: Bool { startSample != 0 || endSample != 0 }

    /// Slice start on the zero-anchored episode clock.
    var episodeRelativeStartSeconds: Double {
        hasSampleClock ? Double(startSample) / Self.sampleRate : max(0, startSeconds - episodeStartSeconds)
    }

    /// Slice end on the zero-anchored episode clock.
    var episodeRelativeEndSeconds: Double {
        hasSampleClock ? Double(endSample) / Self.sampleRate : max(0, endSeconds - episodeStartSeconds)
    }

    var episodeRelativeStartSample: Int64 {
        hasSampleClock ? startSample : Int64((episodeRelativeStartSeconds * Self.sampleRate).rounded())
    }

    var resolvedOverlapPrefixSamples: Int64 {
        overlapPrefixSamples > 0 ? overlapPrefixSamples : Int64((overlapPrefixSeconds * Self.sampleRate).rounded())
    }
}

/// The audio of a slice that is still open, on the zero-anchored episode clock (16 kHz samples).
struct UncommittedAudioTail: Sendable {
    let episodeIndex: Int
    let startSample: Int64
    let endSample: Int64
    /// Leading samples the previous rolling slice already holds (its overlap tail).
    let overlapPrefixSamples: Int64
    let primarySamples: [Float]
    let secondaryMicSamples: [Float]?

    var episodeRelativeStartSeconds: Double { Double(startSample) / SealedAudioSlice.sampleRate }
    var episodeRelativeEndSeconds: Double { Double(endSample) / SealedAudioSlice.sampleRate }
}

struct AmbientVADMetrics: Codable, Equatable, Sendable {
    var totalWallSeconds: Double = 0
    var stage1AwakeSeconds: Double = 0
    var stage2SpeechSeconds: Double = 0
    var writtenAudioSeconds: Double = 0
    var discardedShortBursts: Int = 0
    var sliceCount: Int = 0
    var episodeCount: Int = 0
}

/// Unified streaming state machine driving both live Always-On Ambient capture and file-backed
/// replay (`yap-helper meeting-replay`). Guarantees:
/// - **0 bytes written during silence** (only a bounded 3.0 s circular RAM pre-roll runs while IDLE).
/// - **Zero clipped first syllables** (3.0 s pre-roll flushes cleanly upon confirmed speech onset).
/// - **Two-timer continuity** (`T_slice_silence = 35 s` flushes incremental slices; `T_episode_gap = 4 min`
///   closes an episode; rolling cuts at `10 min` pause / `12 min` hard cap with `25 s` overlap).
final class AmbientSliceStateMachine {
    enum State: String, Sendable {
        case idle
        case active
    }

    private(set) var config: AmbientSliceConfig
    let isDualChannel: Bool
    private(set) var state: State = .idle
    private(set) var metrics = AmbientVADMetrics()

    private let chunkDuration = Double(TwoStageSpeechGate.chunkSamples) / TwoStageSpeechGate.sampleRate
    private var preRollChunks: Int

    private var prePrimary: [[Float]] = []
    private var preMic: [[Float]] = []
    private var bufPrimary: [[Float]] = []
    private var bufMic: [[Float]] = []
    /// Which chunks of `bufPrimary` somebody spoke in.
    private var bufSpeech: [Bool] = []

    private var cursorSeconds: Double = 0
    private var sliceStartSeconds: Double = 0
    private var sliceOverlapPrefix: Double = 0
    // Sample-exact clocks (16 kHz) so padded episode audio lines up 1:1 with wall clock.
    private var cursorSamples: Int64 = 0
    private var sliceStartSample: Int64 = 0
    private var sliceOverlapPrefixSamples: Int64 = 0
    private var episodeStartSample: Int64 = 0
    private var episodeStarted = false
    private var episodeHasSlices = false
    private var pendingEpisodeBreak = false
    private var sliceConfirmedSpeech: Double = 0
    private var silenceRunSeconds: Double = 0
    private var onsetStreak: Int = 0
    private var lastSpeechEndSeconds: Double?
    private var currentEpisodeIndex: Int = 0
    private var nextSliceIndex: Int = 0
    private var episodeIds: Set<Int> = []

    init(config: AmbientSliceConfig = .default, isDualChannel: Bool = false) {
        self.config = config
        self.isDualChannel = isDualChannel
        self.preRollChunks = max(1, Int((config.preRollSeconds / chunkDuration).rounded()))
    }

    /// Switches slice cadence (resource tier change). Takes effect at the next boundary check;
    /// the overlap is resolved per seal, so an open slice is never cut retroactively.
    func applyCadence(_ cadence: AmbientCadence) {
        config = config.applying(cadence)
    }

    /// Overlap carried into the next rolling slice, resolved at seal time.
    var overlapChunks: Int {
        max(4, Int((config.rollingOverlapSeconds / chunkDuration).rounded()))
    }

    /// True while the open (or next) slice is the first one of its episode.
    var isFirstSliceOfEpisode: Bool { !episodeHasSlices }

    /// Discards the idle pre-roll (hold-to-talk dictation / TTS must never leak into Ambient).
    func clearPreRoll() {
        guard state == .idle else { return }
        prePrimary.removeAll(keepingCapacity: true)
        preMic.removeAll(keepingCapacity: true)
        onsetStreak = 0
    }

    /// Scrubs Tier 0 RAM pre-roll and active unsealed buffers immediately (used by Privacy "Forget").
    func scrubInMemoryBuffers() {
        prePrimary.removeAll()
        preMic.removeAll()
        bufPrimary.removeAll()
        bufMic.removeAll()
        bufSpeech.removeAll()
        sliceConfirmedSpeech = 0
        sliceOverlapPrefix = 0
        silenceRunSeconds = 0
        onsetStreak = 0
        sliceOverlapPrefixSamples = 0
        state = .idle
    }

    /// Takes back the newest `seconds` of audio, whoever is in it: somebody nearby is in Ghost Mode.
    /// What was heard before can still be sealed. The clocks go on, as the time has passed.
    func trimTail(seconds: Double) {
        guard seconds > 0 else { return }
        let dropped = Int((seconds / chunkDuration).rounded(.up))
        prePrimary.removeLast(min(dropped, prePrimary.count))
        preMic.removeLast(min(dropped, preMic.count))
        onsetStreak = 0
        guard state == .active else { return }
        let kept = max(0, bufPrimary.count - dropped)
        // The overlap of a rolling cut is in the slice before this one already.
        guard Int64(bufPrimary.prefix(kept).reduce(0) { $0 + $1.count }) > sliceOverlapPrefixSamples else {
            scrubInMemoryBuffers()
            return
        }
        bufPrimary = Array(bufPrimary.prefix(kept))
        bufMic = Array(bufMic.prefix(kept))
        bufSpeech = Array(bufSpeech.prefix(kept))
        sliceConfirmedSpeech = min(sliceConfirmedSpeech, Double(bufSpeech.filter { $0 }.count) * chunkDuration)
        silenceRunSeconds = 0
    }

    /// Forces the next sealed audio into a fresh episode (Mute, Sleep, a manual meeting, or the
    /// 3 h spool cap). While a slice is active its buffered audio moves into the new episode with
    /// no overlap prefix; while idle the next speech onset starts the new episode.
    func breakEpisode() {
        if state == .active {
            if episodeHasSlices { currentEpisodeIndex += 1 }
            episodeHasSlices = false
            episodeStartSample = sliceStartSample
            sliceOverlapPrefix = 0
            sliceOverlapPrefixSamples = 0
        } else {
            pendingEpisodeBreak = true
        }
    }

    /// Seconds elapsed on the current episode's zero-anchored clock (cursor − episode start).
    var episodeElapsedSeconds: Double {
        Double(max(0, cursorSamples - episodeStartSample)) / TwoStageSpeechGate.sampleRate
    }

    /// Monotonic 16 kHz sample cursor across idle + active capture.
    var currentCursorSamples: Int64 { cursorSamples }
    /// Monotonic 16 kHz sample index where the current episode started.
    var currentEpisodeStartSample: Int64 { episodeStartSample }
    /// Monotonic 16 kHz sample index where the current slice started.
    var currentSliceStartSample: Int64 { sliceStartSample }

    /// Advances the idle clock when zero-timer HAL deep quiet sleep skipped `seconds` of silence,
    /// keeping `cursorSamples`, `secondsSinceLastSeal`, and padded episode audio 1:1 with wall clock.
    func advanceIdleSilence(seconds: Double) {
        guard state == .idle, seconds > 0 else { return }
        let samples = Int64((seconds * TwoStageSpeechGate.sampleRate).rounded())
        guard samples > 0 else { return }
        let exactSec = Double(samples) / TwoStageSpeechGate.sampleRate
        cursorSamples += samples
        cursorSeconds += exactSec
        metrics.totalWallSeconds += exactSec
        prePrimary.removeAll(keepingCapacity: true)
        preMic.removeAll(keepingCapacity: true)
        onsetStreak = 0
    }

    /// Absolute machine-clock second the current episode started at.
    var currentEpisodeStartSeconds: Double { Double(episodeStartSample) / TwoStageSpeechGate.sampleRate }

    /// Seconds since the last sealed slice ended (nil before any slice). Used to close episodes
    /// once `episodeGapSeconds` of quiet have passed.
    var secondsSinceLastSeal: Double? {
        lastSpeechEndSeconds.map { max(0, cursorSeconds - $0) }
    }

    var episodeIndex: Int { currentEpisodeIndex }

    /// Feeds one 256 ms tick (4096 samples) of primary (and optional mic) audio + VAD flags.
    /// Returns a sealed `SealedAudioSlice` whenever a slice boundary fires (otherwise `nil`).
    func ingest(
        primary: [Float],
        secondaryMic: [Float]? = nil,
        stage1Awake: Bool,
        isSpeech: Bool
    ) -> SealedAudioSlice? {
        let cdur = Double(primary.count) / TwoStageSpeechGate.sampleRate
        let cSamples = Int64(primary.count)
        metrics.totalWallSeconds += cdur
        if stage1Awake { metrics.stage1AwakeSeconds += cdur }
        if isSpeech { metrics.stage2SpeechSeconds += cdur }

        if state == .idle {
            prePrimary.append(primary)
            if prePrimary.count > preRollChunks { prePrimary.removeFirst() }
            if isDualChannel, let secondaryMic {
                preMic.append(secondaryMic)
                if preMic.count > preRollChunks { preMic.removeFirst() }
            }

            if isSpeech {
                onsetStreak += 1
                if onsetStreak >= config.onsetMinChunks {
                    let gapElapsed = lastSpeechEndSeconds.map { (cursorSeconds - $0) >= config.episodeGapSeconds } ?? false
                    let preSamples = Int64(prePrimary.reduce(0) { $0 + $1.count })
                    let preDur = Double(preSamples) / TwoStageSpeechGate.sampleRate
                    sliceStartSeconds = max(0, cursorSeconds + cdur - preDur)
                    sliceStartSample = max(0, cursorSamples + cSamples - preSamples)
                    if !episodeStarted || gapElapsed || pendingEpisodeBreak {
                        if episodeHasSlices { currentEpisodeIndex += 1 }
                        episodeHasSlices = false
                        episodeStarted = true
                        pendingEpisodeBreak = false
                        episodeStartSample = sliceStartSample
                    }
                    sliceOverlapPrefix = 0
                    sliceOverlapPrefixSamples = 0
                    bufPrimary = prePrimary
                    bufSpeech = prePrimary.indices.map { $0 >= prePrimary.count - onsetStreak }
                    bufMic = isDualChannel ? preMic : []
                    prePrimary.removeAll(keepingCapacity: true)
                    preMic.removeAll(keepingCapacity: true)
                    sliceConfirmedSpeech = Double(onsetStreak) * cdur
                    silenceRunSeconds = 0
                    onsetStreak = 0
                    state = .active
                }
            } else {
                onsetStreak = 0
            }
            cursorSeconds += cdur
            cursorSamples += cSamples
            return nil
        }

        // ACTIVE state
        bufPrimary.append(primary)
        bufSpeech.append(isSpeech)
        if isDualChannel, let secondaryMic {
            bufMic.append(secondaryMic)
        }
        if isSpeech {
            sliceConfirmedSpeech += cdur
            silenceRunSeconds = 0
        } else {
            silenceRunSeconds += cdur
        }

        let sliceDur = Double(bufPrimary.reduce(0) { $0 + $1.count }) / TwoStageSpeechGate.sampleRate
        cursorSeconds += cdur
        cursorSamples += cSamples

        let longSilence = max(config.silenceSliceSeconds, config.longSilenceSealSeconds)
        if silenceRunSeconds >= longSilence
            || (silenceRunSeconds >= config.silenceSliceSeconds
                && sliceConfirmedSpeech >= config.minSpeechForShortSilenceSealSeconds)
        {
            return seal(trigger: .silence, keepRollingTail: false)
        }
        let first = !episodeHasSlices
        let softMax = first ? config.firstSliceSoftMaxSeconds : config.softMaxSliceSeconds
        let hardMax = first ? config.firstSliceHardMaxSeconds : config.hardMaxSliceSeconds
        if sliceDur >= softMax && silenceRunSeconds >= config.rollingPauseSeconds {
            return seal(trigger: .rollingPause, keepRollingTail: true)
        }
        if sliceDur >= hardMax {
            return seal(trigger: .rollingHard, keepRollingTail: true)
        }
        return nil
    }

    /// A copy of the open (unsealed) slice's audio for Quick Catch-Up, newest `maxSeconds` only.
    /// Strictly read-only: nothing is sealed, cleared or advanced, so the next `ingest` / `finish`
    /// behaves exactly as if this was never called. Nil while idle (the pre-roll is not speech).
    func peekUncommittedAudioTail(maxSeconds: Double? = nil) -> UncommittedAudioTail? {
        guard state == .active, !bufPrimary.isEmpty else { return nil }
        var chunks = bufPrimary[...]
        var micChunks = bufMic[...]
        let dual = isDualChannel && bufMic.count == bufPrimary.count
        var skippedSamples: Int64 = 0
        if let maxSeconds {
            let keep = max(1, Int((max(0, maxSeconds) / chunkDuration).rounded(.up)))
            if chunks.count > keep {
                let dropped = chunks.count - keep
                skippedSamples = Int64(chunks.prefix(dropped).reduce(0) { $0 + $1.count })
                chunks = chunks.dropFirst(dropped)
                if dual { micChunks = micChunks.dropFirst(dropped) }
            }
        }
        var primary = flatten(Array(chunks))
        var secondary: [Float]? = dual ? flatten(Array(micChunks)) : nil
        if let s = secondary, s.count != primary.count {
            let n = min(primary.count, s.count)
            primary = Array(primary.prefix(n))
            secondary = Array(s.prefix(n))
        }
        guard !primary.isEmpty else { return nil }
        let start = max(0, sliceStartSample - episodeStartSample) + skippedSamples
        return UncommittedAudioTail(
            episodeIndex: currentEpisodeIndex,
            startSample: start,
            endSample: start + Int64(primary.count),
            overlapPrefixSamples: max(0, sliceOverlapPrefixSamples - skippedSamples),
            primarySamples: primary,
            secondaryMicSamples: secondary)
    }

    /// Flushes any active slice at EOF, sleep, or manual stop.
    func finish(trigger: SealedAudioSlice.Trigger = .eof) -> SealedAudioSlice? {
        guard state == .active, !bufPrimary.isEmpty else { return nil }
        return seal(trigger: trigger, keepRollingTail: false)
    }

    private func seal(trigger: SealedAudioSlice.Trigger, keepRollingTail: Bool) -> SealedAudioSlice? {
        var outPrimary = bufPrimary
        var outMic = bufMic

        // Trim trailing dead silence beyond 1.5 s on silence-triggered slices.
        if trigger == .silence && silenceRunSeconds > 2.0 {
            let trimChunks = max(0, Int((silenceRunSeconds - 1.5) / chunkDuration))
            if trimChunks > 0 && trimChunks < bufPrimary.count - 4 {
                outPrimary = Array(bufPrimary.dropLast(trimChunks))
                if isDualChannel && trimChunks < bufMic.count {
                    outMic = Array(bufMic.dropLast(trimChunks))
                }
            }
        }

        if sliceConfirmedSpeech < config.minSliceSpeechSeconds && trigger != .rollingHard {
            metrics.discardedShortBursts += 1
            bufPrimary.removeAll()
            bufMic.removeAll()
            bufSpeech.removeAll()
            sliceConfirmedSpeech = 0
            sliceOverlapPrefix = 0
            sliceOverlapPrefixSamples = 0
            silenceRunSeconds = 0
            state = .idle
            return nil
        }

        let flatPrimary = flatten(outPrimary)
        let flatMic: [Float]? = isDualChannel ? flatten(outMic) : nil
        let sampleCount: Int
        let finalPrimary: [Float]
        let finalMic: [Float]?
        if let m = flatMic {
            let n = min(flatPrimary.count, m.count)
            sampleCount = n
            finalPrimary = Array(flatPrimary.prefix(n))
            finalMic = Array(m.prefix(n))
            metrics.writtenAudioSeconds += (Double(n) / TwoStageSpeechGate.sampleRate) * 2.0
        } else {
            sampleCount = flatPrimary.count
            finalPrimary = flatPrimary
            finalMic = nil
            metrics.writtenAudioSeconds += Double(sampleCount) / TwoStageSpeechGate.sampleRate
        }

        let endSec = sliceStartSeconds + Double(sampleCount) / TwoStageSpeechGate.sampleRate
        let relStartSample = max(0, sliceStartSample - episodeStartSample)
        let slice = SealedAudioSlice(
            index: nextSliceIndex,
            episodeIndex: currentEpisodeIndex,
            startSeconds: sliceStartSeconds,
            endSeconds: endSec,
            overlapPrefixSeconds: sliceOverlapPrefix,
            trigger: trigger,
            confirmedSpeechSeconds: sliceConfirmedSpeech,
            primarySamples: finalPrimary,
            secondaryMicSamples: finalMic,
            episodeStartSeconds: Double(episodeStartSample) / TwoStageSpeechGate.sampleRate,
            startSample: relStartSample,
            endSample: relStartSample + Int64(sampleCount),
            overlapPrefixSamples: sliceOverlapPrefixSamples
        )
        nextSliceIndex += 1
        episodeHasSlices = true
        episodeIds.insert(currentEpisodeIndex)
        metrics.sliceCount = nextSliceIndex
        metrics.episodeCount = episodeIds.count
        lastSpeechEndSeconds = endSec

        if keepRollingTail {
            let ovChunks = overlapChunks
            let tailP = Array(bufPrimary.suffix(ovChunks))
            let tailM = isDualChannel ? Array(bufMic.suffix(ovChunks)) : []
            let tailSamples = Int64(tailP.reduce(0) { $0 + $1.count })
            let tailDur = Double(tailSamples) / TwoStageSpeechGate.sampleRate
            bufPrimary = tailP
            bufSpeech = Array(bufSpeech.suffix(ovChunks))
            bufMic = tailM
            sliceStartSeconds = max(0, cursorSeconds - tailDur)
            sliceStartSample = max(0, cursorSamples - tailSamples)
            sliceOverlapPrefix = tailDur
            sliceOverlapPrefixSamples = tailSamples
            sliceConfirmedSpeech = min(tailDur, 5.0)
            silenceRunSeconds = 0
            state = .active
        } else {
            bufPrimary.removeAll()
            bufMic.removeAll()
            bufSpeech.removeAll()
            sliceConfirmedSpeech = 0
            sliceOverlapPrefix = 0
            sliceOverlapPrefixSamples = 0
            silenceRunSeconds = 0
            state = .idle
        }
        return slice
    }

    private func flatten(_ chunks: [[Float]]) -> [Float] {
        let total = chunks.reduce(0) { $0 + $1.count }
        var out = [Float]()
        out.reserveCapacity(total)
        for c in chunks { out.append(contentsOf: c) }
        return out
    }
}

// MARK: - What Was Heard Before A Moment

/// Everything up to `cutoff` and nothing after it, by time alone.
enum HeardWindow {
    static func segments(_ segments: [MeetingSegment], before cutoff: Double) -> [MeetingSegment] {
        segments.compactMap { segment in
            guard segment.end > cutoff else { return segment }
            let words = segment.words.filter { $0.end <= cutoff }
            guard segment.start < cutoff, let first = words.first, let last = words.last else { return nil }
            var kept = segment
            (kept.start, kept.end) = (first.start, last.end)
            kept.text = words.map(\.text).joined(separator: " ")
            kept.words = words
            return kept
        }
    }
}

extension MeetingTranscriptDocument {
    /// A slice that was being read while the end of its audio was taken back. What was measured of
    /// the voices in it was measured with that end, so none of it is used.
    mutating func dropWindow(from cutoff: Double) {
        segments = HeardWindow.segments(segments, before: cutoff)
        soundEvents.removeAll { $0.end > cutoff }
        let present = Set(segments.map(\.speakerId))
        speakers.removeAll { !present.contains($0.id) }
        for index in speakers.indices { speakers[index].embedding = nil }
        ambientDiagnostics?.dropTextHashes()
    }
}

// MARK: - Cross-Slice Speaker Stitcher (Word-Accurate Seam Dedup + Rejoin Continuity)

/// Maintains speaker identity continuity across bounded rolling slices AND across long silence gaps
/// / participant & host leave-rejoin cycles:
/// - **Rule 0:** Dual-channel `"YOU"` locks to canonical `"YOU"`.
/// - **Tier 1:** Exact overlap-region Hungarian temporal matching (`>= 1.5 s` co-active, guarded by
///   WeSpeaker cosine `>= 0.45`) across rolling cuts.
/// - **Tier 2:** Episode-wide WeSpeaker centroid Hungarian matching with cannot-link constraints
///   (`>= 0.56`) so participants and hosts who leave for 30–60+ min and return keep the same ID.
/// - **Word-accurate seam deduplication:** Snaps `t_cut` to the widest inter-word pause in the safe
///   middle band of the 25 s overlap and word-trims straddling turns cleanly.
/// - **Retroactive consolidation:** Merges disjoint-slice transient over-splits when an episode closes.
final class CrossSliceSpeakerStitcher {
    struct CanonicalSpeaker: Sendable {
        var globalId: String
        var centroid: [Float]?
        var cleanSeconds: Double
        var seenSlices: Set<Int>
        var isYou: Bool
        /// Optional CAM++ centroid (192-d), kept apart from the WeSpeaker `centroid` so the two
        /// embedding spaces are never mixed.
        var auxCentroid: [Float]? = nil
        var auxSeconds: Double = 0
        /// Stable `Speaker N` number assigned when the speaker was first minted (non-You only), or
        /// first shown when fragments are quarantined.
        var displayNumber: Int? = nil
        /// Diarizer probability summed over the seconds it was measured on.
        var posteriorSum: Double = 0
        var posteriorSeconds: Double = 0

        var meanPosterior: Float? { posteriorSeconds > 0 ? Float(posteriorSum / posteriorSeconds) : nil }
    }

    let embedMergeThreshold: Float
    let overlapGuardCosine: Float
    /// When true (Always-On Ambient), `Speaker N` labels are fixed at creation so an open
    /// episode never renumbers speakers between slice commits.
    let stableSpeakerLabels: Bool
    /// When true (Always-On Ambient), a new voice gets no `Speaker N` until `buildDocument` shows it,
    /// and a clip too short for a steady voiceprint neither moves a speaker's centroid nor starts a
    /// speaker next to one it plausibly belongs to.
    let quarantinesFragments: Bool
    private(set) var canonical: [String: CanonicalSpeaker] = [:]
    private var nextSpeakerIndex: Int = 0
    private var nextDisplayNumber: Int = 1
    private var prevSliceEnd: Double = -1
    private var prevSliceSegments: [(speakerId: String, start: Double, end: Double)] = []
    private(set) var committedWords: [MeetingWord] = []
    private(set) var committedSegments: [MeetingSegment] = []
    /// Non-voice sound events on the master episode clock, deduplicated across rolling seams.
    private(set) var committedSoundEvents: [MeetingSoundEvent] = []
    /// Every speaker merge applied so far (`retroactiveConsolidate` or `mergeSpeaker`), oldest first.
    private(set) var mergeLog: [(drop: String, keep: String)] = []

    /// Same-label sound events closer than this across a cut are merged into one span.
    static let soundEventMergeGapSeconds: Double = 1.0
    /// Tier 2: a local speaker with less clean speech than this is "short". A short clip with a
    /// clear best match (lead `>= shortSpeakerClearMargin` over the runner-up) attaches at the
    /// normal `embedMergeThreshold`; only an ambiguous short clip needs `shortSpeakerMergeThreshold`.
    /// (Demanding 0.62 from every noisy far-field clip minted orphan `SPEAKER_08`-style IDs.)
    static let shortSpeakerSeconds: Double = 4.0
    static let shortSpeakerMergeThreshold: Float = 0.62
    static let shortSpeakerClearMargin: Float = 0.08
    /// Embedding-less micro-fragments (no WeSpeaker or CAM++ vector, under
    /// `orphanFragmentMaxSeconds` of speech) attach to the one existing speaker whose turns sit
    /// within `orphanFragmentAttachGapSeconds` of theirs instead of stranding a new `SPEAKER_XX`.
    static let orphanFragmentMaxSeconds: Double = 1.5
    static let orphanFragmentAttachGapSeconds: Double = 2.5
    /// A voiceprint made from less than this says little, but one this far from its neighbour's is
    /// still somebody else.
    static let fragmentDisagreementCosine: Float = 0.35
    /// Consolidation never merges two speakers who talk over each other for more than this
    /// fraction of the quieter speaker's time (protects genuine multi-speaker separation).
    static let consolidationOverlapGuardRatio: Double = 0.15

    /// Tier 2 acceptance bar for one local speaker. `margin` is the lead of its best canonical
    /// match over the runner-up (nil when there is only one candidate).
    static func tier2RequiredScore(
        localSeconds: Double, margin: Float?, embedMergeThreshold: Float
    ) -> Float {
        guard localSeconds < shortSpeakerSeconds else { return embedMergeThreshold }
        if let margin, margin < shortSpeakerClearMargin {
            return max(embedMergeThreshold, shortSpeakerMergeThreshold)
        }
        return embedMergeThreshold
    }

    /// The speaker an embedding-less fragment should join: the only speaker with a turn within
    /// `orphanFragmentAttachGapSeconds` of the fragment, or, when several qualify, the nearest one
    /// if it is at least 1 s closer than the next. Nil when there is no obvious neighbor.
    static func nearestFragmentNeighbor(
        fragment: [(start: Double, end: Double)],
        neighbors: [(start: Double, end: Double, gid: String)],
        maxGapSeconds: Double = orphanFragmentAttachGapSeconds
    ) -> String? {
        guard !fragment.isEmpty else { return nil }
        var bestGap: [String: Double] = [:]
        for f in fragment {
            for n in neighbors {
                let gap = max(0, max(n.start - f.end, f.start - n.end))
                guard gap <= maxGapSeconds else { continue }
                bestGap[n.gid] = min(bestGap[n.gid] ?? .greatestFiniteMagnitude, gap)
            }
        }
        let ranked = bestGap.sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }
        guard let first = ranked.first else { return nil }
        if ranked.count == 1 { return first.key }
        return ranked[1].value - first.value >= 1.0 ? first.key : nil
    }

    init(
        embedMergeThreshold: Float = 0.56, overlapGuardCosine: Float = 0.45, stableSpeakerLabels: Bool = false,
        quarantinesFragments: Bool = false
    ) {
        self.embedMergeThreshold = embedMergeThreshold
        self.overlapGuardCosine = overlapGuardCosine
        self.stableSpeakerLabels = stableSpeakerLabels
        self.quarantinesFragments = quarantinesFragments
    }

    private func newSpeaker(
        embedding: [Float]?, aux: [Float]? = nil, seconds: Double, sliceIndex: Int, isYou: Bool
    ) -> String {
        let gid: String
        if isYou {
            gid = "YOU"
        } else {
            gid = String(format: "SPEAKER_%02d", nextSpeakerIndex)
            nextSpeakerIndex += 1
        }
        let unit = SpeakerVoiceprintStore.unit(embedding)
        canonical[gid] = CanonicalSpeaker(
            globalId: gid,
            centroid: unit,
            cleanSeconds: max(0.5, seconds),
            seenSlices: [sliceIndex],
            isYou: isYou
        )
        if let aux = SpeakerVoiceprintStore.unit(aux) {
            canonical[gid]?.auxCentroid = aux
            canonical[gid]?.auxSeconds = max(0.5, seconds)
        }
        return gid
    }

    /// Seconds-weighted running mean of the CAM++ centroid (dimension-guarded).
    private func updateAuxCentroid(globalId: String, aux: [Float]?, seconds: Double) {
        guard let aux, !aux.isEmpty, var cs = canonical[globalId] else { return }
        if quarantinesFragments, cs.auxCentroid != nil, seconds < Self.orphanFragmentMaxSeconds { return }
        let u = SpeakerVoiceprintStore.normalize(aux)
        guard !u.isEmpty else { return }
        let w = max(0.5, seconds)
        if let existing = cs.auxCentroid, MeetingSpeakerEmbedder.isCompatible(existing, u) {
            let wOld = Float(cs.auxSeconds)
            let wNew = Float(w)
            cs.auxCentroid = SpeakerVoiceprintStore.normalize(zip(existing, u).map { $0 * wOld + $1 * wNew })
            cs.auxSeconds += w
        } else {
            cs.auxCentroid = u
            cs.auxSeconds = w
        }
        canonical[globalId] = cs
    }

    /// CAM++ cosine between a local speaker and a canonical one, nil when either lacks a vector.
    private func auxCosine(_ local: [Float]?, globalId: String) -> Float? {
        guard let local, let global = canonical[globalId]?.auxCentroid else { return nil }
        return MeetingSpeakerEmbedder.guardedCosine(local, global)
    }

    private func updateCentroid(globalId: String, embedding: [Float]?, seconds: Double, sliceIndex: Int) {
        guard var cs = canonical[globalId] else { return }
        cs.seenSlices.insert(sliceIndex)
        let isUnsteady = quarantinesFragments && cs.centroid != nil && seconds < Self.orphanFragmentMaxSeconds
        if !isUnsteady, let u = SpeakerVoiceprintStore.unit(embedding) {
            let w = max(0.5, seconds)
            if let existing = cs.centroid, existing.count == u.count {
                var merged = [Float](repeating: 0, count: u.count)
                let wOld = Float(cs.cleanSeconds)
                let wNew = Float(w)
                for k in 0..<u.count {
                    merged[k] = existing[k] * wOld + u[k] * wNew
                }
                cs.centroid = SpeakerVoiceprintStore.normalize(merged)
                cs.cleanSeconds += w
            } else {
                cs.centroid = u
                cs.cleanSeconds = w
            }
        }
        canonical[globalId] = cs
    }

    /// Ingests one finalized slice `doc` starting at `sliceStartSeconds` on the master episode clock.
    /// Returns the `localSpeakerId -> globalSpeakerId` mapping applied to this slice.
    /// `guardedIds` (you, in a slice heard while nobody was at the Mac) take in a voice, on any
    /// tier, only at `AmbientSelfPolicy.unattendedStitchCosine` and when `mayJoinGuarded` agrees.
    /// A voice that can't be compared never joins them.
    @discardableResult
    func ingestSlice(
        sliceIndex: Int,
        sliceStartSeconds: Double,
        sliceEndSeconds: Double,
        overlapPrefixSeconds: Double,
        doc: MeetingTranscriptDocument,
        auxEmbeddings: [String: [Float]] = [:],
        guardedIds: Set<String> = [],
        mayJoinGuarded: ((_ localId: String, _ globalId: String) -> Bool)? = nil
    ) -> [String: String] {
        var localSpks: [String: (emb: [Float]?, sec: Double, isYou: Bool)] = [:]
        for spk in doc.speakers where !spk.id.hasPrefix(AmbientSliceScrubber.mutedSpeakerIdPrefix) {
            let emb = SpeakerVoiceprintStore.unit(spk.embedding)
            let isYou = spk.isYou || spk.id == "YOU"
            localSpks[spk.id] = (emb, max(0.5, spk.totalSpeakingSeconds), isYou)
        }
        for seg in doc.segments where !seg.isPeerMuted && localSpks[seg.speakerId] == nil {
            localSpks[seg.speakerId] = (nil, max(0.5, seg.end - seg.start), seg.speakerId == "YOU")
        }

        var localToGlobal: [String: String] = [:]
        var usedGlobals: Set<String> = []

        func mayJoin(_ sid: String, _ gid: String) -> Bool {
            guard guardedIds.contains(gid) else { return true }
            guard let voice = localSpks[sid]?.emb, let theirs = canonical[gid]?.centroid,
                  SpeakerVoiceprintStore.cosine(voice, theirs) >= AmbientSelfPolicy.unattendedStitchCosine
            else { return false }
            return mayJoinGuarded?(sid, gid) ?? true
        }

        // 0. Dedicated dual-channel "YOU" lock.
        for (sid, info) in localSpks where info.isYou {
            if canonical["YOU"] == nil {
                _ = newSpeaker(
                    embedding: info.emb, aux: auxEmbeddings[sid], seconds: info.sec, sliceIndex: sliceIndex, isYou: true)
            } else {
                updateCentroid(globalId: "YOU", embedding: info.emb, seconds: info.sec, sliceIndex: sliceIndex)
                updateAuxCentroid(globalId: "YOU", aux: auxEmbeddings[sid], seconds: info.sec)
            }
            localToGlobal[sid] = "YOU"
            usedGlobals.insert("YOU")
        }

        let currAbsSegs: [(speakerId: String, start: Double, end: Double)] = doc.segments
            .filter { !$0.isPeerMuted }
            .map { ($0.speakerId, sliceStartSeconds + $0.start, sliceStartSeconds + $0.end) }

        // Tier 1: Exact temporal overlap Hungarian matching for rolling cuts.
        if overlapPrefixSeconds >= 5.0 && !prevSliceSegments.isEmpty {
            let ovStart = sliceStartSeconds
            let ovEnd = min(sliceStartSeconds + overlapPrefixSeconds, prevSliceEnd)
            if ovEnd - ovStart >= 3.0 {
                let prevGids = Array(Set(
                    prevSliceSegments
                        .filter { $0.speakerId != "YOU" && $0.end > ovStart && $0.start < ovEnd }
                        .map(\.speakerId)
                )).sorted()
                let currSids = Array(Set(
                    currAbsSegs
                        .filter { localToGlobal[$0.speakerId] == nil && $0.end > ovStart && $0.start < ovEnd }
                        .map(\.speakerId)
                )).sorted()

                if !prevGids.isEmpty && !currSids.isEmpty {
                    let n = max(currSids.count, prevGids.count)
                    var coMatrix = [Double](repeating: 0, count: n * n)
                    var maxCo = 0.0
                    for (i, csid) in currSids.enumerated() {
                        let cIv = currAbsSegs
                            .filter { $0.speakerId == csid && $0.end > ovStart && $0.start < ovEnd }
                            .map { (max(ovStart, $0.start), min(ovEnd, $0.end)) }
                        for (j, pgid) in prevGids.enumerated() {
                            let pIv = prevSliceSegments
                                .filter { $0.speakerId == pgid && $0.end > ovStart && $0.start < ovEnd }
                                .map { (max(ovStart, $0.start), min(ovEnd, $0.end)) }
                            var co = 0.0
                            for a in cIv {
                                for b in pIv {
                                    let d = min(a.1, b.1) - max(a.0, b.0)
                                    if d > 0 { co += d }
                                }
                            }
                            coMatrix[i * n + j] = co
                            if co > maxCo { maxCo = co }
                        }
                    }
                    let scale = 1_000.0
                    let ceilVal = Int((maxCo * scale).rounded()) + 1
                    var cost = [Int](repeating: ceilVal, count: n * n)
                    for r in 0..<currSids.count {
                        for c in 0..<prevGids.count {
                            cost[r * n + c] = max(0, ceilVal - Int((coMatrix[r * n + c] * scale).rounded()))
                        }
                    }
                    let assign = MeetingDiarizerRunner.solveHungarian(costSquare: cost, n: n)
                    for r in 0..<currSids.count {
                        let c = assign[r]
                        guard c < prevGids.count else { continue }
                        let coSec = coMatrix[r * n + c]
                        guard coSec >= 1.5 else { continue }
                        let csid = currSids[r]
                        let pgid = prevGids[c]
                        guard !usedGlobals.contains(pgid), mayJoin(csid, pgid) else { continue }
                        let cEmb = localSpks[csid]?.emb
                        let pEmb = canonical[pgid]?.centroid
                        let ws: Float? = (cEmb != nil && pEmb != nil) ? SpeakerVoiceprintStore.cosine(cEmb!, pEmb!) : nil
                        if let ws {
                            let fused = MeetingSpeakerEmbedder.stitchSimilarity(
                                wespeaker: ws, campPlus: auxCosine(auxEmbeddings[csid], globalId: pgid),
                                threshold: overlapGuardCosine)
                            if fused < overlapGuardCosine { continue }
                        }
                        localToGlobal[csid] = pgid
                        usedGlobals.insert(pgid)
                        updateCentroid(
                            globalId: pgid, embedding: cEmb, seconds: localSpks[csid]?.sec ?? 1.0,
                            sliceIndex: sliceIndex)
                        updateAuxCentroid(globalId: pgid, aux: auxEmbeddings[csid], seconds: localSpks[csid]?.sec ?? 1.0)
                    }
                }
            }
        }

        // Tier 2: Global WeSpeaker centroid Hungarian matching with cannot-link constraints.
        let unmatchedLocal = localSpks.keys.filter { localToGlobal[$0] == nil }.sorted()
        let availGlobal = canonical.keys
            .filter { gid in
                guard !usedGlobals.contains(gid), let cs = canonical[gid] else { return false }
                return !cs.isYou && (cs.centroid != nil || cs.auxCentroid != nil)
            }
            .sorted()

        if !unmatchedLocal.isEmpty && !availGlobal.isEmpty {
            let n = max(unmatchedLocal.count, availGlobal.count)
            var sim = [Float](repeating: -1, count: n * n)
            for (i, sid) in unmatchedLocal.enumerated() {
                let emb = localSpks[sid]?.emb
                let aux = auxEmbeddings[sid]
                guard emb != nil || aux != nil else { continue }
                for (j, gid) in availGlobal.enumerated() {
                    var ws: Float? = nil
                    if let emb, let cEmb = canonical[gid]?.centroid, MeetingSpeakerEmbedder.isCompatible(emb, cEmb) {
                        ws = SpeakerVoiceprintStore.cosine(emb, cEmb)
                    }
                    // CAM++ (when present) rescues borderline or vetoes doubtful WeSpeaker matches.
                    sim[i * n + j] = MeetingSpeakerEmbedder.stitchSimilarity(
                        wespeaker: ws, campPlus: auxCosine(aux, globalId: gid), threshold: embedMergeThreshold)
                }
            }
            let scale = 10_000.0
            var cost = [Int](repeating: Int(2.0 * scale), count: n * n)
            for r in 0..<unmatchedLocal.count {
                for c in 0..<availGlobal.count {
                    cost[r * n + c] = Int(((1.0 - Double(sim[r * n + c])) * scale).rounded())
                }
            }
            let assign = MeetingDiarizerRunner.solveHungarian(costSquare: cost, n: n)
            for r in 0..<unmatchedLocal.count {
                let c = assign[r]
                guard c < availGlobal.count else { continue }
                let score = sim[r * n + c]
                let sid = unmatchedLocal[r]
                var runnerUp: Float? = nil
                for j in 0..<availGlobal.count where j != c {
                    let s = sim[r * n + j]
                    if s > -1, s > (runnerUp ?? -1) { runnerUp = s }
                }
                let required = Self.tier2RequiredScore(
                    localSeconds: localSpks[sid]?.sec ?? 0,
                    margin: runnerUp.map { score - $0 },
                    embedMergeThreshold: embedMergeThreshold)
                let gid = availGlobal[c]
                guard score >= required, mayJoin(sid, gid) else { continue }
                localToGlobal[sid] = gid
                usedGlobals.insert(gid)
                updateCentroid(
                    globalId: gid, embedding: localSpks[sid]?.emb, seconds: localSpks[sid]?.sec ?? 1.0,
                    sliceIndex: sliceIndex)
                updateAuxCentroid(globalId: gid, aux: auxEmbeddings[sid], seconds: localSpks[sid]?.sec ?? 1.0)
            }
        }

        // Embedding-less micro-fragments (no vector to match on) are held back from minting: they
        // first try to join the single speaker whose turns sit right next to theirs.
        // With `quarantinesFragments` a vector does not excuse them: made from a second of noise, it
        // is what used to turn every cough into a new speaker.
        func isOrphanFragment(_ sid: String) -> Bool {
            guard let info = localSpks[sid], !info.isYou,
                  quarantinesFragments || (info.emb == nil && (auxEmbeddings[sid] ?? []).isEmpty)
            else { return false }
            let spoken = doc.segments.filter { $0.speakerId == sid }.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
            return max(spoken, doc.speakers.first { $0.id == sid }?.totalSpeakingSeconds ?? 0)
                < Self.orphanFragmentMaxSeconds
        }

        func soundsUnlike(_ sid: String, _ gid: String) -> Bool {
            guard let voice = localSpks[sid]?.emb, let theirs = canonical[gid]?.centroid,
                  voice.count == theirs.count
            else { return false }
            return SpeakerVoiceprintStore.cosine(voice, theirs) < Self.fragmentDisagreementCosine
        }

        // Mint fresh global IDs for genuinely new speakers.
        var minted: [(gid: String, sid: String)] = []
        for sid in localSpks.keys.sorted() where localToGlobal[sid] == nil && !isOrphanFragment(sid) {
            let info = localSpks[sid]!
            let gid = newSpeaker(
                embedding: info.emb, aux: auxEmbeddings[sid], seconds: info.sec, sliceIndex: sliceIndex, isYou: info.isYou)
            localToGlobal[sid] = gid
            usedGlobals.insert(gid)
            if !info.isYou { minted.append((gid, sid)) }
        }
        for sid in localSpks.keys.sorted() where localToGlobal[sid] == nil {
            let fragSegs = currAbsSegs.filter { $0.speakerId == sid }
            var neighbors: [(start: Double, end: Double, gid: String)] = []
            for seg in currAbsSegs where seg.speakerId != sid {
                if let gid = localToGlobal[seg.speakerId] { neighbors.append((seg.start, seg.end, gid)) }
            }
            for seg in committedSegments {
                neighbors.append((seg.start, seg.end, seg.speakerId))
            }
            if let gid = Self.nearestFragmentNeighbor(
                fragment: fragSegs.map { ($0.start, $0.end) },
                neighbors: neighbors.filter {
                    $0.gid != "YOU" && canonical[$0.gid]?.isYou != true && !guardedIds.contains($0.gid)
                }),
                !soundsUnlike(sid, gid)
            {
                localToGlobal[sid] = gid
                updateCentroid(globalId: gid, embedding: nil, seconds: localSpks[sid]?.sec ?? 0.5, sliceIndex: sliceIndex)
                continue
            }
            let info = localSpks[sid]!
            let gid = newSpeaker(
                embedding: info.emb, aux: auxEmbeddings[sid], seconds: info.sec, sliceIndex: sliceIndex, isYou: info.isYou)
            localToGlobal[sid] = gid
            usedGlobals.insert(gid)
            if !info.isYou { minted.append((gid, sid)) }
        }
        for spk in doc.speakers {
            guard let p = spk.diarizerConfidence, p.isFinite, let gid = localToGlobal[spk.id] else { continue }
            let seconds = max(0.1, spk.totalSpeakingSeconds)
            canonical[gid]?.posteriorSum += Double(p) * seconds
            canonical[gid]?.posteriorSeconds += seconds
        }
        // Stable `Speaker N` numbers follow first appearance inside the slice that minted them.
        if !minted.isEmpty, !quarantinesFragments {
            var firstStart: [String: Double] = [:]
            for seg in doc.segments where firstStart[seg.speakerId] == nil || seg.start < firstStart[seg.speakerId]! {
                firstStart[seg.speakerId] = seg.start
            }
            for m in minted.sorted(by: {
                let a = firstStart[$0.sid] ?? .greatestFiniteMagnitude
                let b = firstStart[$1.sid] ?? .greatestFiniteMagnitude
                return a != b ? a < b : $0.gid < $1.gid
            }) {
                canonical[m.gid]?.displayNumber = nextDisplayNumber
                nextDisplayNumber += 1
            }
        }

        // Word-accurate overlap seam cut: snap t_cut to the widest inter-word pause in the middle band.
        var tCut = sliceStartSeconds
        if overlapPrefixSeconds >= 2.0 && !committedWords.isEmpty {
            let ovLo = sliceStartSeconds + min(6.0, overlapPrefixSeconds * 0.25)
            let ovHi = sliceStartSeconds + max(overlapPrefixSeconds - 6.0, overlapPrefixSeconds * 0.75)
            tCut = sliceStartSeconds + overlapPrefixSeconds * 0.5
            let ovWords = committedWords
                .filter { $0.start >= ovLo && $0.start <= ovHi }
                .sorted { $0.start < $1.start }
            var bestGap = 0.0
            if ovWords.count >= 2 {
                for i in 0..<(ovWords.count - 1) {
                    let gap = ovWords[i + 1].start - ovWords[i].end
                    if gap > bestGap {
                        bestGap = gap
                        tCut = 0.5 * (ovWords[i].end + ovWords[i + 1].start)
                    }
                }
            }

            committedWords.removeAll { 0.5 * ($0.start + $0.end) >= tCut }
            var trimmedSegs: [MeetingSegment] = []
            trimmedSegs.reserveCapacity(committedSegments.count)
            for seg in committedSegments {
                if seg.end <= tCut {
                    trimmedSegs.append(seg)
                } else if seg.start < tCut {
                    if !seg.words.isEmpty {
                        let kept = seg.words.filter { 0.5 * ($0.start + $0.end) < tCut }
                        if !kept.isEmpty {
                            // Copy-and-mutate so emotion / emotionScore survive the seam trim.
                            var s = seg
                            s.start = kept[0].start
                            s.end = kept[kept.count - 1].end
                            s.text = kept.map(\.text).joined(separator: " ")
                            s.words = kept
                            trimmedSegs.append(s)
                        }
                    } else if 0.5 * (seg.start + seg.end) < tCut {
                        trimmedSegs.append(seg)
                    }
                }
            }
            committedSegments = trimmedSegs
            committedSoundEvents.removeAll { 0.5 * ($0.start + $0.end) >= tCut }
        }

        // Commit post-cut words & segments onto the master episode clock.
        var mappedPrevForNext: [(speakerId: String, start: Double, end: Double)] = []
        for seg in doc.segments {
            let absStart = sliceStartSeconds + seg.start
            let absEnd = sliceStartSeconds + seg.end

            if seg.isPeerMuted {
                if 0.5 * (absStart + absEnd) >= tCut {
                    var s = seg
                    s.start = absStart
                    s.end = absEnd
                    s.text = ""
                    s.words = []
                    s.emotion = nil
                    s.emotionScore = nil
                    s.isProvisional = false
                    s.isPeerMutedRedaction = true
                    committedSegments.append(s)
                }
                continue
            }

            let gid = localToGlobal[seg.speakerId] ?? seg.speakerId
            mappedPrevForNext.append((gid, absStart, absEnd))

            if !seg.words.isEmpty {
                var relabelled = seg
                for i in relabelled.words.indices { relabelled.words[i].speakerId = gid }
                relabelled.relabelOverlap { localToGlobal[$0] ?? $0 }
                var keptWords: [MeetingWord] = []
                for w in relabelled.words {
                    let ws = sliceStartSeconds + w.start
                    let we = sliceStartSeconds + w.end
                    if 0.5 * (ws + we) >= tCut {
                        keptWords.append(MeetingWord(
                            text: w.text, start: ws, end: we, confidence: w.confidence,
                            speakerId: gid, channel: w.channel, isOverlap: w.isOverlap, language: w.language,
                            overlapWith: w.overlapWith, isTimed: w.isTimed
                        ))
                    }
                }
                guard !keptWords.isEmpty else { continue }
                committedWords.append(contentsOf: keptWords)
                // Copy-and-mutate so emotion / emotionScore (SenseVoice mood) survive stitching.
                var s = relabelled
                s.speakerId = gid
                s.speakerLabel = gid == "YOU" ? "You" : gid
                s.start = keptWords[0].start
                s.end = keptWords[keptWords.count - 1].end
                s.text = keptWords.map(\.text).joined(separator: " ")
                s.words = keptWords
                s.isProvisional = false
                committedSegments.append(s)
            } else if 0.5 * (absStart + absEnd) >= tCut {
                var s = seg
                s.speakerId = gid
                s.speakerLabel = gid == "YOU" ? "You" : gid
                s.start = absStart
                s.end = absEnd
                s.words = []
                s.isProvisional = false
                committedSegments.append(s)
            }
        }
        if committedSegments.contains(where: \.isPeerMuted) {
            committedSegments = AmbientSliceScrubber.collapseConsecutiveRedactions(
                committedSegments.sorted { $0.start < $1.start }
            )
        }

        // Sound events: shift onto the episode clock, drop the pre-cut half of the overlap, and
        // merge same-label/channel hits that straddle the cut (gap <= 1 s).
        let incomingEvents = doc.soundEvents
            .map { ev -> MeetingSoundEvent in
                var e = ev
                e.start = sliceStartSeconds + ev.start
                e.end = sliceStartSeconds + ev.end
                return e
            }
            .filter { 0.5 * ($0.start + $0.end) >= tCut }
            .sorted { $0.start < $1.start }
        for ev in incomingEvents {
            if let idx = committedSoundEvents.lastIndex(where: {
                $0.label == ev.label && $0.channel == ev.channel
                    && ev.start - $0.end <= Self.soundEventMergeGapSeconds && ev.end >= $0.start
            }) {
                committedSoundEvents[idx].end = max(committedSoundEvents[idx].end, ev.end)
                committedSoundEvents[idx].start = min(committedSoundEvents[idx].start, ev.start)
                committedSoundEvents[idx].confidence = max(committedSoundEvents[idx].confidence, ev.confidence)
            } else {
                committedSoundEvents.append(ev)
            }
        }

        prevSliceSegments = mappedPrevForNext
        prevSliceEnd = sliceEndSeconds
        return localToGlobal
    }

    /// Lightweight episode-close consolidation: merges any pair of non-You canonical speakers whose
    /// `seenSlices` are completely disjoint (never co-occurred in any slice) and whose episode-wide
    /// centroids exceed `mergeCosine` (0.68), healing transient early-slice over-splits.
    /// `maxCleanSeconds` (when set) skips pairs where both speakers already have that much clean
    /// speech, unless their cosine reaches `capLiftCosine` (disjoint slices) or
    /// `sameSliceCapLiftCosine` (same slice): a pair that similar is one voice split in two no
    /// matter how long each half talked. Pairs that genuinely talk over each other are never merged.
    @discardableResult
    func retroactiveConsolidate(
        mergeCosine: Float = 0.68,
        sameSliceMergeCosine: Float = 0.75,
        maxCleanSeconds: Double? = nil,
        capLiftCosine: Float? = nil,
        sameSliceCapLiftCosine: Float? = nil,
        canMerge: ((_ a: String, _ b: String) -> Bool)? = nil
    ) -> Int {
        var merges = 0
        while true {
            let ids = canonical.keys.filter { canonical[$0]?.isYou == false }.sorted()
            var bestPair: (keep: String, drop: String, sim: Float)?
            for i in 0..<ids.count {
                guard let a = canonical[ids[i]], let embA = a.centroid else { continue }
                for j in (i + 1)..<ids.count {
                    guard let b = canonical[ids[j]], let embB = b.centroid else { continue }
                    let disjointSlices = a.seenSlices.isDisjoint(with: b.seenSlices)
                    let sim = SpeakerVoiceprintStore.cosine(embA, embB)
                    let threshold = disjointSlices ? mergeCosine : sameSliceMergeCosine
                    guard sim >= threshold, sim > (bestPair?.sim ?? 0) else { continue }
                    if let maxCleanSeconds, min(a.cleanSeconds, b.cleanSeconds) >= maxCleanSeconds {
                        let lift = disjointSlices ? capLiftCosine : sameSliceCapLiftCosine
                        guard let lift, sim >= lift else { continue }
                    }
                    if let canMerge, !canMerge(ids[i], ids[j]) { continue }
                    // Never merge two speakers who genuinely talk at the same time (disjoint-slice
                    // pairs can still share time inside a rolling overlap).
                    let overlapSec = segmentOverlapSeconds(ids[i], ids[j])
                    let minSpeak = max(1.0, min(a.cleanSeconds, b.cleanSeconds))
                    guard overlapSec < minSpeak * Self.consolidationOverlapGuardRatio else { continue }
                    // Keep the speaker with more accumulated clean speech (tie-break by ID).
                    if a.cleanSeconds >= b.cleanSeconds {
                        bestPair = (ids[i], ids[j], sim)
                    } else {
                        bestPair = (ids[j], ids[i], sim)
                    }
                }
            }
            guard let pair = bestPair, mergeSpeaker(drop: pair.drop, into: pair.keep) else {
                break
            }
            merges += 1
        }
        return merges
    }

    /// Light post-commit consolidation for open episodes, stricter than the episode-close pass
    /// (`0.72` across disjoint slices, `0.75` within a slice) so live labels rarely churn.
    /// The old `< 15 s` size cap is lifted at exactly those cosines: a pair that similar is one
    /// voice split in two however long each half talked (e.g. `0.815` at 52 s / 65 s). Pairs that
    /// talk over each other are still never merged.
    @discardableResult
    func lightConsolidate(canMerge: ((_ a: String, _ b: String) -> Bool)? = nil) -> Int {
        retroactiveConsolidate(
            mergeCosine: Self.lightMergeCosine, sameSliceMergeCosine: Self.lightSameSliceMergeCosine,
            maxCleanSeconds: 15,
            capLiftCosine: Self.lightMergeCosine, sameSliceCapLiftCosine: Self.lightSameSliceMergeCosine,
            canMerge: canMerge)
    }

    static let lightMergeCosine: Float = 0.72
    static let lightSameSliceMergeCosine: Float = 0.75

    /// Folds canonical speaker `drop` into `keep`: unions slices, seconds-weights the centroid,
    /// and relabels every committed word / segment (and the overlap matcher's previous slice).
    /// Returns false when either speaker is unknown or they are the same.
    @discardableResult
    func mergeSpeaker(drop: String, into keep: String) -> Bool {
        guard drop != keep, canonical[keep] != nil, let dropSpeaker = canonical.removeValue(forKey: drop) else {
            return false
        }
        if var keepSpeaker = canonical[keep] {
            keepSpeaker.seenSlices.formUnion(dropSpeaker.seenSlices)
            if let eA = keepSpeaker.centroid, let eB = dropSpeaker.centroid, eA.count == eB.count {
                let wA = Float(keepSpeaker.cleanSeconds)
                let wB = Float(dropSpeaker.cleanSeconds)
                var sum = [Float](repeating: 0, count: eA.count)
                for k in 0..<eA.count { sum[k] = eA[k] * wA + eB[k] * wB }
                keepSpeaker.centroid = SpeakerVoiceprintStore.normalize(sum)
                keepSpeaker.cleanSeconds += dropSpeaker.cleanSeconds
            } else if keepSpeaker.centroid == nil {
                keepSpeaker.centroid = dropSpeaker.centroid
                keepSpeaker.cleanSeconds += dropSpeaker.cleanSeconds
            }
            keepSpeaker.isYou = keepSpeaker.isYou || dropSpeaker.isYou
            if keepSpeaker.displayNumber == nil { keepSpeaker.displayNumber = dropSpeaker.displayNumber }
            keepSpeaker.posteriorSum += dropSpeaker.posteriorSum
            keepSpeaker.posteriorSeconds += dropSpeaker.posteriorSeconds
            canonical[keep] = keepSpeaker
        }
        for idx in committedWords.indices where committedWords[idx].speakerId == drop {
            committedWords[idx].speakerId = keep
        }
        for idx in committedWords.indices {
            committedWords[idx].relabelOverlap { $0 == drop ? keep : $0 }
        }
        for idx in committedSegments.indices where committedSegments[idx].speakerId == drop {
            committedSegments[idx].speakerId = keep
            if committedSegments[idx].speakerLabel == drop {
                committedSegments[idx].speakerLabel = keep
            }
            for wIdx in committedSegments[idx].words.indices {
                committedSegments[idx].words[wIdx].speakerId = keep
            }
        }
        for idx in committedSegments.indices {
            committedSegments[idx].relabelOverlap { $0 == drop ? keep : $0 }
        }
        for idx in prevSliceSegments.indices where prevSliceSegments[idx].speakerId == drop {
            prevSliceSegments[idx].speakerId = keep
        }
        mergeLog.append((drop, keep))
        return true
    }

    struct RetroactiveScrubResult: Sendable {
        var removedSegments: Int
        var scrubbedSpans: [(start: Double, end: Double)]
        var removedSpeakerIds: Set<String>
        var isNowEmpty: Bool
    }

    /// Retroactively replaces segments (and removes words) belonging to `matchingSpeakerIds` or
    /// overlapping `vadSpansEpisodeRelative` whose end falls at or after `cutoff` on the episode
    /// clock with zero-text redacted placeholder markers (`isPeerMutedRedaction = true`).
    /// Earlier segments (`seg.end < cutoff`) and other speakers' turns are preserved intact.
    func scrubSegments(
        matchingSpeakerIds: Set<String>,
        vadSpansEpisodeRelative: [(start: Double, end: Double)],
        fromEpisodeSeconds cutoff: Double,
        mutedPeerId: String = "target",
        mutedPeerDisplayName: String = "Nearby peer"
    ) -> RetroactiveScrubResult {
        let hasUnmuted = committedSegments.contains { !$0.isPeerMuted }
        guard !matchingSpeakerIds.isEmpty || !vadSpansEpisodeRelative.isEmpty else {
            return RetroactiveScrubResult(
                removedSegments: 0,
                scrubbedSpans: [],
                removedSpeakerIds: [],
                isNowEmpty: !hasUnmuted
            )
        }

        func overlapsVad(_ start: Double, _ end: Double) -> Bool {
            for span in vadSpansEpisodeRelative {
                if end >= span.start && start <= span.end { return true }
            }
            return false
        }

        var nextSegments: [MeetingSegment] = []
        nextSegments.reserveCapacity(committedSegments.count)
        var removedCount = 0
        var spans: [(start: Double, end: Double)] = []
        var removedRangesBySpeaker: [(speakerId: String, start: Double, end: Double)] = []

        for seg in committedSegments {
            if seg.isPeerMuted {
                nextSegments.append(seg)
                continue
            }
            guard seg.end >= cutoff else {
                nextSegments.append(seg)
                continue
            }
            let bySpeaker = matchingSpeakerIds.contains(seg.speakerId)
            let byVad = seg.speakerId != "YOU" && !(canonical[seg.speakerId]?.isYou ?? false) && overlapsVad(seg.start, seg.end)
            if bySpeaker || byVad {
                removedCount += 1
                spans.append((max(0, seg.start), max(seg.start, seg.end)))
                removedRangesBySpeaker.append((seg.speakerId, seg.start, seg.end))
                nextSegments.append(AmbientSliceScrubber.makeRedactedPlaceholder(
                    peerId: mutedPeerId,
                    displayName: mutedPeerDisplayName,
                    start: seg.start,
                    end: seg.end,
                    channel: seg.channel
                ))
            } else {
                nextSegments.append(seg)
            }
        }

        guard removedCount > 0 else {
            return RetroactiveScrubResult(
                removedSegments: 0,
                scrubbedSpans: [],
                removedSpeakerIds: [],
                isNowEmpty: !hasUnmuted
            )
        }

        committedSegments = AmbientSliceScrubber.collapseConsecutiveRedactions(nextSegments)
        committedWords.removeAll { w in
            let mid = 0.5 * (w.start + w.end)
            guard w.end >= cutoff else { return false }
            if matchingSpeakerIds.contains(w.speakerId) { return true }
            return removedRangesBySpeaker.contains { $0.speakerId == w.speakerId && mid >= $0.start && mid <= $0.end }
        }
        prevSliceSegments.removeAll { seg in
            guard seg.end >= cutoff else { return false }
            if matchingSpeakerIds.contains(seg.speakerId) { return true }
            return seg.speakerId != "YOU" && !(canonical[seg.speakerId]?.isYou ?? false) && overlapsVad(seg.start, seg.end)
        }

        let remainingUnmutedSpeakerIds = Set(committedSegments.filter { !$0.isPeerMuted }.map(\.speakerId))
        var droppedSpeakers: Set<String> = []
        for gid in Array(canonical.keys) where !remainingUnmutedSpeakerIds.contains(gid) {
            canonical.removeValue(forKey: gid)
            droppedSpeakers.insert(gid)
        }

        let stillHasUnmuted = committedSegments.contains { !$0.isPeerMuted }
        return RetroactiveScrubResult(
            removedSegments: removedCount,
            scrubbedSpans: AmbientSliceScrubber.mergeSpans(spans),
            removedSpeakerIds: droppedSpeakers,
            isNowEmpty: !stillHasUnmuted
        )
    }

    /// Takes back everything that was heard from `cutoff` on, on the episode clock, whoever said it.
    /// Speakers are not looked at: this is the same with all of them unknown, or taken for each
    /// other. What was heard before stays as it is. Returns whether anything went.
    @discardableResult
    func scrubWindow(from cutoff: Double) -> Bool {
        let before = Set(committedSegments.map(\.speakerId))
        let kept = HeardWindow.segments(committedSegments, before: cutoff)
        let changed = kept != committedSegments || committedSoundEvents.contains { $0.end > cutoff }
        committedSegments = kept
        committedWords.removeAll { $0.end > cutoff }
        committedSoundEvents.removeAll { $0.end > cutoff }
        prevSliceSegments = prevSliceSegments.filter { $0.start < cutoff }.map { ($0.speakerId, $0.start, min($0.end, cutoff)) }
        // A voice that was only heard since then leaves nothing behind here either.
        for gone in before.subtracting(kept.map(\.speakerId)) { canonical.removeValue(forKey: gone) }
        return changed
    }

    private func segmentOverlapSeconds(_ idA: String, _ idB: String) -> Double {
        let segsA = committedSegments.filter { $0.speakerId == idA }
        let segsB = committedSegments.filter { $0.speakerId == idB }
        guard !segsA.isEmpty, !segsB.isEmpty else { return 0 }
        var overlap = 0.0
        var j = 0
        for a in segsA {
            while j < segsB.count && segsB[j].end <= a.start { j += 1 }
            var k = j
            while k < segsB.count && segsB[k].start < a.end {
                let lo = max(a.start, segsB[k].start)
                let hi = min(a.end, segsB[k].end)
                if hi > lo { overlap += hi - lo }
                k += 1
            }
        }
        return overlap
    }

    /// Builds a finalized `MeetingTranscriptDocument` with clean speaker labels (`You`, `Speaker 1`, …),
    /// exact turn/word counts, and L2-normalized embeddings ready for `SpeakerVoiceprintStore`.
    /// With `diarization`, only voices `AmbientDiarizationGuard` stands behind are speakers, and
    /// the rest are shown under one of them or as `Unknown`.
    func buildDocument(
        id: String,
        title: String,
        createdAt: String,
        endedAt: String?,
        captureMode: MeetingCaptureMode,
        languageMode: MeetingLanguageMode,
        durationSeconds: Double,
        asrEngine: String,
        diarizerEngine: String,
        processingSeconds: Double,
        isAmbient: Bool = false,
        diarization: AmbientDiarizationContext? = nil
    ) -> MeetingTranscriptDocument {
        var sortedSegs = committedSegments.sorted { $0.start < $1.start }
        let decision = diarization.map {
            AmbientDiarizationGuard.decide(diarizationEvidence($0), policy: $0.policy)
        }
        if let decision, !decision.reasons.isEmpty {
            for i in sortedSegs.indices where !sortedSegs[i].isPeerMuted {
                let shown = decision.shownId(for: sortedSegs[i].speakerId)
                if shown != sortedSegs[i].speakerId {
                    sortedSegs[i].speakerId = shown
                    for w in sortedSegs[i].words.indices { sortedSegs[i].words[w].speakerId = shown }
                }
                sortedSegs[i].relabelOverlap { decision.shownId(for: $0) }
            }
        }

        var speakingSec: [String: Double] = [:]
        var turns: [String: Int] = [:]
        var wordCounts: [String: Int] = [:]
        var orderSeen: [String] = []
        for seg in sortedSegs where !seg.isPeerMuted {
            if !orderSeen.contains(seg.speakerId) { orderSeen.append(seg.speakerId) }
            speakingSec[seg.speakerId, default: 0] += max(0, seg.end - seg.start)
            turns[seg.speakerId, default: 0] += 1
            let wc = seg.words.isEmpty ? seg.text.split(whereSeparator: \.isWhitespace).count : seg.words.count
            wordCounts[seg.speakerId, default: 0] += wc
        }

        var nextDisplayNum = 1
        var labelMap: [String: String] = [:]
        var speakers: [MeetingSpeaker] = []
        for gid in orderSeen {
            let isYou = gid == "YOU" || (canonical[gid]?.isYou ?? false)
            let label: String
            if gid == AmbientDiarizationGuard.unknownSpeakerId {
                label = AmbientDiarizationGuard.unknownSpeakerLabel
            } else if isYou {
                label = "You"
            } else if quarantinesFragments, decision != nil {
                let n = canonical[gid]?.displayNumber ?? nextDisplayNumber
                if canonical[gid]?.displayNumber == nil {
                    canonical[gid]?.displayNumber = n
                    nextDisplayNumber += 1
                }
                label = "Speaker \(n)"
            } else if stableSpeakerLabels, let n = canonical[gid]?.displayNumber {
                label = "Speaker \(n)"
            } else {
                label = "Speaker \(nextDisplayNum)"
                nextDisplayNum += 1
            }
            labelMap[gid] = label
            speakers.append(MeetingSpeaker(
                id: gid,
                displayName: label,
                isYou: isYou,
                totalSpeakingSeconds: speakingSec[gid] ?? 0,
                turnCount: turns[gid] ?? 0,
                wordCount: wordCounts[gid] ?? 0,
                embedding: canonical[gid]?.centroid
            ))
            speakers[speakers.count - 1].diarizerConfidence = canonical[gid]?.meanPosterior
        }

        let labeledSegments = sortedSegs.map { seg -> MeetingSegment in
            if seg.isPeerMuted {
                var copy = seg
                copy.text = ""
                copy.words = []
                copy.emotion = nil
                copy.emotionScore = nil
                return copy
            }
            var copy = seg
            copy.speakerLabel = labelMap[seg.speakerId] ?? seg.speakerLabel
            return copy
        }

        let totalWords = labeledSegments.reduce(0) { partial, seg in
            guard !seg.isPeerMuted else { return partial }
            return partial + (seg.words.isEmpty ? seg.text.split(whereSeparator: \.isWhitespace).count : seg.words.count)
        }
        let overlapWords = committedWords.filter(\.isOverlap).count

        var metrics = MeetingQualityMetadata()
        metrics.durationSeconds = max(durationSeconds, labeledSegments.map(\.end).max() ?? 0)
        metrics.processingSeconds = processingSeconds
        metrics.rtfx = processingSeconds > 0 ? metrics.durationSeconds / processingSeconds : 0
        metrics.peakMemoryMB = ProcessMemory.peakPhysicalFootprintMB()
        metrics.wordCount = totalWords
        metrics.speakerCount = speakers.lazy.filter { $0.id != AmbientDiarizationGuard.unknownSpeakerId }.count
        metrics.overlapWordRatio = committedWords.isEmpty ? 0 : Double(overlapWords) / Double(committedWords.count)
        metrics.asrEngine = asrEngine
        metrics.diarizerEngine = diarizerEngine
        metrics.captureMode = captureMode

        var document = MeetingTranscriptDocument(
            id: id,
            title: title,
            createdAt: createdAt,
            endedAt: endedAt,
            status: .completed,
            captureMode: captureMode,
            languageMode: languageMode,
            speakers: speakers,
            segments: labeledSegments,
            soundEvents: committedSoundEvents.sorted { $0.start < $1.start },
            metrics: metrics,
            isAmbient: isAmbient
        )
        if let decision {
            var diagnostics = AmbientEpisodeDiagnostics()
            diagnostics.speakerBudget = decision.budget
            for reason in decision.reasons.values { diagnostics.quarantined[reason.rawValue, default: 0] += 1 }
            diagnostics.foldedVoices = decision.folds.count
            document.ambientDiagnostics = diagnostics
        }
        return document
    }
}

// MARK: - Bounded-Memory Long-Session Rolling Finalizer (> 12 min)

/// Processes long continuous sessions (`> 12 min`) in bounded `10–12 min` rolling slices with
/// `25 s` carry-forward overlap, streaming directly from disk so peak RAM stays flat (`< 800 MB`)
/// instead of loading multi-hour `[Float]` arrays all at once.
enum MeetingLongSessionFinalizer {
    static let rollingThresholdSeconds: Double = 720.0   // 12 min
    static let softSliceSeconds: Double = 600.0          // 10 min soft cut
    static let hardSliceSeconds: Double = 720.0          // 12 min hard cut
    static let overlapSeconds: Double = 25.0             // 25 s overlap

    struct SliceWindow: Equatable, Sendable {
        let index: Int
        let startSeconds: Double
        let endSeconds: Double
        let overlapPrefixSeconds: Double
    }

    /// Plans deterministic bounded rolling windows over `totalDurationSeconds`.
    static func planWindows(totalDurationSeconds: Double) -> [SliceWindow] {
        guard totalDurationSeconds > 0 else { return [] }
        if totalDurationSeconds <= hardSliceSeconds {
            return [SliceWindow(index: 0, startSeconds: 0, endSeconds: totalDurationSeconds, overlapPrefixSeconds: 0)]
        }
        var windows: [SliceWindow] = []
        var cursor = 0.0
        var idx = 0
        while cursor < totalDurationSeconds - 0.5 {
            let remaining = totalDurationSeconds - cursor
            let end: Double
            if remaining <= hardSliceSeconds {
                end = totalDurationSeconds
            } else {
                end = cursor + softSliceSeconds
            }
            let overlap = idx == 0 ? 0.0 : overlapSeconds
            windows.append(SliceWindow(index: idx, startSeconds: cursor, endSeconds: end, overlapPrefixSeconds: overlap))
            if end >= totalDurationSeconds - 0.1 { break }
            cursor = max(cursor + 60.0, end - overlapSeconds)
            idx += 1
        }
        return windows
    }

    /// Turns the audio of one slice into a transcript, with times counted from the start of the slice.
    /// Yap's models do it unless a test passes something else.
    typealias SliceTranscriber = @Sendable (SliceWindow, _ mic: [Float], _ sys: [Float]) async throws
        -> MeetingTranscriptDocument

    /// Runs bounded-slice finalization when duration exceeds 12 min. Of the recording itself, memory
    /// holds one slice at a time, however long the session was.
    static func processBounded(
        id: String,
        title: String,
        createdAt: String,
        endedAt: String?,
        mic: MeetingAudioTrack,
        sys: MeetingAudioTrack,
        micSourceURL: URL,
        sysSourceURL: URL,
        micAnchors: [MeetingTimeAnchor],
        sysAnchors: [MeetingTimeAnchor],
        excludedSpans: [(start: Double, end: Double)],
        captureMode: MeetingCaptureMode,
        options: MeetingFinalizer.Options,
        transcriber: SliceTranscriber? = nil,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingTranscriptDocument {
        let totalStart = Date()
        let sr = 16_000.0
        let totalSamples = max(mic.count, sys.count)
        let totalDuration = Double(totalSamples) / sr
        let windows = planWindows(totalDurationSeconds: totalDuration)

        let micMapper = MeetingTimelineMapper(anchors: micAnchors)
        let sysMapper = MeetingTimelineMapper(anchors: sysAnchors)
        // Judged once over the whole recording: a slice edge would cost each side its context.
        let music = MeetingFinalizer.musicOnlyRanges(mic: mic, sys: sys, options: options, progress: progress)
        let isDual: Bool
        if captureMode == .dualChannel && !mic.isEmpty && !sys.isEmpty {
            progress?("Checking system audio for remote speakers…")
            isDual = try await MeetingASRRunner.systemTrackHasRemoteSpeech(
                sys: sys,
                engine: options.asrEngine,
                computeUnits: options.computeUnits,
                musicOnly: music.sys
            )
            if !isDual {
                Log.info("meeting: bounded finalizer found no remote speech on system track; switching to single-mic speaker diarization")
            }
        } else {
            isDual = false
        }

        let stitcher = CrossSliceSpeakerStitcher()
        var actualASR = options.asrEngine.rawValue
        var asrSeconds = 0.0
        var diarizationSeconds = 0.0
        var attributionSeconds = 0.0
        let embedderBackend = MeetingSpeakerEmbedder.resolveBackend(options.speakerEmbedder)
        if embedderBackend == .campplus {
            Log.info("meeting: stitching slices with WeSpeaker + CAM++ speaker embeddings")
        }

        for win in windows {
            progress?("Processing slice \(win.index + 1)/\(windows.count) (\(MeetingFormatting.clock(win.startSeconds))–\(MeetingFormatting.clock(win.endSeconds)))…")
            let s0 = max(0, Int((win.startSeconds * sr).rounded()))
            let s1 = min(totalSamples, Int((win.endSeconds * sr).rounded()))
            guard s1 > s0 else { continue }

            let sliceExcluded: [(start: Double, end: Double)] = excludedSpans.compactMap { span in
                let lo = max(0, span.start - win.startSeconds)
                let hi = min(win.endSeconds - win.startSeconds, span.end - win.startSeconds)
                return hi > lo ? (lo, hi) : nil
            }

            let sliceDoc: MeetingTranscriptDocument
            var mSlice = try mic.read(s0..<s1)
            var sysSlice = try sys.read(s0..<s1)
            func local(_ ranges: [Range<Int>]) -> [Range<Int>] {
                ranges.compactMap { r in
                    let lo = max(r.lowerBound, s0), hi = min(r.upperBound, s1)
                    return hi > lo ? (lo - s0)..<(hi - s0) : nil
                }
            }
            (mSlice, sysSlice) = await MeetingFinalizer.prepareForTranscription(
                mic: mSlice, sys: sysSlice, dualChannel: isDual, options: options,
                music: (local(music.mic), local(music.sys)), progress: progress)
            if let transcriber {
                sliceDoc = try await transcriber(win, mSlice, sysSlice)
            } else if isDual {
                // Shift anchors into slice-local coordinates for accurate drift alignment.
                let sliceMicAnchors = sliceAnchors(from: micMapper, startSample: Int64(s0), endSample: Int64(s1), startSec: win.startSeconds)
                let sliceSysAnchors = sliceAnchors(from: sysMapper, startSample: Int64(s0), endSample: Int64(s1), startSec: win.startSeconds)
                sliceDoc = try await MeetingFinalizer.processDualChannelSamples(
                    id: "\(id)-s\(win.index)", title: title,
                    micSamples: mSlice, sysSamples: sysSlice,
                    micSourceURL: micSourceURL, sysSourceURL: sysSourceURL,
                    micAnchors: sliceMicAnchors, sysAnchors: sliceSysAnchors,
                    excludedSpans: sliceExcluded, options: options,
                    fallbackToSingleMicWhenRemoteSilent: false)
            } else {
                let srcURL = !mic.isEmpty ? micSourceURL : sysSourceURL
                let slice = !mic.isEmpty ? mSlice : sysSlice
                sliceDoc = try await MeetingFinalizer.processSingleChannelSamples(
                    id: "\(id)-s\(win.index)", title: title,
                    samples: slice, audioSourceURL: srcURL,
                    excludedSpans: sliceExcluded, options: options)
            }
            if !sliceDoc.metrics.asrEngine.isEmpty { actualASR = sliceDoc.metrics.asrEngine }
            asrSeconds += sliceDoc.metrics.asrSeconds
            diarizationSeconds += sliceDoc.metrics.diarizationSeconds
            attributionSeconds += sliceDoc.metrics.attributionSeconds
            var auxEmbeddings: [String: [Float]] = [:]
            if embedderBackend == .campplus {
                auxEmbeddings = await MeetingSpeakerEmbedder.shared.campPlusEmbeddings(
                    segments: sliceDoc.segments,
                    speakerIds: sliceDoc.speakers.map(\.id),
                    mic: isDual || !mic.isEmpty ? mSlice : [],
                    sys: sysSlice)
            }
            stitcher.ingestSlice(
                sliceIndex: win.index,
                sliceStartSeconds: win.startSeconds,
                sliceEndSeconds: win.endSeconds,
                overlapPrefixSeconds: win.overlapPrefixSeconds,
                doc: sliceDoc,
                auxEmbeddings: auxEmbeddings
            )
        }

        _ = stitcher.retroactiveConsolidate()
        let procSec = Date().timeIntervalSince(totalStart)
        var document = stitcher.buildDocument(
            id: id, title: title, createdAt: createdAt, endedAt: endedAt,
            captureMode: isDual ? .dualChannel : .singleMic,
            languageMode: options.languageMode,
            durationSeconds: totalDuration,
            asrEngine: actualASR,
            diarizerEngine: options.diarizerEngine.rawValue,
            processingSeconds: procSec
        )
        document.metrics.asrSeconds = asrSeconds
        document.metrics.diarizationSeconds = diarizationSeconds
        document.metrics.attributionSeconds = attributionSeconds
        return document
    }

    private static func sliceAnchors(
        from mapper: MeetingTimelineMapper,
        startSample: Int64,
        endSample: Int64,
        startSec: Double
    ) -> [MeetingTimeAnchor] {
        guard !mapper.anchors.isEmpty else { return [] }
        let step: Int64 = 16_000 * 10
        var out: [MeetingTimeAnchor] = []
        var idx = startSample
        while idx <= endSample {
            let t = mapper.sessionTime(forSampleIndex: idx) - startSec
            out.append(MeetingTimeAnchor(sampleIndex: idx - startSample, hostTime: 0, sessionSeconds: max(0, t)))
            idx += step
        }
        return out
    }
}

// MARK: - File-Backed Swift Replay Benchmark Runner (`yap-helper meeting-replay`)

/// Exercises Yap's **real Swift** `TwoStageSpeechGate`, `AmbientSliceStateMachine`, `MeetingFinalizer`,
/// `CrossSliceSpeakerStitcher`, and `MeetingStorageTier` directly against multi-hour audio files
/// (e.g. `~/.cache/yap-meeting-eval/long_sim/`) and emits structured JSON for ground-truth scoring.
enum MeetingReplayRunner {
    struct Report: Codable, Sendable {
        var scenario: String
        var totalWallSeconds: Double
        var sliceCount: Int
        var episodeCount: Int
        var stage1AwakeSeconds: Double
        var stage2SpeechSeconds: Double
        var writtenAudioSeconds: Double
        var discardedShortBursts: Int
        var processingSeconds: Double
        var peakMemoryMB: Double
        var rawPCMBytes: Int64
        var compactAudioBytes: Int64
        var transcriptJSONBytes: Int64
        var speakerCount: Int
        var wordCount: Int
        var document: MeetingTranscriptDocument
        var rttm: String
        var ctm: String
    }

    static func run(
        primaryURL: URL,
        micURL: URL?,
        useSilero: Bool = false,
        computeUnits: MLComputeUnits = .cpuAndGPU,
        config: AmbientSliceConfig = .default,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> Report {
        let totalStart = Date()
        let isDual = micURL != nil
        let primarySamples = try AudioConverter().resampleAudioFile(path: primaryURL.path)
        let micSamples: [Float]? = try micURL.map { try AudioConverter().resampleAudioFile(path: $0.path) }

        let silero: VadManager?
        if useSilero {
            silero = try? await VadManager(config: VadConfig(computeUnits: .cpuOnly))
        } else {
            silero = nil
        }

        let gatePrimary = TwoStageSpeechGate()
        let gateMic = isDual ? TwoStageSpeechGate() : nil
        let machine = AmbientSliceStateMachine(config: config, isDualChannel: isDual)

        var slices: [SealedAudioSlice] = []
        let chunkN = TwoStageSpeechGate.chunkSamples
        let totalN = primarySamples.count
        var offset = 0

        progress?("Replaying \(String(format: "%.1f", Double(totalN) / 16_000.0)) s through Swift two-stage VAD & slicer…")
        while offset < totalN {
            let end = min(totalN, offset + chunkN)
            let cP = Array(primarySamples[offset..<end])
            let cM: [Float]?
            if let micSamples {
                if offset < micSamples.count {
                    let mEnd = min(micSamples.count, end)
                    var slice = Array(micSamples[offset..<mEnd])
                    if slice.count < cP.count {
                        slice.append(contentsOf: [Float](repeating: 0, count: cP.count - slice.count))
                    }
                    cM = slice
                } else {
                    cM = [Float](repeating: 0, count: cP.count)
                }
            } else {
                cM = nil
            }

            let dP = await gatePrimary.analyze(cP, silero: silero)
            let dM: TwoStageSpeechGate.Decision?
            if let gateMic, let cM {
                dM = await gateMic.analyze(cM, silero: silero)
            } else {
                dM = nil
            }
            let awake = dP.stage1Awake || (dM?.stage1Awake ?? false)
            let speech = dP.isSpeech || (dM?.isSpeech ?? false)
            if let sealed = machine.ingest(primary: cP, secondaryMic: cM, stage1Awake: awake, isSpeech: speech) {
                slices.append(sealed)
            }
            offset = end
        }
        if let tail = machine.finish(trigger: .eof) {
            slices.append(tail)
        }

        let stitcher = CrossSliceSpeakerStitcher(stableSpeakerLabels: true, quarantinesFragments: true)
        var options = MeetingFinalizer.Options()
        options.computeUnits = computeUnits
        options.archiveToCompactTier = false
        options.enableBoundedSlicing = false

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-replay-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        var rawPCMBytes: Int64 = 0
        var compactAudioBytes: Int64 = 0
        var asrSeconds = 0.0
        var diarizationSeconds = 0.0

        for slice in slices {
            progress?("Finalizing Swift slice \(slice.index + 1)/\(slices.count) [\(MeetingFormatting.clock(slice.startSeconds))–\(MeetingFormatting.clock(slice.endSeconds))] (\(slice.trigger.rawValue))…")
            let sDir = tmpRoot.appendingPathComponent(String(format: "slice_%04d", slice.index), isDirectory: true)
            try FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)

            let doc: MeetingTranscriptDocument
            if isDual, let micSlice = slice.secondaryMicSamples {
                rawPCMBytes += Int64((slice.primarySamples.count + micSlice.count) * 2)
                doc = try await MeetingFinalizer.processDualChannelSamples(
                    id: "replay-\(slice.index)", title: "Replay",
                    micSamples: micSlice, sysSamples: slice.primarySamples,
                    micSourceURL: sDir, sysSourceURL: sDir,
                    options: options)
                // Measure real CoreAudio Tier 2 compression footprint on non-overlapping portion.
                let newStart = Int((slice.overlapPrefixSeconds * 16_000.0).rounded())
                let newSys = newStart < slice.primarySamples.count ? Array(slice.primarySamples[newStart...]) : []
                let newMic = newStart < micSlice.count ? Array(micSlice[newStart...]) : []
                let mURL = sDir.appendingPathComponent("mic.m4a")
                let sURL = sDir.appendingPathComponent("sys.m4a")
                if MeetingStorageTier.writeCompactAAC(samples16k: newMic, to: mURL),
                   let sz = (try? FileManager.default.attributesOfItem(atPath: mURL.path))?[.size] as? NSNumber
                { compactAudioBytes += sz.int64Value }
                if MeetingStorageTier.writeCompactAAC(samples16k: newSys, to: sURL),
                   let sz = (try? FileManager.default.attributesOfItem(atPath: sURL.path))?[.size] as? NSNumber
                { compactAudioBytes += sz.int64Value }
            } else {
                rawPCMBytes += Int64(slice.primarySamples.count * 2)
                doc = try await MeetingFinalizer.processSingleChannelSamples(
                    id: "replay-\(slice.index)", title: "Replay",
                    samples: slice.primarySamples, audioSourceURL: sDir,
                    options: options)
                let newStart = Int((slice.overlapPrefixSeconds * 16_000.0).rounded())
                let newMono = newStart < slice.primarySamples.count ? Array(slice.primarySamples[newStart...]) : []
                let aURL = sDir.appendingPathComponent("audio.m4a")
                if MeetingStorageTier.writeCompactAAC(samples16k: newMono, to: aURL),
                   let sz = (try? FileManager.default.attributesOfItem(atPath: aURL.path))?[.size] as? NSNumber
                { compactAudioBytes += sz.int64Value }
            }

            stitcher.ingestSlice(
                sliceIndex: slice.index,
                sliceStartSeconds: slice.startSeconds,
                sliceEndSeconds: slice.endSeconds,
                overlapPrefixSeconds: slice.overlapPrefixSeconds,
                doc: doc
            )
            asrSeconds += doc.metrics.asrSeconds
            diarizationSeconds += doc.metrics.diarizationSeconds
        }

        _ = stitcher.retroactiveConsolidate()
        stitcher.foldQuarantinedVoices(AmbientDiarizationContext())
        let procSec = Date().timeIntervalSince(totalStart)
        let nowISO = ISO8601DateFormatter().string(from: Date())
        var finalDoc = stitcher.buildDocument(
            id: "replay-\(primaryURL.deletingPathExtension().lastPathComponent)",
            title: primaryURL.deletingPathExtension().lastPathComponent,
            createdAt: nowISO,
            endedAt: nowISO,
            captureMode: isDual ? .dualChannel : .singleMic,
            languageMode: .auto,
            durationSeconds: Double(totalN) / 16_000.0,
            asrEngine: options.asrEngine.rawValue,
            diarizerEngine: options.diarizerEngine.rawValue,
            processingSeconds: procSec,
            isAmbient: true,
            diarization: AmbientDiarizationContext()
        )
        finalDoc.metrics.asrSeconds = asrSeconds
        finalDoc.metrics.diarizationSeconds = diarizationSeconds

        let compactJSON = (try? JSONEncoder().encode(finalDoc))?.count ?? 0
        return Report(
            scenario: primaryURL.deletingPathExtension().lastPathComponent,
            totalWallSeconds: machine.metrics.totalWallSeconds,
            sliceCount: machine.metrics.sliceCount,
            episodeCount: machine.metrics.episodeCount,
            stage1AwakeSeconds: machine.metrics.stage1AwakeSeconds,
            stage2SpeechSeconds: machine.metrics.stage2SpeechSeconds,
            writtenAudioSeconds: machine.metrics.writtenAudioSeconds,
            discardedShortBursts: machine.metrics.discardedShortBursts,
            processingSeconds: procSec,
            peakMemoryMB: ProcessMemory.peakPhysicalFootprintMB(),
            rawPCMBytes: rawPCMBytes,
            compactAudioBytes: compactAudioBytes,
            transcriptJSONBytes: Int64(compactJSON),
            speakerCount: finalDoc.visibleSpeakerCount,
            wordCount: finalDoc.metrics.wordCount,
            document: finalDoc,
            rttm: finalDoc.renderRTTM(fileID: primaryURL.deletingPathExtension().lastPathComponent),
            ctm: finalDoc.renderCTM(fileID: primaryURL.deletingPathExtension().lastPathComponent)
        )
    }
}

// MARK: - Warm-TTL Off-ANE Incremental Finalizer Worker (`yap-helper ambient-finalize`)

/// Out-of-process `.background` QoS off-ANE (`.cpuAndGPU`) slice finalizer that stays warm for
/// `idleTTLSeconds` (default 60 s) between ambient slices so models don't reload on every slice,
/// then exits cleanly to return 100% of ML RAM (~580 MB) to macOS when the room goes quiet.
enum AmbientFinalizeWorker {
    static let defaultIdleTTLSeconds: TimeInterval = 60.0

    struct Request: Codable, Sendable {
        let sessionDir: String
        let sliceIndex: Int
        let startSeconds: Double
        let endSeconds: Double
        let overlapPrefixSeconds: Double
        let micPath: String
        let sysPath: String?
        let isDualChannel: Bool
        /// Tag each turn with a SenseVoice mood (off-ANE) when the model is on disk.
        var emotionTagging: Bool = false
        /// Run CED-Tiny sound-event detection (off-ANE) on the slice audio.
        var detectSounds: Bool = false
        /// Slice-local `[start, end]` spans of hold-to-talk dictation / TTS to drop from the transcript.
        var excludedSpans: [[Double]] = []
        /// The episode has closed: hear all of it once more for who spoke (`AmbientEpisodeDiarizer`).
        /// `sessionDir` is then the only path that counts, and no words are recognized.
        var wholeEpisode: Bool = false

        var excludedSpanTuples: [(start: Double, end: Double)] {
            excludedSpans.compactMap { pair in
                guard pair.count == 2, pair[1] > pair[0] else { return nil }
                return (pair[0], pair[1])
            }
        }
    }

    struct Response: Codable, Sendable {
        let ok: Bool
        let sliceIndex: Int
        let document: MeetingTranscriptDocument?
        let error: String?
        var episode: AmbientEpisodeDiarization? = nil
    }

    /// What a slice is transcribed with: the user's own meeting enhancements, LocalVQE noise cleanup
    /// among them, on the CPU and GPU so hold-to-talk dictation always keeps <50 ms ANE access.
    static func options(from config: Config) -> MeetingFinalizer.Options {
        var options = MeetingFinalizer.Options()
        options.applyEnhancements(from: config)
        options.computeUnits = .cpuAndGPU
        options.archiveToCompactTier = false
        options.enableBoundedSlicing = false
        options.micIsRoom = true
        return options
    }

    /// Diarizes and recognizes prepared audio. The models do it unless a test passes something else.
    typealias Transcriber = @Sendable (
        _ request: Request, _ mic: [Float], _ sys: [Float]?, _ options: MeetingFinalizer.Options
    ) async throws -> MeetingTranscriptDocument

    /// One slice from its audio files to a cleaned transcript with its timings and diagnostics.
    static func finalize(
        _ req: Request, config: Config, transcriber: Transcriber? = nil,
        denoiser: MeetingFinalizer.Denoiser? = nil, useModels: Bool = true
    ) async throws -> MeetingTranscriptDocument {
        let options = Self.options(from: config)
        let micURL = URL(fileURLWithPath: req.micPath)
        var sysURL: URL? = nil
        if req.isDualChannel, let sysPath = req.sysPath, FileManager.default.fileExists(atPath: sysPath) {
            sysURL = URL(fileURLWithPath: sysPath)
        }
        let rawMic = try AudioConverter().resampleAudioFile(path: micURL.path)
        let rawSys = try sysURL.map { try AudioConverter().resampleAudioFile(path: $0.path) }
        let prepared = await MeetingFinalizer.prepareReporting(
            mic: rawMic, sys: rawSys ?? [], dualChannel: rawSys != nil, options: options, denoiser: denoiser)

        var doc: MeetingTranscriptDocument
        if let transcriber {
            doc = try await transcriber(req, prepared.mic, rawSys == nil ? nil : prepared.sys, options)
        } else if let sysURL {
            doc = try await MeetingFinalizer.processDualChannelSamples(
                id: "ambient-slice-\(req.sliceIndex)",
                title: "Ambient Slice",
                micSamples: prepared.mic,
                sysSamples: prepared.sys,
                micSourceURL: micURL,
                sysSourceURL: sysURL,
                excludedSpans: req.excludedSpanTuples,
                options: options
            )
        } else {
            doc = try await MeetingFinalizer.processSingleChannelSamples(
                id: "ambient-slice-\(req.sliceIndex)",
                title: "Ambient Slice",
                samples: prepared.mic,
                audioSourceURL: micURL,
                excludedSpans: req.excludedSpanTuples,
                options: options
            )
        }

        let rawHash = AmbientTextFormatter.transcriptHash(doc.segments)
        let formatStart = Date()
        let formatted = config.format ? AmbientTextFormatter.apply(to: &doc, useModels: useModels) : .init()
        let level = levels(rawMic, segments: doc.segments)
        var slice = AmbientSliceDiagnostics(
            sliceIndex: req.sliceIndex, startSeconds: req.startSeconds, endSeconds: req.endSeconds,
            denoise: prepared.denoise, rawTranscriptHash: rawHash,
            finalTranscriptHash: AmbientTextFormatter.transcriptHash(doc.segments),
            inputRMS: rms(rawMic), preparedRMS: rms(prepared.mic),
            estimatedSNRdB: level.snr, activeSpeechSeconds: level.speechSeconds,
            asrSeconds: doc.metrics.asrSeconds, diarizationSeconds: doc.metrics.diarizationSeconds)
        slice.formatSeconds = Date().timeIntervalSince(formatStart)
        slice.formattedTurns = formatted.changedTurns
        slice.keptVerbatimTurns = formatted.keptVerbatimTurns
        slice.fillersBySpeaker = formatted.fillers.isEmpty ? nil : formatted.fillers
        doc.ambientDiagnostics = AmbientEpisodeDiagnostics(slices: [slice])

        await yieldCheckpoint()
        return await enrich(doc, request: req, micURL: micURL, sysURL: sysURL)
    }

    static func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var out: Float = 0
        vDSP_rmsqv(samples, 1, &out, vDSP_Length(samples.count))
        return out.isFinite ? Double(out) : 0
    }

    /// How far the turns rise above the quietest tenth of the slice, and how long somebody talked.
    static func levels(_ samples: [Float], segments: [MeetingSegment]) -> (snr: Double, speechSeconds: Double) {
        var speech = 0.0, end = 0.0
        for seg in segments.filter({ !$0.isPeerMuted }).sorted(by: { $0.start < $1.start }) {
            speech += max(0, seg.end - max(end, seg.start))
            end = max(end, seg.end)
        }
        let turns = AmbientSelfPolicy.turnLevels(in: segments, samples: samples)
        let seconds = turns.reduce(0.0) { $0 + $1.end - $1.start }
        guard seconds > 0 else { return (0, speech) }
        return (turns.reduce(0.0) { $0 + Double($1.snr) * ($1.end - $1.start) } / seconds, speech)
    }

    static func runCLI(idleTTLSeconds: TimeInterval = defaultIdleTTLSeconds) async {
        // Keep Nemotron 3 / WeSpeaker / Parakeet loaded between slices (freed when we exit).
        MeetingWarmModelCache.shared.isEnabled = true

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var reader = IdleTimeoutLineReader(fd: STDIN_FILENO)
        var lastActivity = Date()

        func respond(_ resp: Response) {
            if let data = try? encoder.encode(resp), let s = String(data: data, encoding: .utf8) {
                print(s)
                fflush(stdout)
            }
            // The idle clock starts after the reply, not when the request arrived.
            lastActivity = Date()
        }

        while true {
            let idle = Date().timeIntervalSince(lastActivity)
            if idle >= idleTTLSeconds { break }
            // Orphaned (daemon gone): exit instead of holding ML RAM forever.
            if getppid() == 1 { break }
            let waitSeconds = min(5.0, idleTTLSeconds - idle)
            let next = reader.nextLine(timeoutSeconds: waitSeconds)
            let line: String
            switch next {
            case .eof: return
            case .timeout: continue
            case .line(let l): line = l
            }
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }

            await yieldCheckpoint()

            guard let req = try? decoder.decode(Request.self, from: Data(line.utf8)) else {
                respond(Response(ok: false, sliceIndex: -1, document: nil, error: "Invalid request"))
                continue
            }

            // Read for every request: this process outlives a change in Settings.
            let config = Config.load()
            do {
                if req.wholeEpisode {
                    let episode = try await AmbientEpisodeDiarizer.run(
                        sessionDir: URL(fileURLWithPath: req.sessionDir), options: options(from: config))
                    respond(Response(ok: true, sliceIndex: req.sliceIndex, document: nil, error: nil, episode: episode))
                } else {
                    let doc = try await finalize(req, config: config)
                    respond(Response(ok: true, sliceIndex: req.sliceIndex, document: doc, error: nil))
                }
            } catch {
                respond(Response(ok: false, sliceIndex: req.sliceIndex, document: nil, error: error.localizedDescription))
            }
        }
        MeetingWarmModelCache.shared.purge()
    }

    /// Stage yield checkpoint: waits (bounded, 90 s) while the daemon is dictating or speaking.
    /// The daemon also `SIGSTOP`s this process on those transitions; this covers the window
    /// before the signal lands and workers launched by older daemons.
    static func yieldCheckpoint(maxWaitSeconds: TimeInterval = 90) async {
        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while Self.isDaemonDictatingOrSpeaking(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
    }

    /// Off-ANE (`.cpuAndGPU`) sound events + SenseVoice mood for one slice. Any failure leaves
    /// the transcript as it was.
    static func enrich(
        _ doc: MeetingTranscriptDocument,
        request req: Request,
        micURL: URL,
        sysURL: URL?
    ) async -> MeetingTranscriptDocument {
        guard req.detectSounds || req.emotionTagging else { return doc }
        var out = doc
        let mic = (try? PCM16WAVFile.readFloats(from: micURL)) ?? []
        let sys = sysURL.flatMap { try? PCM16WAVFile.readFloats(from: $0) } ?? []
        if req.detectSounds, !mic.isEmpty, MeetingSoundEventDetector.offANE.isAvailable {
            await yieldCheckpoint()
            out.soundEvents = sys.isEmpty
                ? MeetingSoundEventDetector.offANE.detect(
                    samples16k: mic, channel: .mic, excludedSpans: req.excludedSpanTuples)
                : MeetingSoundEventDetector.offANE.detectDualChannel(
                    micSamples: mic, sysSamples: sys, excludedSpans: req.excludedSpanTuples)
        }
        if req.emotionTagging, !out.segments.isEmpty, MeetingEmotionAnalyzer.isModelCached {
            await yieldCheckpoint()
            out.segments = await MeetingEmotionAnalyzer.offANE.annotate(segments: out.segments, mic: mic, sys: sys)
            // Stamped so the background mood scan never re-reads this already-tagged slice.
            out.moodScanVersion = MeetingTranscriptDocument.currentMoodScanVersion
        }
        return out
    }

    private static func isDaemonDictatingOrSpeaking() -> Bool {
        guard let data = try? Data(contentsOf: Paths.state),
              let state = try? JSONDecoder().decode(DaemonState.self, from: data)
        else { return false }
        return state.phase == "recording" || state.phase == "transcribing" || state.phase == "speaking"
    }
}

/// Reads newline-delimited lines from a file descriptor with a `poll()` timeout, so an idle
/// worker can notice its TTL instead of blocking forever inside `readLine()`.
struct IdleTimeoutLineReader {
    enum Next: Equatable {
        case line(String)
        case timeout
        case eof
    }

    let fd: Int32
    private var buffer = Data()
    private var sawEOF = false

    init(fd: Int32) {
        self.fd = fd
    }

    mutating func nextLine(timeoutSeconds: TimeInterval) -> Next {
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return .line(String(decoding: lineData, as: UTF8.self))
            }
            if sawEOF {
                if buffer.isEmpty { return .eof }
                let rest = String(decoding: buffer, as: UTF8.self)
                buffer.removeAll()
                return .line(rest)
            }
            let remainingMs = Int32(max(0, min(Double(Int32.max), deadline.timeIntervalSinceNow * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, remainingMs)
            if rc < 0 {
                if errno == EINTR { continue }
                sawEOF = true
                continue
            }
            if rc == 0 { return .timeout }
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
            } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
                sawEOF = true
            }
        }
    }
}

extension AmbientFinalizeWorker.Request {
    private enum CodingKeys: String, CodingKey {
        case sessionDir, sliceIndex, startSeconds, endSeconds, overlapPrefixSeconds, micPath, sysPath, isDualChannel
        case emotionTagging, detectSounds, excludedSpans, wholeEpisode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionDir: try c.decode(String.self, forKey: .sessionDir),
            sliceIndex: try c.decode(Int.self, forKey: .sliceIndex),
            startSeconds: try c.decode(Double.self, forKey: .startSeconds),
            endSeconds: try c.decode(Double.self, forKey: .endSeconds),
            overlapPrefixSeconds: try c.decode(Double.self, forKey: .overlapPrefixSeconds),
            micPath: try c.decode(String.self, forKey: .micPath),
            sysPath: try c.decodeIfPresent(String.self, forKey: .sysPath),
            isDualChannel: try c.decode(Bool.self, forKey: .isDualChannel),
            emotionTagging: try c.decodeIfPresent(Bool.self, forKey: .emotionTagging) ?? false,
            detectSounds: try c.decodeIfPresent(Bool.self, forKey: .detectSounds) ?? false,
            excludedSpans: try c.decodeIfPresent([[Double]].self, forKey: .excludedSpans) ?? [],
            wholeEpisode: try c.decodeIfPresent(Bool.self, forKey: .wholeEpisode) ?? false
        )
    }
}
