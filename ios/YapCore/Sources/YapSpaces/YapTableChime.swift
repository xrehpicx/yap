import Accelerate
import Foundation

// Not on the Mac, which has it already (`CollabChimeModem`). It is the same code: a test on the Mac compares them.

/// The "Yap Chime": a 0.79 s audible acoustic token proving the joining Mac is in the host's room.
///
///     ┌ 100 ms up-chirp 1.5→6.8 kHz ┐┌20 ms┐┌ 14 × 48 ms pentatonic tones (3 bits each) ┐
///
/// Payload: the 32-bit session-bound `chimeToken` + CRC-8 + 2 zero bits = 42 bits.
/// Everything sits in 1.5–7 kHz so it survives a 16 kHz room mic and AirPods HFP. The host finds the
/// chirp with a normalized matched filter, reads each tone with Goertzel filters, corrects up to
/// three weak symbols against the CRC, and soft-matches up to two wrong symbols against the tokens
/// it is waiting for (a random 14-symbol sequence lands that close with p ≈ 10⁻⁹).
public enum YapTableChime {
    public static let decodeSampleRate: Double = 16_000
    static let preambleSeconds = 0.100
    static let gapSeconds = 0.020
    static let symbolSeconds = 0.048
    static let symbolCount = 14
    static let bitsPerSymbol = 3
    static let chirpStartHz = 1_500.0
    static let chirpEndHz = 6_800.0
    /// D7 E7 G7 A7 C8 D8 E8 G8: a major pentatonic, so any token sounds like a little melody, and
    /// clear of most speech energy.
    static let toneFrequencies: [Double] = [2349.32, 2637.02, 3135.96, 3520.00, 4186.01, 4698.64, 5274.04, 6271.93]
    public static let defaultAmplitude: Float = 0.32
    /// Normalized matched-filter score worth decoding. Deliberately low (white noise peaks near
    /// 0.11; ±0.3 % clock drift alone costs ~40 %): every peak must still pass the symbol match.
    public static let preambleThreshold: Float = 0.15
    /// A chirp this strong in system audio near a mic detection means call/speaker loopback.
    /// Sensitive on purpose: system audio is a clean digital copy.
    static let loopbackThreshold: Float = 0.18
    /// Wrong symbols tolerated when soft-matching a known token.
    static let maxSoftMismatches = 2

    public static var durationSeconds: Double { preambleSeconds + gapSeconds + Double(symbolCount) * symbolSeconds }

    // MARK: Payload

    static func crc8(_ token: UInt32) -> UInt8 {
        var crc: UInt8 = 0
        for shift in stride(from: 24, through: 0, by: -8) {
            crc ^= UInt8((token >> UInt32(shift)) & 0xFF)
            for _ in 0..<8 {
                crc = (crc & 0x80) != 0 ? (crc << 1) ^ 0x07 : crc << 1
            }
        }
        return crc
    }

    /// The 14 tone indices (0–7) that carry `token`.
    static func symbols(for token: UInt32) -> [Int] {
        let packed = ((UInt64(token) << 8) | UInt64(crc8(token))) << 2
        return (0..<symbolCount).map { k in Int((packed >> UInt64(3 * (symbolCount - 1 - k))) & 0x7) }
    }

    /// The token, when the CRC and the padding check out.
    static func token(fromSymbols symbols: [Int]) -> UInt32? {
        guard symbols.count == symbolCount, symbols.allSatisfy({ (0..<8).contains($0) }) else { return nil }
        let packed = symbols.reduce(UInt64(0)) { ($0 << 3) | UInt64($1) }
        guard packed & 0x3 == 0 else { return nil }
        let token = UInt32(truncatingIfNeeded: packed >> 10)
        let crc = UInt8(truncatingIfNeeded: packed >> 2)
        return crc8(token) == crc ? token : nil
    }

    // MARK: Synthesis

    private static func offset(_ seconds: Double, _ sampleRate: Double) -> Int { Int((seconds * sampleRate).rounded()) }

    static func symbolStart(_ k: Int, sampleRate: Double) -> Int {
        offset(preambleSeconds + gapSeconds + Double(k) * symbolSeconds, sampleRate)
    }

    private static func ramp(_ i: Int, count: Int, rampLength: Int) -> Float {
        guard rampLength > 0 else { return 1 }
        let edge = min(i, count - 1 - i)
        guard edge < rampLength else { return 1 }
        return Float(0.5 - 0.5 * cos(Double.pi * Double(edge) / Double(rampLength)))
    }

    /// The bare up-chirp (also the matched-filter template).
    static func preamble(sampleRate: Double) -> [Float] {
        let n = offset(preambleSeconds, sampleRate)
        let rampLength = offset(0.008, sampleRate)
        let sweep = (chirpEndHz - chirpStartHz) / preambleSeconds
        return (0..<n).map { i in
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * (chirpStartHz * t + 0.5 * sweep * t * t)
            return Float(sin(phase)) * ramp(i, count: n, rampLength: rampLength)
        }
    }

    public static func synthesize(token: UInt32, sampleRate: Double, amplitude: Float = defaultAmplitude) -> [Float] {
        let total = offset(durationSeconds, sampleRate)
        var out = [Float](repeating: 0, count: total)
        for (i, v) in preamble(sampleRate: sampleRate).enumerated() where i < total { out[i] = v * amplitude * 0.85 }
        let rampLength = offset(0.006, sampleRate)
        for (k, symbol) in symbols(for: token).enumerated() {
            let start = symbolStart(k, sampleRate: sampleRate)
            let end = min(total, symbolStart(k + 1, sampleRate: sampleRate))
            let count = end - start
            let w = 2 * Double.pi * toneFrequencies[symbol] / sampleRate
            for i in 0..<count {
                out[start + i] = Float(sin(w * Double(i))) * amplitude * ramp(i, count: count, rampLength: rampLength)
            }
        }
        return out
    }

