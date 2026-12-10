import Foundation
import MLX
import MLXNN
import YapMLXCore

// MARK: - 4D RoPE Positional Embeddings (theta = 2000, axes = [32, 32, 32, 32])

struct Flux2PosEmbed {
    let theta: Float
    let axesDim: [Int]

    init(theta: Float = Flux2KleinDims.ropeTheta, axesDim: [Int] = Flux2KleinDims.axesDimsRoPE) {
        self.theta = theta
        self.axesDim = axesDim
    }

    /// Computes `(cos, sin)` of shape `[S, sum(axesDim)/2]` (`[S, 64]`, Float32) for 4D integer coords `[S, 4]`.
    func callAsFunction(_ ids: MLXArray) -> (cos: MLXArray, sin: MLXArray) {
        let pos = ids.asType(.float32)
        var cosParts: [MLXArray] = []
        var sinParts: [MLXArray] = []
        cosParts.reserveCapacity(axesDim.count)
        sinParts.reserveCapacity(axesDim.count)

        for (i, dim) in axesDim.enumerated() {
            let scale = MLXArray(stride(from: 0, to: dim, by: 2).map { Float($0) / Float(dim) })
            let omega = 1.0 / MLX.pow(MLXArray(theta), scale)            // [dim/2]
            let axisPos = pos[.ellipsis, i].expandedDimensions(axis: -1) // [S, 1]
            let angles = axisPos * omega.expandedDimensions(axis: 0)     // [S, dim/2]
            cosParts.append(MLX.cos(angles))
            sinParts.append(MLX.sin(angles))
        }
        return (
            MLX.concatenated(cosParts, axis: -1),
            MLX.concatenated(sinParts, axis: -1)
        )
    }

    /// Applies interleaved (complex-pair) RoPE to `q` and `k` of shape `[B, H, S, D]`.
    static func applyRoPE(
        q: MLXArray,
        k: MLXArray,
        cos: MLXArray,
        sin: MLXArray
    ) -> (MLXArray, MLXArray) {
        let outDType = q.dtype
        let cosB = cos.reshaped([1, 1, cos.dim(0), cos.dim(1)])
        let sinB = sin.reshaped([1, 1, sin.dim(0), sin.dim(1)])

        func mix(_ x: MLXArray) -> MLXArray {
            let xf = x.asType(.float32)
            let b = xf.dim(0), h = xf.dim(1), s = xf.dim(2), d = xf.dim(3)
            let pairs = xf.reshaped([b, h, s, d / 2, 2])
            let real = pairs[.ellipsis, 0]
            let imag = pairs[.ellipsis, 1]
            let out0 = real * cosB - imag * sinB
            let out1 = imag * cosB + real * sinB
            return MLX.stacked([out0, out1], axis: -1).reshaped([b, h, s, d])
        }

        return (mix(q).asType(outDType), mix(k).asType(outDType))
    }
}

// MARK: - Timestep Embeddings & Modulation

final class Flux2TimestepGuidanceEmbeddings: Module {
    @ModuleInfo(key: "linear_1") var linear1: QuantizedLinear
    @ModuleInfo(key: "linear_2") var linear2: QuantizedLinear

    let inChannels: Int

    init(
        inChannels: Int = Flux2KleinDims.timestepGuidanceChannels,
        embeddingDim: Int = Flux2KleinDims.innerDim
    ) {
        self.inChannels = inChannels
        self._linear1.wrappedValue = flux2PreQuantizedLinear(inChannels, embeddingDim, bias: false)
        self._linear2.wrappedValue = flux2PreQuantizedLinear(embeddingDim, embeddingDim, bias: false)
        super.init()
    }

    func callAsFunction(_ timestep: MLXArray) -> MLXArray {
        let tEmb = Self.sinusoidalEmbedding(timestep.asType(.float32), dim: inChannels)
        return linear2(silu(linear1(tEmb)))
    }

    private static func sinusoidalEmbedding(_ timesteps: MLXArray, dim: Int) -> MLXArray {
        let half = dim / 2
        let logMax = Float(log(10000.0))
        let arange = MLXArray((0..<half).map { Float($0) })
        let freqs = MLX.exp((-logMax) * arange / Float(half))
        let args = timesteps.expandedDimensions(axis: 1) * freqs.expandedDimensions(axis: 0)
        // `flip_sin_to_cos = true`: concatenate [cos, sin].
        return MLX.concatenated([MLX.cos(args), MLX.sin(args)], axis: -1)
    }
}

