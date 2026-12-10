import Foundation
import MLX
import MLXNN
import YapMLXCore

// MARK: - Standard MHA Self-Attention (DiT-Small is NOT differential)

final class SelfAttentionSmall: Module {
    @ModuleInfo(key: "to_qkv") var toQKV: QuantizedLinear
    @ModuleInfo(key: "to_out") var toOut: QuantizedLinear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    let scale: Float

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        let E = DiTSmallDims.embedDim
        let D = DiTSmallDims.headDim
        self._toQKV.wrappedValue = sa3PreQuantizedLinear(E, 3 * E, bias: false, groupSize: groupSize, bits: bits)
        self._toOut.wrappedValue = sa3PreQuantizedLinear(E, E, bias: false, groupSize: groupSize, bits: bits)
        self._qNorm.wrappedValue = RMSNorm(dimensions: D, eps: DiTSmallDims.qkNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: D, eps: DiTSmallDims.qkNormEps)
        self.scale = 1.0 / Float(D).squareRoot()
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let B = x.dim(0), T = x.dim(1)
        let H = DiTSmallDims.numHeads, D = DiTSmallDims.headDim
        let qkv = toQKV(x)                                        // [B, T, 3E]
        let parts = MLX.split(qkv, parts: 3, axis: -1)

        func toHeads(_ t: MLXArray) -> MLXArray {
            t.reshaped([B, T, H, D]).transposed(0, 2, 1, 3)
        }
        var q = qNorm(toHeads(parts[0]))
        var k = kNorm(toHeads(parts[1]))
        let v = toHeads(parts[2])

        q = MLXFast.RoPE(
            q, dimensions: DiTSmallDims.ropeDims, traditional: false,
            base: DiTSmallDims.ropeBase, scale: 1.0, offset: 0)
        k = MLXFast.RoPE(
            k, dimensions: DiTSmallDims.ropeDims, traditional: false,
            base: DiTSmallDims.ropeBase, scale: 1.0, offset: 0)

        let attnOut = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: nil)
        let merged = attnOut.transposed(0, 2, 1, 3).reshaped([B, T, DiTSmallDims.embedDim])
        return toOut(merged)
    }
}

// MARK: - Standard MHA Cross-Attention

final class CrossAttentionSmall: Module {
    @ModuleInfo(key: "to_q") var toQ: QuantizedLinear
    @ModuleInfo(key: "to_kv") var toKV: QuantizedLinear
    @ModuleInfo(key: "to_out") var toOut: QuantizedLinear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    let scale: Float

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        let E = DiTSmallDims.embedDim
        let D = DiTSmallDims.headDim
        self._toQ.wrappedValue = sa3PreQuantizedLinear(E, E, bias: false, groupSize: groupSize, bits: bits)
        self._toKV.wrappedValue = sa3PreQuantizedLinear(E, 2 * E, bias: false, groupSize: groupSize, bits: bits)
        self._toOut.wrappedValue = sa3PreQuantizedLinear(E, E, bias: false, groupSize: groupSize, bits: bits)
        self._qNorm.wrappedValue = RMSNorm(dimensions: D, eps: DiTSmallDims.qkNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: D, eps: DiTSmallDims.qkNormEps)
        self.scale = 1.0 / Float(D).squareRoot()
        super.init()
    }

    func callAsFunction(_ x: MLXArray, context: MLXArray) -> MLXArray {
        let B = x.dim(0), Tx = x.dim(1), Tc = context.dim(1)
        let H = DiTSmallDims.numHeads, D = DiTSmallDims.headDim

        let q = qNorm(toQ(x).reshaped([B, Tx, H, D]).transposed(0, 2, 1, 3))
        let kvParts = MLX.split(toKV(context), parts: 2, axis: -1)
        let k = kNorm(kvParts[0].reshaped([B, Tc, H, D]).transposed(0, 2, 1, 3))
        let v = kvParts[1].reshaped([B, Tc, H, D]).transposed(0, 2, 1, 3)

        let attnOut = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: nil)
        let merged = attnOut.transposed(0, 2, 1, 3).reshaped([B, Tx, DiTSmallDims.embedDim])
        return toOut(merged)
    }
}