    // MARK: Detection

    /// Goertzel power of one frequency over `samples[range]`.
    static func goertzelPower(_ samples: UnsafeBufferPointer<Float>, range: Range<Int>, frequency: Double, sampleRate: Double) -> Float {
        let coefficient = 2 * cos(2 * Double.pi * frequency / sampleRate)
        var s1 = 0.0, s2 = 0.0
        for i in range {
            let s0 = Double(samples[i]) + coefficient * s1 - s2
            s2 = s1
            s1 = s0
        }
        return Float(s1 * s1 + s2 * s2 - coefficient * s1 * s2)
    }

    /// Normalized matched-filter scores of the chirp at every offset of `samples`.
    static func preambleScores(in samples: [Float], sampleRate: Double = decodeSampleRate) -> [Float] {
        let template = preamble(sampleRate: sampleRate)
        let l = template.count
        guard samples.count >= l else { return [] }
        let r = samples.count - l + 1
        var correlation = [Float](repeating: 0, count: r)
        samples.withUnsafeBufferPointer { s in
            template.withUnsafeBufferPointer { t in
                correlation.withUnsafeMutableBufferPointer { c in
                    vDSP_conv(s.baseAddress!, 1, t.baseAddress!, 1, c.baseAddress!, 1, vDSP_Length(r), vDSP_Length(l))
                }
            }
        }
        var templateEnergy: Float = 0
        vDSP_svesq(template, 1, &templateEnergy, vDSP_Length(l))
        let templateNorm = sqrt(Double(templateEnergy))
        var cumulative = [Double](repeating: 0, count: samples.count + 1)
        for i in 0..<samples.count { cumulative[i + 1] = cumulative[i] + Double(samples[i]) * Double(samples[i]) }
        var scores = [Float](repeating: 0, count: r)
        for i in 0..<r {
            let energy = max(0, cumulative[i + l] - cumulative[i])
            let denominator = templateNorm * sqrt(energy)
            scores[i] = denominator > 1e-9 ? Float(Double(correlation[i]) / denominator) : 0
        }
        return scores
    }

    /// Strongest chirp onsets (scores ≥ threshold), at least one chime apart, best first.
    static func preamblePeaks(_ scores: [Float], sampleRate: Double, threshold: Float, maxPeaks: Int) -> [(index: Int, score: Float)] {
        var remaining = scores
        var peaks: [(Int, Float)] = []
        let suppress = offset(durationSeconds * 0.5, sampleRate)
        while peaks.count < maxPeaks {
            var best: Float = 0
            var index: vDSP_Length = 0
            vDSP_maxvi(remaining, 1, &best, &index, vDSP_Length(remaining.count))
            guard best >= threshold else { break }
            let i = Int(index)
            peaks.append((i, best))
            for j in max(0, i - suppress)..<min(remaining.count, i + suppress + 1) { remaining[j] = 0 }
        }
        return peaks
    }

    /// Every complete chime in `samples` (16 kHz mono), strongest first.
    public static func detect(
        in samples: [Float],
        sampleRate: Double = decodeSampleRate,
        threshold: Float = preambleThreshold,
        maxCandidates: Int = 6
    ) -> [YapTableChimeDetection] {
        let total = offset(durationSeconds, sampleRate)
        guard samples.count >= total else { return [] }
        let scores = preambleScores(in: samples, sampleRate: sampleRate)
        let peaks = preamblePeaks(scores, sampleRate: sampleRate, threshold: threshold, maxPeaks: maxCandidates)
        let guardLength = offset(0.008, sampleRate)
        return samples.withUnsafeBufferPointer { buffer -> [YapTableChimeDetection] in
            peaks.compactMap { peak in
                guard peak.index + total <= samples.count else { return nil }
                var best: [Int] = [], second: [Int] = [], confidence: [Float] = []
                for k in 0..<symbolCount {
                    let start = peak.index + symbolStart(k, sampleRate: sampleRate) + guardLength
                    let end = peak.index + symbolStart(k + 1, sampleRate: sampleRate) - guardLength
                    let powers = toneFrequencies.map { goertzelPower(buffer, range: start..<end, frequency: $0, sampleRate: sampleRate) }
                    let order = powers.indices.sorted { powers[$0] > powers[$1] }
                    best.append(order[0])
                    second.append(order[1])
                    confidence.append(powers[order[0]] / max(powers[order[1]], 1e-12))
                }
                return YapTableChimeDetection(
                    startSample: peak.index, preambleScore: peak.score, symbols: best, runnerUp: second,
                    confidence: confidence, token: correctedToken(best: best, second: second, confidence: confidence))
            }
        }
    }

    /// CRC-checked token, trying the runner-up tone on up to the three least-confident symbols.
    static func correctedToken(best: [Int], second: [Int], confidence: [Float]) -> UInt32? {
        if let token = token(fromSymbols: best) { return token }
        let weakest = confidence.indices.sorted { confidence[$0] < confidence[$1] }.prefix(3)
        for mask in 1..<(1 << weakest.count) {
            var trial = best
            for (bit, k) in weakest.enumerated() where mask & (1 << bit) != 0 { trial[k] = second[k] }
            if let token = token(fromSymbols: trial) { return token }
        }
        return nil
    }
}

public struct YapTableChimeDetection: Equatable, Sendable {
    /// Index of the chirp onset in the scanned buffer.
    var startSample: Int
    var preambleScore: Float
    var symbols: [Int]
    var runnerUp: [Int]
    var confidence: [Float]
    /// CRC-verified token, when the blind decode succeeded.
    public var token: UInt32?
}