final class Flux2Modulation: Module {
    @ModuleInfo(key: "linear") var linear: QuantizedLinear
    let modParamSets: Int

    init(dim: Int = Flux2KleinDims.innerDim, modParamSets: Int) {
        self.modParamSets = modParamSets
        self._linear.wrappedValue = flux2PreQuantizedLinear(dim, dim * 3 * modParamSets, bias: false)
        super.init()
    }

    func callAsFunction(_ temb: MLXArray) -> [(shift: MLXArray, scale: MLXArray, gate: MLXArray)] {
        var mod = linear(silu(temb))
        if mod.ndim == 2 {
            mod = mod.expandedDimensions(axis: 1)
        }
        let chunks = MLX.split(mod, parts: 3 * modParamSets, axis: -1)
        return (0..<modParamSets).map { i in
            (shift: chunks[3 * i], scale: chunks[3 * i + 1], gate: chunks[3 * i + 2])
        }
    }
}

final class Flux2AdaLayerNormContinuous: Module {
    @ModuleInfo(key: "linear") var linear: QuantizedLinear
    let norm: LayerNorm
    let embeddingDim: Int

    init(embeddingDim: Int = Flux2KleinDims.innerDim) {
        self.embeddingDim = embeddingDim
        self._linear.wrappedValue = flux2PreQuantizedLinear(embeddingDim, embeddingDim * 2, bias: false)
        self.norm = LayerNorm(dimensions: embeddingDim, eps: Flux2KleinDims.layerNormEps, affine: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, temb: MLXArray) -> MLXArray {
        let cond = linear(silu(temb).asType(.bfloat16))
        // Note: AdaLayerNormContinuous splits [scale, shift] (scale first, shift second).
        let scale = cond[0..., 0..<embeddingDim].expandedDimensions(axis: 1)
        let shift = cond[0..., embeddingDim..<(2 * embeddingDim)].expandedDimensions(axis: 1)
        return norm(x) * (1 + scale) + shift
    }
}

// MARK: - Feed-Forward (SwiGLU)

final class Flux2FeedForward: Module {
    @ModuleInfo(key: "linear_in") var linearIn: QuantizedLinear
    @ModuleInfo(key: "linear_out") var linearOut: QuantizedLinear

    init(dim: Int = Flux2KleinDims.innerDim, mult: Int = Flux2KleinDims.mlpRatio) {
        let inner = dim * mult
        self._linearIn.wrappedValue = flux2PreQuantizedLinear(dim, inner * 2, bias: false)
        self._linearOut.wrappedValue = flux2PreQuantizedLinear(inner, dim, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let projected = linearIn(x)
        let parts = MLX.split(projected, parts: 2, axis: -1)
        return linearOut(silu(parts[0]) * parts[1])
    }
}

// MARK: - Double-Stream Attention & Block

final class Flux2Attention: Module {
    @ModuleInfo(key: "to_q") var toQ: QuantizedLinear
    @ModuleInfo(key: "to_k") var toK: QuantizedLinear
    @ModuleInfo(key: "to_v") var toV: QuantizedLinear
    @ModuleInfo(key: "norm_q") var normQ: RMSNorm
    @ModuleInfo(key: "norm_k") var normK: RMSNorm
    @ModuleInfo(key: "to_out") var toOut: QuantizedLinear

    @ModuleInfo(key: "add_q_proj") var addQProj: QuantizedLinear
    @ModuleInfo(key: "add_k_proj") var addKProj: QuantizedLinear
    @ModuleInfo(key: "add_v_proj") var addVProj: QuantizedLinear
    @ModuleInfo(key: "norm_added_q") var normAddedQ: RMSNorm
    @ModuleInfo(key: "norm_added_k") var normAddedK: RMSNorm
    @ModuleInfo(key: "to_add_out") var toAddOut: QuantizedLinear

    let heads: Int
    let dimHead: Int
    let scale: Float

