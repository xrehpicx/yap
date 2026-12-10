import Foundation
import MLX
import MLXNN
import YapMLXCore

/// Gemma-2-style RMSNorm: normalize in FP32, scale by `(1 + weight)`, cast back.
@inline(__always)
private func gemmaRMSNorm(_ x: MLXArray, weight: MLXArray, eps: Float) -> MLXArray {
    let dtype = x.dtype
    let x32 = x.asType(.float32)
    let varX = (x32 * x32).mean(axis: -1, keepDims: true)
    let normalized = x32 * MLX.rsqrt(varX + MLXArray(eps))
    let scaled = normalized * (MLXArray(Float(1.0)) + weight.asType(.float32))
    return scaled.asType(dtype)
}

final class GemmaNorm: Module {
    @ParameterInfo var weight: MLXArray
    let eps: Float

    init(dim: Int, eps: Float = T5GemmaDims.rmsNormEps) {
        self._weight.wrappedValue = MLXArray.zeros([dim], dtype: .float16)
        self.eps = eps
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        gemmaRMSNorm(x, weight: weight, eps: eps)
    }
}

@inline(__always)
private func t5RopeCosSin(seqLen: Int, headDim: Int, theta: Float) -> (cos: MLXArray, sin: MLXArray) {
    let half = headDim / 2
    let dimIdx = MLXArray(stride(from: 0, to: headDim, by: 2).map { Float($0) })
    let invFreq = MLXArray(Float(1.0)) / MLX.pow(MLXArray(theta), dimIdx / Float(headDim))
    let pos = MLXArray(0..<seqLen).asType(.float32)
    let freqs = pos.reshaped([seqLen, 1]) * invFreq.reshaped([1, half])
    let emb = MLX.concatenated([freqs, freqs], axis: -1)
    return (MLX.cos(emb), MLX.sin(emb))
}

@inline(__always)
private func t5RotateHalf(_ x: MLXArray) -> MLXArray {
    let half = x.dim(-1) / 2
    let lower = x[.ellipsis, 0..<half]
    let upper = x[.ellipsis, half..<(2 * half)]
    return MLX.concatenated([-upper, lower], axis: -1)
}

@inline(__always)
private func t5ApplyRope(_ q: MLXArray, _ k: MLXArray, cos: MLXArray, sin: MLXArray) -> (MLXArray, MLXArray) {
    let cosE = cos.expandedDimensions(axis: 0).expandedDimensions(axis: 0)
    let sinE = sin.expandedDimensions(axis: 0).expandedDimensions(axis: 0)
    let qOut = (q * cosE.asType(q.dtype)) + (t5RotateHalf(q) * sinE.asType(q.dtype))
    let kOut = (k * cosE.asType(k.dtype)) + (t5RotateHalf(k) * sinE.asType(k.dtype))
    return (qOut, kOut)
}

final class T5GemmaSelfAttention: Module {
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear

    let numHeads: Int
    let headDim: Int
    let scaling: Float
    let softcap: Float

    override init() {
        let H = T5GemmaDims.numAttentionHeads
        let D = T5GemmaDims.headDim
        let HS = T5GemmaDims.hiddenSize
        self.numHeads = H
        self.headDim = D
        self.scaling = 1.0 / Float(T5GemmaDims.queryPreAttnScalar).squareRoot()
        self.softcap = T5GemmaDims.attnLogitSoftcapping

        self._qProj.wrappedValue = Linear(HS, H * D, bias: false)
        self._kProj.wrappedValue = Linear(HS, T5GemmaDims.numKeyValueHeads * D, bias: false)
        self._vProj.wrappedValue = Linear(HS, T5GemmaDims.numKeyValueHeads * D, bias: false)
        self._oProj.wrappedValue = Linear(H * D, HS, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray, addMask: MLXArray?) -> MLXArray {
        let B = x.dim(0), S = x.dim(1)
        let H = numHeads, D = headDim
        var q = qProj(x).reshaped([B, S, H, D]).transposed(0, 2, 1, 3)
        var k = kProj(x).reshaped([B, S, H, D]).transposed(0, 2, 1, 3)
        let v = vProj(x).reshaped([B, S, H, D]).transposed(0, 2, 1, 3)
        (q, k) = t5ApplyRope(q, k, cos: cos, sin: sin)

        // Manual softcapped attention (`MLXFast.scaledDotProductAttention` has no softcap argument).
        var qk = MLX.matmul(q, k.transposed(0, 1, 3, 2)) * MLXArray(scaling).asType(q.dtype)
        let cap = MLXArray(softcap).asType(qk.dtype)
        qk = MLX.tanh(qk / cap) * cap
        if let mask = addMask {
            qk = qk + mask
        }
        let probs = MLX.softmax(qk.asType(.float32), axis: -1).asType(v.dtype)
        let out = MLX.matmul(probs, v).transposed(0, 2, 1, 3).reshaped([B, S, H * D])
        return oProj(out)
    }
}

final class T5GemmaMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    override init() {
        let HS = T5GemmaDims.hiddenSize
        let IS = T5GemmaDims.intermediateSize
        self._gateProj.wrappedValue = Linear(HS, IS, bias: false)
        self._upProj.wrappedValue = Linear(HS, IS, bias: false)
        self._downProj.wrappedValue = Linear(IS, HS, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(geluApproximate(gateProj(x)) * upProj(x))
    }
}

final class T5GemmaEncoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: T5GemmaSelfAttention
    @ModuleInfo var mlp: T5GemmaMLP
    @ModuleInfo(key: "pre_self_attn_layernorm") var preSelfAttnLN: GemmaNorm
    @ModuleInfo(key: "post_self_attn_layernorm") var postSelfAttnLN: GemmaNorm
    @ModuleInfo(key: "pre_feedforward_layernorm") var preFFLN: GemmaNorm
    @ModuleInfo(key: "post_feedforward_layernorm") var postFFLN: GemmaNorm

