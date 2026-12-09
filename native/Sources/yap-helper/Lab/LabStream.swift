import Accelerate
@preconcurrency import CoreML
import FluidAudio
import Foundation

/// R&D: a re-implementation of FluidAudio's `StreamingUnifiedAsrManager` whose decoder state can be
/// forked, so a *speculative* final flush can run while the hotkey is still held without disturbing
/// the committed stream. Not thread-safe: drive it from one serial queue.
final class LabStream {
    struct Shape {
        let left: Int, chunk: Int, right: Int
        var suffix: String { "\(left)_\(chunk)_\(right)" }
        static let frameSamples = 1280
        var windowSamples: Int { (left + chunk + right) * Self.frameSamples }
        var chunkSamples: Int { chunk * Self.frameSamples }
        var rightSamples: Int { right * Self.frameSamples }
    }

    static let modelDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/parakeet-unified-en-0.6b")

    let shape: Shape
    private let encoder: MLModel
    private let decoder: MLModel?
    private let joint: MLModel?
    private let vocab: [Int: String]
    private let mel: AudioMelSpectrogram
    private let blank: Int32 = 1024
    private let maxSymbols = 10
    private let totalMelFrames: Int

    // Rolling stream state (committed).
    private(set) var samples: [Float] = []
    private var samplesGlobalStart = 0
    private var consumed = 0
    private var decodedFrames = 0
    private var state: DecState
    private(set) var text = ""
    /// Retained 16 kHz audio for cold-start blank-deadlock rescue when `finish()` returns empty
    /// on clearly voiced speech. Capped at 30 s (~1.9 MB) and cleared on `reset()`.
    private var rescueSamples: [Float] = []
    private static let rescueMaxSamples = 30 * 16_000
    /// Start-state blank logit penalty used only during cold-start rescue passes (`0` normally).
    private var activeStartBlankPenalty: Float = 0

    // Instrumentation.
    var encoderMs: [Double] = []
    var decodeMs: [Double] = []
    var melMs: [Double] = []

    struct DecState {
        var h: MLMultiArray
        var c: MLMultiArray
        var lastToken: Int32
        var decoderOut: MLMultiArray?  // cached decoder output for lastToken (h,c are pre-lastToken)
        var native = NativeRNNT.State()
    }

    var nativeDec: NativeRNNT?

    init(
        shape: Shape,
        encoderUnits: MLComputeUnits = .cpuAndNeuralEngine,
        decoderUnits: MLComputeUnits = .cpuOnly,
        loadCoreMLDecoder: Bool = true
    ) throws {
        self.shape = shape
        let encCfg = MLModelConfiguration()
        encCfg.computeUnits = encoderUnits
        encoder = try MLModel(
            contentsOf: Self.modelDir.appendingPathComponent("parakeet_unified_encoder_streaming_\(shape.suffix)_int8.mlmodelc"),
            configuration: encCfg)
        if loadCoreMLDecoder {
            let cpu = MLModelConfiguration()
            cpu.computeUnits = decoderUnits
            decoder = try MLModel(contentsOf: Self.modelDir.appendingPathComponent("parakeet_unified_decoder.mlmodelc"), configuration: cpu)
            joint = try MLModel(
                contentsOf: Self.modelDir.appendingPathComponent("parakeet_unified_joint_decision_single_step.mlmodelc"), configuration: cpu)
        } else {
            decoder = nil
            joint = nil
        }
        let tok = try Tokenizer(vocabPath: Self.modelDir.appendingPathComponent("vocab.json"))
        var v: [Int: String] = [:]
        for (k, _) in tok.vocabulary { if let p = tok.piece(forId: k) { v[k] = p.replacingOccurrences(of: "\u{2581}", with: " ") } }
        vocab = v
        mel = AudioMelSpectrogram(
            sampleRate: 16000, nMels: 128, nFFT: 512, hopLength: 160, winLength: 400, preemph: 0.97, padTo: 0,
            windowPeriodic: false)
        totalMelFrames = shape.windowSamples / 160 + 1
        state = try Self.zeroState()
    }

    static func zeroState() throws -> DecState {
        let h = try MLMultiArray(shape: [2, 1, 640], dataType: .float32)
        let c = try MLMultiArray(shape: [2, 1, 640], dataType: .float32)
        memset(h.dataPointer, 0, h.count * 4)
        memset(c.dataPointer, 0, c.count * 4)
        return DecState(h: h, c: c, lastToken: 1024, decoderOut: nil)
    }

