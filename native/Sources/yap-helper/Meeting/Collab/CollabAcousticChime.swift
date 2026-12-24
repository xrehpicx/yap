import AVFoundation
import Accelerate
import CoreAudio
import Foundation

// MARK: - Yap Chime Modem

/// A pending pairing request the host's mic is listening for.
struct CollabChimeCandidate: Equatable, Sendable {
    var id: String
    var token: UInt32
}

/// The "Yap Chime": a 0.79 s audible acoustic token proving the joining Mac is in the host's room.
///
///     ┌ 100 ms up-chirp 1.5→6.8 kHz ┐┌20 ms┐┌ 14 × 48 ms pentatonic tones (3 bits each) ┐
///
/// Payload: the 32-bit session-bound `CollabPairingSAS.chimeToken` + CRC-8 + 2 zero bits = 42 bits.
/// Everything sits in 1.5–7 kHz so it survives a 16 kHz room mic and AirPods HFP. The host finds the
/// chirp with a normalized matched filter, reads each tone with Goertzel filters, corrects up to
/// three weak symbols against the CRC, and soft-matches up to two wrong symbols against the tokens
/// it is waiting for (a random 14-symbol sequence lands that close with p ≈ 10⁻⁹).
enum CollabChimeModem {
    static let decodeSampleRate: Double = 16_000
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
    static let defaultAmplitude: Float = 0.32
    /// Normalized matched-filter score worth decoding. Deliberately low (white noise peaks near
    /// 0.11; ±0.3 % clock drift alone costs ~40 %): every peak must still pass the symbol match.
    static let preambleThreshold: Float = 0.15
    /// A chirp this strong in system audio near a mic detection means call/speaker loopback.
    /// Sensitive on purpose: system audio is a clean digital copy.
    static let loopbackThreshold: Float = 0.18
    /// Wrong symbols tolerated when soft-matching a known token.
    static let maxSoftMismatches = 2

    static var durationSeconds: Double { preambleSeconds + gapSeconds + Double(symbolCount) * symbolSeconds }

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

