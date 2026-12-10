import CoreGraphics
import Foundation
import ImageIO
import MLX
import MLXNN
import UniformTypeIdentifiers
import YapMLXCore

// MARK: - FLUX.2 VAE Decoder (NHWC native, BF16 Conv2d + FP32 GroupNorm + 4-bit Mid-Block Attention)

final class Flux2BatchNormStats: Module {
    @ParameterInfo(key: "running_mean") var runningMean: MLXArray
    @ParameterInfo(key: "running_var") var runningVar: MLXArray
    let eps: Float

    init(numFeatures: Int = Flux2VAEDims.bnFeatures, eps: Float = Flux2VAEDims.bnEps) {
        self._runningMean.wrappedValue = MLXArray.zeros([numFeatures], dtype: .bfloat16)
        self._runningVar.wrappedValue = MLXArray.ones([numFeatures], dtype: .bfloat16)
        self.eps = eps
        super.init()
    }
}

final class Flux2ResnetBlock2D: Module {
    @ModuleInfo(key: "norm1") var norm1: GroupNorm
    @ModuleInfo(key: "conv1") var conv1: Conv2d
    @ModuleInfo(key: "norm2") var norm2: GroupNorm
    @ModuleInfo(key: "conv2") var conv2: Conv2d
    @ModuleInfo(key: "conv_shortcut") var convShortcut: Conv2d?

    init(
        inChannels: Int,
        outChannels: Int,
        eps: Float = Flux2VAEDims.normEps,
        groups: Int = Flux2VAEDims.normGroups
    ) {
        self._norm1.wrappedValue = GroupNorm(groupCount: groups, dimensions: inChannels, eps: eps, affine: true, pytorchCompatible: true)
        self._conv1.wrappedValue = Conv2d(inputChannels: inChannels, outputChannels: outChannels, kernelSize: 3, stride: 1, padding: 1)
        self._norm2.wrappedValue = GroupNorm(groupCount: groups, dimensions: outChannels, eps: eps, affine: true, pytorchCompatible: true)
        self._conv2.wrappedValue = Conv2d(inputChannels: outChannels, outputChannels: outChannels, kernelSize: 3, stride: 1, padding: 1)
        if inChannels != outChannels {
            self._convShortcut.wrappedValue = Conv2d(inputChannels: inChannels, outputChannels: outChannels, kernelSize: 1, stride: 1)
        } else {
            self._convShortcut.wrappedValue = nil
        }
        super.init()
    }

    /// Operates directly on NHWC `[B, H, W, C]`.
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var residual = x
        var h = norm1(x.asType(.float32)).asType(.bfloat16)
        h = silu(h)
        h = conv1(h)
        h = norm2(h.asType(.float32)).asType(.bfloat16)
        h = silu(h)
        h = conv2(h)
        if let shortcut = convShortcut {
            residual = shortcut(residual)
        }
        return h + residual
    }
}

final class Flux2VAEAttentionBlock: Module {
    @ModuleInfo(key: "group_norm") var groupNorm: GroupNorm
    @ModuleInfo(key: "to_q") var toQ: QuantizedLinear
    @ModuleInfo(key: "to_k") var toK: QuantizedLinear
    @ModuleInfo(key: "to_v") var toV: QuantizedLinear
    @ModuleInfo(key: "to_out") var toOut: QuantizedLinear

    let scale: Float

    init(channels: Int, groups: Int = Flux2VAEDims.normGroups, eps: Float = Flux2VAEDims.normEps) {
        self.scale = 1.0 / Float(channels).squareRoot()
        self._groupNorm.wrappedValue = GroupNorm(groupCount: groups, dimensions: channels, eps: eps, affine: true, pytorchCompatible: true)
        // Note: VAE mid-block attention linears in mlx-community/FLUX.2-Klein-4B-4bit are 4-bit quantized WITH bias.
        self._toQ.wrappedValue = flux2PreQuantizedLinear(channels, channels, bias: true)
        self._toK.wrappedValue = flux2PreQuantizedLinear(channels, channels, bias: true)
        self._toV.wrappedValue = flux2PreQuantizedLinear(channels, channels, bias: true)
        self._toOut.wrappedValue = flux2PreQuantizedLinear(channels, channels, bias: true)
        super.init()
    }

    /// Operates directly on NHWC `[B, H, W, C]`.
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let b = x.dim(0), h = x.dim(1), w = x.dim(2), c = x.dim(3)
        let normed = groupNorm(x.asType(.float32)).asType(.bfloat16)

        let q = toQ(normed).reshaped([b, h * w, 1, c]).transposed(0, 2, 1, 3)
        let k = toK(normed).reshaped([b, h * w, 1, c]).transposed(0, 2, 1, 3)
        let v = toV(normed).reshaped([b, h * w, 1, c]).transposed(0, 2, 1, 3)

