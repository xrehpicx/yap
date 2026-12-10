import Accelerate
import Darwin
import Foundation

// MARK: - Monotonic Nanosecond Clock

/// Every timestamp that crosses the wire between Macs is in **nanoseconds** of the sender's
/// monotonic clock. Raw `mach_absolute_time()` ticks never leave a Mac: their timebase is 1 ns on
/// Intel but ~41.67 ns on Apple Silicon, so mixing them silently breaks alignment.
enum CollabMonotonicClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Current monotonic time in nanoseconds (`CLOCK_UPTIME_RAW` = mach time in ns).
    static func nowNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    /// Converts this Mac's `mach_absolute_time()` ticks to nanoseconds.
    static func nanoseconds(fromMachTicks ticks: UInt64) -> UInt64 {
        let numer = UInt64(max(1, timebase.numer))
        let denom = UInt64(max(1, timebase.denom))
        if numer == denom { return ticks }
        let (high, low) = ticks.multipliedFullWidth(by: numer)
        return denom.dividingFullWidth((high, low)).quotient
    }

    /// Signed `a - b` for two monotonic nanosecond readings (wrap-safe).
    @inline(__always)
    static func signedDelta(_ a: UInt64, _ b: UInt64) -> Int64 {
        Int64(bitPattern: a &- b)
    }
}

// MARK: - Coarse Network Sync (PTP-style ping-pong)

/// One ping-pong exchange. The **peer is the client** and the **host is the server**:
///
///     t1 = peer sends ping        (peer clock)
///     t2 = host receives ping     (host clock)
///     t3 = host sends pong        (host clock)
///     t4 = peer receives pong     (peer clock)
///
/// so `offset = ((t2 - t1) + (t3 - t4)) / 2` satisfies **`t_host = t_peer + offset`** and
/// `rtt = (t4 - t1) - (t3 - t2)`. Maps 1:1 onto the Phase 1 wire structs: `CollabClockPing.t0`
/// is `t1`, and `CollabClockPong` carries `(t0, t1, t2)` = `(t1, t2, t3)`.
struct CollabClockSample: Equatable, Sendable {
    let t1: UInt64
    let t2: UInt64
    let t3: UInt64
    let t4: UInt64

    init(t1: UInt64, t2: UInt64, t3: UInt64, t4: UInt64) {
        self.t1 = t1
        self.t2 = t2
        self.t3 = t3
        self.t4 = t4
    }

    /// Builds a sample from the host's pong and the peer's local receive time.
    init(pong: CollabClockPong, receivedAtPeerNanos t4: UInt64) {
        self.init(t1: pong.t0, t2: pong.t1, t3: pong.t2, t4: t4)
    }

    /// Host clock minus peer clock (`t_host = t_peer + offset`), in nanoseconds.
    var offsetNanoseconds: Int64 {
        let a = CollabMonotonicClock.signedDelta(t2, t1)
        let b = CollabMonotonicClock.signedDelta(t3, t4)
        // Halve each term first so two large offsets can never overflow Int64.
        return a / 2 + b / 2 + (a % 2 + b % 2) / 2
    }

    /// Network round trip excluding the host's processing time, in nanoseconds (never negative).
    var roundTripNanoseconds: Int64 {
        max(0, CollabMonotonicClock.signedDelta(t4, t1) - CollabMonotonicClock.signedDelta(t3, t2))
    }

    /// Peer clock at the midpoint of the exchange.
    var peerMidpointNanoseconds: UInt64 {
        t1 &+ UInt64(max(0, CollabMonotonicClock.signedDelta(t4, t1)) / 2)
    }

    /// Host clock at the midpoint of the exchange.
    var hostMidpointNanoseconds: UInt64 {
        t2 &+ UInt64(max(0, CollabMonotonicClock.signedDelta(t3, t2)) / 2)
    }

    /// Structurally valid: receive after send on both clocks, RTT under 2 s.
    var isPlausible: Bool {
        CollabMonotonicClock.signedDelta(t4, t1) >= 0
            && CollabMonotonicClock.signedDelta(t3, t2) >= 0
            && roundTripNanoseconds < 2_000_000_000
    }
}

/// Min-RTT clock-offset estimator over a window of ≥ 16 ping-pong samples.
///
/// Wi-Fi delays are asymmetric and bursty, so averaging every sample biases the offset by half the
/// asymmetry. Only the fastest exchanges (lowest RTT) bound the asymmetry tightly; among those, a
/// median/MAD pass rejects the remaining outliers.
struct CollabClockEstimator: Sendable {
    struct Estimate: Equatable, Sendable {
        /// Host minus peer (`t_host = t_peer + offset`).
        var offsetNanoseconds: Int64
        /// Best (minimum) round trip among the samples used.
        var roundTripNanoseconds: Int64
        /// Peer clock the offset refers to (mean midpoint of the samples used).
        var peerMidpointNanoseconds: UInt64
        var samplesUsed: Int

