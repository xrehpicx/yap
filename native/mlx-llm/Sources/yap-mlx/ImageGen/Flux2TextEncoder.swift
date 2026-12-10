import Foundation
import MLX
import MLXNN
import Tokenizers
import YapMLXCore

// MARK: - Qwen3 Tokenizer Wrapper

/// Tokenizes prompts identically to `mflux`'s `LanguageTokenizer` with Qwen3 chat template
/// (`add_generation_prompt=True`, `enable_thinking=False`, right-padded to 512 with `<|endoftext|>`).
struct Flux2Qwen3Tokenizer {
    private let tokenizer: any Tokenizers.Tokenizer

    static func load(from directory: URL) async throws -> Flux2Qwen3Tokenizer {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("tokenizer.json").path) else {
            throw Flux2Error.missingFile(directory.appendingPathComponent("tokenizer.json").path)
        }
        do {
            let upstream = try await AutoTokenizer.from(modelFolder: directory)
            return Flux2Qwen3Tokenizer(tokenizer: upstream)
        } catch {
            throw Flux2Error.tokenizerLoadFailed("\(directory.path): \(error)")
        }
    }

    /// Encodes `prompt` into `[1, 512]` Int32 `inputIDs` and `[1, 512]` Int32 `attentionMask`.
    func tokenize(
        prompt: String,
        maxLength: Int = Flux2TextEncoderDims.maxSequenceLength
    ) -> (inputIDs: MLXArray, attentionMask: MLXArray) {
        // Strip any raw special-token markers from user text so chat framing cannot be broken,
        // then wrap with the exact Qwen3 non-thinking chat template prefix/suffix IDs.
        let cleanPrompt = prompt
            .replacingOccurrences(of: "<|im_start|>", with: "")
            .replacingOccurrences(of: "<|im_end|>", with: "")
            .replacingOccurrences(of: "<|endoftext|>", with: "")

        let promptIDs = tokenizer.encode(text: cleanPrompt, addSpecialTokens: false).map { Int32($0) }
        var combined: [Int32] = []
        combined.reserveCapacity(maxLength)
        combined.append(contentsOf: Flux2TextEncoderDims.chatPrefixIDs)
        combined.append(contentsOf: promptIDs)
        combined.append(contentsOf: Flux2TextEncoderDims.chatSuffixIDs)

        if combined.count > maxLength {
            combined = Array(combined.prefix(maxLength))
        }

        let validCount = combined.count
        var mask = Array(repeating: Int32(1), count: validCount)
        if validCount < maxLength {
            let padCount = maxLength - validCount
            combined.append(contentsOf: repeatElement(Flux2TextEncoderDims.padTokenID, count: padCount))
            mask.append(contentsOf: repeatElement(Int32(0), count: padCount))
        }

        let idsArray = MLXArray(combined, [1, maxLength])
        let maskArray = MLXArray(mask, [1, maxLength])
        return (idsArray, maskArray)
    }
}

// MARK: - Qwen3-4B 4-Bit Text Encoder (Layers 0..<27)

/// Exact match to `mflux`'s `Qwen3VLRMSNorm` (float32 variance & rsqrt, cast back to input dtype).
final class Qwen3TextRMSNorm: Module {
    @ParameterInfo(key: "weight") var weight: MLXArray
    let eps: Float

    init(dimensions: Int, eps: Float = Flux2TextEncoderDims.rmsNormEps) {
        self._weight.wrappedValue = MLXArray.ones([dimensions], dtype: .bfloat16)
        self.eps = eps
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let inputDType = x.dtype
        let xF32 = x.asType(.float32)
        let variance = MLX.mean(xF32 * xF32, axis: -1, keepDims: true)
        let normed = xF32 * MLX.rsqrt(variance + eps)
        return (weight.asType(.float32) * normed).asType(inputDType)
    }
}

/// Rotary position embeddings for Qwen3-4B (`base = 1_000_000.0`, `headDim = 128`).
final class Qwen3TextRotaryEmbedding: Module {
    @ParameterInfo(key: "inv_freq") var invFreq: MLXArray

    init(dim: Int = Flux2TextEncoderDims.headDim, base: Float = Flux2TextEncoderDims.ropeTheta) {
        let arange = MLXArray(stride(from: 0, to: dim, by: 2).map { Float($0) })
        let exponent = arange / Float(dim)
        self._invFreq.wrappedValue = 1.0 / MLX.pow(MLXArray(base), exponent)
        super.init()
    }

