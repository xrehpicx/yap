import Foundation
import MLX
import MLXNN
import YapMLXCore

// MARK: - DyT Normalization (gamma * tanh(alpha * x) + beta)

final class DyT: Module {
    @ParameterInfo var alpha: MLXArray
    @ParameterInfo var gamma: MLXArray
    @ParameterInfo var beta: MLXArray

    init(dim: Int) {
        self._alpha.wrappedValue = MLXArray([Float(1.0)])
        self._gamma.wrappedValue = MLXArray.ones([dim], dtype: .float32)
        self._beta.wrappedValue = MLXArray.zeros([dim], dtype: .float32)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        gamma * MLX.tanh(alpha * x) + beta
    }
}

// MARK: - Differential Attention (SAME-S runs full differential SDPA inside 34-token chunks)

final class DiffAttentionSAMES: Module {
    @ModuleInfo(key: "to_qkv") var toQKV: Linear
    @ModuleInfo(key: "to_out") var toOut: Linear
    @ModuleInfo(key: "q_norm") var qNorm: DyT
    @ModuleInfo(key: "k_norm") var kNorm: DyT

    let scale: Float

    override init() {
        let D = SAMESDims.dim
        self._toQKV.wrappedValue = Linear(D, 5 * D, bias: false)
        self._toOut.wrappedValue = Linear(D, D, bias: false)
        self._qNorm.wrappedValue = DyT(dim: SAMESDims.headDim)
        self._kNorm.wrappedValue = DyT(dim: SAMESDims.headDim)
        self.scale = 1.0 / Float(SAMESDims.headDim).squareRoot()
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let B = x.dim(0), T = x.dim(1)
        let H = SAMESDims.numHeads, D = SAMESDims.headDim
        let parts = MLX.split(toQKV(x), parts: 5, axis: -1)

        func toHeads(_ t: MLXArray) -> MLXArray {
            t.reshaped([B, T, H, D]).transposed(0, 2, 1, 3)
        }
        var q1 = qNorm(toHeads(parts[0]))
        var k1 = kNorm(toHeads(parts[1]))
        let v = toHeads(parts[2])
        var q2 = qNorm(toHeads(parts[3]))
        var k2 = kNorm(toHeads(parts[4]))

        q1 = MLXFast.RoPE(q1, dimensions: SAMESDims.ropeDims, traditional: false, base: SAMESDims.ropeBase, scale: 1.0, offset: 0)
        k1 = MLXFast.RoPE(k1, dimensions: SAMESDims.ropeDims, traditional: false, base: SAMESDims.ropeBase, scale: 1.0, offset: 0)
        q2 = MLXFast.RoPE(q2, dimensions: SAMESDims.ropeDims, traditional: false, base: SAMESDims.ropeBase, scale: 1.0, offset: 0)
        k2 = MLXFast.RoPE(k2, dimensions: SAMESDims.ropeDims, traditional: false, base: SAMESDims.ropeBase, scale: 1.0, offset: 0)

        let outMain = MLXFast.scaledDotProductAttention(queries: q1, keys: k1, values: v, scale: scale, mask: nil)
        let outDiff = MLXFast.scaledDotProductAttention(queries: q2, keys: k2, values: v, scale: scale, mask: nil)
        let merged = (outMain - outDiff).transposed(0, 2, 1, 3).reshaped([B, T, SAMESDims.dim])
        return toOut(merged)
    }
}

// MARK: - SwiGLU Feed-Forward (SAME-S uses SiLU on all 6 blocks; sinusoidalBlocks == 0)

final class GLUFFSAMES: Module {
    @ModuleInfo(key: "glu_proj") var gluProj: Linear
    @ModuleInfo(key: "proj_out") var projOut: Linear
    let useSin: Bool

    init(useSin: Bool) {
        self.useSin = useSin
        self._gluProj.wrappedValue = Linear(SAMESDims.dim, SAMESDims.ffInner * 2, bias: true)
        self._projOut.wrappedValue = Linear(SAMESDims.ffInner, SAMESDims.dim, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let parts = MLX.split(gluProj(x), parts: 2, axis: -1)
        let value = parts[0], gate = parts[1]
        let activated = useSin
            ? (value * MLX.sin(gate * MLXArray(Float.pi)))
            : (value * silu(gate))
        return projOut(activated)
    }
}

final class TransformerBlockSAMES: Module {
    @ModuleInfo(key: "pre_norm") var preNorm: DyT
    @ModuleInfo var attn: DiffAttentionSAMES
    @ModuleInfo(key: "ff_norm") var ffNorm: DyT
    @ModuleInfo var ff: GLUFFSAMES