        var offsetSeconds: Double { Double(offsetNanoseconds) / 1e9 }
        var roundTripSeconds: Double { Double(roundTripNanoseconds) / 1e9 }
        var hostMidpointNanoseconds: UInt64 {
            UInt64(bitPattern: Int64(bitPattern: peerMidpointNanoseconds) &+ offsetNanoseconds)
        }
    }

    static let minimumSamples = 16

    let capacity: Int
    private(set) var samples: [CollabClockSample] = []

    init(capacity: Int = 64) {
        self.capacity = max(Self.minimumSamples, capacity)
    }

    var isReady: Bool { samples.count >= Self.minimumSamples }

    mutating func add(_ sample: CollabClockSample) {
        guard sample.isPlausible else { return }
        samples.append(sample)
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
    }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    func estimate() -> Estimate? {
        Self.estimate(from: samples)
    }

    static func estimate(from samples: [CollabClockSample]) -> Estimate? {
        let valid = samples.filter(\.isPlausible)
        guard valid.count >= minimumSamples else { return nil }
        let byRTT = valid.sorted { $0.roundTripNanoseconds < $1.roundTripNanoseconds }
        let minRTT = byRTT[0].roundTripNanoseconds
        // Fastest quarter (at least 4), plus anything within 25% / 0.3 ms of the best round trip.
        let quarter = max(4, byRTT.count / 4)
        let rttCeiling = max(minRTT + minRTT / 4, minRTT + 300_000)
        var kept = byRTT.enumerated()
            .filter { $0.offset < quarter || $0.element.roundTripNanoseconds <= rttCeiling }
            .map(\.element)

        // Median/MAD outlier rejection on the offsets of the fast samples.
        let offsets = kept.map(\.offsetNanoseconds).sorted()
        let median = offsets[offsets.count / 2]
        let deviations = offsets.map { abs($0 - median) }.sorted()
        let mad = deviations[deviations.count / 2]
        let tolerance = max(3 * mad, minRTT / 2, 100_000)
        let inliers = kept.filter { abs($0.offsetNanoseconds - median) <= tolerance }
        if inliers.count >= 2 { kept = inliers }

        // Mean offset at the mean peer time stays exact under linear drift within the window.
        let n = Int64(kept.count)
        let base = kept[0].peerMidpointNanoseconds
        var offsetSum: Int64 = 0
        var midSum: Int64 = 0
        for s in kept {
            offsetSum += s.offsetNanoseconds
            midSum += CollabMonotonicClock.signedDelta(s.peerMidpointNanoseconds, base)
        }
        return Estimate(
            offsetNanoseconds: offsetSum / n,
            roundTripNanoseconds: kept.map(\.roundTripNanoseconds).min() ?? minRTT,
            peerMidpointNanoseconds: UInt64(bitPattern: Int64(bitPattern: base) &+ midSum / n),
            samplesUsed: kept.count)
    }

    /// Manifest anchor for the current estimate. `hostSessionSeconds` converts a host monotonic
    /// nanosecond reading to host session seconds (the host's own clock, so it's exact).
    func makeAnchor(
        peerId: String,
        hostSessionSeconds: (UInt64) -> Double
    ) -> MeetingClockSyncAnchor? {
        guard let e = estimate() else { return nil }
        return MeetingClockSyncAnchor(
            peerId: peerId,
            offsetSeconds: e.offsetSeconds,
            roundTripSeconds: e.roundTripSeconds,
            sessionSeconds: hostSessionSeconds(e.hostMidpointNanoseconds),
            peerMonotonicNanos: e.peerMidpointNanoseconds,
            offsetNanos: e.offsetNanoseconds)
    }
}

// MARK: - Voice-Band DSP Primitives (shared with MeetingMultiMicFusion)

/// Cascaded biquad filter on `vDSP_biquad`, keeping its delay state across `process` calls so
/// long recordings can be streamed block by block.
final class CollabBiquadCascade {
    private let setup: vDSP_biquad_Setup
    private var delay: [Float]
    private let sectionCount: Int

    /// `sections` holds `[b0, b1, b2, a1, a2]` per section, already normalized by `a0`.
    init?(sections: [[Double]]) {
        let flat = sections.flatMap { $0 }
        guard !sections.isEmpty, flat.count == sections.count * 5,
              let setup = vDSP_biquad_CreateSetup(flat, vDSP_Length(sections.count))
        else { return nil }
        self.setup = setup
        self.sectionCount = sections.count
        self.delay = [Float](repeating: 0, count: 2 * sections.count + 2)
    }