        let attended = MLXFast.scaledDotProductAttention(
            queries: q, keys: k, values: v, scale: scale, mask: nil
        ).transposed(0, 2, 1, 3).reshaped([b, h, w, c])

        return x + toOut(attended)
    }
}

final class Flux2UNetMidBlock2D: Module {
    @ModuleInfo(key: "resnets") var resnets: [Flux2ResnetBlock2D]
    @ModuleInfo(key: "attentions") var attentions: [Flux2VAEAttentionBlock]

    init(channels: Int) {
        self._resnets.wrappedValue = [
            Flux2ResnetBlock2D(inChannels: channels, outChannels: channels),
            Flux2ResnetBlock2D(inChannels: channels, outChannels: channels),
        ]
        self._attentions.wrappedValue = [Flux2VAEAttentionBlock(channels: channels)]
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = resnets[0](x)
        h = attentions[0](h)
        h = resnets[1](h)
        return h
    }
}

final class Flux2Upsample2D: Module {
    @ModuleInfo(key: "conv") var conv: Conv2d

    init(channels: Int) {
        self._conv.wrappedValue = Conv2d(inputChannels: channels, outputChannels: channels, kernelSize: 3, stride: 1, padding: 1)
        super.init()
    }

    /// 2x nearest-neighbor spatial upsampling on NHWC `[B, H, W, C]` followed by 3x3 Conv2d.
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = MLX.repeated(x, count: 2, axis: 1)
        h = MLX.repeated(h, count: 2, axis: 2)
        return conv(h)
    }
}

final class Flux2UpDecoderBlock2D: Module {
    @ModuleInfo(key: "resnets") var resnets: [Flux2ResnetBlock2D]
    @ModuleInfo(key: "upsamplers") var upsamplers: [Flux2Upsample2D]

    init(inChannels: Int, outChannels: Int, numLayers: Int = Flux2VAEDims.layersPerUpBlock, addUpsample: Bool) {
        self._resnets.wrappedValue = (0..<numLayers).map { i in
            Flux2ResnetBlock2D(inChannels: i == 0 ? inChannels : outChannels, outChannels: outChannels)
        }
        self._upsamplers.wrappedValue = addUpsample ? [Flux2Upsample2D(channels: outChannels)] : []
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = x
        for resnet in resnets {
            h = resnet(h)
        }
        for upsampler in upsamplers {
            h = upsampler(h)
        }
        return h
    }
}

final class Flux2Decoder: Module {
    @ModuleInfo(key: "conv_in") var convIn: Conv2d
    @ModuleInfo(key: "mid_block") var midBlock: Flux2UNetMidBlock2D
    @ModuleInfo(key: "up_blocks") var upBlocks: [Flux2UpDecoderBlock2D]
    @ModuleInfo(key: "conv_norm_out") var convNormOut: GroupNorm
    @ModuleInfo(key: "conv_out") var convOut: Conv2d

    init(
        inChannels: Int = Flux2VAEDims.latentChannels,
        outChannels: Int = 3,
        blockOutChannels: [Int] = Flux2VAEDims.blockOutChannels
    ) {
        self._convIn.wrappedValue = Conv2d(inputChannels: inChannels, outputChannels: blockOutChannels.last!, kernelSize: 3, stride: 1, padding: 1)
        self._midBlock.wrappedValue = Flux2UNetMidBlock2D(channels: blockOutChannels.last!)

        let reversed = Array(blockOutChannels.reversed())
        var blocks: [Flux2UpDecoderBlock2D] = []
        for (i, outCh) in reversed.enumerated() {
            let prevCh = i == 0 ? outCh : reversed[i - 1]
            let isFinal = i == reversed.count - 1
            blocks.append(Flux2UpDecoderBlock2D(inChannels: prevCh, outChannels: outCh, addUpsample: !isFinal))
        }
        self._upBlocks.wrappedValue = blocks
        self._convNormOut.wrappedValue = GroupNorm(
            groupCount: Flux2VAEDims.normGroups,
            dimensions: blockOutChannels[0],
            eps: Flux2VAEDims.normEps,
            affine: true,
            pytorchCompatible: true)
        self._convOut.wrappedValue = Conv2d(inputChannels: blockOutChannels[0], outputChannels: outChannels, kernelSize: 3, stride: 1, padding: 1)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = convIn(x)
        h = midBlock(h)
        for block in upBlocks {
            h = block(h)
            // Materialize between up-blocks so peak intermediate activation memory stays minimal.
            eval(h)
        }
        h = convNormOut(h.asType(.float32)).asType(.bfloat16)
        h = silu(h)
        return convOut(h)
    }
}