    override init() {
        let HS = T5GemmaDims.hiddenSize
        self._selfAttn.wrappedValue = T5GemmaSelfAttention()
        self._mlp.wrappedValue = T5GemmaMLP()
        self._preSelfAttnLN.wrappedValue = GemmaNorm(dim: HS)
        self._postSelfAttnLN.wrappedValue = GemmaNorm(dim: HS)
        self._preFFLN.wrappedValue = GemmaNorm(dim: HS)
        self._postFFLN.wrappedValue = GemmaNorm(dim: HS)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, cos: MLXArray, sin: MLXArray, addMask: MLXArray?) -> MLXArray {
        var h = preSelfAttnLN(x)
        h = selfAttn(h, cos: cos, sin: sin, addMask: addMask)
        h = postSelfAttnLN(h)
        var y = x + h
        h = preFFLN(y)
        h = mlp(h)
        h = postFFLN(h)
        y = y + h
        return y
    }
}

final class T5GemmaEncoderModel: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo var layers: [T5GemmaEncoderLayer]
    @ModuleInfo var norm: GemmaNorm

    private let normalizer: Float

    override init() {
        let HS = T5GemmaDims.hiddenSize
        self._embedTokens.wrappedValue = Embedding(embeddingCount: T5GemmaDims.vocabSize, dimensions: HS)
        self._layers.wrappedValue = (0..<T5GemmaDims.numLayers).map { _ in T5GemmaEncoderLayer() }
        self._norm.wrappedValue = GemmaNorm(dim: HS)
        self.normalizer = Float(HS).squareRoot()
        super.init()
    }

    /// `inputIds`: `[B, S]` Int32. `attentionMask`: `[B, S]` Int32 (`1 = real`, `0 = pad`).
    func callAsFunction(_ inputIds: MLXArray, attentionMask: MLXArray?) -> MLXArray {
        var x = embedTokens(inputIds).asType(.float16)
        x = x * MLXArray(normalizer).asType(.float16)
        let (cos, sin) = t5RopeCosSin(
            seqLen: x.dim(1),
            headDim: T5GemmaDims.headDim,
            theta: T5GemmaDims.ropeTheta)

        var addMask: MLXArray? = nil
        if let m = attentionMask {
            let keep = m.asType(.float32)
            let negInf = (MLXArray(Float(1.0)) - keep) * MLXArray(Float(-1e9))
            addMask = negInf.expandedDimensions(axis: 1).expandedDimensions(axis: 1).asType(x.dtype)
        }
        for layer in layers {
            x = layer(x, cos: cos, sin: sin, addMask: addMask)
        }
        return norm(x)
    }
}

/// High-level T5Gemma encoder + embedded SentencePiece tokenizer.
final class SA3T5GemmaText {
    let encoder: T5GemmaEncoderModel
    let tokenizer: SA3SentencePieceTokenizer

    init(encoder: T5GemmaEncoderModel, tokenizer: SA3SentencePieceTokenizer) {
        self.encoder = encoder
        self.tokenizer = tokenizer
    }

    /// Encodes one prompt into `(embeds: [1, maxLen, 768] FP16, mask: [1, maxLen] Int32)`.
    func encode(_ prompt: String, maxLen: Int = T5GemmaDims.maxPromptTokens) -> (embeds: MLXArray, mask: MLXArray) {
        let (ids, mask) = tokenizer.tokenizeToMLX(prompt, maxLen: maxLen)
        let visibleCount = mask.sum().item(Int32.self)
        let attnMask: MLXArray
        if visibleCount == 0 {
            var fallback = [Int32](repeating: 0, count: maxLen)
            fallback[0] = 1
            attnMask = MLXArray(fallback, [1, maxLen])
        } else {
            attnMask = mask
        }
        let hidden = encoder(ids, attentionMask: attnMask)
        return (hidden, mask)
    }

    /// Loads T5Gemma weights and its embedded `TOKENIZER_MODEL` protobuf tensor.
    static func load(weightsURL: URL) throws -> SA3T5GemmaText {
        var raw = try sa3LoadSafetensors(at: weightsURL)
        guard let tokenizerTensor = raw.removeValue(forKey: "TOKENIZER_MODEL") else {
            throw SA3Error.missingTensor("TOKENIZER_MODEL")
        }
        _ = raw.removeValue(forKey: "META")
        _ = raw.removeValue(forKey: "rope_inv_freq")

        let tokenizer = try SA3SentencePieceTokenizer.fromEmbeddedTensor(tokenizerTensor)
        let model = T5GemmaEncoderModel()
        try sa3ApplyFlatWeights(into: model, mapping: raw, component: "t5gemma")
        eval(model.parameters())
        return SA3T5GemmaText(encoder: model, tokenizer: tokenizer)
    }
}