    deinit {
        vDSP_biquad_DestroySetup(setup)
    }

    func reset() {
        for i in delay.indices { delay[i] = 0 }
    }

    func process(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return [] }
        var output = [Float](repeating: 0, count: input.count)
        input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                delay.withUnsafeMutableBufferPointer { d in
                    vDSP_biquad(setup, d.baseAddress!, src.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(input.count))
                }
            }
        }
        // Denormal / instability guard: a NaN must never reach the mix or the gates.
        for i in output.indices where !output[i].isFinite {
            output[i] = 0
            reset()
        }
        return output
    }

    /// RBJ-cookbook 2nd-order Butterworth (Q = 1/√2) sections.
    static func butterworthSection(lowPass: Bool, cutoffHz: Double, sampleRate: Double) -> [Double] {
        let nyquistSafe = min(cutoffHz, sampleRate * 0.49)
        let w0 = 2 * Double.pi * nyquistSafe / sampleRate
        let cosw = cos(w0)
        let alpha = sin(w0) / (2 * (1 / 2.0.squareRoot()))
        let a0 = 1 + alpha
        let a1 = -2 * cosw / a0
        let a2 = (1 - alpha) / a0
        if lowPass {
            let b = (1 - cosw) / 2 / a0
            return [b, (1 - cosw) / a0, b, a1, a2]
        }
        let b = (1 + cosw) / 2 / a0
        return [b, -(1 + cosw) / a0, b, a1, a2]
    }
}

enum CollabVoiceBand {
    static let lowHz: Double = 300
    static let highHz: Double = 3_400

    /// 300–3400 Hz Butterworth band-pass (2nd-order high-pass + 2nd-order low-pass), rejecting AC
    /// hum, desk thumps and keyboard-click / hiss energy.
    static func makeFilter(sampleRate: Int = 16_000) -> CollabBiquadCascade? {
        let sr = Double(sampleRate)
        return CollabBiquadCascade(sections: [
            CollabBiquadCascade.butterworthSection(lowPass: false, cutoffHz: lowHz, sampleRate: sr),
            CollabBiquadCascade.butterworthSection(lowPass: true, cutoffHz: highHz, sampleRate: sr),
        ])
    }

    /// 4th-order Butterworth high-pass above the HFP telephone band (narrowband mic detection).
    static func makeAboveBandFilter(sampleRate: Int = 16_000, cutoffHz: Double = 4_200) -> CollabBiquadCascade? {
        let sr = Double(sampleRate)
        let section = CollabBiquadCascade.butterworthSection(lowPass: false, cutoffHz: cutoffHz, sampleRate: sr)
        return CollabBiquadCascade(sections: [section, section])
    }

    /// Framed RMS (`window` samples every `hop` samples).
    static func frameRMS(_ x: [Float], hop: Int, window: Int) -> [Float] {
        guard hop > 0, window > 0, x.count >= window else { return [] }
        let frames = (x.count - window) / hop + 1
        var out = [Float](repeating: 0, count: frames)
        x.withUnsafeBufferPointer { buf in
            for f in 0..<frames {
                var r: Float = 0
                vDSP_rmsqv(buf.baseAddress! + f * hop, 1, &r, vDSP_Length(window))
                out[f] = r
            }
        }
        return out
    }

    /// Voice-band log-energy envelope in dB (floored at −100 dB).
    static func logEnergyEnvelope(
        _ samples: [Float], sampleRate: Int = 16_000, hopSeconds: Double, windowSeconds: Double = 0.02
    ) -> [Float] {
        guard let filter = makeFilter(sampleRate: sampleRate) else { return [] }
        let band = filter.process(samples)
        let hop = max(1, Int((Double(sampleRate) * hopSeconds).rounded()))
        let window = max(1, Int((Double(sampleRate) * windowSeconds).rounded()))
        return frameRMS(band, hop: hop, window: window).map { 20 * log10f(max($0, 1e-5)) }
    }

    static func percentile(_ values: [Float], _ p: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }
}

// MARK: - Fine Acoustic Lag (mean-removed log-energy envelope cross-correlation)

struct CollabAcousticLagResult: Equatable, Sendable {
    /// Positive when `other` lags `reference`: `other(t) ≈ reference(t − lag)`.
    var lagSeconds: Double
    /// Pearson correlation at the best coarse lag (mean-removed, so unrelated noise scores ≈ 0).
    var peakCorrelation: Float
    /// Best competing local peak at least `exclusionFrames` away from the main peak.
    var secondPeakCorrelation: Float
    var sharpness: Float
    var zScore: Float
    var isConfident: Bool
}

