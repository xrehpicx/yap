import Accelerate
import Foundation

/// R&D: the Parakeet Unified RNNT prediction network (embed + 2×LSTM-640) and joint
/// (enc 1024→640, pred 640→640, relu, 640→1025, argmax) run natively with Accelerate/AMX,
/// with fp16 weights pulled straight out of the Core ML `weight.bin` blobs. Replaces ~2 Core ML
/// CPU predictions per frame/token with a handful of sgemv calls.
final class NativeRNNT {
    // weights (fp32, row-major [out, in])
    let embed: [Float]  // [1025, 640]
    let wih: [[Float]], whh: [[Float]], b: [[Float]]  // per layer [2560,640],[2560,640],[2560]
    let encW: [Float], encB: [Float]  // [640,1024],[640]
    let predW: [Float], predB: [Float]  // [640,640],[640]
    let outW: [Float], outB: [Float]  // [1025,640],[1025]
    var gateOrder: [Int] = [0, 1, 2, 3]  // which slice is i,f,g,o in MIL concat

    static func blob(_ data: Data, at metaOffset: Int, count: Int) -> [Float] {
        let (sentinel, dtype, size, off): (UInt32, UInt32, UInt64, UInt64) = data.withUnsafeBytes { p in
            (
                p.load(fromByteOffset: metaOffset, as: UInt32.self), p.load(fromByteOffset: metaOffset + 4, as: UInt32.self),
                p.load(fromByteOffset: metaOffset + 8, as: UInt64.self), p.load(fromByteOffset: metaOffset + 16, as: UInt64.self)
            )
        }
        precondition(sentinel == 0xDEAD_BEEF && dtype == 1 && Int(size) == count * 2, "bad blob @\(metaOffset)")
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { p in
            let src = p.baseAddress!.advanced(by: Int(off)).assumingMemoryBound(to: UInt16.self)
            var sb = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: 1, width: vImagePixelCount(count), rowBytes: count * 2)
            out.withUnsafeMutableBufferPointer { d in
                var db = vImage_Buffer(data: d.baseAddress!, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
                vImageConvert_Planar16FtoPlanarF(&sb, &db, 0)
            }
        }
        return out
    }

    init(dir: URL) throws {
        let dec = try Data(contentsOf: dir.appendingPathComponent("parakeet_unified_decoder.mlmodelc/weights/weight.bin"), options: .alwaysMapped)
        let jnt = try Data(
            contentsOf: dir.appendingPathComponent("parakeet_unified_joint_decision_single_step.mlmodelc/weights/weight.bin"), options: .alwaysMapped)
        embed = Self.blob(dec, at: 64, count: 1025 * 640)
        wih = [Self.blob(dec, at: 1_312_128, count: 2560 * 640), Self.blob(dec, at: 7_871_040, count: 2560 * 640)]
        whh = [Self.blob(dec, at: 4_588_992, count: 2560 * 640), Self.blob(dec, at: 11_147_904, count: 2560 * 640)]
        b = [Self.blob(dec, at: 7_865_856, count: 2560), Self.blob(dec, at: 14_424_768, count: 2560)]
        encW = Self.blob(jnt, at: 64, count: 640 * 1024)
        encB = Self.blob(jnt, at: 1_310_848, count: 640)
        predW = Self.blob(jnt, at: 1_312_192, count: 640 * 640)
        predB = Self.blob(jnt, at: 2_131_456, count: 640)
        outW = Self.blob(jnt, at: 2_132_800, count: 1025 * 640)
        outB = Self.blob(jnt, at: 3_444_864, count: 1025)
    }

    struct State {
        var h: [Float] = [Float](repeating: 0, count: 1280)  // [2,640]
        var c: [Float] = [Float](repeating: 0, count: 1280)
        var lastToken: Int = 1024
        var predOut: [Float]? = nil  // pred-projected decoder output for lastToken given (h,c)-after
        var hAfter: [Float]? = nil
        var cAfter: [Float]? = nil
    }

    @inline(__always) static func sigmoid(_ x: Float) -> Float { 1 / (1 + expf(-x)) }