// MARK: - GeGLU Feed-Forward & Local Conditioning MLP

final class GLUWrapSmall: Module {
    @ModuleInfo var proj: QuantizedLinear

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        self._proj.wrappedValue = sa3PreQuantizedLinear(
            DiTSmallDims.embedDim, 2 * DiTSmallDims.ffInner,
            bias: true, groupSize: groupSize, bits: bits)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let parts = MLX.split(proj(x), parts: 2, axis: -1)
        return parts[0] * silu(parts[1])
    }
}

final class FeedForwardSmall: Module {
    final class Inner: Module {
        @ModuleInfo var glu: GLUWrapSmall
        @ModuleInfo var out: QuantizedLinear

        init(bits: Int, groupSize: Int) {
            self._glu.wrappedValue = GLUWrapSmall(bits: bits, groupSize: groupSize)
            self._out.wrappedValue = sa3PreQuantizedLinear(
                DiTSmallDims.ffInner, DiTSmallDims.embedDim,
                bias: true, groupSize: groupSize, bits: bits)
            super.init()
        }
    }

    @ModuleInfo var ff: Inner

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        self._ff.wrappedValue = Inner(bits: bits, groupSize: groupSize)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        ff.out(ff.glu(x))
    }
}

/// Per-layer local-conditioning MLP: `257 -> 1024 -> 1024`.
/// `seq.0` has input dim 257 (not divisible by 64), so it stays a plain FP16 `Linear`.
final class LocalEmbedSeqSmall: Module {
    final class Seq: Module {
        @ModuleInfo var inProj: Linear
        @ModuleInfo var outProj: QuantizedLinear

        init(bits: Int, groupSize: Int) {
            self._inProj.wrappedValue = Linear(DiTSmallDims.localAddCondDim, DiTSmallDims.embedDim, bias: true)
            self._outProj.wrappedValue = sa3PreQuantizedLinear(
                DiTSmallDims.embedDim, DiTSmallDims.embedDim,
                bias: true, groupSize: groupSize, bits: bits)
            super.init()
        }
    }

    @ModuleInfo var seq: Seq

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        self._seq.wrappedValue = Seq(bits: bits, groupSize: groupSize)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        seq.outProj(silu(seq.inProj(x)))
    }
}

// MARK: - Transformer Block & Continuous Transformer

final class TransformerBlockSmall: Module {
    @ModuleInfo(key: "pre_norm") var preNorm: RMSNorm
    @ModuleInfo(key: "self_attn") var selfAttn: SelfAttentionSmall
    @ModuleInfo(key: "cross_attend_norm") var crossAttendNorm: RMSNorm
    @ModuleInfo(key: "cross_attn") var crossAttn: CrossAttentionSmall
    @ModuleInfo(key: "ff_norm") var ffNorm: RMSNorm
    @ModuleInfo var ff: FeedForwardSmall
    @ModuleInfo(key: "to_local_embed") var toLocalEmbed: LocalEmbedSeqSmall
    @ParameterInfo(key: "to_scale_shift_gate") var toScaleShiftGate: MLXArray

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        let E = DiTSmallDims.embedDim
        self._preNorm.wrappedValue = RMSNorm(dimensions: E, eps: DiTSmallDims.normEps)
        self._selfAttn.wrappedValue = SelfAttentionSmall(bits: bits, groupSize: groupSize)
        self._crossAttendNorm.wrappedValue = RMSNorm(dimensions: E, eps: DiTSmallDims.normEps)
        self._crossAttn.wrappedValue = CrossAttentionSmall(bits: bits, groupSize: groupSize)
        self._ffNorm.wrappedValue = RMSNorm(dimensions: E, eps: DiTSmallDims.normEps)
        self._ff.wrappedValue = FeedForwardSmall(bits: bits, groupSize: groupSize)
        self._toLocalEmbed.wrappedValue = LocalEmbedSeqSmall(bits: bits, groupSize: groupSize)
        self._toScaleShiftGate.wrappedValue = MLXArray.zeros([6 * E], dtype: .float16)
        super.init()
    }

    func callAsFunction(
        _ xIn: MLXArray,
        context: MLXArray,
        globalCond: MLXArray,
        localEmbPadded: MLXArray
    ) -> MLXArray {
        let ss = (toScaleShiftGate.asType(globalCond.dtype) + globalCond).expandedDimensions(axis: 1)
        let parts = MLX.split(ss, parts: 6, axis: -1)
        let scaleSelf = parts[0], shiftSelf = parts[1], gateSelf = parts[2]
        let scaleFF = parts[3], shiftFF = parts[4], gateFF = parts[5]
        let one = MLXArray(Float(1.0)).asType(scaleSelf.dtype)

        var x = xIn
        var residual = x
        var h = preNorm(x)
        h = h * (one + scaleSelf) + shiftSelf
        h = selfAttn(h)
        h = h * MLX.sigmoid(one - gateSelf)
        x = h + residual

        x = x + crossAttn(crossAttendNorm(x), context: context)
        x = x + localEmbPadded

        residual = x
        h = ffNorm(x)
        h = h * (one + scaleFF) + shiftFF
        h = ff(h)
        h = h * MLX.sigmoid(one - gateFF)
        x = h + residual
        return x
    }
}