enum CollabAcousticLag {
    struct Config: Sendable {
        var sampleRate: Int = 16_000
        var maxLagSeconds: Double = 0.30
        /// Coarse stage: 20 ms hop over the voice-band log-energy envelope.
        var coarseHopSeconds: Double = 0.02
        /// Fine stage: 1 ms hop around the coarse peak, then parabolic interpolation.
        var fineHopSeconds: Double = 0.001
        var envelopeWindowSeconds: Double = 0.02
        var minPeakCorrelation: Float = 0.5
        var minSharpness: Float = 1.2
        // A single broad lobe over ±300 ms tops out near z ≈ 2–4, so z only backs up peak + sharpness.
        var minZScore: Float = 1.5
        /// Competing peaks closer than this (coarse frames) are the same lobe, not a rival.
        var exclusionFrames: Int = 3
        /// p90 − p10 of the dB envelope: stationary noise sits near 1 dB, speech well above 10 dB.
        var minDynamicRangeDB: Float = 8
        var minOverlapFraction: Double = 0.5

        static let `default` = Config()
    }

    /// Mean-removed (Pearson) correlation of `a[i]` against `b[i + lag]` for `lag ∈ -maxLag...maxLag`.
    static func correlate(_ a: [Float], _ b: [Float], maxLag: Int, minOverlap: Int) -> [Float] {
        var out = [Float](repeating: 0, count: 2 * maxLag + 1)
        for lag in -maxLag...maxLag {
            let i0 = max(0, -lag)
            let i1 = min(a.count, b.count - lag)
            let n = i1 - i0
            guard n >= max(4, minOverlap) else { continue }
            var ma: Float = 0
            var mb: Float = 0
            a.withUnsafeBufferPointer { pa in vDSP_meanv(pa.baseAddress! + i0, 1, &ma, vDSP_Length(n)) }
            b.withUnsafeBufferPointer { pb in vDSP_meanv(pb.baseAddress! + i0 + lag, 1, &mb, vDSP_Length(n)) }
            var dot: Float = 0
            var na: Float = 0
            var nb: Float = 0
            for i in i0..<i1 {
                let x = a[i] - ma
                let y = b[i + lag] - mb
                dot += x * y
                na += x * x
                nb += y * y
            }
            guard na > 1e-9, nb > 1e-9 else { continue }
            out[lag + maxLag] = dot / (na.squareRoot() * nb.squareRoot())
        }
        return out
    }

    static func hasSpeechDynamics(_ envelopeDB: [Float], minRangeDB: Float) -> Bool {
        guard envelopeDB.count >= 10 else { return false }
        return CollabVoiceBand.percentile(envelopeDB, 0.9) - CollabVoiceBand.percentile(envelopeDB, 0.1) >= minRangeDB
    }

