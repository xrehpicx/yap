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

    /// Analyzes synchronized 16 kHz mono `mic` and `system` buffers and returns local-only speech
    /// regions, suppressing acoustic bleed from speakers and optional `excludedSpans` (e.g. Yap
    /// dictation or TTS playback spans).
    static func analyze(
        mic: [Float],
        system: [Float],
        excludedSpans: [(start: Double, end: Double)] = [],
        config: Config = .default
    ) -> AnalysisResult {
        let frameSamples = max(1, Int((Double(config.sampleRate) * config.frameSeconds).rounded()))
        let numFrames = min(mic.count, system.count) / frameSamples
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
            system.withUnsafeBufferPointer { sysBuf in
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
            }
            winStart = winEnd
        }

        // Track adaptive bleed coupling gain (in linear amplitude ratio) across 3 bands via NLMS
        // whenever remote audio is active and mic isn't overwhelmingly louder (double-talk guard).
        var gainFull: Float = 0.25
        var gainLow: Float = 0.25
        var gainHigh: Float = 0.25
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
                // Remote is silent → mic energy above noise floor is unambiguously local speech.
                localMask[f] = true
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