    /// One prediction-network step: consume `token` from state (h,c) → (decoderOut, h', c').
    func step(token: Int, h: [Float], c: [Float]) -> ([Float], [Float], [Float]) {
        var x = Array(embed[(token * 640)..<(token * 640 + 640)])
        var hOut = [Float](repeating: 0, count: 1280)
        var cOut = [Float](repeating: 0, count: 1280)
        var gates = [Float](repeating: 0, count: 2560)
        for l in 0..<2 {
            gates = b[l]
            wih[l].withUnsafeBufferPointer { w in
                cblas_sgemv(CblasRowMajor, CblasNoTrans, 2560, 640, 1, w.baseAddress!, 640, x, 1, 1, &gates, 1)
            }
            h.withUnsafeBufferPointer { hp in
                whh[l].withUnsafeBufferPointer { w in
                    cblas_sgemv(CblasRowMajor, CblasNoTrans, 2560, 640, 1, w.baseAddress!, 640, hp.baseAddress! + l * 640, 1, 1, &gates, 1)
                }
            }
            // MIL lstm gate layout: [i, f, o, g] (input, forget, output, cell)
            let gi = gateOrder[0] * 640, gf = gateOrder[1] * 640, go = gateOrder[2] * 640, gg = gateOrder[3] * 640
            for k in 0..<640 {
                let i = Self.sigmoid(gates[gi + k]), f = Self.sigmoid(gates[gf + k])
                let o = Self.sigmoid(gates[go + k]), g = tanhf(gates[gg + k])
                let cn = f * c[l * 640 + k] + i * g
                let hn = o * tanhf(cn)
                cOut[l * 640 + k] = cn
                hOut[l * 640 + k] = hn
                x[k] = hn
            }
        }
        return (x, hOut, cOut)
    }

    func predProject(_ dec: [Float]) -> [Float] {
        var y = predB
        cblas_sgemv(CblasRowMajor, CblasNoTrans, 640, 640, 1, predW, 640, dec, 1, 1, &y, 1)
        return y
    }

    /// enc: pointer to [1024, T] with strides; projects frames `range` → [T', 640]
    func encProject(enc: UnsafePointer<Float>, s1: Int, s2: Int, range: Range<Int>) -> [Float] {
        let T = range.count
        // gather [T, 1024]
        var x = [Float](repeating: 0, count: T * 1024)
        for (ti, t) in range.enumerated() {
            for d in 0..<1024 { x[ti * 1024 + d] = enc[d * s1 + t * s2] }
        }
        var y = [Float](repeating: 0, count: T * 640)
        for ti in 0..<T { for k in 0..<640 { y[ti * 640 + k] = encB[k] } }
        // y[T,640] += x[T,1024] · encWᵀ
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(T), 640, 1024, 1, x, 1024, encW, 1024, 1, &y, 640)
        return y
    }

    /// argmax over joint logits for one (encProj frame, predProj) pair.
    /// When `blankPenalty > 0` (used ONLY while the decoder is in its initial blank start state
    /// during cold-start deadlock rescue), subtracts `blankPenalty` from `logits[1024]`.
    func jointArgmax(
        encP: UnsafePointer<Float>, predP: [Float], scratch: inout [Float], logits: inout [Float],
        blankPenalty: Float = 0
    ) -> Int {
        for k in 0..<640 { scratch[k] = max(0, encP[k] + predP[k]) }
        logits = outB
        cblas_sgemv(CblasRowMajor, CblasNoTrans, 1025, 640, 1, outW, 640, scratch, 1, 1, &logits, 1)
        if blankPenalty != 0 { logits[1024] -= blankPenalty }
        var maxV: Float = 0
        var idx: vDSP_Length = 0
        vDSP_maxvi(logits, 1, &maxV, &idx, 1025)
        return Int(idx)
    }

    /// Greedy RNNT decode with state semantics identical to UnifiedRnntDecoder.
    /// `startBlankPenalty` applies ONLY while `tok == 1024` (the utterance start state);
    /// once the first non-blank token is emitted, decoding proceeds with zero penalty.
    func decode(
        enc: UnsafePointer<Float>, s1: Int, s2: Int, range: Range<Int>, state: State,
        maxSymbols: Int = 10, startBlankPenalty: Float = 0
    )
        -> (tokens: [Int], state: State)
    {
        var tok = state.lastToken
        var h = state.h
        var c = state.c
        var (dOut, hA, cA) = step(token: tok, h: h, c: c)
        var pred = predProject(dOut)
        let encP = encProject(enc: enc, s1: s1, s2: s2, range: range)
        var scratch = [Float](repeating: 0, count: 640)
        var logits = [Float](repeating: 0, count: 1025)
        var out: [Int] = []
        encP.withUnsafeBufferPointer { ep in
            for ti in 0..<range.count {
                for _ in 0..<maxSymbols {
                    let penalty: Float = (tok == 1024) ? startBlankPenalty : 0
                    let id = jointArgmax(
                        encP: ep.baseAddress! + ti * 640, predP: pred, scratch: &scratch, logits: &logits,
                        blankPenalty: penalty)
                    if id == 1024 { break }
                    out.append(id)
                    tok = id
                    h = hA
                    c = cA
                    (dOut, hA, cA) = step(token: tok, h: h, c: c)
                    pred = predProject(dOut)
                }
            }
        }
        var st = State()
        st.h = h
        st.c = c
        st.lastToken = tok
        return (out, st)
    }
}