    /// Estimates the lag of `other` relative to `reference` (both 16 kHz, roughly aligned already).
    /// Returns nil when either side lacks speech dynamics (silence / stationary noise only).
    static func estimate(
        reference: [Float], other: [Float], config: Config = .default
    ) -> CollabAcousticLagResult? {
        let sr = config.sampleRate
        let coarseA = CollabVoiceBand.logEnergyEnvelope(
            reference, sampleRate: sr, hopSeconds: config.coarseHopSeconds, windowSeconds: config.envelopeWindowSeconds)
        let coarseB = CollabVoiceBand.logEnergyEnvelope(
            other, sampleRate: sr, hopSeconds: config.coarseHopSeconds, windowSeconds: config.envelopeWindowSeconds)
        guard hasSpeechDynamics(coarseA, minRangeDB: config.minDynamicRangeDB),
              hasSpeechDynamics(coarseB, minRangeDB: config.minDynamicRangeDB)
        else { return nil }

        let maxLag = max(1, Int((config.maxLagSeconds / config.coarseHopSeconds).rounded(.up)))
        let minOverlap = Int(Double(min(coarseA.count, coarseB.count)) * config.minOverlapFraction)
        let corr = correlate(coarseA, coarseB, maxLag: maxLag, minOverlap: minOverlap)
        guard let peakIdx = corr.indices.max(by: { corr[$0] < corr[$1] }) else { return nil }
        let peak = corr[peakIdx]

        // Second-best *non-adjacent* local peak; if the curve has none, the strongest value outside
        // the main lobe stands in (floored so a single clean lobe yields a finite ratio).
        var second: Float = -1
        for i in corr.indices where abs(i - peakIdx) > config.exclusionFrames {
            let left = i > 0 ? corr[i - 1] : -Float.infinity
            let right = i + 1 < corr.count ? corr[i + 1] : -Float.infinity
            if corr[i] >= left && corr[i] >= right { second = max(second, corr[i]) }
        }
        if second < 0 {
            second = corr.indices.filter { abs($0 - peakIdx) > config.exclusionFrames }.map { corr[$0] }.max() ?? 0
        }
        second = max(second, 0.05)
        var mean: Float = 0
        var std: Float = 0
        vDSP_normalize(corr, 1, nil, 1, &mean, &std, vDSP_Length(corr.count))
        let z = std > 1e-6 ? (peak - mean) / std : 0
        let sharpness = peak / second

        // Fine stage: 1 ms hop envelope, searched ±(one coarse hop + 5 ms) around the coarse lag.
        let coarseLagSeconds = Double(peakIdx - maxLag) * config.coarseHopSeconds
        var lagSeconds = coarseLagSeconds
        let fineA = CollabVoiceBand.logEnergyEnvelope(
            reference, sampleRate: sr, hopSeconds: config.fineHopSeconds, windowSeconds: config.envelopeWindowSeconds)
        let fineB = CollabVoiceBand.logEnergyEnvelope(
            other, sampleRate: sr, hopSeconds: config.fineHopSeconds, windowSeconds: config.envelopeWindowSeconds)
        let fineCenter = Int((coarseLagSeconds / config.fineHopSeconds).rounded())
        let fineRadius = Int(((config.coarseHopSeconds + 0.005) / config.fineHopSeconds).rounded())
        let fineMinOverlap = Int(Double(min(fineA.count, fineB.count)) * config.minOverlapFraction)
        if fineA.count > 8, fineB.count > 8 {
            // Shift `b` so the fine search is centered on the coarse lag.
            let fineMax = abs(fineCenter) + fineRadius
            let fineCorr = correlate(fineA, fineB, maxLag: fineMax, minOverlap: fineMinOverlap)
            let lo = fineCenter - fineRadius + fineMax
            let hi = fineCenter + fineRadius + fineMax
            if lo >= 0, hi < fineCorr.count,
               let best = (lo...hi).max(by: { fineCorr[$0] < fineCorr[$1] })
            {
                var refined = Double(best - fineMax)
                if best > lo, best < hi {
                    let y0 = Double(fineCorr[best - 1])
                    let y1 = Double(fineCorr[best])
                    let y2 = Double(fineCorr[best + 1])
                    let denom = y0 - 2 * y1 + y2
                    if abs(denom) > 1e-9 {
                        refined += max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom))
                    }
                }
                lagSeconds = refined * config.fineHopSeconds
            }
        }

        let confident = peak >= config.minPeakCorrelation
            && sharpness >= config.minSharpness
            && z >= config.minZScore
        return CollabAcousticLagResult(
            lagSeconds: lagSeconds,
            peakCorrelation: peak,
            secondPeakCorrelation: second,
            sharpness: sharpness,
            zScore: z,
            isConfident: confident)
    }

    /// Splits two equally-indexed buffers into `windowSeconds` windows every `hopSeconds`.
    static func windows(
        _ a: [Float], _ b: [Float], sampleRate: Int, windowSeconds: Double, hopSeconds: Double
    ) -> [(reference: [Float], other: [Float])] {
        let n = min(a.count, b.count)
        let win = Int(windowSeconds * Double(sampleRate))
        let hop = max(1, Int(hopSeconds * Double(sampleRate)))
        guard n > 0 else { return [] }
        if n <= win { return [(Array(a[0..<n]), Array(b[0..<n]))] }
        var out: [(reference: [Float], other: [Float])] = []
        var s = 0
        while s + win <= n {
            out.append((Array(a[s..<(s + win)]), Array(b[s..<(s + win)])))
            s += hop
        }
        return out
    }
}

/// Phase 3 simultaneous-start merge verification: are two recordings of the *same room*?
enum CollabAcousticRoomCheck {
    struct Result: Equatable, Sendable {
        var isSameRoom: Bool
        /// Median lag of `peer` relative to `host` over confident windows.
        var lagSeconds: Double?
        var speechWindows: Int
        var confidentWindows: Int
        var medianPeakCorrelation: Float
    }