final class GlobalCondEmbedderSmall: Module {
    @ModuleInfo var inProj: QuantizedLinear
    @ModuleInfo var outProj: QuantizedLinear

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        let E = DiTSmallDims.embedDim
        self._inProj.wrappedValue = sa3PreQuantizedLinear(E, E, bias: true, groupSize: groupSize, bits: bits)
        self._outProj.wrappedValue = sa3PreQuantizedLinear(E, 6 * E, bias: true, groupSize: groupSize, bits: bits)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        outProj(silu(inProj(x)))
    }
}

final class ContinuousTransformerSmall: Module {
    @ModuleInfo(key: "project_in") var projectIn: QuantizedLinear
    @ModuleInfo(key: "project_out") var projectOut: QuantizedLinear
    @ParameterInfo(key: "memory_tokens") var memoryTokens: MLXArray
    @ModuleInfo(key: "global_cond_embedder") var globalCondEmbedder: GlobalCondEmbedderSmall
    @ModuleInfo var layers: [TransformerBlockSmall]

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        let E = DiTSmallDims.embedDim
        self._projectIn.wrappedValue = sa3PreQuantizedLinear(
            DiTSmallDims.ioChannels, E, bias: false, groupSize: groupSize, bits: bits)
        self._projectOut.wrappedValue = sa3PreQuantizedLinear(
            E, DiTSmallDims.ioChannels, bias: false, groupSize: groupSize, bits: bits)
        self._memoryTokens.wrappedValue = MLXArray.zeros([DiTSmallDims.numMemoryTokens, E], dtype: .float16)
        self._globalCondEmbedder.wrappedValue = GlobalCondEmbedderSmall(bits: bits, groupSize: groupSize)
        self._layers.wrappedValue = (0..<DiTSmallDims.depth).map { _ in
            TransformerBlockSmall(bits: bits, groupSize: groupSize)
        }
        super.init()
    }

    func callAsFunction(
        _ xIn: MLXArray,
        context: MLXArray,
        globalEmbed: MLXArray,
        localAddCond: MLXArray
    ) -> MLXArray {
        let B = xIn.dim(0)
        let E = DiTSmallDims.embedDim
        let M = DiTSmallDims.numMemoryTokens

        var x = projectIn(xIn)
        let mem = MLX.broadcast(
            memoryTokens.expandedDimensions(axis: 0).asType(x.dtype),
            to: [B, M, E])
        x = MLX.concatenated([mem, x], axis: 1)

        let g = globalCondEmbedder(globalEmbed)                   // [B, 6E]
        let pad = MLXArray.zeros([B, M, E], dtype: x.dtype)

        for layer in layers {
            let localEmb = layer.toLocalEmbed(localAddCond)       // [B, T, E]
            let localEmbPadded = MLX.concatenated([pad, localEmb], axis: 1)
            x = layer(x, context: context, globalCond: g, localEmbPadded: localEmbPadded)
        }

        x = x[0..., M..., 0...]
        return projectOut(x)
    }
}