    init(
        dim: Int = Flux2KleinDims.innerDim,
        heads: Int = Flux2KleinDims.numAttentionHeads,
        dimHead: Int = Flux2KleinDims.attentionHeadDim
    ) {
        self.heads = heads
        self.dimHead = dimHead
        self.scale = 1.0 / Float(dimHead).squareRoot()
        let inner = heads * dimHead

        self._toQ.wrappedValue = flux2PreQuantizedLinear(dim, inner, bias: false)
        self._toK.wrappedValue = flux2PreQuantizedLinear(dim, inner, bias: false)
        self._toV.wrappedValue = flux2PreQuantizedLinear(dim, inner, bias: false)
        self._normQ.wrappedValue = RMSNorm(dimensions: dimHead, eps: Flux2KleinDims.qkNormEps)
        self._normK.wrappedValue = RMSNorm(dimensions: dimHead, eps: Flux2KleinDims.qkNormEps)
        self._toOut.wrappedValue = flux2PreQuantizedLinear(inner, dim, bias: false)

        self._addQProj.wrappedValue = flux2PreQuantizedLinear(dim, inner, bias: false)
        self._addKProj.wrappedValue = flux2PreQuantizedLinear(dim, inner, bias: false)
        self._addVProj.wrappedValue = flux2PreQuantizedLinear(dim, inner, bias: false)
        self._normAddedQ.wrappedValue = RMSNorm(dimensions: dimHead, eps: Flux2KleinDims.qkNormEps)
        self._normAddedK.wrappedValue = RMSNorm(dimensions: dimHead, eps: Flux2KleinDims.qkNormEps)
        self._toAddOut.wrappedValue = flux2PreQuantizedLinear(inner, dim, bias: false)
        super.init()
    }

    func callAsFunction(
        hiddenStates: MLXArray,
        encoderHiddenStates: MLXArray,
        ropeCos: MLXArray,
        ropeSin: MLXArray
    ) -> (imgOut: MLXArray, txtOut: MLXArray) {
        let bsz = hiddenStates.dim(0)
        let imgSeq = hiddenStates.dim(1)
        let txtSeq = encoderHiddenStates.dim(1)

        func qkv(
            _ x: MLXArray,
            seq: Int,
            qProj: QuantizedLinear,
            kProj: QuantizedLinear,
            vProj: QuantizedLinear,
            qNorm: RMSNorm,
            kNorm: RMSNorm
        ) -> (MLXArray, MLXArray, MLXArray) {
            var q = qProj(x).reshaped([bsz, seq, heads, dimHead]).transposed(0, 2, 1, 3)
            var k = kProj(x).reshaped([bsz, seq, heads, dimHead]).transposed(0, 2, 1, 3)
            let v = vProj(x).reshaped([bsz, seq, heads, dimHead]).transposed(0, 2, 1, 3)
            let qDType = q.dtype
            let kDType = k.dtype
            q = qNorm(q.asType(.float32)).asType(qDType)
            k = kNorm(k.asType(.float32)).asType(kDType)
            return (q, k, v)
        }

        let (imgQ, imgK, imgV) = qkv(hiddenStates, seq: imgSeq, qProj: toQ, kProj: toK, vProj: toV, qNorm: normQ, kNorm: normK)
        let (txtQ, txtK, txtV) = qkv(
            encoderHiddenStates, seq: txtSeq,
            qProj: addQProj, kProj: addKProj, vProj: addVProj,
            qNorm: normAddedQ, kNorm: normAddedK)

        var q = MLX.concatenated([txtQ, imgQ], axis: 2)
        var k = MLX.concatenated([txtK, imgK], axis: 2)
        let v = MLX.concatenated([txtV, imgV], axis: 2)

        (q, k) = Flux2PosEmbed.applyRoPE(q: q, k: k, cos: ropeCos, sin: ropeSin)

        let attended = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: nil
        ).transposed(0, 2, 1, 3).reshaped([bsz, txtSeq + imgSeq, heads * dimHead])