    static func check(
        host: [Float],
        peer: [Float],
        windowSeconds: Double = 8,
        hopSeconds: Double = 4,
        config: CollabAcousticLag.Config = .default
    ) -> Result {
        let wins = CollabAcousticLag.windows(
            host, peer, sampleRate: config.sampleRate, windowSeconds: windowSeconds, hopSeconds: hopSeconds)
        var speech = 0
        var lags: [Double] = []
        var peaks: [Float] = []
        for w in wins {
            guard let r = CollabAcousticLag.estimate(reference: w.reference, other: w.other, config: config) else { continue }
            speech += 1
            peaks.append(r.peakCorrelation)
            if r.isConfident { lags.append(r.lagSeconds) }
        }
        let medianPeak = peaks.isEmpty ? 0 : CollabVoiceBand.percentile(peaks, 0.5)
        guard speech > 0, !lags.isEmpty else {
            return Result(isSameRoom: false, lagSeconds: nil, speechWindows: speech, confidentWindows: 0, medianPeakCorrelation: medianPeak)
        }
        let sorted = lags.sorted()
        let median = sorted[sorted.count / 2]
        let consistent = lags.filter { abs($0 - median) <= 0.03 }.count
        let same = Double(lags.count) / Double(speech) >= 0.6 && Double(consistent) / Double(lags.count) >= 0.6
        return Result(
            isSameRoom: same, lagSeconds: same ? median : nil, speechWindows: speech,
            confidentWindows: lags.count, medianPeakCorrelation: medianPeak)
    }

    /// Constant device / Bluetooth latency of `other` vs `reference` (±250 ms), as the median over
    /// confident speech windows. Nil when no window is confident.
    static func estimateDeviceLag(
        windows: [(reference: [Float], other: [Float])],
        maxLagSeconds: Double = 0.25,
        config: CollabAcousticLag.Config = .default
    ) -> (lagSeconds: Double, windowsUsed: Int)? {
        var cfg = config
        cfg.maxLagSeconds = maxLagSeconds
        var lags: [Double] = []
        for w in windows {
            if let r = CollabAcousticLag.estimate(reference: w.reference, other: w.other, config: cfg), r.isConfident {
                lags.append(r.lagSeconds)
            }
        }
        guard !lags.isEmpty else { return nil }
        let sorted = lags.sorted()
        let mid = sorted.count / 2
        let median = sorted.count % 2 == 1 ? sorted[mid] : 0.5 * (sorted[mid - 1] + sorted[mid])
        return (median, lags.count)
    }

    static func estimateDeviceLag(
        reference: [Float], other: [Float], windowSeconds: Double = 8, maxLagSeconds: Double = 0.25,
        config: CollabAcousticLag.Config = .default
    ) -> (lagSeconds: Double, windowsUsed: Int)? {
        estimateDeviceLag(
            windows: CollabAcousticLag.windows(
                reference, other, sampleRate: config.sampleRate, windowSeconds: windowSeconds, hopSeconds: windowSeconds),
            maxLagSeconds: maxLagSeconds, config: config)
    }
}

// MARK: - Per-Epoch Timeline Mapping

/// Ordinary least-squares line `y = meanY + slope · (x − meanX)` (centered for precision).
struct CollabLinearFit: Equatable, Sendable {
    var meanX: Double
    var meanY: Double
    var slope: Double

    func y(atX x: Double) -> Double { meanY + (x - meanX) * slope }
    func x(atY y: Double) -> Double { slope != 0 ? meanX + (y - meanY) / slope : meanX }

    /// Fits `ys` against `xs`; slopes more than `maxRelativeDeviation` from `nominalSlope` (or a
    /// single point) fall back to the nominal slope through the mean.
    static func fit(
        xs: [Double], ys: [Double], nominalSlope: Double, maxRelativeDeviation: Double = 0.01
    ) -> CollabLinearFit? {
        let n = min(xs.count, ys.count)
        guard n > 0 else { return nil }
        let meanX = xs.prefix(n).reduce(0, +) / Double(n)
        let meanY = ys.prefix(n).reduce(0, +) / Double(n)
        var num = 0.0
        var den = 0.0
        for i in 0..<n {
            let dx = xs[i] - meanX
            num += dx * (ys[i] - meanY)
            den += dx * dx
        }
        var slope = nominalSlope
        if n >= 2, den > 0 {
            let raw = num / den
            if raw.isFinite, nominalSlope != 0, abs(raw / nominalSlope - 1) <= maxRelativeDeviation {
                slope = raw
            }
        }
        return CollabLinearFit(meanX: meanX, meanY: meanY, slope: slope)
    }
}

/// One continuous capture run of one peer track, with its own clock fit.
///
/// Chain: peer `sampleIndex` → peer monotonic ns (OLS over the peer's chunk anchors) →
/// `+ offset(t)` → host `sessionSeconds` (OLS over the peer's clock-sync anchors) → minus the
/// acoustically measured constant device latency. Times are **never clamped**: audio captured before
/// the host's session origin keeps its negative session time.
struct CollabTimelineEpoch: Sendable {
    let deviceId: String
    let channel: MeetingChannel
    let trackEpoch: Int
    let chunks: [MeetingChunkRecord]
    let sampleRate: Double
    /// First / one-past-last capture sample index covered by `chunks`.
    let startSampleIndex: Int64
    let endSampleIndex: Int64
    /// Composite `sampleIndex → sessionSeconds` line (before `deviceLagSeconds`).
    let sampleToSession: CollabLinearFit
    /// True when the fit went through clock-sync anchors (false = fallback from chunk anchors).
    let usedClockSync: Bool
    /// Constant capture latency of this device vs the host mic (positive = this track arrives late).
    var deviceLagSeconds: Double = 0