    func reset() {
        samples.removeAll(keepingCapacity: true)
        rescueSamples.removeAll(keepingCapacity: false)
        samplesGlobalStart = 0
        consumed = 0
        decodedFrames = 0
        state = try! Self.zeroState()
        text = ""
        activeStartBlankPenalty = 0
        encoderMs.removeAll(keepingCapacity: false)
        decodeMs.removeAll(keepingCapacity: false)
        melMs.removeAll(keepingCapacity: false)
    }

    var totalSamples: Int { samplesGlobalStart + samples.count }

    func snapshot() -> Snapshot {
        Snapshot(samples: samples, globalStart: samplesGlobalStart, consumed: consumed, decoded: decodedFrames, state: state, text: text)
    }

    func restore(_ s: Snapshot) {
        samples = s.samples
        samplesGlobalStart = s.globalStart
        consumed = s.consumed
        decodedFrames = s.decoded
        state = s.state
        text = s.text
    }

    func append(_ s: [Float]) {
        samples.append(contentsOf: s)
        if activeStartBlankPenalty == 0 && rescueSamples.count < Self.rescueMaxSamples {
            let take = min(s.count, Self.rescueMaxSamples - rescueSamples.count)
            if take > 0 { rescueSamples.append(contentsOf: s.prefix(take)) }
        }
    }

    /// Process every complete chunk (committed, with right-context holdback).
    func process() throws {
        while true {
            let feed = consumed == 0 ? shape.chunkSamples + shape.rightSamples : shape.chunkSamples
            guard consumed + feed <= totalSamples else { return }
            let newConsumed = consumed + feed
            consumed = newConsumed
            let (tokens, newState, newDecoded) = try runWindow(end: newConsumed, holdback: shape.right, from: decodedFrames, state: state)
            state = newState
            decodedFrames = newDecoded
            text += tokens
            trim()
        }
    }

    /// Silence appended (virtually) after the take for the final flush: 160 ms pad + 300 ms, which
    /// settles terminal punctuation and makes speculative and real flushes agree.
    static let finalPadSamples = 2_560 + 4_800

    /// The real key-up flush (mutates). ONE encoder pass over the last window with a *virtual*
    /// silence pad: appending real zeros and calling `process()` first can cross a chunk seam and
    /// cost a second encoder pass (the p90 spikes in the stock path).
    ///
    /// Cold-start blank-deadlock rescue: if the RNNT decoder never left its start state (`text` is
    /// empty) despite clearly voiced, dynamic speech audio, replays once with a start-state blank
    /// penalty (which turns off immediately after the first token is emitted). Zero cost on all
    /// normal takes and zero hallucination on silence/stationary noise.
    func finish(padSamples: Int = LabStream.finalPadSamples) throws -> String {
        let end = totalSamples + padSamples
        let (tokens, newState, newDecoded) = try runWindow(end: end, holdback: 0, from: decodedFrames, state: state, virtualPad: padSamples)
        state = newState
        decodedFrames = newDecoded
        consumed = totalSamples
        text += tokens
        let result = text.trimmingCharacters(in: .whitespaces)
        if result.isEmpty, activeStartBlankPenalty == 0, nativeDec != nil, Self.hasVoicedSpeech(rescueSamples) {
            let saved = rescueSamples
            if let rescued = try? runColdStartRescue(saved, padSamples: padSamples, penalty: 2.0), !rescued.isEmpty {
                Log.info("LabStream: cold-start blank-deadlock rescue recovered \(rescued.count) chars")
                return rescued
            }
        }
        return result
    }