/// FLUX.2 VAE decoder-only wrapper (skips `encoder.*` and `quant_conv.*` weights for lower RAM).
final class Flux2VAEDecoderOnly: Module {
    @ModuleInfo(key: "bn") var bn: Flux2BatchNormStats
    @ModuleInfo(key: "post_quant_conv") var postQuantConv: Conv2d
    @ModuleInfo(key: "decoder") var decoder: Flux2Decoder

    override init() {
        self._bn.wrappedValue = Flux2BatchNormStats()
        self._postQuantConv.wrappedValue = Conv2d(
            inputChannels: Flux2VAEDims.latentChannels,
            outputChannels: Flux2VAEDims.latentChannels,
            kernelSize: 1,
            stride: 1,
            padding: 0)
        self._decoder.wrappedValue = Flux2Decoder()
        super.init()
    }

    /// Decodes packed transformer latents `[B, H_p * W_p, 128]` into RGB `[B, H, W, 3]` in `[-1, 1]`.
    func decodePackedLatents(
        _ packedSequence: MLXArray,
        latentHeight: Int,
        latentWidth: Int
    ) -> MLXArray {
        let b = packedSequence.dim(0)
        let c = packedSequence.dim(2)   // 128

        // [B, H_p * W_p, 128] -> [B, 128, H_p, W_p]
        let packedNCHW = packedSequence
            .reshaped([b, latentHeight, latentWidth, c])
            .transposed(0, 3, 1, 2)

        // Reverse BatchNorm in 2x2-patchified space
        let bnMean = bn.runningMean.reshaped([1, c, 1, 1])
        let bnStd = MLX.sqrt(bn.runningVar.reshaped([1, c, 1, 1]) + bn.eps)
        let denorm = packedNCHW * bnStd + bnMean

        // Unpatchify: [B, 128, H_p, W_p] -> [B, 32, 2, 2, H_p, W_p] -> [B, 32, H_p*2, W_p*2]
        let unpatchNCHW = denorm
            .reshaped([b, c / 4, 2, 2, latentHeight, latentWidth])
            .transposed(0, 1, 4, 2, 5, 3)
            .reshaped([b, c / 4, latentHeight * 2, latentWidth * 2])

        // Convert once to NHWC for all Conv2d/GroupNorm decoder layers.
        let nhwc = unpatchNCHW.transposed(0, 2, 3, 1).asType(.bfloat16)
        let postQuant = postQuantConv(nhwc)
        return decoder(postQuant)
    }

    static func load(from directory: URL) throws -> Flux2VAEDecoderOnly {
        let weights = try flux2LoadSafetensorsDirectory(at: directory) { key in
            // Skip encoder and quant_conv (txt2img only needs bn + post_quant_conv + decoder).
            !key.hasPrefix("encoder.") && !key.hasPrefix("quant_conv.")
        }
        let vae = Flux2VAEDecoderOnly()
        try flux2ApplyFlatWeights(into: vae, mapping: weights, component: "vae")
        eval(vae.parameters())
        return vae
    }
}

// MARK: - PNG Encoder (CoreGraphics sRGB 8-bit)

enum Flux2PNGEncoder {
    /// Converts VAE decoder NHWC output `[1, H, W, 3]` in `[-1, 1]` to PNG bytes.
    static func encodeRGBPNG(decodedNHWC: MLXArray) throws -> Data {
        let h = decodedNHWC.dim(1)
        let w = decodedNHWC.dim(2)

        let normalized = MLX.clip(decodedNHWC[0].asType(.float32) * 0.5 + 0.5, min: 0.0, max: 1.0)
        let uint8RGB = MLX.clip(MLX.round(normalized * 255.0), min: 0.0, max: 255.0).asType(.uint8)
        eval(uint8RGB)

        let rgbBytes: [UInt8] = uint8RGB.asArray(UInt8.self)
        guard rgbBytes.count == w * h * 3 else {
            throw Flux2Error.pngEncodeFailed("expected \(w * h * 3) RGB bytes, got \(rgbBytes.count)")
        }

        // Convert tightly packed RGB to RGBA for CGImage (kCGImageAlphaNoneSkipLast).
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[i * 4 + 0] = rgbBytes[i * 3 + 0]
            rgba[i * 4 + 1] = rgbBytes[i * 3 + 1]
            rgba[i * 4 + 2] = rgbBytes[i * 3 + 2]
        }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw Flux2Error.pngEncodeFailed("could not create sRGB color space")
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                width: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              )
        else {
            throw Flux2Error.pngEncodeFailed("failed to create CGImage (\(w)x\(h))")
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw Flux2Error.pngEncodeFailed("failed to create PNG destination")
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw Flux2Error.pngEncodeFailed("CGImageDestinationFinalize failed")
        }
        return mutableData as Data
    }
}