    func sessionSeconds(forSampleIndex index: Int64) -> Double {
        sampleToSession.y(atX: Double(index)) - deviceLagSeconds
    }

    func sampleIndex(forSessionSeconds t: Double) -> Double {
        sampleToSession.x(atY: t + deviceLagSeconds)
    }

    var startSessionSeconds: Double { sessionSeconds(forSampleIndex: startSampleIndex) }
    var endSessionSeconds: Double { sessionSeconds(forSampleIndex: endSampleIndex) }

    /// Anchors every `stepSamples` for the legacy `MeetingTimelineMapper` (which clamps at 0 —
    /// use `sessionSeconds(forSampleIndex:)` wherever pre-origin audio matters).
    func timeAnchors(stepSamples: Int64 = 16_000) -> [MeetingTimeAnchor] {
        guard endSampleIndex > startSampleIndex else { return [] }
        var out: [MeetingTimeAnchor] = []
        var i = startSampleIndex
        while i < endSampleIndex {
            out.append(MeetingTimeAnchor(sampleIndex: i, hostTime: 0, sessionSeconds: sessionSeconds(forSampleIndex: i)))
            i += max(1, stepSamples)
        }
        out.append(MeetingTimeAnchor(
            sampleIndex: endSampleIndex, hostTime: 0, sessionSeconds: sessionSeconds(forSampleIndex: endSampleIndex)))
        return out
    }

    func timelineMapper() -> MeetingTimelineMapper {
        MeetingTimelineMapper(anchors: timeAnchors(), nominalSampleRate: sampleRate)
    }

    /// `[start, end)` on a 16 kHz master grid whose sample 0 sits at `gridOriginSeconds`.
    func masterSampleRange(gridOriginSeconds: Double, gridSampleRate: Double = 16_000) -> Range<Int64> {
        let s = Int64(((startSessionSeconds - gridOriginSeconds) * gridSampleRate).rounded())
        let e = Int64(((endSessionSeconds - gridOriginSeconds) * gridSampleRate).rounded())
        return s..<max(s, e)
    }
}

struct CollabEpochTimeline: Sendable {
    let deviceId: String
    let channel: MeetingChannel
    var epochs: [CollabTimelineEpoch]

    /// Maps a capture sample in the given epoch to host session seconds (unclamped).
    func sessionSeconds(forSampleIndex index: Int64, epoch: Int) -> Double? {
        epochs.first { $0.trackEpoch == epoch }?.sessionSeconds(forSampleIndex: index)
    }