final class CondEmbed2Small: Module {
    @ModuleInfo var inProj: QuantizedLinear
    @ModuleInfo var outProj: QuantizedLinear

    init(
        inDim: Int,
        outDim: Int,
        bias: Bool,
        bits: Int = DiTSmallDims.quantizationBits,
        groupSize: Int = DiTSmallDims.quantizationGroupSize
    ) {
        self._inProj.wrappedValue = sa3PreQuantizedLinear(inDim, outDim, bias: bias, groupSize: groupSize, bits: bits)
        self._outProj.wrappedValue = sa3PreQuantizedLinear(outDim, outDim, bias: bias, groupSize: groupSize, bits: bits)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        outProj(silu(inProj(x)))
    }
}

// MARK: - Top-level DiT-Small (sa3-sm-music)

final class DiTSmall: Module {
    @ModuleInfo(key: "preprocess_conv") var preprocessConv: Conv1d
    @ModuleInfo(key: "postprocess_conv") var postprocessConv: Conv1d
    @ModuleInfo(key: "to_cond_embed") var toCondEmbed: CondEmbed2Small
    @ModuleInfo(key: "to_global_embed") var toGlobalEmbed: CondEmbed2Small
    @ModuleInfo(key: "to_timestep_embed") var toTimestepEmbed: CondEmbed2Small
    @ModuleInfo var transformer: ContinuousTransformerSmall

    init(bits: Int = DiTSmallDims.quantizationBits, groupSize: Int = DiTSmallDims.quantizationGroupSize) {
        let IO = DiTSmallDims.ioChannels
        let E = DiTSmallDims.embedDim
        let CT = DiTSmallDims.condTokenDim
        let GC = DiTSmallDims.globalCondDim
        let TF = DiTSmallDims.timestepFeatDim

        self._preprocessConv.wrappedValue = Conv1d(inputChannels: IO, outputChannels: IO, kernelSize: 1, bias: false)
        self._postprocessConv.wrappedValue = Conv1d(inputChannels: IO, outputChannels: IO, kernelSize: 1, bias: false)
        self._toCondEmbed.wrappedValue = CondEmbed2Small(inDim: CT, outDim: E, bias: false, bits: bits, groupSize: groupSize)
        self._toGlobalEmbed.wrappedValue = CondEmbed2Small(inDim: GC, outDim: E, bias: false, bits: bits, groupSize: groupSize)
        self._toTimestepEmbed.wrappedValue = CondEmbed2Small(inDim: TF, outDim: E, bias: true, bits: bits, groupSize: groupSize)
        self._transformer.wrappedValue = ContinuousTransformerSmall(bits: bits, groupSize: groupSize)
        super.init()
    }

    /// `x`: `[B, 256, T_lat]` channels-first. `t`: `[B]`.
    /// `crossAttnCondRaw`: `[B, 257, 768]`. `globalCondRaw`: `[B, 768]`.
    func callAsFunction(
        _ x: MLXArray,
        t: MLXArray,
        crossAttnCondRaw: MLXArray,
        globalCondRaw: MLXArray,
        localAddCond: MLXArray? = nil
    ) -> MLXArray {
        let B = x.dim(0)
        let tLat = x.dim(2)

        let context = toCondEmbed(crossAttnCondRaw)
        let globalPre = toGlobalEmbed(globalCondRaw)
        let tf = expoFourierFeatures(t, dim: DiTSmallDims.timestepFeatDim, minFreq: 0.5, maxFreq: 10_000.0)
        let tEmbed = toTimestepEmbed(tf.asType(globalPre.dtype))
        let globalEmbed = globalPre + tEmbed

        // MLX Conv1d operates on NLC `[B, T, C]`.
        let xLC = x.transposed(0, 2, 1)
        let xPP = preprocessConv(xLC) + xLC

        let local = localAddCond ?? MLXArray.zeros([B, tLat, DiTSmallDims.localAddCondDim], dtype: xPP.dtype)
        let h = transformer(xPP, context: context, globalEmbed: globalEmbed, localAddCond: local)
        let out = postprocessConv(h) + h
        return out.transposed(0, 2, 1)
    }

