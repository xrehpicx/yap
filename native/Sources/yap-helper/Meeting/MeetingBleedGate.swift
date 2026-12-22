import Accelerate
import Foundation

/// Dual-channel acoustic bleed gate for online meetings when the user is not wearing headphones.
///
/// Rather than running invasive OS voice-processing AEC (which ducks meeting audio and mutates
/// CoreAudio channel layouts), this pure DSP gate estimates the acoustic propagation delay from
/// speakers to microphone (via time-domain normalized cross-correlation / envelope correlation)
/// and tracks per-band speaker-to-mic bleed gain with NLMS over 20 ms log-energy frames.
///
/// Output: clean local speech regions ("You") on the mic channel, with remote speaker bleed and
/// Yap's own TTS narration spans suppressed so no word is double-transcribed.
enum MeetingBleedGate {
    struct Config: Sendable {
        var sampleRate: Int = 16_000
        /// Frame length for energy & gating (20 ms = 320 samples @ 16 kHz).
        var frameSeconds: Double = 0.02
        /// Maximum speaker-to-mic acoustic delay searched (seconds).
        var maxDelaySeconds: Double = 0.20
        /// Re-estimate acoustic delay every N seconds (handles clock drift & laptop movement).
        var delayWindowSeconds: Double = 10.0
        /// Margin (dB) mic energy must exceed predicted bleed to count as local speech ("You").
        var bleedMarginDB: Float = 6.0
        /// Absolute mic RMS floor below which a frame is silence.
        var micNoiseFloorRMS: Float = 0.008
        /// System audio RMS threshold above which remote audio is considered active.
        var sysActiveRMS: Float = 0.006
        /// NLMS adaptation rate for bleed gain tracking during remote-only frames.
        var nlmsStep: Float = 0.08
        /// Hangover padding around local speech regions so word onsets/offsets aren't clipped.
        var speechPadSeconds: Double = 0.25
        /// Merge local speech regions separated by less than this gap.
        var mergeGapSeconds: Double = 0.45
        /// Drop isolated local speech bursts shorter than this duration.
        var minSpeechSeconds: Double = 0.14

        static let `default` = Config()
    }

    struct Region: Equatable, Sendable {
        let startSeconds: Double
        let endSeconds: Double
        var durationSeconds: Double { max(0, endSeconds - startSeconds) }
    }

    struct AnalysisResult: Sendable {
        /// Time intervals (in seconds) on the mic channel confirmed to be local speech ("You").
        let localSpeechRegions: [Region]
        /// Estimated speaker-to-mic acoustic delay in milliseconds (median across active windows).
        let estimatedDelayMs: Double
        /// Fraction of active mic frames classified as remote speaker bleed and suppressed.
        let bleedSuppressedRatio: Double
        /// Total number of 20 ms frames analyzed.
        let totalFrames: Int
        /// Per-frame classification (true = local speech, false = silence or bleed).
        let localSpeechMask: [Bool]
    }