    init(blockIdx: Int) {
        self._preNorm.wrappedValue = DyT(dim: SAMESDims.dim)
        self._attn.wrappedValue = DiffAttentionSAMES()
        self._ffNorm.wrappedValue = DyT(dim: SAMESDims.dim)
        self._ff.wrappedValue = GLUFFSAMES(useSin: SAMESDims.useSinusoidalGate(blockIndex: blockIdx))
        super.init()
    }

    func callAsFunction(_ xIn: MLXArray) -> MLXArray {
        var x = xIn
        x = x + attn(preNorm(x))
        x = x + ff(ffNorm(x))
        return x
    }
}

// MARK: - SAME-S Decoder (FP32, chunk_midpoint_shift, Conv1d kernel=3 mapping)

/// SAME-S decoder for `sa3-sm-music` (FP32).
///
/// Mirrors Stability AI's `optimized/mlx/models/defs/same_s_decoder.py` exactly:
/// - 6 blocks (`dim = 768`, `numHeads = 12`, `ffInner = 2304`, `sinusoidalBlocks = 0`)
/// - First half (blocks 0..2) runs on chunks of 34 tokens (`2 * 17`); second half (blocks 3..5)
///   shifts by 17 on each side (`left = x[:, :17]`, `right = x[:, -17:]`), runs on chunks of 34,
///   then unshifts `[17 ..< internalT + 17]`.
/// - Output mapping is `Conv1d(in: 768, out: 512, kernelSize: 3, padding: 1, bias: true)`.
///
/// Input: `[B, 256, T_lat]` (even `T_lat`). Output: `[B, 512, T_lat * 16]`.
final class SAMESDecoder: Module {
    @ParameterInfo(key: "running_std") var runningStd: MLXArray
    @ModuleInfo(key: "project_in") var projectIn: Linear
    @ParameterInfo(key: "new_tokens") var newTokens: MLXArray
    @ModuleInfo var blocks: [TransformerBlockSAMES]
    @ModuleInfo var mapping: Conv1d

    override init() {
        self._runningStd.wrappedValue = MLXArray([Float(1.0)])
        self._projectIn.wrappedValue = Linear(SAMESDims.latentDim, SAMESDims.dim, bias: true)
        self._newTokens.wrappedValue = MLXArray.zeros([1, 1, SAMESDims.dim], dtype: .float32)
        self._blocks.wrappedValue = (0..<SAMESDims.numBlocks).map { TransformerBlockSAMES(blockIdx: $0) }
        self._mapping.wrappedValue = Conv1d(
            inputChannels: SAMESDims.dim,
            outputChannels: SAMESDims.outChannels,
            kernelSize: SAMESDims.mappingKernelSize,
            padding: SAMESDims.mappingPadding,
            bias: true)
        super.init()
    }

    func callAsFunction(_ latents: MLXArray) -> MLXArray {
        let B = latents.dim(0)
        let tLat = latents.dim(2)
        precondition(tLat % 2 == 0, "SAME-S un-chunked decode requires even T_lat (got \(tLat))")

        let dim = SAMESDims.dim
        let subChunk = SAMESDims.subChunkSize        // 17
        let effChunk = SAMESDims.effectiveChunk      // 34
        let shift = SAMESDims.shift                  // 17
        let sinPerPos = SAMESDims.sinPerPos          // 16

        // Softnorm bottleneck decode in FP32.
        var x = latents.asType(.float32) * runningStd.asType(.float32)

        // [B, 256, T_lat] -> [B, T_lat, 256] -> [B, T_lat, 768]
        x = projectIn(x.transposed(0, 2, 1))

        // Broadcast single learnable `new_tokens` to 16 slots after each latent token -> [B, T_lat * 17, 768].
        let xE = x.expandedDimensions(axis: 2)
        let nt = MLX.broadcast(
            newTokens.expandedDimensions(axis: 0).asType(x.dtype),
            to: [B, tLat, sinPerPos, dim])
        x = MLX.concatenated([xE, nt], axis: 2).reshaped([B, tLat * subChunk, dim])

        // First half (blocks 0..2): chunks of 34.
        let internalT = tLat * subChunk
        let nc1 = internalT / effChunk
        x = x.reshaped([B * nc1, effChunk, dim])
        for idx in 0..<(SAMESDims.numBlocks / 2) {
            x = blocks[idx](x)
        }
        x = x.reshaped([B, internalT, dim])

        // Midpoint shift by 17 on both ends -> second half (blocks 3..5).
        let left = x[0..., 0..<shift, 0...]
        let right = x[0..., (internalT - shift)..., 0...]
        x = MLX.concatenated([left, x, right], axis: 1)
        let nc2 = (internalT + effChunk) / effChunk
        x = x.reshaped([B * nc2, effChunk, dim])
        for idx in (SAMESDims.numBlocks / 2)..<SAMESDims.numBlocks {
            x = blocks[idx](x)
        }
        x = x.reshaped([B, internalT + effChunk, dim])
        x = x[0..., shift..<(internalT + shift), 0...]

        // Drop the original latent position at index 0 of each 17-group; keep the 16 decoded tokens.
        x = x.reshaped([B * tLat, subChunk, dim])
        x = x[0..., 1..., 0...]
        x = x.reshaped([B, tLat * sinPerPos, dim])

        // Conv1d expects NLC [B, T_lat * 16, 768] -> [B, T_lat * 16, 512] -> transpose to [B, 512, T_lat * 16].
        return mapping(x).transposed(0, 2, 1)
    }