        let txtAttn = attended[0..., 0..<txtSeq, 0...]
        let imgAttn = attended[0..., txtSeq..., 0...]
        return (toOut(imgAttn), toAddOut(txtAttn))
    }
}

final class Flux2TransformerBlock: Module {
    let norm1: LayerNorm
    let norm1Context: LayerNorm
    @ModuleInfo(key: "attn") var attn: Flux2Attention
    let norm2: LayerNorm
    @ModuleInfo(key: "ff") var ff: Flux2FeedForward
    let norm2Context: LayerNorm
    @ModuleInfo(key: "ff_context") var ffContext: Flux2FeedForward

    init(
        dim: Int = Flux2KleinDims.innerDim,
        heads: Int = Flux2KleinDims.numAttentionHeads,
        dimHead: Int = Flux2KleinDims.attentionHeadDim,
        mlpRatio: Int = Flux2KleinDims.mlpRatio
    ) {
        self.norm1 = LayerNorm(dimensions: dim, eps: Flux2KleinDims.layerNormEps, affine: false)
        self.norm1Context = LayerNorm(dimensions: dim, eps: Flux2KleinDims.layerNormEps, affine: false)
        self._attn.wrappedValue = Flux2Attention(dim: dim, heads: heads, dimHead: dimHead)
        self.norm2 = LayerNorm(dimensions: dim, eps: Flux2KleinDims.layerNormEps, affine: false)
        self._ff.wrappedValue = Flux2FeedForward(dim: dim, mult: mlpRatio)
        self.norm2Context = LayerNorm(dimensions: dim, eps: Flux2KleinDims.layerNormEps, affine: false)
        self._ffContext.wrappedValue = Flux2FeedForward(dim: dim, mult: mlpRatio)
        super.init()
    }

    func callAsFunction(
        hiddenStates: MLXArray,
        encoderHiddenStates: MLXArray,
        imgMod: [(shift: MLXArray, scale: MLXArray, gate: MLXArray)],
        txtMod: [(shift: MLXArray, scale: MLXArray, gate: MLXArray)],
        ropeCos: MLXArray,
        ropeSin: MLXArray
    ) -> (encoderHiddenStates: MLXArray, hiddenStates: MLXArray) {
        let imgMSA = imgMod[0], imgMLP = imgMod[1]
        let txtMSA = txtMod[0], txtMLP = txtMod[1]

        let normImg = (1 + imgMSA.scale) * norm1(hiddenStates) + imgMSA.shift
        let normTxt = (1 + txtMSA.scale) * norm1Context(encoderHiddenStates) + txtMSA.shift

        let (attnImg, attnTxt) = attn(
            hiddenStates: normImg,
            encoderHiddenStates: normTxt,
            ropeCos: ropeCos,
            ropeSin: ropeSin)

        var hImg = hiddenStates + imgMSA.gate * attnImg
        var hTxt = encoderHiddenStates + txtMSA.gate * attnTxt

        let normImg2 = (1 + imgMLP.scale) * norm2(hImg) + imgMLP.shift
        hImg = hImg + imgMLP.gate * ff(normImg2)

        let normTxt2 = (1 + txtMLP.scale) * norm2Context(hTxt) + txtMLP.shift
        hTxt = hTxt + txtMLP.gate * ffContext(normTxt2)

        return (hTxt, hImg)
    }
}

// MARK: - Single-Stream Parallel Attention & Block

final class Flux2ParallelSelfAttention: Module {
    @ModuleInfo(key: "to_qkv_mlp_proj") var toQKVMLPProj: QuantizedLinear
    @ModuleInfo(key: "norm_q") var normQ: RMSNorm
    @ModuleInfo(key: "norm_k") var normK: RMSNorm
    @ModuleInfo(key: "to_out") var toOut: QuantizedLinear

    let heads: Int
    let dimHead: Int
    let innerDim: Int
    let mlpHiddenDim: Int
    let scale: Float