    /// Splits chunk records into capture epochs: an explicit `trackEpoch` change, a sample counter
    /// that goes backwards (reconnect / device switch), or a > `maxClockJumpSeconds` jump between
    /// the monotonic clock and the sample count (capture gap) each start a new epoch.
    static func segmentEpochs(
        _ chunks: [MeetingChunkRecord], sampleRate: Double = 16_000, maxClockJumpSeconds: Double = 0.05
    ) -> [[MeetingChunkRecord]] {
        let sorted = chunks.sorted {
            let e0 = $0.trackEpoch ?? Int.min
            let e1 = $1.trackEpoch ?? Int.min
            if e0 != e1 { return e0 < e1 }
            // M5: Newest-first backfill writes earlier sample ranges with higher chunk indices
            // inside the same explicit `trackEpoch`. Sorting by `startSampleIndex` reassembles
            // them into one contiguous epoch while keeping legacy (`trackEpoch == nil`) index order.
            if $0.trackEpoch != nil && $1.trackEpoch != nil && $0.startSampleIndex != $1.startSampleIndex {
                return $0.startSampleIndex < $1.startSampleIndex
            }
            return $0.index < $1.index
        }
        var groups: [[MeetingChunkRecord]] = []
        var current: [MeetingChunkRecord] = []
        for rec in sorted {
            if let prev = current.last {
                var split = rec.trackEpoch != prev.trackEpoch
                if rec.startSampleIndex < prev.startSampleIndex + prev.frameCount { split = true }
                if !split,
                   let a = prev.anchors.last(where: { $0.monotonicNanos != nil }),
                   let b = rec.anchors.first(where: { $0.monotonicNanos != nil }),
                   let na = a.monotonicNanos, let nb = b.monotonicNanos
                {
                    let actual = Double(CollabMonotonicClock.signedDelta(nb, na)) / 1e9
                    let expected = Double(b.sampleIndex - a.sampleIndex) / sampleRate
                    if abs(actual - expected) > maxClockJumpSeconds { split = true }
                }
                if split {
                    groups.append(current)
                    current = []
                }
            }
            current.append(rec)
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    /// Builds per-epoch fits for one peer track.
    ///
    /// - `clockAnchors`: this peer's `MeetingClockSyncAnchor`s (those without `peerMonotonicNanos`
    ///   are ignored; slow round trips are rejected).
    /// - `fallbackStartSessionSeconds`: where to place an epoch with no usable clock data at all
    ///   (e.g. the `peerJoined` time).
    static func build(
        deviceId: String,
        channel: MeetingChannel,
        chunks: [MeetingChunkRecord],
        clockAnchors: [MeetingClockSyncAnchor],
        sampleRate: Double = 16_000,
        fallbackStartSessionSeconds: Double = 0
    ) -> CollabEpochTimeline {
        let usable = filteredClockAnchors(clockAnchors)
        var epochs: [CollabTimelineEpoch] = []
        for (ordinal, group) in segmentEpochs(chunks, sampleRate: sampleRate).enumerated() {
            guard let first = group.first else { continue }
            let start = group.map(\.startSampleIndex).min() ?? first.startSampleIndex
            let end = group.map { $0.startSampleIndex + $0.frameCount }.max() ?? start
            let anchors = group.flatMap(\.anchors).sorted { $0.sampleIndex < $1.sampleIndex }
            let nsAnchors = anchors.filter { $0.monotonicNanos != nil }
            let nominal = 1.0 / sampleRate

            var composite: CollabLinearFit?
            var usedClock = false
            if !nsAnchors.isEmpty, !usable.isEmpty, let ref = nsAnchors.first?.monotonicNanos {
                // Stage 1: sample index → peer ns (relative to `ref` for precision).
                let xs = nsAnchors.map { Double($0.sampleIndex) }
                let ys = nsAnchors.map { Double(CollabMonotonicClock.signedDelta($0.monotonicNanos!, ref)) }
                let s2p = CollabLinearFit.fit(xs: xs, ys: ys, nominalSlope: 1e9 * nominal)
                // Stage 2: peer ns → host session seconds, from anchors near this epoch.
                let lo = (ys.min() ?? 0) - 60e9
                let hi = (ys.max() ?? 0) + 60e9
                var near = usable.filter {
                    let x = Double(CollabMonotonicClock.signedDelta($0.peerMonotonicNanos!, ref))
                    return x >= lo && x <= hi
                }
                if near.count < 2 { near = usable }
                let px = near.map { Double(CollabMonotonicClock.signedDelta($0.peerMonotonicNanos!, ref)) }
                let py = near.map(\.sessionSeconds)
                if let s2p, let p2s = CollabLinearFit.fit(xs: px, ys: py, nominalSlope: 1e-9, maxRelativeDeviation: 0.001) {
                    let slope = s2p.slope * p2s.slope
                    let meanY = p2s.y(atX: s2p.meanY)
                    composite = CollabLinearFit(meanX: s2p.meanX, meanY: meanY, slope: slope)
                    usedClock = true
                }
            }
            if composite == nil, !anchors.isEmpty {
                // No clock sync: trust the anchors' own session seconds (already host-relative).
                composite = CollabLinearFit.fit(
                    xs: anchors.map { Double($0.sampleIndex) }, ys: anchors.map(\.sessionSeconds), nominalSlope: nominal)
            }
            let fit = composite ?? CollabLinearFit(
                meanX: Double(start), meanY: fallbackStartSessionSeconds, slope: nominal)
            epochs.append(CollabTimelineEpoch(
                deviceId: deviceId, channel: channel, trackEpoch: first.trackEpoch ?? ordinal,
                chunks: group, sampleRate: sampleRate, startSampleIndex: start, endSampleIndex: end,
                sampleToSession: fit, usedClockSync: usedClock))
        }
        return CollabEpochTimeline(deviceId: deviceId, channel: channel, epochs: epochs)
    }

    /// Keeps anchors carrying peer nanoseconds and drops slow exchanges (> 4× median RTT, ≥ 50 ms).
    static func filteredClockAnchors(_ anchors: [MeetingClockSyncAnchor]) -> [MeetingClockSyncAnchor] {
        let withNs = anchors.filter { $0.peerMonotonicNanos != nil && $0.sessionSeconds.isFinite }
        guard !withNs.isEmpty else { return [] }
        let rtts = withNs.map(\.roundTripSeconds).sorted()
        let ceiling = max(0.05, 4 * rtts[rtts.count / 2])
        return withNs.filter { $0.roundTripSeconds <= ceiling }
    }
}