    /// Applies SNR-gated linear auto-gain to abnormally quiet mic captures (e.g. when macOS or a call
    /// app's AGC ducks system input volume to ~30–40%, landing speech around -55 dB while room noise is
    /// -68 dB). Never amplifies digital silence, muted mics, or steady flat fan/AC noise (requires real
    /// dynamic range `p95 / p15 >= 2.2` and `peak >= 0.002`).
    static func normalizeQuietMicIfNeeded(
        _ samples: [Float],
        sampleRate: Int = 16_000,
        targetP95RMS: Float = 0.06,
        maxGain: Float = 25.0,
        maxPeak: Float = 0.75
    ) -> (samples: [Float], gain: Float) {
        // Only a track on disk can fail to be read.
        let gain = (try? quietMicGain(
            MeetingAudioTrack(samples: samples), sampleRate: sampleRate, targetP95RMS: targetP95RMS,
            maxGain: maxGain, maxPeak: maxPeak)) ?? 1
        guard gain != 1 else { return (samples, 1.0) }
        var out = [Float](repeating: 0, count: samples.count)
        var g = gain
        samples.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                vDSP_vsmul(src.baseAddress!, 1, &g, dst.baseAddress!, 1, vDSP_Length(samples.count))
            }
        }
        return (out, gain)
    }

    /// The gain `normalizeQuietMicIfNeeded` would apply, 1 for none. Keeps one level for each 20 ms.
    static func quietMicGain(
        _ track: MeetingAudioTrack,
        sampleRate: Int = 16_000,
        targetP95RMS: Float = 0.06,
        maxGain: Float = 25.0,
        maxPeak: Float = 0.75
    ) throws -> Float {
        let frameSamples = max(1, sampleRate / 50) // 20 ms
        let numFrames = track.count / frameSamples
        guard numFrames >= 25 else { return 1 }

        var absMax: Float = 0
        var frameRMS: [Float] = []
        frameRMS.reserveCapacity(numFrames)
        try track.forEachChunk(frames: frameSamples * 200) { chunk, _ in
            let base = chunk.baseAddress!
            var peak: Float = 0
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(chunk.count))
            absMax = max(absMax, peak)
            for f in 0..<(chunk.count / frameSamples) {
                var r: Float = 0
                vDSP_rmsqv(base + f * frameSamples, 1, &r, vDSP_Length(frameSamples))
                if r > 1e-6 { frameRMS.append(r) }
            }
        }
        guard absMax >= 0.002, frameRMS.count >= 20 else { return 1 }
        frameRMS.sort()

        let p15 = frameRMS[min(frameRMS.count - 1, Int(Double(frameRMS.count - 1) * 0.15))]
        let p95 = frameRMS[min(frameRMS.count - 1, Int(Double(frameRMS.count - 1) * 0.95))]

        // Already healthy speech level (>= -28 dB), or near-zero noise, or flat steady noise without speech peaks.
        guard p95 >= 0.0008, p95 < 0.04, p95 / max(1e-6, p15) >= 2.2 else {
            return 1
        }

        let desiredGain = targetP95RMS / p95
        let peakLimitedGain = maxPeak / absMax
        let gain = min(desiredGain, peakLimitedGain, maxGain)
        return gain >= 1.5 ? gain : 1
    }

    /// Re-indexes `system` onto `mic`'s nominal sample timeline using their respective per-epoch
    /// clock mappers whenever clock drift or gap offsets exceed 15 ms, preventing `+50 ppm` crystal
    /// drift from walking past `maxDelaySeconds` (200 ms) during multi-hour calls.
    static func alignSystemToMicTimeline(
        micCount: Int,
        system: [Float],
        micMapper: MeetingTimelineMapper,
        sysMapper: MeetingTimelineMapper,
        sampleRate: Int = 16_000
    ) -> [Float] {
        guard micCount > 0, !system.isEmpty else { return system }
        guard !micMapper.anchors.isEmpty || !sysMapper.anchors.isEmpty else { return system }

        // Check max relative offset at start, middle, and end before allocating a copy.
        let sr = Double(sampleRate)
        let probes: [Int64] = [0, Int64(micCount / 2), Int64(max(0, micCount - 1))]
        var maxDriftSamples: Int64 = 0
        for p in probes {
            let tSession = micMapper.sessionTime(forSampleIndex: p)
            let sysIdx = sysMapper.sampleIndex(forSessionSeconds: tSession)
            maxDriftSamples = max(maxDriftSamples, abs(sysIdx - p))
        }
        guard Double(maxDriftSamples) / sr > 0.015 else { return system }

        // Piece-wise constant block alignment every 100 ms (fast, zero phase distortion inside 20 ms frames).
        let block = max(1, sampleRate / 10)
        var aligned = [Float](repeating: 0, count: micCount)
        let sysCount = system.count
        var mPos = 0
        while mPos < micCount {
            let n = min(block, micCount - mPos)
            let tSession = micMapper.sessionTime(forSampleIndex: Int64(mPos))
            let sStart = Int(sysMapper.sampleIndex(forSessionSeconds: tSession))
            if sStart < sysCount && sStart + n > 0 {
                let srcLo = max(0, sStart)
                let dstLo = mPos + (srcLo - sStart)
                let copyLen = min(n - (srcLo - sStart), sysCount - srcLo)
                if copyLen > 0 {
                    for k in 0..<copyLen {
                        aligned[dstLo + k] = system[srcLo + k]
                    }
                }
            }
            mPos += n
        }
        return aligned
    }

    /// Analyzes synchronized 16 kHz mono `mic` and `system` buffers and returns local-only speech
    /// regions, suppressing acoustic bleed from speakers and optional `excludedSpans` (e.g. Yap
    /// dictation or TTS playback spans).
    static func analyze(
        mic: [Float],
        system: [Float],
        micMapper: MeetingTimelineMapper? = nil,
        sysMapper: MeetingTimelineMapper? = nil,
        excludedSpans: [(start: Double, end: Double)] = [],
        config: Config = .default
    ) -> AnalysisResult {
        let alignedSystem: [Float]
        if let micMapper, let sysMapper {
            alignedSystem = alignSystemToMicTimeline(
                micCount: mic.count, system: system, micMapper: micMapper, sysMapper: sysMapper,
                sampleRate: config.sampleRate)
        } else {
            alignedSystem = system
        }
        let frameSamples = max(1, Int((Double(config.sampleRate) * config.frameSeconds).rounded()))
        let numFrames = min(mic.count, alignedSystem.count) / frameSamples
        guard numFrames > 0 else {
            return AnalysisResult(
                localSpeechRegions: [], estimatedDelayMs: 0, bleedSuppressedRatio: 0,
                totalFrames: 0, localSpeechMask: [])
        }

        // Compute per-frame RMS and 3-band spectral energy (low/mid/high via simple 1st-order diffs
        // & moving-average filters, ultra-fast on vDSP with zero FFT overhead).
        var micRMS = [Float](repeating: 0, count: numFrames)
        var sysRMS = [Float](repeating: 0, count: numFrames)
        var micLow = [Float](repeating: 0, count: numFrames)
        var micHigh = [Float](repeating: 0, count: numFrames)
        var sysLow = [Float](repeating: 0, count: numFrames)
        var sysHigh = [Float](repeating: 0, count: numFrames)

        mic.withUnsafeBufferPointer { micBuf in
            alignedSystem.withUnsafeBufferPointer { sysBuf in
                for f in 0..<numFrames {
                    let off = f * frameSamples
                    var mRms: Float = 0
                    var sRms: Float = 0
                    vDSP_rmsqv(micBuf.baseAddress! + off, 1, &mRms, vDSP_Length(frameSamples))
                    vDSP_rmsqv(sysBuf.baseAddress! + off, 1, &sRms, vDSP_Length(frameSamples))
                    micRMS[f] = mRms
                    sysRMS[f] = sRms

                    // High-frequency proxy (first-difference energy) vs low-frequency proxy (2-tap sum).
                    var mHi: Float = 0
                    var mLo: Float = 0
                    var sHi: Float = 0
                    var sLo: Float = 0
                    let mPtr = micBuf.baseAddress! + off
                    let sPtr = sysBuf.baseAddress! + off
                    for k in 1..<frameSamples {
                        let md = mPtr[k] - mPtr[k - 1]
                        let ms = 0.5 * (mPtr[k] + mPtr[k - 1])
                        mHi += md * md
                        mLo += ms * ms
                        let sd = sPtr[k] - sPtr[k - 1]
                        let ss = 0.5 * (sPtr[k] + sPtr[k - 1])
                        sHi += sd * sd
                        sLo += ss * ss
                    }
                    let invN = 1.0 / Float(max(1, frameSamples - 1))
                    micHigh[f] = (mHi * invN).squareRoot()
                    micLow[f] = (mLo * invN).squareRoot()
                    sysHigh[f] = (sHi * invN).squareRoot()
                    sysLow[f] = (sLo * invN).squareRoot()
                }
            }
        }

        // Estimate speaker-to-mic delay in frames (0...maxDelayFrames) per 10s window via normalized
        // cross-correlation on the 20 ms RMS envelopes.
        let maxLag = max(1, Int((config.maxDelaySeconds / config.frameSeconds).rounded()))
        let winFrames = max(50, Int((config.delayWindowSeconds / config.frameSeconds).rounded()))
        var lagPerFrame = [Int](repeating: 0, count: numFrames)
        var corrPerFrame = [Float](repeating: 0, count: numFrames)
        var estimatedLags: [Int] = []
        var lastGoodLag = 2 // ~40 ms default

        var winStart = 0
        while winStart < numFrames {
            let winEnd = min(numFrames, winStart + winFrames)
            let (bestLag, bestCorr) = estimateLag(
                micEnv: micRMS, sysEnv: sysRMS, start: winStart, end: winEnd, maxLag: maxLag)
            if bestCorr >= 0.35 {
                lastGoodLag = bestLag
                estimatedLags.append(bestLag)
            }
            for f in winStart..<winEnd {
                lagPerFrame[f] = lastGoodLag
                corrPerFrame[f] = bestCorr
            }
            winStart = winEnd
        }

        // Unbiased initial coupling gain from correlated remote-active frames (p40 ratio).
        // Prevents gain deadlock when true speaker-to-mic coupling exceeds ~0.5 (e.g. loud laptop speakers).
        var initFullRatios: [Float] = []
        var initLowRatios: [Float] = []
        var initHighRatios: [Float] = []
        var quietMicSamples: [Float] = []
        for f in 0..<numFrames {
            let m = micRMS[f]
            let lag = lagPerFrame[f]
            let sIdx = max(0, f - lag)
            let s = sysRMS[sIdx]
            if s < config.sysActiveRMS {
                if m > 1e-5 { quietMicSamples.append(m) }
            } else if corrPerFrame[f] >= 0.45 && m >= config.micNoiseFloorRMS {
                initFullRatios.append(min(1.5, m / max(1e-5, s)))
                initLowRatios.append(min(1.5, micLow[f] / max(1e-5, sysLow[sIdx])))
                initHighRatios.append(min(1.5, micHigh[f] / max(1e-5, sysHigh[sIdx])))
            }
        }
        func percentile(_ vals: [Float], _ p: Double, fallback: Float) -> Float {
            guard vals.count >= 8 else { return fallback }
            let sorted = vals.sorted()
            let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
            return sorted[idx]
        }

        // Adaptive room-noise floor when host is away (protects against steady fan/AC noise > 0.008 RMS).
        let adaptiveMicFloor: Float = quietMicSamples.count >= 25
            ? min(0.035, percentile(quietMicSamples, 0.20, fallback: config.micNoiseFloorRMS))
            : 0
        let effectiveRemoteSilentFloor = max(config.micNoiseFloorRMS, adaptiveMicFloor * 2.1)

        var gainFull: Float = max(0.02, min(1.35, percentile(initFullRatios, 0.40, fallback: 0.25)))
        var gainLow: Float = max(0.02, min(1.35, percentile(initLowRatios, 0.40, fallback: 0.25)))
        var gainHigh: Float = max(0.02, min(1.35, percentile(initHighRatios, 0.40, fallback: 0.25)))
        let marginLinear = powf(10.0, config.bleedMarginDB / 20.0)

        var localMask = [Bool](repeating: false, count: numFrames)
        var activeMicFrames = 0
        var suppressedBleedFrames = 0

        for f in 0..<numFrames {
            let t = (Double(f) + 0.5) * config.frameSeconds
            if excludedSpans.contains(where: { t >= $0.start && t <= $0.end }) {
                localMask[f] = false
                continue
            }

            let m = micRMS[f]
            guard m >= config.micNoiseFloorRMS else {
                localMask[f] = false
                continue
            }
            activeMicFrames += 1

            let lag = lagPerFrame[f]
            // Look across [lag-1, lag+2] to absorb sub-frame delay & room reverberation tail.
            // On the very first frames of a buffer (f < lag - 1), clamp to 0...f so the range
            // never inverts (lowerBound > upperBound) while still catching continuous bleed at t=0.
            var sPeak: Float = 0
            var sLoPeak: Float = 0
            var sHiPeak: Float = 0
            let hi = min(f, lag + 2)
            let lo = f < max(0, lag - 1) ? 0 : max(0, lag - 1)
            if lo <= hi {
                for d in lo...hi {
                    let idx = f - d
                    if idx >= 0 && idx < numFrames {
                        sPeak = max(sPeak, sysRMS[idx])
                        sLoPeak = max(sLoPeak, sysLow[idx])
                        sHiPeak = max(sHiPeak, sysHigh[idx])
                    }
                }
            }

            if sPeak < config.sysActiveRMS {
                // Remote is silent: guard against steady host-away room noise (AC/fan/hiss) by
                // requiring energy above the adaptive floor AND non-degenerate low/high speech balance.
                let hiLoRatio = micHigh[f] / max(1e-5, micLow[f])
                let looksLikeSpeech = m >= effectiveRemoteSilentFloor && hiLoRatio < 2.8
                localMask[f] = looksLikeSpeech
                continue
            }

            let predFull = max(1e-5, gainFull * sPeak)
            let predLow = max(1e-5, gainLow * sLoPeak)
            let predHigh = max(1e-5, gainHigh * sHiPeak)

            let ratioFull = m / predFull
            let ratioLow = micLow[f] / predLow
            let ratioHigh = micHigh[f] / predHigh

            // Double-talk / local speech detection: mic exceeds predicted bleed by >= marginDB
            // either overall OR strongly in high-frequency speech formants (bleed loses highs).
            let isLocal = (ratioFull >= marginLinear) || (ratioFull >= marginLinear * 0.72 && ratioHigh >= marginLinear * 1.15)
                || (ratioLow >= marginLinear * 1.2 && ratioFull >= 1.35)

            if isLocal {
                localMask[f] = true
            } else {
                localMask[f] = false
                suppressedBleedFrames += 1
                // Update bleed gain estimates only on confirmed bleed frames (prevents double-talk divergence).
                let obsFull = min(1.5, m / max(1e-5, sPeak))
                let obsLow = min(1.5, micLow[f] / max(1e-5, sLoPeak))
                let obsHigh = min(1.5, micHigh[f] / max(1e-5, sHiPeak))
                let alpha = config.nlmsStep
                gainFull = gainFull * (1 - alpha) + obsFull * alpha
                gainLow = gainLow * (1 - alpha) + obsLow * alpha
                gainHigh = gainHigh * (1 - alpha) + obsHigh * alpha
            }
        }

        // Convert frame mask into padded, merged speech regions.
        let totalDuration = Double(numFrames) * config.frameSeconds
        let regions = buildRegions(from: localMask, totalDuration: totalDuration, config: config)
        let bleedRatio = activeMicFrames > 0 ? Double(suppressedBleedFrames) / Double(activeMicFrames) : 0
        let medianLagMs: Double
        if estimatedLags.isEmpty {
            medianLagMs = 0
        } else {
            let sorted = estimatedLags.sorted()
            medianLagMs = Double(sorted[sorted.count / 2]) * config.frameSeconds * 1000.0
        }

        return AnalysisResult(
            localSpeechRegions: regions,
            estimatedDelayMs: medianLagMs,
            bleedSuppressedRatio: bleedRatio,
            totalFrames: numFrames,
            localSpeechMask: localMask
        )
    }

    /// Uncentered normalized envelope correlation over lags `0...maxLag` (frames). Shared with
    /// `MeetingMultiMicFusion`; only valid when one signal is known to lead the other (speaker → mic).
    static func estimateLag(
        micEnv: [Float], sysEnv: [Float], start: Int, end: Int, maxLag: Int
    ) -> (lag: Int, corr: Float) {
        var bestLag = 0
        var bestCorr: Float = -1
        for lag in 0...maxLag {
            guard end - (start + lag) >= 10 else { break }
            var dot: Float = 0
            var mNorm: Float = 0
            var sNorm: Float = 0
            var count = 0
            for f in (start + lag)..<end {
                let m = micEnv[f]
                let s = sysEnv[f - lag]
                dot += m * s
                mNorm += m * m
                sNorm += s * s
                count += 1
            }
            guard count >= 10, mNorm > 1e-6, sNorm > 1e-6 else { continue }
            let corr = dot / (mNorm.squareRoot() * sNorm.squareRoot())
            if corr > bestCorr {
                bestCorr = corr
                bestLag = lag
            }
        }
        return (bestLag, bestCorr)
    }

    /// Converts a per-frame activity mask into padded, merged regions (drops bursts shorter than
    /// `minSpeechSeconds`, pads by `speechPadSeconds`, merges gaps under `mergeGapSeconds`).
    /// Shared with `MeetingMultiMicFusion` so every gate uses identical hysteresis.
    static func buildRegions(
        from mask: [Bool], totalDuration: Double, config: Config
    ) -> [Region] {
        var raw: [Region] = []
        var runStart: Int?
        for i in 0..<mask.count {
            if mask[i] {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                let t0 = Double(s) * config.frameSeconds
                let t1 = Double(i) * config.frameSeconds
                if t1 - t0 >= config.minSpeechSeconds {
                    raw.append(Region(startSeconds: t0, endSeconds: t1))
                }
                runStart = nil
            }
        }
        if let s = runStart {
            let t0 = Double(s) * config.frameSeconds
            let t1 = Double(mask.count) * config.frameSeconds
            if t1 - t0 >= config.minSpeechSeconds {
                raw.append(Region(startSeconds: t0, endSeconds: t1))
            }
        }
        guard !raw.isEmpty else { return [] }

        // Pad and merge adjacent regions.
        var merged: [Region] = []
        for r in raw {
            let p0 = max(0, r.startSeconds - config.speechPadSeconds)
            let p1 = min(totalDuration, r.endSeconds + config.speechPadSeconds)
            if let last = merged.last, p0 - last.endSeconds <= config.mergeGapSeconds {
                merged[merged.count - 1] = Region(startSeconds: last.startSeconds, endSeconds: max(last.endSeconds, p1))
            } else {
                merged.append(Region(startSeconds: p0, endSeconds: p1))
            }
        }
        return merged
    }
}