    init(
        dim: Int = Flux2KleinDims.innerDim,
        heads: Int = Flux2KleinDims.numAttentionHeads,
        dimHead: Int = Flux2KleinDims.attentionHeadDim,
        mlpRatio: Int = Flux2KleinDims.mlpRatio
    ) {
        self.heads = heads
        self.dimHead = dimHead
        self.innerDim = heads * dimHead
        self.mlpHiddenDim = dim * mlpRatio
        self.scale = 1.0 / Float(dimHead).squareRoot()

        self._toQKVMLPProj.wrappedValue = flux2PreQuantizedLinear(dim, innerDim * 3 + mlpHiddenDim * 2, bias: false)
        self._normQ.wrappedValue = RMSNorm(dimensions: dimHead, eps: Flux2KleinDims.qkNormEps)
        self._normK.wrappedValue = RMSNorm(dimensions: dimHead, eps: Flux2KleinDims.qkNormEps)
        self._toOut.wrappedValue = flux2PreQuantizedLinear(innerDim + mlpHiddenDim, dim, bias: false)
        super.init()
    }

    func callAsFunction(_ hiddenStates: MLXArray, ropeCos: MLXArray, ropeSin: MLXArray) -> MLXArray {
        let bsz = hiddenStates.dim(0)
        let seqLen = hiddenStates.dim(1)

        let proj = toQKVMLPProj(hiddenStates)
        let splitQKVMLP = MLX.split(proj, indices: [innerDim * 3], axis: -1)
        let qkvParts = MLX.split(splitQKVMLP[0], parts: 3, axis: -1)
        let mlpParts = MLX.split(splitQKVMLP[1], parts: 2, axis: -1)

        var q = qkvParts[0].reshaped([bsz, seqLen, heads, dimHead]).transposed(0, 2, 1, 3)
        var k = qkvParts[1].reshaped([bsz, seqLen, heads, dimHead]).transposed(0, 2, 1, 3)
        let v = qkvParts[2].reshaped([bsz, seqLen, heads, dimHead]).transposed(0, 2, 1, 3)

        q = normQ(q.asType(.float32)).asType(.bfloat16)
        k = normK(k.asType(.float32)).asType(.bfloat16)

        (q, k) = Flux2PosEmbed.applyRoPE(q: q, k: k, cos: ropeCos, sin: ropeSin)

        let attn = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: nil
        ).transposed(0, 2, 1, 3).reshaped([bsz, seqLen, innerDim])

        let mlpOut = silu(mlpParts[0]) * mlpParts[1]
        return toOut(MLX.concatenated([attn, mlpOut], axis: -1))
    }
}

final class Flux2SingleTransformerBlock: Module {
    let norm: LayerNorm
    @ModuleInfo(key: "attn") var attn: Flux2ParallelSelfAttention

    init(
        dim: Int = Flux2KleinDims.innerDim,
        heads: Int = Flux2KleinDims.numAttentionHeads,
        dimHead: Int = Flux2KleinDims.attentionHeadDim,
        mlpRatio: Int = Flux2KleinDims.mlpRatio
    ) {
        self.norm = LayerNorm(dimensions: dim, eps: Flux2KleinDims.layerNormEps, affine: false)
        self._attn.wrappedValue = Flux2ParallelSelfAttention(dim: dim, heads: heads, dimHead: dimHead, mlpRatio: mlpRatio)
        super.init()
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mod: (shift: MLXArray, scale: MLXArray, gate: MLXArray),
        ropeCos: MLXArray,
        ropeSin: MLXArray
    ) -> MLXArray {
        let normed = (1 + mod.scale) * norm(hiddenStates) + mod.shift
        return hiddenStates + mod.gate * attn(normed, ropeCos: ropeCos, ropeSin: ropeSin)
    }
}

// MARK: - Complete FLUX.2-Klein-4B Transformer

final class Flux2Transformer: Module {
    let posEmbed = Flux2PosEmbed()
    @ModuleInfo(key: "time_guidance_embed") var timeGuidanceEmbed: Flux2TimestepGuidanceEmbeddings
    @ModuleInfo(key: "double_stream_modulation_img") var doubleStreamModulationImg: Flux2Modulation
    @ModuleInfo(key: "double_stream_modulation_txt") var doubleStreamModulationTxt: Flux2Modulation
    @ModuleInfo(key: "single_stream_modulation") var singleStreamModulation: Flux2Modulation
    @ModuleInfo(key: "x_embedder") var xEmbedder: QuantizedLinear
    @ModuleInfo(key: "context_embedder") var contextEmbedder: QuantizedLinear
    @ModuleInfo(key: "transformer_blocks") var transformerBlocks: [Flux2TransformerBlock]
    @ModuleInfo(key: "single_transformer_blocks") var singleTransformerBlocks: [Flux2SingleTransformerBlock]
    @ModuleInfo(key: "norm_out") var normOut: Flux2AdaLayerNormContinuous
    @ModuleInfo(key: "proj_out") var projOut: QuantizedLinear