    /// Loads `same_s_decoder/model.safetensors` in FP32, transposing PyTorch Conv1d
    /// `mapping.weight` from `[512, 768, 3]` to MLX `[512, 3, 768]`.
    static func load(weightsURL: URL) throws -> SAMESDecoder {
        var raw = try sa3LoadSafetensors(at: weightsURL)

        if let w = raw["mapping.weight"],
           w.ndim == 3,
           w.dim(1) == SAMESDims.dim,
           w.dim(2) == SAMESDims.mappingKernelSize
        {
            raw["mapping.weight"] = w.transposed(0, 2, 1)
        }

        // SAME-S MUST remain FP32 (differential attention cancels in FP16).
        var fp32Weights: [String: MLXArray] = [:]
        fp32Weights.reserveCapacity(raw.count)
        for (k, v) in raw {
            fp32Weights[k] = v.asType(.float32)
        }

        let model = SAMESDecoder()
        try sa3ApplyFlatWeights(into: model, mapping: fp32Weights, component: "same_s_decoder")
        eval(model.parameters())
        return model
    }
}

/// Uniform-kernel chunked decode for SAME-S (`chunk = 8, overlap = 2`, `kernel = 12`), matching
/// Stability AI's `same_s_decoder.decode_chunked` and handling odd short latent lengths cleanly.
func sameSDecodeChunked(
    _ model: SAMESDecoder,
    latents: MLXArray,
    chunkSize: Int = SAMESDims.defaultDecodeChunk,
    overlap: Int = SAMESDims.defaultDecodeOverlap,
    checkCancel: (() throws -> Void)? = nil
) throws -> MLXArray {
    let T = latents.dim(2)
    let kernel = chunkSize + 2 * overlap
    precondition(kernel % 2 == 0, "SAME-S chunked decode requires even kernel (chunk + 2*overlap), got \(kernel)")

    if T <= kernel {
        if T % 2 == 0 {
            return model(latents)
        } else if T > 6 {
            return try sameSDecodeChunked(model, latents: latents, chunkSize: 2, overlap: 2, checkCancel: checkCancel)
        } else {
            let last = latents[0..., 0..., (T - 1)..<T]
            let even = MLX.concatenated([latents, last], axis: 2)
            let out = model(even)
            return out[0..., 0..., 0..<(T * SAMESDims.sinPerPos)]
        }
    }

    var pieces: [MLXArray] = []
    let stride = SAMESDims.sinPerPos // 16

    // 1) Leading segment: covers [0, chunk + overlap)
    try checkCancel?()
    let firstOut = model(latents[0..., 0..., 0..<kernel])
    let validFirst = chunkSize + overlap
    let firstPiece = firstOut[0..., 0..., 0..<(validFirst * stride)]
    eval(firstPiece)
    pieces.append(firstPiece)
    var i = validFirst

    // 2) Interior segments: stride by `chunkSize` with bilateral `overlap` context
    while i + chunkSize + overlap <= T {
        try checkCancel?()
        let lo = i - overlap
        let hi = i + chunkSize + overlap
        let out = model(latents[0..., 0..., lo..<hi])
        let piece = out[0..., 0..., (overlap * stride)..<((overlap + chunkSize) * stride)]
        eval(piece)
        pieces.append(piece)
        i += chunkSize
    }

    // 3) Trailing segment: covers remaining `(T - i)` latent positions
    let remaining = T - i
    if remaining > 0 {
        try checkCancel?()
        let lastOut = model(latents[0..., 0..., (T - kernel)..<T])
        let total = lastOut.dim(2)
        let tail = remaining * stride
        let tailPiece = lastOut[0..., 0..., (total - tail)..<total]
        eval(tailPiece)
        pieces.append(tailPiece)
    }

    return MLX.concatenated(pieces, axis: -1)
}
