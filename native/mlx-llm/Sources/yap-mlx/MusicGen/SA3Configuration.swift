import Foundation
import MLX
import MLXNN
import YapMLXCore

/// Errors thrown during Stable Audio 3 Small-Music loading, downloading, or generation.
enum SA3Error: Error, LocalizedError {
    case missingFile(String)
    case missingTensor(String)
    case weightLoadFailed(String)
    case tokenizerLoadFailed(String)
    case downloadFailed(String)
    case nonFiniteAudio(Int)
    case invalidRequest(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let path):
            return "Stable Audio 3: missing model file \(path)"
        case .missingTensor(let key):
            return "Stable Audio 3: missing tensor \(key)"
        case .weightLoadFailed(let detail):
            return "Stable Audio 3: failed to load weights: \(detail)"
        case .tokenizerLoadFailed(let detail):
            return "Stable Audio 3: failed to load SentencePiece tokenizer: \(detail)"
        case .downloadFailed(let detail):
            return "Stable Audio 3: download failed: \(detail)"
        case .nonFiniteAudio(let count):
            return "Stable Audio 3: decoder produced \(count) non-finite audio sample(s)"
        case .invalidRequest(let detail):
            return "Stable Audio 3: invalid request: \(detail)"
        }
    }
}

/// Constructs an empty pre-quantized `QuantizedLinear` whose packed uint32 weight / scales / biases
/// shapes match an INT4 (`groupSize: 64`) MLX safetensors checkpoint, without allocating or quantizing
/// throwaway float weights.
func sa3PreQuantizedLinear(
    _ inputDim: Int,
    _ outputDim: Int,
    bias: Bool,
    groupSize: Int = DiTSmallDims.quantizationGroupSize,
    bits: Int = DiTSmallDims.quantizationBits
) -> QuantizedLinear {
    precondition(inputDim % groupSize == 0, "inputDim \(inputDim) must be divisible by groupSize \(groupSize)")
    precondition((inputDim * bits) % 32 == 0, "inputDim*bits must pack evenly into uint32")
    let packedCols = (inputDim * bits) / 32
    let numGroups = inputDim / groupSize
    let weight = MLXArray.zeros([outputDim, packedCols], dtype: .uint32)
    let scales = MLXArray.zeros([outputDim, numGroups], dtype: .float16)
    let biases = MLXArray.zeros([outputDim, numGroups], dtype: .float16)
    let linearBias: MLXArray? = bias ? MLXArray.zeros([outputDim], dtype: .float16) : nil
    return QuantizedLinear(
        weight: weight,
        bias: linearBias,
        scales: scales,
        biases: biases,
        groupSize: groupSize,
        bits: bits,
        mode: .affine)
}

/// Loads a `model.safetensors` file into a `[String: MLXArray]` dictionary.
func sa3LoadSafetensors(at url: URL) throws -> [String: MLXArray] {
    guard FileManager.default.fileExists(atPath: url.path) else {
        throw SA3Error.missingFile(url.path)
    }
    do {
        return try MLX.loadArrays(url: url)
    } catch {
        throw SA3Error.weightLoadFailed("\(url.path): \(error)")
    }
}

/// Applies a flat `[String: MLXArray]` weight map onto an MLX `Module` with strict key + shape checks.
func sa3ApplyFlatWeights(into module: Module, mapping: [String: MLXArray], component: String) throws {
    let parameters = ModuleParameters.unflattened(mapping)
    do {
        try module.update(parameters: parameters, verify: .all)
    } catch {
        throw SA3Error.weightLoadFailed("\(component): \(error)")
    }
}