    /// Rewrites PyTorch sequential `.0.` / `.2.` indices into named MLX-Swift child modules.
    static func rewriteCheckpointKeys(_ weights: [String: MLXArray]) -> [String: MLXArray] {
        let topSequentialOwners = [
            "to_cond_embed",
            "to_global_embed",
            "to_timestep_embed",
            "transformer.global_cond_embedder",
        ]

        func rewriteKey(_ k: String) -> String {
            var out = k
            for owner in topSequentialOwners {
                if out.hasPrefix(owner + ".0.") {
                    out = owner + ".inProj." + out.dropFirst((owner + ".0.").count)
                    return out
                }
                if out.hasPrefix(owner + ".2.") {
                    out = owner + ".outProj." + out.dropFirst((owner + ".2.").count)
                    return out
                }
            }
            if let layerRange = out.range(of: "transformer.layers.") {
                let tail = out[layerRange.upperBound...]
                if let dot = tail.firstIndex(of: ".") {
                    let layerIdx = String(tail[..<dot])
                    let body = String(tail[tail.index(after: dot)...])
                    let base = "transformer.layers.\(layerIdx)."
                    if body.hasPrefix("to_local_embed.seq.0.") {
                        return base + "to_local_embed.seq.inProj." + String(body.dropFirst("to_local_embed.seq.0.".count))
                    }
                    if body.hasPrefix("to_local_embed.seq.2.") {
                        return base + "to_local_embed.seq.outProj." + String(body.dropFirst("to_local_embed.seq.2.".count))
                    }
                    if body.hasPrefix("ff.ff.0.") {
                        return base + "ff.ff.glu." + String(body.dropFirst("ff.ff.0.".count))
                    }
                    if body.hasPrefix("ff.ff.2.") {
                        return base + "ff.ff.out." + String(body.dropFirst("ff.ff.2.".count))
                    }
                }
            }
            return out
        }

        var renamed: [String: MLXArray] = [:]
        renamed.reserveCapacity(weights.count)
        for (k, v) in weights {
            // Keep packed INT4 uint32 weights untouched; cast floating-point weights/biases/norms
            // to FP16 so the entire DiT-Small forward pass stays in FP16 without promotion.
            let typed = (v.dtype == .uint32) ? v : v.asType(.float16)
            renamed[rewriteKey(k)] = typed
        }
        return renamed
    }

    /// Loads `dit_sm_music/model.safetensors` and returns the DiT + embedded conditioner tensors.
    static func load(weightsURL: URL) throws
        -> (model: DiTSmall, paddingEmbedding: MLXArray, secondsEmbedder: SecondsTotalEmbedder)
    {
        var raw = try sa3LoadSafetensors(at: weightsURL)

        guard let padding = raw.removeValue(forKey: "cond.padding_embedding") else {
            throw SA3Error.missingTensor("cond.padding_embedding")
        }
        guard let secondsWeight = raw.removeValue(forKey: "cond.seconds_total_weight") else {
            throw SA3Error.missingTensor("cond.seconds_total_weight")
        }
        guard let secondsBias = raw.removeValue(forKey: "cond.seconds_total_bias") else {
            throw SA3Error.missingTensor("cond.seconds_total_bias")
        }
        // RoPE frequencies are computed dynamically by MLXFast.RoPE.
        _ = raw.removeValue(forKey: "transformer.rotary_pos_emb.inv_freq")

        let secondsEmbedder = SecondsTotalEmbedder(weight: secondsWeight, bias: secondsBias)
        let model = DiTSmall()
        let rewritten = rewriteCheckpointKeys(raw)
        try sa3ApplyFlatWeights(into: model, mapping: rewritten, component: "dit_sm_music")
        eval(model.parameters())
        return (model, padding.asType(.float32), secondsEmbedder)
    }
}