    static func synthesize(token: UInt32, sampleRate: Double, amplitude: Float = defaultAmplitude) -> [Float] {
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
    static func detect(
        in samples: [Float],
        sampleRate: Double = decodeSampleRate,
        threshold: Float = preambleThreshold,
        maxCandidates: Int = 6
    ) -> [CollabChimeDetection] {
        let total = offset(durationSeconds, sampleRate)
        guard samples.count >= total else { return [] }
        let scores = preambleScores(in: samples, sampleRate: sampleRate)
        let peaks = preamblePeaks(scores, sampleRate: sampleRate, threshold: threshold, maxPeaks: maxCandidates)
        let guardLength = offset(0.008, sampleRate)
        return samples.withUnsafeBufferPointer { buffer -> [CollabChimeDetection] in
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
                return CollabChimeDetection(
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

struct CollabChimeDetection: Equatable, Sendable {
    /// Index of the chirp onset in the scanned buffer.
    var startSample: Int
    var preambleScore: Float
    var symbols: [Int]
    var runnerUp: [Int]
    var confidence: [Float]
    /// CRC-verified token, when the blind decode succeeded.
    var token: UInt32?

    /// The single waiting request this chime belongs to: an exact CRC-verified token, or a unique
    /// soft match within `maxSoftMismatches` symbols.
    func match(_ candidates: [CollabChimeCandidate]) -> CollabChimeCandidate? {
        if let token, let exact = candidates.first(where: { $0.token == token }) { return exact }
        let scored = candidates.map { c -> (CollabChimeCandidate, Int) in
            let expected = CollabChimeModem.symbols(for: c.token)
            return (c, zip(expected, symbols).filter { $0 != $1 }.count)
        }.sorted { $0.1 < $1.1 }
        guard let best = scored.first, best.1 <= CollabChimeModem.maxSoftMismatches else { return nil }
        if scored.count > 1, scored[1].1 <= best.1 + 1 { return nil }
        return best.0
    }
}

// MARK: - Host Listener

/// Taps the 16 kHz mic and system-audio batches the meeting recorder already produces (no extra
/// mic, nothing on the dictation path). `ingest` is a lock + copy on the writer queue and returns at
/// once while no pairing request is waiting; `scan` runs on a utility queue.
final class CollabRoomAudioListener: @unchecked Sendable {
    struct Detection: Equatable, Sendable {
        var requestId: String
        var startSessionSeconds: Double
        var endSessionSeconds: Double
    }

    struct ScanResult: Equatable, Sendable {
        var detections: [Detection] = []
        /// Chimes also present in system audio (a call or a speaker bridge), refused.
        var rejectedLoopback = 0
    }

    private struct Track {
        var samples: [Float] = []
        var startSeconds: Double = 0
        var endSeconds: Double { startSeconds + Double(samples.count) / CollabChimeModem.decodeSampleRate }

        mutating func append(_ batch: [Float], at seconds: Double, capacity: Int) {
            guard !batch.isEmpty else { return }
            if samples.isEmpty || abs(seconds - endSeconds) > 0.25 {
                samples = batch
                startSeconds = seconds
            } else {
                samples.append(contentsOf: batch)
            }
            let excess = samples.count - capacity
            if excess > 0 {
                samples.removeFirst(excess)
                startSeconds += Double(excess) / CollabChimeModem.decodeSampleRate
            }
        }

        func slice(from: Double, to: Double) -> (samples: [Float], start: Double)? {
            let rate = CollabChimeModem.decodeSampleRate
            let i0 = max(0, Int(((from - startSeconds) * rate).rounded(.down)))
            let i1 = min(samples.count, Int(((to - startSeconds) * rate).rounded(.up)))
            guard i1 > i0 else { return nil }
            return (Array(samples[i0..<i1]), startSeconds + Double(i0) / rate)
        }
    }

    static let loopbackTolerance = 0.150
    let micCapacitySeconds: Double
    let scanWindowSeconds: Double
    private let lock = NSLock()
    private var active = false
    private var mic = Track()
    private var system = Track()
    private var handledStarts: [Double] = []

    init(micCapacitySeconds: Double = 12, scanWindowSeconds: Double = 1.9) {
        self.micCapacitySeconds = micCapacitySeconds
        self.scanWindowSeconds = scanWindowSeconds
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    func setActive(_ on: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard active != on else { return }
        active = on
        if !on {
            mic = Track()
            system = Track()
            handledStarts.removeAll()
        }
    }

    /// Writer queue. Must stay cheap.
    func ingest(channel: MeetingChannel, samples: [Float], sessionSeconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        let capacity = Int(micCapacitySeconds * CollabChimeModem.decodeSampleRate)
        switch channel {
        case .mic: mic.append(samples, at: sessionSeconds, capacity: capacity)
        case .system: system.append(samples, at: sessionSeconds, capacity: capacity / 2)
        case .mixed: break
        }
    }

    /// Recent mic audio for a span (for the soft Voice ID hint).
    func micAudio(from: Double, to: Double) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return mic.slice(from: from, to: to)?.samples ?? []
    }

    /// Looks for chimes of the waiting requests in the latest mic audio.
    func scan(candidates: [CollabChimeCandidate]) -> ScanResult {
        guard !candidates.isEmpty else { return ScanResult() }
        lock.lock()
        let micEnd = mic.endSeconds
        let window = mic.slice(from: micEnd - scanWindowSeconds, to: micEnd)
        let systemTrack = system
        let handled = handledStarts
        lock.unlock()
        guard let window else { return ScanResult() }

        var result = ScanResult()
        var newlyHandled: [Double] = []
        let rate = CollabChimeModem.decodeSampleRate
        for detection in CollabChimeModem.detect(in: window.samples) {
            guard let candidate = detection.match(candidates) else { continue }
            let start = window.start + Double(detection.startSample) / rate
            guard !(handled + newlyHandled).contains(where: { abs($0 - start) < 0.3 }) else { continue }
            let end = start + CollabChimeModem.durationSeconds
            switch Self.loopbackCheck(systemTrack: systemTrack, micEnd: micEnd, chimeStart: start) {
            case .pending:
                continue
            case .loopback:
                result.rejectedLoopback += 1
            case .clear:
                result.detections.append(Detection(requestId: candidate.id, startSessionSeconds: start, endSessionSeconds: end))
            }
            newlyHandled.append(start)
        }
        if !newlyHandled.isEmpty {
            lock.lock()
            handledStarts.append(contentsOf: newlyHandled)
            handledStarts.removeAll { $0 < micEnd - micCapacitySeconds }
            lock.unlock()
        }
        return result
    }

    private enum LoopbackVerdict { case clear, loopback, pending }

    /// A chime that is also in system audio within ±150 ms came from a call or a speaker bridge,
    /// not from a Mac in this room.
    private static func loopbackCheck(systemTrack: Track, micEnd: Double, chimeStart: Double) -> LoopbackVerdict {
        guard !systemTrack.samples.isEmpty else { return .clear }
        let tolerance = loopbackTolerance
        let needEnd = chimeStart + CollabChimeModem.preambleSeconds + tolerance + 0.02
        if systemTrack.endSeconds < needEnd {
            // System audio lags the mic by at most a drain tick; wait for it unless it stopped.
            return micEnd - systemTrack.endSeconds < 1.0 ? .pending : .clear
        }
        guard let slice = systemTrack.slice(from: chimeStart - tolerance, to: needEnd) else { return .clear }
        let scores = CollabChimeModem.preambleScores(in: slice.samples)
        guard let peak = scores.max() else { return .clear }
        return Self.isLoopback(peakScore: peak) ? .loopback : .clear
    }

    static func isLoopback(peakScore: Float) -> Bool {
        peakScore >= CollabChimeModem.loopbackThreshold
    }
}

// MARK: - Guest Player

/// Plays the chime once on the joining Mac, through the built-in speakers when there are some (so
/// AirPods or a headset don't swallow it), at the device's native rate.
final class CollabChimePlayer: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private let queue = DispatchQueue(label: "yap.collab.chime", qos: .userInitiated)

    /// `completion(true)` once the chime finished playing, `false` when no output could start.
    func play(token: UInt32, completion: (@Sendable (Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()
            let engine = AVAudioEngine()
            let output = engine.outputNode
            if let device = Self.builtInSpeakerDeviceID(), let unit = output.audioUnit {
                var id = device
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                    UInt32(MemoryLayout<AudioDeviceID>.size))
            }
            let hardwareRate = output.outputFormat(forBus: 0).sampleRate
            let rate = hardwareRate > 0 ? hardwareRate : 48_000
            let samples = CollabChimeModem.synthesize(token: token, sampleRate: rate)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buffer.floatChannelData?[0]
            else {
                AudioEngineRetirementDrain.shared.schedule(engine)
                completion?(false)
                return
            }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { src in channel.update(from: src.baseAddress!, count: samples.count) }
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            do {
                try engine.start()
            } catch {
                AudioEngineRetirementDrain.shared.schedule(engine)
                Log.info("collab: chime output failed (\(error.localizedDescription))")
                completion?(false)
                return
            }
            self.lock.lock()
            self.engine = engine
            self.lock.unlock()
            player.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
                self?.queue.asyncAfter(deadline: .now() + 0.15) {
                    self?.finish(engine)
                    completion?(true)
                }
            }
            player.play()
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopLocked() }
    }

    private func stopLocked() {
        lock.lock()
        let current = engine
        engine = nil
        lock.unlock()
        if let current { AudioEngineRetirementDrain.shared.schedule(current) }
    }

    private func finish(_ finished: AVAudioEngine) {
        lock.lock()
        let isCurrent = engine === finished
        if isCurrent { engine = nil }
        lock.unlock()
        // Otherwise `stopLocked` has retired it.
        if isCurrent { AudioEngineRetirementDrain.shared.schedule(finished) }
    }

    // MARK: Built-in speakers

    static func builtInSpeakerDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0
        else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return nil
        }
        let speakerSource: UInt32 = 0x6973_706B  // 'ispk'
        let headphoneSource: UInt32 = 0x6864_706E  // 'hdpn'
        var fallback: AudioDeviceID?
        for id in ids where uint32Property(id, kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal) == kAudioDeviceTransportTypeBuiltIn
            && hasOutputStreams(id)
        {
            let source = uint32Property(id, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput)
            let name = deviceName(id)
            if source == speakerSource || name.localizedCaseInsensitiveContains("speaker") { return id }
            if fallback == nil, source != headphoneSource, !name.localizedCaseInsensitiveContains("headphone") { fallback = id }
        }
        return fallback
    }

    private static func uint32Property(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func hasOutputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func deviceName(_ id: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfName: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &cfName) { ptr in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, ptr)
        }
        return (status == noErr ? (cfName as String?) : nil) ?? ""
    }
}

// MARK: - Soft Voice ID hint

/// "🎙 Sounds like Mayank": the closest saved Voice ID to the spoken pairing words. Informational
/// only; it never verifies or gates anything.
enum CollabVoiceHint {
    static let minimumCosine: Float = 0.62
    static let minimumMargin: Float = 0.05

    static func bestMatch(embedding: [Float], entries: [SpeakerVoiceprintStore.Entry]) -> String? {
        var scored: [(String, Float)] = []
        for entry in entries where !entry.isSelfProfile && !entry.centroid.isEmpty {
            if let cosine = MeetingSpeakerEmbedder.guardedCosine(embedding, entry.centroid) { scored.append((entry.name, cosine)) }
        }
        scored.sort { $0.1 > $1.1 }
        guard let best = scored.first, best.1 >= minimumCosine else { return nil }
        if scored.count > 1, best.1 - scored[1].1 < minimumMargin { return nil }
        return best.0
    }
}