    private func runColdStartRescue(_ audio: [Float], padSamples: Int, penalty: Float) throws -> String {
        samples.removeAll(keepingCapacity: true)
        samplesGlobalStart = 0
        consumed = 0
        decodedFrames = 0
        state = try Self.zeroState()
        text = ""
        activeStartBlankPenalty = penalty
        defer { activeStartBlankPenalty = 0 }
        samples.append(contentsOf: audio)
        try process()
        let end = totalSamples + padSamples
        let (tokens, newState, newDecoded) = try runWindow(end: end, holdback: 0, from: decodedFrames, state: state, virtualPad: padSamples)
        state = newState
        decodedFrames = newDecoded
        consumed = totalSamples
        text += tokens
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Distinguishes real speech from silence, steady room hum, white noise, or brief clicks so
    /// cold-start rescue never hallucinates on non-speech takes.
    static func hasVoicedSpeech(_ audio: [Float]) -> Bool {
        let hop = 320  // 20 ms @ 16 kHz
        guard audio.count >= hop * 12 else { return false }  // >= 240 ms
        var frameRMS: [Float] = []
        frameRMS.reserveCapacity(audio.count / hop)
        var peak: Float = 0
        var idx = 0
        while idx + hop <= audio.count {
            var ss: Float = 0
            for j in idx..<(idx + hop) {
                let v = audio[j]
                let a = abs(v)
                if a > peak { peak = a }
                ss += v * v
            }
            frameRMS.append((ss / Float(hop)).squareRoot())
            idx += hop
        }
        guard peak >= 0.035, !frameRMS.isEmpty else { return false }
        let loudFrames = frameRMS.filter { $0 >= 0.012 }.count
        guard loudFrames >= 10 else { return false }  // >= 200 ms above speech RMS
        // Stationary noise/hum has nearly constant RMS across frames; speech has strong amplitude modulation.
        let sorted = frameRMS.sorted()
        let p20 = sorted[Int(Double(sorted.count - 1) * 0.20)]
        let p90 = sorted[Int(Double(sorted.count - 1) * 0.90)]
        return p90 >= max(0.015, p20 * 1.6)
    }

    /// Speculative flush: exactly what `finish()` would return if the take ended right now.
    /// Same single encoder pass, decoded with a *forked* decoder state; committed state is untouched.
    func speculativeFinish(padSamples: Int = LabStream.finalPadSamples) throws -> String {
        let end = totalSamples + padSamples
        let (tokens, _, _) = try runWindow(end: end, holdback: 0, from: decodedFrames, state: state, virtualPad: padSamples)
        return (text + tokens).trimmingCharacters(in: .whitespaces)
    }

    // MARK: core

    private func runWindow(end: Int, holdback: Int, from decoded: Int, state: DecState, virtualPad: Int = 0) throws
        -> (String, DecState, Int)
    {
        var bufferStart = max(0, end - shape.windowSamples)
        bufferStart += (Shape.frameSamples - bufferStart % Shape.frameSamples) % Shape.frameSamples
        let realEnd = end - virtualPad
        var window = [Float](repeating: 0, count: shape.windowSamples)
        let localStart = bufferStart - samplesGlobalStart
        let realCount = max(0, realEnd - bufferStart)
        precondition(localStart >= 0, "trimmed too far")
        samples.withUnsafeBufferPointer { src in
            window.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.update(from: src.baseAddress! + localStart, count: realCount)
            }
        }
        let validCount = end - bufferStart
        let t0 = CFAbsoluteTimeGetCurrent()
        let (melArr, lenArr) = try features(window: window, validCount: validCount)
        let t1 = CFAbsoluteTimeGetCurrent()
        // autoreleasepool: tight Core ML loops on background threads otherwise accumulate
        // IOSurface-backed outputs until the E5RT surface pool runs dry.
        let out = try autoreleasepool {
            try encoder.prediction(from: try MLDictionaryFeatureProvider(dictionary: ["mel": melArr, "mel_length": lenArr]))
        }
        let t2 = CFAbsoluteTimeGetCurrent()
        melMs.append((t1 - t0) * 1000)
        encoderMs.append((t2 - t1) * 1000)
        let enc = out.featureValue(for: "encoder")!.multiArrayValue!
        let encLen = min(out.featureValue(for: "encoder_length")!.multiArrayValue![0].intValue, enc.shape[2].intValue)
        let bufferStartFrame = bufferStart / Shape.frameSamples
        let ls = decoded - bufferStartFrame
        let le = encLen - holdback
        guard le > ls, ls >= 0 else { return ("", state, decoded) }
        let (tokens, st): (String, DecState)
        if let nd = nativeDec {
            let src = enc.dataPointer.bindMemory(to: Float.self, capacity: enc.count)
            let r = nd.decode(
                enc: src, s1: enc.strides[1].intValue, s2: enc.strides[2].intValue,
                range: ls..<le, state: state.native, startBlankPenalty: activeStartBlankPenalty)
            var ns = state
            ns.native = r.state
            tokens = r.tokens.map { vocab[$0] ?? "" }.joined()
            st = ns
        } else {
            (tokens, st) = try decode(enc: enc, range: ls..<le, state: state)
        }
        decodeMs.append((CFAbsoluteTimeGetCurrent() - t2) * 1000)
        return (tokens, st, decoded + (le - ls))
    }

    private func trim() {
        let keepFrom = consumed - shape.windowSamples - shape.chunkSamples
        guard keepFrom > samplesGlobalStart else { return }
        let drop = keepFrom - samplesGlobalStart
        guard drop > 0, drop <= samples.count else { return }
        samples.removeFirst(drop)
        samplesGlobalStart = keepFrom
    }

