import Foundation
import MLX
import YapMLXCore

/// Builds the LogSNR-shifted rectified-flow ping-pong schedule (`steps + 1` sigmas from `sigmaMax -> 0`).
func buildPingPongSchedule(
    steps: Int,
    sigmaMax: Float = 1.0,
    useLogSNRShift: Bool = true
) -> MLXArray {
    let t = MLX.linspace(sigmaMax, 0.0, count: steps + 1).asType(.float32)
    guard useLogSNRShift else { return t }
    let anchorLogSNR: Float = -6.2
    let logsnrEnd: Float = 2.0
    let logsnr = MLXArray(logsnrEnd) - t * (MLXArray(logsnrEnd) - MLXArray(anchorLogSNR))
    var warped = MLX.sigmoid(-logsnr)
    let zeros = MLXArray.zeros(warped.shape, dtype: .float32)
    let ones = MLXArray.ones(warped.shape, dtype: .float32)
    warped = MLX.where(t .<= MLXArray(Float(0.0)), zeros, warped)
    warped = MLX.where(t .>= MLXArray(Float(1.0)), ones, warped)
    let head = MLXArray([sigmaMax])
    return MLX.concatenated([head, warped[1...]], axis: 0)
}

/// Rectified-flow ping-pong sampler used by Stable Audio 3's distilled 8-step `rf_denoiser`.
///
/// Per step:
/// - `denoised = x - sigma_curr * v(x, sigma_curr)`
/// - `x_next = (1 - sigma_next) * denoised + sigma_next * noise` (intermediate steps)
/// - `x_final = denoised` (final step)
func sampleFlowPingPong(
    modelFn: (MLXArray, MLXArray) -> MLXArray,
    initial: MLXArray,
    sigmas: MLXArray,
    seed: UInt64,
    checkCancel: (() throws -> Void)? = nil,
    onStep: ((Int, Int) -> Void)? = nil
) throws -> MLXArray {
    var x = initial
    let numSteps = sigmas.dim(0) - 1
    var key = MLXRandom.key(seed)

    for i in 0..<numSteps {
        try checkCancel?()
        let sigCurr = sigmas[i]
        let sigNext = sigmas[i + 1]
        let tTensor = MLXArray.ones([x.dim(0)], dtype: x.dtype) * sigCurr.asType(x.dtype)
        let v = modelFn(x, tTensor)
        let denoised = x - sigCurr.asType(x.dtype) * v

        if i < numSteps - 1 && sigNext.item(Float.self) > 0 {
            let split = MLXRandom.split(key: key)
            key = split.0
            let subKey = split.1
            let noise = MLXRandom.normal(x.shape, dtype: x.dtype, key: subKey)
            let one = MLXArray(Float(1.0)).asType(x.dtype)
            let nextS = sigNext.asType(x.dtype)
            x = (one - nextS) * denoised + nextS * noise
        } else {
            x = denoised
        }
        eval(x)
        onStep?(i + 1, numSteps)
    }
    return x
}

/// Adaptive Projected Guidance (APG) / Classifier-Free Guidance velocity update in FP32.
func guidedFlowVelocity(
    x: MLXArray,
    t: MLXArray,
    condV: MLXArray,
    uncondV: MLXArray,
    cfgScale: Float,
    apg: Float
) -> MLXArray {
    let sigma = t.reshaped([-1, 1, 1]).asType(.float32)
    let x32 = x.asType(.float32)
    let condD = x32 - condV.asType(.float32) * sigma
    let uncondD = x32 - uncondV.asType(.float32) * sigma
    let diff = condD - uncondD

    let cfgDiff: MLXArray
    if apg <= 0.0 {
        cfgDiff = diff
    } else {
        let norm = MLX.sqrt((condD * condD).sum(axes: [-2, -1], keepDims: true))
        let unit = condD / MLX.maximum(norm, MLXArray(Float(1e-8)))
        let parallel = (diff * unit).sum(axes: [-2, -1], keepDims: true) * unit
        let diffOrth = diff - parallel
        if apg >= 1.0 {
            cfgDiff = diffOrth
        } else {
            cfgDiff = MLXArray(apg) * diffOrth + MLXArray(1.0 - apg) * diff
        }
    }

    let cfgD = condD + MLXArray(cfgScale - 1.0) * cfgDiff
    let cfgV = (x32 - cfgD) / sigma
    return cfgV.asType(x.dtype)
}

/// Unpatches decoder output `[B, 512, T*16]` → stereo waveform `[B, 2, T*4096]`.
/// Mirrors einops `rearrange("b (c h) l -> b c (l h)", c=2, h=256)`.
func patchedDecode(
    _ patches: MLXArray,
    patchSize: Int = SA3Audio.patchSize,
    channels: Int = SA3Audio.channels
) -> MLXArray {
    let B = patches.dim(0)
    let CH = patches.dim(1)
    let L = patches.dim(2)
    precondition(CH == channels * patchSize, "Expected \(channels * patchSize) patch channels, got \(CH)")
    return patches
        .reshaped([B, channels, patchSize, L])
        .transposed(0, 1, 3, 2)
        .reshaped([B, channels, L * patchSize])
}