    override init() {
        let dim = Flux2KleinDims.innerDim
        self._timeGuidanceEmbed.wrappedValue = Flux2TimestepGuidanceEmbeddings(
            inChannels: Flux2KleinDims.timestepGuidanceChannels,
            embeddingDim: dim)
        self._doubleStreamModulationImg.wrappedValue = Flux2Modulation(dim: dim, modParamSets: 2)
        self._doubleStreamModulationTxt.wrappedValue = Flux2Modulation(dim: dim, modParamSets: 2)
        self._singleStreamModulation.wrappedValue = Flux2Modulation(dim: dim, modParamSets: 1)
        self._xEmbedder.wrappedValue = flux2PreQuantizedLinear(Flux2KleinDims.inChannels, dim, bias: false)
        self._contextEmbedder.wrappedValue = flux2PreQuantizedLinear(Flux2KleinDims.jointAttentionDim, dim, bias: false)
        self._transformerBlocks.wrappedValue = (0..<Flux2KleinDims.numDoubleLayers).map { _ in Flux2TransformerBlock() }
        self._singleTransformerBlocks.wrappedValue = (0..<Flux2KleinDims.numSingleLayers).map { _ in Flux2SingleTransformerBlock() }
        self._normOut.wrappedValue = Flux2AdaLayerNormContinuous(embeddingDim: dim)
        self._projOut.wrappedValue = flux2PreQuantizedLinear(dim, Flux2KleinDims.outChannels, bias: false)
        super.init()
    }

    func callAsFunction(
        hiddenStates: MLXArray,
        encoderHiddenStates: MLXArray,
        timestep: Float,
        ropeCos: MLXArray,
        ropeSin: MLXArray
    ) -> MLXArray {
        let bsz = hiddenStates.dim(0)
        let scaledT = timestep <= 1.0 ? timestep * 1000.0 : timestep
        let tArr = MLXArray.full([bsz], values: MLXArray(scaledT, dtype: hiddenStates.dtype))
        let temb = timeGuidanceEmbed(tArr).asType(.bfloat16)

        var hImg = xEmbedder(hiddenStates)
        var hTxt = contextEmbedder(encoderHiddenStates)

        let imgMod = doubleStreamModulationImg(temb)
        let txtMod = doubleStreamModulationTxt(temb)

        for block in transformerBlocks {
            (hTxt, hImg) = block(
                hiddenStates: hImg,
                encoderHiddenStates: hTxt,
                imgMod: imgMod,
                txtMod: txtMod,
                ropeCos: ropeCos,
                ropeSin: ropeSin)
        }

        let txtLen = hTxt.dim(1)
        var joint = MLX.concatenated([hTxt, hImg], axis: 1)
        let singleMod = singleStreamModulation(temb)[0]

        for block in singleTransformerBlocks {
            joint = block(joint, mod: singleMod, ropeCos: ropeCos, ropeSin: ropeSin)
        }

        var out = joint[0..., txtLen..., 0...]
        out = normOut(out, temb: temb)
        return projOut(out)
    }

    /// Precomputes concatenated `[txt, img]` 4D RoPE `(cos, sin)` once before the denoising loop.
    func precomputeRoPE(txtIDs: MLXArray, imgIDs: MLXArray) -> (cos: MLXArray, sin: MLXArray) {
        let txtRoPE = posEmbed(txtIDs)
        let imgRoPE = posEmbed(imgIDs)
        return (
            MLX.concatenated([txtRoPE.cos, imgRoPE.cos], axis: 0),
            MLX.concatenated([txtRoPE.sin, imgRoPE.sin], axis: 0)
        )
    }

    static func load(from directory: URL) throws -> Flux2Transformer {
        let weights = try flux2LoadSafetensorsDirectory(at: directory)
        let model = Flux2Transformer()
        try flux2ApplyFlatWeights(into: model, mapping: weights, component: "transformer")
        eval(model.parameters())
        return model
    }
}