    func callAsFunction(positionIDs: MLXArray, dtype: DType) -> (cos: MLXArray, sin: MLXArray) {
        let inv = invFreq.asType(.float32).reshaped([1, 1, invFreq.dim(0)])
        let pos = positionIDs.asType(.float32).expandedDimensions(axis: -1)   // [B, S, 1]
        let freqs = pos * inv                                                 // [B, S, 64]
        let emb = MLX.concatenated([freqs, freqs], axis: -1)                  // [B, S, 128]
        return (MLX.cos(emb).asType(dtype), MLX.sin(emb).asType(dtype))
    }
}

/// Grouped-query self-attention for Qwen3-4B (32 Q heads, 8 KV heads, QK-RMSNorm, split-half RoPE).
final class Qwen3TextAttention: Module {
    @ModuleInfo(key: "q_proj") var qProj: QuantizedLinear
    @ModuleInfo(key: "k_proj") var kProj: QuantizedLinear
    @ModuleInfo(key: "v_proj") var vProj: QuantizedLinear
    @ModuleInfo(key: "o_proj") var oProj: QuantizedLinear
    @ModuleInfo(key: "q_norm") var qNorm: Qwen3TextRMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: Qwen3TextRMSNorm

    let numHeads: Int
    let numKVHeads: Int
    let headDim: Int
    let numKVGroups: Int
    let scale: Float

    init(
        hiddenSize: Int = Flux2TextEncoderDims.hiddenSize,
        numHeads: Int = Flux2TextEncoderDims.numAttentionHeads,
        numKVHeads: Int = Flux2TextEncoderDims.numKeyValueHeads,
        headDim: Int = Flux2TextEncoderDims.headDim
    ) {
        self.numHeads = numHeads
        self.numKVHeads = numKVHeads
        self.headDim = headDim
        self.numKVGroups = numHeads / numKVHeads
        self.scale = 1.0 / Float(headDim).squareRoot()

        self._qProj.wrappedValue = flux2PreQuantizedLinear(hiddenSize, numHeads * headDim, bias: false)
        self._kProj.wrappedValue = flux2PreQuantizedLinear(hiddenSize, numKVHeads * headDim, bias: false)
        self._vProj.wrappedValue = flux2PreQuantizedLinear(hiddenSize, numKVHeads * headDim, bias: false)
        self._oProj.wrappedValue = flux2PreQuantizedLinear(numHeads * headDim, hiddenSize, bias: false)
        self._qNorm.wrappedValue = Qwen3TextRMSNorm(dimensions: headDim)
        self._kNorm.wrappedValue = Qwen3TextRMSNorm(dimensions: headDim)
        super.init()
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        attentionMask: MLXArray,
        cos: MLXArray,
        sin: MLXArray
    ) -> MLXArray {
        let bsz = hiddenStates.dim(0)
        let seqLen = hiddenStates.dim(1)
        let streamDType = hiddenStates.dtype

        var q = qProj(hiddenStates).reshaped([bsz, seqLen, numHeads, headDim])
        var k = kProj(hiddenStates).reshaped([bsz, seqLen, numKVHeads, headDim])
        var v = vProj(hiddenStates).reshaped([bsz, seqLen, numKVHeads, headDim])

        q = qNorm(q).transposed(0, 2, 1, 3)   // [B, Hq, S, D]
        k = kNorm(k).transposed(0, 2, 1, 3)   // [B, Hkv, S, D]
        v = v.transposed(0, 2, 1, 3)

        let cosE = cos.expandedDimensions(axis: 1)   // [B, 1, S, D]
        let sinE = sin.expandedDimensions(axis: 1)
        q = (q * cosE) + (Self.rotateHalf(q) * sinE)
        k = (k * cosE) + (Self.rotateHalf(k) * sinE)

        // Expand KV heads 8 -> 32 (matches mflux's `_repeat_kv` before float32 SDPA).
        if numKVGroups > 1 {
            k = Self.repeatKV(k, groups: numKVGroups)
            v = Self.repeatKV(v, groups: numKVGroups)
        }

        let attn = MLXFast.scaledDotProductAttention(
            queries: q.asType(.float32),
            keys: k.asType(.float32),
            values: v.asType(.float32),
            scale: scale,
            mask: .array(attentionMask.asType(.float32))
        ).asType(streamDType)

        let merged = attn.transposed(0, 2, 1, 3).reshaped([bsz, seqLen, numHeads * headDim])
        return oProj(merged)
    }

