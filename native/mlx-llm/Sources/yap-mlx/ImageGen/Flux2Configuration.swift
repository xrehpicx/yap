import Foundation
import MLX
import MLXNN
import YapMLXCore

/// Errors thrown during FLUX.2-Klein-4B-4bit loading, downloading, or generation.
enum Flux2Error: Error, LocalizedError {
    case missingFile(String)
    case missingTensor(String)
    case weightLoadFailed(String)
    case tokenizerLoadFailed(String)
    case downloadFailed(String)
    case pngEncodeFailed(String)
    case nonFiniteLatents(String)
    case invalidRequest(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let path):
            return "FLUX.2-Klein: missing model file \(path)"
        case .missingTensor(let key):
            return "FLUX.2-Klein: missing tensor \(key)"
        case .weightLoadFailed(let detail):
            return "FLUX.2-Klein: failed to load weights: \(detail)"
        case .tokenizerLoadFailed(let detail):
            return "FLUX.2-Klein: failed to load Qwen3 tokenizer: \(detail)"
        case .downloadFailed(let detail):
            return "FLUX.2-Klein: download failed: \(detail)"
        case .pngEncodeFailed(let detail):
            return "FLUX.2-Klein: failed to encode PNG: \(detail)"
        case .nonFiniteLatents(let detail):
            return "FLUX.2-Klein: non-finite values detected: \(detail)"
        case .invalidRequest(let detail):
            return "FLUX.2-Klein: invalid request: \(detail)"
        }
    }
}

/// Constructs an empty pre-quantized `QuantizedLinear` whose packed uint32 weight / BF16 scales / BF16 biases
/// match `mlx-community/FLUX.2-Klein-4B-4bit` (`groupSize: 64, bits: 4, mode: .affine`) without allocating
/// throwaway float weights.
func flux2PreQuantizedLinear(
    _ inputDim: Int,
    _ outputDim: Int,
    bias: Bool = false,
    groupSize: Int = Flux2KleinDims.quantizationGroupSize,
    bits: Int = Flux2KleinDims.quantizationBits
) -> QuantizedLinear {
    precondition(inputDim % groupSize == 0, "inputDim \(inputDim) must be divisible by groupSize \(groupSize)")
    precondition((inputDim * bits) % 32 == 0, "inputDim*bits must pack evenly into uint32")
    let packedCols = (inputDim * bits) / 32
    let numGroups = inputDim / groupSize
    let weight = MLXArray.zeros([outputDim, packedCols], dtype: .uint32)
    let scales = MLXArray.zeros([outputDim, numGroups], dtype: .bfloat16)
    let biases = MLXArray.zeros([outputDim, numGroups], dtype: .bfloat16)
    let linearBias: MLXArray? = bias ? MLXArray.zeros([outputDim], dtype: .bfloat16) : nil
    return QuantizedLinear(
        weight: weight,
        bias: linearBias,
        scales: scales,
        biases: biases,
        groupSize: groupSize,
        bits: bits,
        mode: .affine)
}

/// Pre-quantized 4-bit embedding layer matching `mlx-community/FLUX.2-Klein-4B-4bit`'s `embed_tokens`
/// without allocating a full unquantized float embedding matrix.
final class Flux2QuantizedEmbedding: Module {
    let groupSize: Int
    let bits: Int

    @ParameterInfo(key: "weight") var weight: MLXArray
    @ParameterInfo(key: "scales") var scales: MLXArray
    @ParameterInfo(key: "biases") var biases: MLXArray

    init(
        embeddingCount: Int,
        dimensions: Int,
        groupSize: Int = Flux2TextEncoderDims.quantizationGroupSize,
        bits: Int = Flux2TextEncoderDims.quantizationBits
    ) {
        self.groupSize = groupSize
        self.bits = bits
        let packedCols = (dimensions * bits) / 32
        let numGroups = dimensions / groupSize
        self._weight.wrappedValue = MLXArray.zeros([embeddingCount, packedCols], dtype: .uint32)
        self._scales.wrappedValue = MLXArray.zeros([embeddingCount, numGroups], dtype: .bfloat16)
        self._biases.wrappedValue = MLXArray.zeros([embeddingCount, numGroups], dtype: .bfloat16)
        super.init()
    }

    func callAsFunction(_ indices: MLXArray) -> MLXArray {
        let origShape = indices.shape
        let flat = indices.flattened()
        let out = MLX.dequantized(
            weight[flat],
            scales: scales[flat],
            biases: biases[flat],
            groupSize: groupSize,
            bits: bits,
            mode: .affine)
        return out.reshaped(origShape + [-1])
    }
}

/// Loads all `*.safetensors` shard files in `directory` (sorted by filename), optionally filtering keys
/// so unused layers (e.g. text encoder layers 27..35 or VAE encoder) are immediately discarded.
func flux2LoadSafetensorsDirectory(
    at directory: URL,
    keepKey: ((String) -> Bool)? = nil
) throws -> [String: MLXArray] {
    let fm = FileManager.default
    guard fm.fileExists(atPath: directory.path) else {
        throw Flux2Error.missingFile(directory.path)
    }
    let entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "safetensors" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !entries.isEmpty else {
        throw Flux2Error.missingFile("\(directory.path)/*.safetensors")
    }

    var merged: [String: MLXArray] = [:]
    for url in entries {
        let shard: [String: MLXArray]
        do {
            shard = try MLX.loadArrays(url: url)
        } catch {
            throw Flux2Error.weightLoadFailed("\(url.path): \(error)")
        }
        for (key, value) in shard {
            if let keepKey, !keepKey(key) { continue }
            merged[key] = value
        }
    }
    return merged
}

/// Applies a flat `[String: MLXArray]` mapping onto an MLX `Module` with strict `.all` verification.
func flux2ApplyFlatWeights(into module: Module, mapping: [String: MLXArray], component: String) throws {
    let parameters = ModuleParameters.unflattened(mapping)
    do {
        try module.update(parameters: parameters, verify: .all)
    } catch {
        throw Flux2Error.weightLoadFailed("\(component): \(error)")
    }
}
