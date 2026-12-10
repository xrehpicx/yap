import Foundation
import MLX
import YapMLXCore

/// Log-spaced exponential Fourier features in `[minFreq, maxFreq]` projected onto `[cos, sin]`.
/// Shared by `SecondsTotalEmbedder` and DiT-Small's timestep embedding.
@inline(__always)
func expoFourierFeatures(
    _ t: MLXArray,
    dim: Int,
    minFreq: Float = 0.5,
    maxFreq: Float = 10_000.0
) -> MLXArray {
    let half = dim / 2
    let logMin = MLX.log(MLXArray(minFreq))
    let logMax = MLX.log(MLXArray(maxFreq))
    let ramp = MLXArray(0..<half).asType(.float32) / Float(max(half - 1, 1))
    let freqs = MLX.exp(ramp * (logMax - logMin) + logMin) * MLXArray(2.0 * Float.pi)
    let t32 = t.asType(.float32).reshaped([t.size, 1])                  // [B, 1]
    let args = t32 * freqs.reshaped([1, half])                          // [B, half]
    return MLX.concatenated([MLX.cos(args), MLX.sin(args)], axis: -1)   // [B, dim]
}

/// `NumberConditioner({min_val: 0, max_val: 384, fourier_features_type: "expo"})`
/// → 768-d embedding: `ExpoFourierFeatures(256) → Linear(256, 768) + bias`.
final class SecondsTotalEmbedder {
    let weight: MLXArray    // [768, 256] FP32
    let bias: MLXArray      // [768] FP32
    let minVal: Float
    let maxVal: Float
    let fourierDim: Int

    init(
        weight: MLXArray,
        bias: MLXArray,
        minVal: Float = 0.0,
        maxVal: Float = Float(SA3Audio.maxSeconds),
        fourierDim: Int = 256
    ) {
        self.weight = weight.asType(.float32)
        self.bias = bias.asType(.float32)
        self.minVal = minVal
        self.maxVal = maxVal
        self.fourierDim = fourierDim
    }

    func callAsFunction(_ seconds: Double) -> MLXArray {
        // The seconds conditioner was trained on whole seconds; ceil keeps fractional durations in-distribution.
        let wholeSeconds = Float(seconds.rounded(.up))
        let clipped = max(minVal, min(maxVal, wholeSeconds))
        let norm = (clipped - minVal) / (maxVal - minVal)
        let t = MLXArray([norm])
        let ff = expoFourierFeatures(t, dim: fourierDim, minFreq: 0.5, maxFreq: 10_000.0)
        let out = MLX.matmul(ff, weight.transposed()) + bias            // [1, 768]
        return out.expandedDimensions(axis: 1)                          // [1, 1, 768]
    }
}

/// Replaces padded T5Gemma positions (`mask == 0`) with the learned `paddingEmbedding` (`[768]`).
/// `embeds`: `[B, S, 768]`, `mask`: `[B, S]` Int32.
func applyPromptPadding(
    embeds: MLXArray,
    mask: MLXArray,
    paddingEmbedding: MLXArray
) -> MLXArray {
    let m = mask.asType(embeds.dtype).expandedDimensions(axis: -1)      // [B, S, 1]
    let pe = paddingEmbedding.asType(embeds.dtype).reshaped([1, 1, -1]) // [1, 1, 768]
    let one = MLXArray(Float(1.0)).asType(embeds.dtype)
    return embeds * m + pe * (one - m)
}