    private static func rotateHalf(_ x: MLXArray) -> MLXArray {
        let half = x.dim(-1) / 2
        let x1 = x[.ellipsis, 0..<half]
        let x2 = x[.ellipsis, half...]
        return MLX.concatenated([-x2, x1], axis: -1)
    }

    private static func repeatKV(_ x: MLXArray, groups: Int) -> MLXArray {
        let b = x.dim(0), h = x.dim(1), s = x.dim(2), d = x.dim(3)
        let expanded = x.expandedDimensions(axis: 2)
        let repeated = MLX.broadcast(expanded, to: [b, h, groups, s, d])
        return repeated.reshaped([b, h * groups, s, d])
    }
}

final class Qwen3TextMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: QuantizedLinear
    @ModuleInfo(key: "up_proj") var upProj: QuantizedLinear
    @ModuleInfo(key: "down_proj") var downProj: QuantizedLinear

    init(
        hiddenSize: Int = Flux2TextEncoderDims.hiddenSize,
        intermediateSize: Int = Flux2TextEncoderDims.intermediateSize
    ) {
        self._gateProj.wrappedValue = flux2PreQuantizedLinear(hiddenSize, intermediateSize, bias: false)
        self._upProj.wrappedValue = flux2PreQuantizedLinear(hiddenSize, intermediateSize, bias: false)
        self._downProj.wrappedValue = flux2PreQuantizedLinear(intermediateSize, hiddenSize, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

final class Qwen3TextDecoderLayer: Module {
    @ModuleInfo(key: "input_layernorm") var inputLayerNorm: Qwen3TextRMSNorm
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3TextAttention
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayerNorm: Qwen3TextRMSNorm
    @ModuleInfo(key: "mlp") var mlp: Qwen3TextMLP

    override init() {
        self._inputLayerNorm.wrappedValue = Qwen3TextRMSNorm(dimensions: Flux2TextEncoderDims.hiddenSize)
        self._selfAttn.wrappedValue = Qwen3TextAttention()
        self._postAttentionLayerNorm.wrappedValue = Qwen3TextRMSNorm(dimensions: Flux2TextEncoderDims.hiddenSize)
        self._mlp.wrappedValue = Qwen3TextMLP()
        super.init()
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        attentionMask: MLXArray,
        cos: MLXArray,
        sin: MLXArray
    ) -> MLXArray {
        let residual1 = hiddenStates
        let attnOut = selfAttn(inputLayerNorm(hiddenStates), attentionMask: attentionMask, cos: cos, sin: sin)
        let h = residual1 + attnOut
        let residual2 = h
        let mlpOut = mlp(postAttentionLayerNorm(h))
        return residual2 + mlpOut
    }
}

/// Qwen3-4B 4-bit text encoder truncated to layers `0..<27` (since FLUX.2-Klein extracts layers `(9, 18, 27)`
/// where index 0 is the embedding output and index `k` is the output of layer `k - 1`).
final class Flux2Qwen3TextEncoder: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Flux2QuantizedEmbedding
    @ModuleInfo(key: "layers") var layers: [Qwen3TextDecoderLayer]
    @ModuleInfo(key: "rotary_emb") var rotaryEmb: Qwen3TextRotaryEmbedding

    init(numActiveLayers: Int = Flux2TextEncoderDims.activeLayerCount) {
        self._embedTokens.wrappedValue = Flux2QuantizedEmbedding(
            embeddingCount: Flux2TextEncoderDims.vocabSize,
            dimensions: Flux2TextEncoderDims.hiddenSize)
        self._layers.wrappedValue = (0..<numActiveLayers).map { _ in Qwen3TextDecoderLayer() }
        self._rotaryEmb.wrappedValue = Qwen3TextRotaryEmbedding()
        super.init()
    }

    /// Runs Qwen3 layers 0..<27 and concatenates hidden states `[9, 18, 27]` into `[B, S, 7680]` (BF16).
    func getPromptEmbeds(
        inputIDs: MLXArray,
        attentionMask: MLXArray
    ) -> (promptEmbeds: MLXArray, textIDs: MLXArray) {
        let bsz = inputIDs.dim(0)
        let seqLen = inputIDs.dim(1)

        var hiddenStates = embedTokens(inputIDs).asType(.bfloat16)

        // Build 4D additive causal + padding mask: 0.0 for valid causal positions, -inf elsewhere.
        let maskDType: DType = .float32
        let validMask = (attentionMask .== Int32(1))
        let zerosPad = MLXArray.zeros(attentionMask.shape, dtype: maskDType)
        let negInfPad = MLXArray.full(attentionMask.shape, values: MLXArray(-Float.infinity, dtype: maskDType))
        let paddingMask = MLX.where(validMask, zerosPad, negInfPad)
            .expandedDimensions(axis: 1)
            .expandedDimensions(axis: 1)   // [B, 1, 1, S]

        let idx = MLXArray(0..<Int32(seqLen))
        let iMat = idx.expandedDimensions(axis: 1)   // [S, 1]
        let jMat = idx.expandedDimensions(axis: 0)   // [1, S]
        let causalMask2D = MLX.where(
            jMat .> iMat,
            MLXArray.full([seqLen, seqLen], values: MLXArray(-Float.infinity, dtype: maskDType)),
            MLXArray.zeros([seqLen, seqLen], dtype: maskDType)
        )
        let causalMask4D = MLX.broadcast(
            causalMask2D.expandedDimensions(axis: 0).expandedDimensions(axis: 0),
            to: [bsz, 1, seqLen, seqLen]
        )
        let attentionMask4D = causalMask4D + paddingMask

        let positionIDs = MLX.broadcast(idx.expandedDimensions(axis: 0), to: [bsz, seqLen])
        let (cos, sin) = rotaryEmb(positionIDs: positionIDs, dtype: hiddenStates.dtype)

        // Index 0 = embedding output; index `k` = output after `layers[k - 1]`.
        var captured: [Int: MLXArray] = [:]
        let targetIndices = Set(Flux2TextEncoderDims.extractedLayerIndices)
        if targetIndices.contains(0) {
            captured[0] = hiddenStates
        }
        for (layerIdx, layer) in layers.enumerated() {
            hiddenStates = layer(hiddenStates, attentionMask: attentionMask4D, cos: cos, sin: sin)
            let stateIndex = layerIdx + 1
            if targetIndices.contains(stateIndex) {
                captured[stateIndex] = hiddenStates
            }
            // Periodically materialize every 9 layers to keep intermediate graph memory low.
            if stateIndex % 9 == 0 {
                eval(hiddenStates)
            }
        }

        let ordered = Flux2TextEncoderDims.extractedLayerIndices.map { captured[$0]! }
        // Stack [B, 3, S, 2560] -> transpose [B, S, 3, 2560] -> reshape [B, S, 7680]
        let stacked = MLX.stacked(ordered, axis: 1)
        let promptEmbeds = stacked.transposed(0, 2, 1, 3)
            .reshaped([bsz, seqLen, ordered.count * Flux2TextEncoderDims.hiddenSize])
            .asType(.bfloat16)

        // Prepare 4D text position IDs `[S, 4]`: `(t=0, h=0, w=0, token_idx)`.
        let zeros1D = MLXArray.zeros([seqLen], dtype: .int32)
        let textIDs = MLX.stacked([zeros1D, zeros1D, zeros1D, idx], axis: 1)

        return (promptEmbeds, textIDs)
    }

    /// Loads Qwen3-4B 4-bit weights from `text_encoder/`, skipping layers 27..35 and final `norm.weight`
    /// (which are unused when extracting layers `(9, 18, 27)`).
    static func load(from directory: URL) throws -> Flux2Qwen3TextEncoder {
        let activeCount = Flux2TextEncoderDims.activeLayerCount
        let weights = try flux2LoadSafetensorsDirectory(at: directory) { key in
            if key == "norm.weight" { return false }
            if key.hasPrefix("layers.") {
                let tail = key.dropFirst("layers.".count)
                if let dot = tail.firstIndex(of: "."), let idx = Int(tail[..<dot]) {
                    return idx < activeCount
                }
            }
            return true
        }
        let encoder = Flux2Qwen3TextEncoder(numActiveLayers: activeCount)
        try flux2ApplyFlatWeights(into: encoder, mapping: weights, component: "text_encoder")
        eval(encoder.parameters())
        return encoder
    }
}