    private func features(window: [Float], validCount: Int) throws -> (MLMultiArray, MLMultiArray) {
        var flat = mel.computeFlatTransposed(
            audio: window, lastAudioSample: 0, paddingMode: .center, expectedFrameCount: totalMelFrames
        ).mel
        let nM = 128
        let T = totalMelFrames
        let valid = min(validCount / 160, T)
        let arr = try MLMultiArray(shape: [1, NSNumber(value: nM), NSNumber(value: T)], dataType: .float32)
        // per_feature normalisation (vectorised): flat is [T, nM] time-major.
        flat.withUnsafeMutableBufferPointer { x in
            arr.withUnsafeMutableBufferPointer(ofType: Float.self) { dst, _ in
                dst.initialize(repeating: 0)
                guard valid > 0 else { return }
                let denom = Float(valid > 1 ? valid - 1 : 1)
                for m in 0..<nM {
                    var mean: Float = 0
                    vDSP_meanv(x.baseAddress! + m, vDSP_Stride(nM), &mean, vDSP_Length(valid))
                    var negMean = -mean
                    // copy column m (strided) into dst row m, then normalise in place
                    let row = dst.baseAddress! + m * T
                    vDSP_vsadd(x.baseAddress! + m, vDSP_Stride(nM), &negMean, row, 1, vDSP_Length(valid))
                    var ss: Float = 0
                    vDSP_svesq(row, 1, &ss, vDSP_Length(valid))
                    var inv = 1 / ((ss / denom).squareRoot() + 1e-5)
                    vDSP_vsmul(row, 1, &inv, row, 1, vDSP_Length(valid))
                }
            }
        }
        let len = try MLMultiArray(shape: [1], dataType: .int32)
        len[0] = NSNumber(value: valid)
        return (arr, len)
    }

    private let targetArr: MLMultiArray = try! MLMultiArray(shape: [1, 1], dataType: .int32)
    private let targetLen: MLMultiArray = {
        let a = try! MLMultiArray(shape: [1], dataType: .int32)
        a[0] = 1
        return a
    }()

    private func runDecoder(token: Int32, h: MLMultiArray, c: MLMultiArray) throws -> (MLMultiArray, MLMultiArray, MLMultiArray) {
        guard let decoder else {
            throw NSError(domain: "LabStream", code: 1, userInfo: [NSLocalizedDescriptionKey: "CoreML decoder not loaded"])
        }
        targetArr[0] = NSNumber(value: token)
        let out = try decoder.prediction(
            from: try MLDictionaryFeatureProvider(dictionary: [
                "targets": targetArr, "target_length": targetLen, "h_in": h, "c_in": c,
            ]))
        return (
            out.featureValue(for: "decoder")!.multiArrayValue!, out.featureValue(for: "h_out")!.multiArrayValue!,
            out.featureValue(for: "c_out")!.multiArrayValue!
        )
    }

    private func decode(enc: MLMultiArray, range: Range<Int>, state: DecState) throws -> (String, DecState) {
        guard let joint else {
            throw NSError(domain: "LabStream", code: 2, userInfo: [NSLocalizedDescriptionKey: "CoreML joint model not loaded"])
        }
        var tok = state.lastToken
        var h = state.h
        var c = state.c
        var out = ""
        var step = try runDecoder(token: tok, h: h, c: c)
        let dim = enc.shape[1].intValue
        let s1 = enc.strides[1].intValue
        let s2 = enc.strides[2].intValue
        let encStep = try MLMultiArray(shape: [1, NSNumber(value: dim), 1], dataType: .float32)
        let src = enc.dataPointer.bindMemory(to: Float.self, capacity: enc.count)
        let dst = encStep.dataPointer.bindMemory(to: Float.self, capacity: dim)
        for t in range {
            for d in 0..<dim { dst[d] = src[d * s1 + t * s2] }
            for _ in 0..<maxSymbols {
                let j = try joint.prediction(
                    from: try MLDictionaryFeatureProvider(dictionary: ["encoder_step": encStep, "decoder_step": step.0]))
                let id = j.featureValue(for: "token_id")!.multiArrayValue![0].int32Value
                if id == blank { break }
                out += vocab[Int(id)] ?? ""
                tok = id
                h = step.1
                c = step.2
                step = try runDecoder(token: tok, h: h, c: c)
            }
        }
        return (out, DecState(h: h, c: c, lastToken: tok, decoderOut: nil))
    }
}
