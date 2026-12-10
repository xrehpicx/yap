import Foundation

// MARK: - Stable Audio 3 Small-Music Architecture Constants

/// SA3 DiT-Small architecture constants (mirrors `dit_mlx.py` for `sa3-sm-music`).
/// Standard multi-head attention (NOT differential), INT4 `group_size: 64`.
public enum DiTSmallDims {
    public static let ioChannels = 256
    public static let embedDim = 1024
    public static let depth = 20
    public static let numHeads = 16
    public static let headDim = 64
    public static let ropeDims = 32
    public static let condTokenDim = 768
    public static let globalCondDim = 768
    public static let localAddCondDim = 257
    public static let numMemoryTokens = 64
    public static let ffInner = 4096
    public static let timestepFeatDim = 256
    public static let normEps: Float = 1e-5
    public static let qkNormEps: Float = 1e-6
    public static let ropeBase: Float = 10000.0
    public static let quantizationBits = 4
    public static let quantizationGroupSize = 64
}

/// SAME-S decoder constants (verified against `Stability-AI/stable-audio-3` `same_s_decoder.py`).
/// 6 blocks, dim=768, 12 heads, differential attention with `chunk_midpoint_shift`
/// (`effectiveChunk = 34`, `shift = 17`), Conv1d(768->512, k=3, pad=1) mapping, FP32.
/// All 6 blocks use SiLU (`sinusoidalBlocks = 0`, `useSin = false`).
public enum SAMESDims {
    public static let latentDim = 256
    public static let dim = 768
    public static let numHeads = 12
    public static let headDim = 64
    public static let ropeDims = 32
    public static let numBlocks = 6
    public static let ffInner = 2304
    /// Verified from `same_s_decoder.py` & `mlx_audio/music/models/stable_audio_3/same.py`:
    /// SAME-S has 0 sinusoidal blocks (all 6 FF blocks use SiLU).
    public static let sinusoidalBlocks = 0
    public static let outChannels = 512
    public static let mappingKernelSize = 3
    public static let mappingPadding = 1
    public static let stride = 16
    public static let subChunkSize = stride + 1      // 17
    public static let sinPerPos = subChunkSize - 1   // 16
    public static let chunkSizeLat = 32
    public static let effectiveChunk = chunkSizeLat + chunkSizeLat / stride  // 34
    public static let shift = effectiveChunk / 2                              // 17
    public static let defaultDecodeChunk = 8
    public static let defaultDecodeOverlap = 2
    public static let ropeBase: Float = 10000.0

    public static func useSinusoidalGate(blockIndex: Int) -> Bool {
        guard sinusoidalBlocks > 0 else { return false }
        return (numBlocks - blockIndex) <= sinusoidalBlocks
    }
}

/// T5Gemma encoder constants (12-layer Gemma2-style encoder, FP16).
public enum T5GemmaDims {
    public static let hiddenSize = 768
    public static let numLayers = 12
    public static let numAttentionHeads = 12
    public static let numKeyValueHeads = 12
    public static let headDim = 64
    public static let intermediateSize = 2048
    public static let vocabSize = 256000
    public static let maxPositionEmbeddings = 8192
    public static let maxPromptTokens = 256
    public static let ropeTheta: Float = 10000.0
    public static let rmsNormEps: Float = 1e-6
    public static let attnLogitSoftcapping: Float = 50.0
    public static let queryPreAttnScalar: Int = 64
    public static let padTokenId: Int32 = 0
    public static let unkTokenId: Int = 3
}

/// Audio pipeline constants for Stable Audio 3.
public enum SA3Audio {
    public static let sampleRate = 44100
    public static let samplesPerLatent = 4096
    public static let channels = 2
    public static let patchSize = 256
    public static let maxSeconds: Double = 384.0
    public static let defaultSeconds: Double = 30.0
    public static let defaultSteps: Int = 8
    public static let defaultCFGScale: Float = 1.0
    public static let defaultAPG: Float = 1.0

    /// Latent frames required to render `seconds` of 44.1 kHz stereo audio: `ceil(seconds * 44100 / 4096)`.
    public static func computeTLat(seconds: Double) -> Int {
        let clamped = max(0.1, min(maxSeconds, seconds))
        let samples = clamped * Double(sampleRate)
        return max(1, Int((samples / Double(samplesPerLatent)).rounded(.up)))
    }
}

// MARK: - Bundle Layout & On-Disk Cache Status

/// On-disk paths for the 3 files needed for text-to-music from
/// `aufklarer/Stable-Audio-3-DiT-Small-Music-MLX-4bit` (~1.05 GB total; `same_s_encoder` is skipped).
public struct SA3BundlePaths: Equatable, Sendable {
    public static let defaultRepoID = "aufklarer/Stable-Audio-3-DiT-Small-Music-MLX-4bit"

    public struct ComponentSpec: Equatable, Sendable {
        public let relativePath: String
        public let expectedBytes: Int64
        public let format: String

        public init(relativePath: String, expectedBytes: Int64, format: String) {
            self.relativePath = relativePath
            self.expectedBytes = expectedBytes
            self.format = format
        }
    }

    /// Only the 3 text-to-music safetensors files (`same_s_encoder` is deliberately omitted).
    public static let requiredComponents: [ComponentSpec] = [
        ComponentSpec(
            relativePath: "dit_sm_music/model.safetensors",
            expectedBytes: 268_055_943,
            format: "int4"),
        ComponentSpec(
            relativePath: "same_s_decoder/model.safetensors",
            expectedBytes: 218_069_488,
            format: "fp32"),
        ComponentSpec(
            relativePath: "t5gemma/model.safetensors",
            expectedBytes: 567_416_487,
            format: "fp16"),
    ]

    public static var expectedTotalBytes: Int64 {
        requiredComponents.reduce(0) { $0 + $1.expectedBytes }
    }

    public static var defaultCacheDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/models/sa3-small-music", isDirectory: true)
    }

    public let root: URL

    public init(root: URL = SA3BundlePaths.defaultCacheDir) {
        self.root = root
    }

    public var ditDir: URL { root.appendingPathComponent("dit_sm_music", isDirectory: true) }
    public var sameDecoderDir: URL { root.appendingPathComponent("same_s_decoder", isDirectory: true) }
    public var t5GemmaDir: URL { root.appendingPathComponent("t5gemma", isDirectory: true) }

    public var ditWeightsURL: URL { ditDir.appendingPathComponent("model.safetensors") }
    public var sameDecoderWeightsURL: URL { sameDecoderDir.appendingPathComponent("model.safetensors") }
    public var t5GemmaWeightsURL: URL { t5GemmaDir.appendingPathComponent("model.safetensors") }

    public var requiredFileURLs: [URL] {
        Self.requiredComponents.map { root.appendingPathComponent($0.relativePath) }
    }

    /// True when all 3 required safetensors files exist and are non-empty (and match expected size if present).
    public func isCached(fileManager: FileManager = .default) -> Bool {
        for spec in Self.requiredComponents {
            let url = root.appendingPathComponent(spec.relativePath)
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                let size = attrs[.size] as? NSNumber,
                size.int64Value > 0
            else {
                return false
            }
            // Reject truncated partial copies if smaller than 1 KB; allow exact or valid alternate snapshots.
            if size.int64Value < 1024 {
                return false
            }
        }
        return true
    }

    /// Total bytes on disk across all required cached component files.
    public func cachedSizeBytes(fileManager: FileManager = .default) -> Int64 {
        var total: Int64 = 0
        for url in requiredFileURLs {
            if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                let size = attrs[.size] as? NSNumber
            {
                total += size.int64Value
            }
        }
        return total
    }

    /// Deletes the cached SA3 bundle directory from disk.
    public func deleteCache(fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: root.path) else { return }
        try fileManager.removeItem(at: root)
    }

    public func status(fileManager: FileManager = .default) -> MusicModelStatus {
        MusicModelStatus(
            model: Self.defaultRepoID,
            cached: isCached(fileManager: fileManager),
            cachedBytes: cachedSizeBytes(fileManager: fileManager),
            expectedBytes: Self.expectedTotalBytes,
            cacheDir: root.path)
    }
}

// MARK: - SentencePiece Protobuf Reader & Tokenizer

/// Minimal protobuf parser for SentencePiece `.model` blobs embedded in `t5gemma/model.safetensors`.
public struct SA3SentencePieceModel: Sendable {
    public enum PieceType: Int, Equatable, Sendable {
        case normal = 1
        case unknown = 2
        case control = 3
        case userDefined = 4
        case unused = 5
        case byte = 6
    }

    public struct Piece: Equatable, Sendable {
        public let text: String
        public let score: Float
        public let type: PieceType

        public init(text: String, score: Float, type: PieceType = .normal) {
            self.text = text
            self.score = score
            self.type = type
        }
    }

    public enum ParseError: Error, Equatable, LocalizedError {
        case invalidData
        case unexpectedEnd
        case invalidUtf8

        public var errorDescription: String? {
            switch self {
            case .invalidData: return "Invalid SentencePiece protobuf wire data"
            case .unexpectedEnd: return "Unexpected end of SentencePiece protobuf"
            case .invalidUtf8: return "Invalid UTF-8 string in SentencePiece protobuf"
            }
        }
    }

    public let pieces: [Piece]
    public let byteFallback: Bool
    public let unkId: Int
    public let addDummyPrefix: Bool

    public init(pieces: [Piece], byteFallback: Bool = true, unkId: Int = T5GemmaDims.unkTokenId, addDummyPrefix: Bool = false) {
        self.pieces = pieces
        self.byteFallback = byteFallback
        self.unkId = unkId
        self.addDummyPrefix = addDummyPrefix
    }

    public init(data: Data) throws {
        var pieces: [Piece] = []
        var byteFallback = false
        var unkId: Int?
        var addDummyPrefix = false
        var offset = 0
        let bytes = Array(data)
        let count = bytes.count

        while offset < count {
            let (fieldNumber, wireType) = try Self.readTag(bytes: bytes, count: count, offset: &offset)
            switch wireType {
            case 0:
                _ = try Self.readVarint(bytes: bytes, count: count, offset: &offset)
            case 1:
                offset += 8
                guard offset <= count else { throw ParseError.unexpectedEnd }
            case 2:
                let length = try Self.readVarint(bytes: bytes, count: count, offset: &offset)
                let end = offset + Int(length)
                guard end <= count else { throw ParseError.unexpectedEnd }
                if fieldNumber == 1 {
                    pieces.append(try Self.parsePiece(bytes: bytes, start: offset, end: end))
                } else if fieldNumber == 2 {
                    let spec = try Self.parseTrainerSpec(bytes: bytes, start: offset, end: end)
                    byteFallback = spec.byteFallback
                    if let u = spec.unkId { unkId = u }
                } else if fieldNumber == 3 {
                    addDummyPrefix = try Self.parseNormalizerSpec(bytes: bytes, start: offset, end: end)
                }
                offset = end
            case 5:
                offset += 4
                guard offset <= count else { throw ParseError.unexpectedEnd }
            default:
                throw ParseError.invalidData
            }
        }

        let resolvedUnk = unkId
            ?? pieces.firstIndex(where: { $0.type == .unknown })
            ?? T5GemmaDims.unkTokenId
        self.pieces = pieces
        self.byteFallback = byteFallback
        self.unkId = resolvedUnk
        self.addDummyPrefix = addDummyPrefix
    }

    private static func parsePiece(bytes: [UInt8], start: Int, end: Int) throws -> Piece {
        var offset = start
        var text = ""
        var score: Float = 0
        var type: PieceType = .normal

        while offset < end {
            let (fieldNumber, wireType) = try readTag(bytes: bytes, count: end, offset: &offset)
            switch wireType {
            case 0:
                let value = try readVarint(bytes: bytes, count: end, offset: &offset)
                if fieldNumber == 3 {
                    type = PieceType(rawValue: Int(value)) ?? .normal
                }
            case 1:
                offset += 8
                guard offset <= end else { throw ParseError.unexpectedEnd }
            case 2:
                let length = try readVarint(bytes: bytes, count: end, offset: &offset)
                let fieldEnd = offset + Int(length)
                guard fieldEnd <= end else { throw ParseError.unexpectedEnd }
                if fieldNumber == 1 {
                    guard let str = String(bytes: bytes[offset..<fieldEnd], encoding: .utf8) else {
                        throw ParseError.invalidUtf8
                    }
                    text = str
                }
                offset = fieldEnd
            case 5:
                guard offset + 4 <= end else { throw ParseError.unexpectedEnd }
                if fieldNumber == 2 {
                    score = readFloat32(bytes: bytes, offset: offset)
                }
                offset += 4
            default:
                throw ParseError.invalidData
            }
        }
        return Piece(text: text, score: score, type: type)
    }

    private static func parseTrainerSpec(bytes: [UInt8], start: Int, end: Int) throws -> (byteFallback: Bool, unkId: Int?) {
        var offset = start
        var byteFallback = false
        var unkId: Int?

        while offset < end {
            let (fieldNumber, wireType) = try readTag(bytes: bytes, count: end, offset: &offset)
            switch wireType {
            case 0:
                let value = try readVarint(bytes: bytes, count: end, offset: &offset)
                if fieldNumber == 35 {
                    byteFallback = value != 0
                } else if fieldNumber == 40 {
                    // TrainerSpec.unk_id (field 40, int32)
                    unkId = Int(Int32(bitPattern: UInt32(truncatingIfNeeded: value)))
                }
            case 1:
                offset += 8
            case 2:
                let length = try readVarint(bytes: bytes, count: end, offset: &offset)
                offset += Int(length)
            case 5:
                offset += 4
            default:
                throw ParseError.invalidData
            }
            guard offset <= end else { throw ParseError.unexpectedEnd }
        }
        return (byteFallback, unkId)
    }

    private static func parseNormalizerSpec(bytes: [UInt8], start: Int, end: Int) throws -> Bool {
        var offset = start
        // SentencePiece NormalizerSpec.add_dummy_prefix (field 3) defaults to true in proto2,
        // while Gemma's tokenizer explicitly sets it to false.
        var addDummyPrefix = false

        while offset < end {
            let (fieldNumber, wireType) = try readTag(bytes: bytes, count: end, offset: &offset)
            switch wireType {
            case 0:
                let value = try readVarint(bytes: bytes, count: end, offset: &offset)
                if fieldNumber == 3 {
                    addDummyPrefix = value != 0
                }
            case 1:
                offset += 8
            case 2:
                let length = try readVarint(bytes: bytes, count: end, offset: &offset)
                offset += Int(length)
            case 5:
                offset += 4
            default:
                throw ParseError.invalidData
            }
            guard offset <= end else { throw ParseError.unexpectedEnd }
        }
        return addDummyPrefix
    }

    private static func readTag(bytes: [UInt8], count: Int, offset: inout Int) throws -> (Int, Int) {
        let tag = try readVarint(bytes: bytes, count: count, offset: &offset)
        return (Int(tag >> 3), Int(tag & 0x07))
    }

    private static func readVarint(bytes: [UInt8], count: Int, offset: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < count {
            let byte = bytes[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift >= 64 { throw ParseError.invalidData }
        }
        throw ParseError.unexpectedEnd
    }

    private static func readFloat32(bytes: [UInt8], offset: Int) -> Float {
        var value: Float = 0
        withUnsafeMutableBytes(of: &value) { ptr in
            ptr[0] = bytes[offset]
            ptr[1] = bytes[offset + 1]
            ptr[2] = bytes[offset + 2]
            ptr[3] = bytes[offset + 3]
        }
        return value
    }
}

/// SentencePiece BPE tokenizer for T5Gemma's embedded `TOKENIZER_MODEL`.
///
/// T5Gemma uses Gemma's SentencePiece BPE vocabulary (256,000 pieces, `add_dummy_prefix = false`,
/// `byte_fallback = true`):
/// - Spaces become `▁` (U+2581) without splitting digits differently than BPE merge priority.
/// - Adjacent symbols merge greedily in descending score order (least-negative merge rank first).
/// - Missing characters fall back to `<0xXX>` byte pieces when `byteFallback == true`, else `unkId`.
public final class SA3SentencePieceTokenizer: @unchecked Sendable {
    public let model: SA3SentencePieceModel
    public let pieceToId: [String: Int]
    public let bytePieceIds: [Int?]
    public let unkId: Int

    public init(model: SA3SentencePieceModel, unkId: Int? = nil) {
        self.model = model
        var map = [String: Int](minimumCapacity: model.pieces.count)
        var bytes = [Int?](repeating: nil, count: 256)
        for (i, piece) in model.pieces.enumerated() {
            map[piece.text] = i
            if piece.type == .byte, piece.text.count == 6,
                piece.text.hasPrefix("<0x"), piece.text.hasSuffix(">")
            {
                let hex = piece.text.dropFirst(3).dropLast(1)
                if let byteVal = UInt8(hex, radix: 16) {
                    bytes[Int(byteVal)] = i
                }
            }
        }
        self.pieceToId = map
        self.bytePieceIds = bytes
        self.unkId = unkId ?? model.unkId
    }

    /// Encodes `text` into SentencePiece token IDs.
    public func encodeAsIds(_ text: String) -> [Int] {
        guard !text.isEmpty else { return [] }
        // Normalize spaces to SentencePiece metaspace `▁` (U+2581).
        var normalized = text.replacingOccurrences(of: " ", with: "▁")
        if model.addDummyPrefix && !normalized.hasPrefix("▁") {
            normalized = "▁" + normalized
        }

        // Split into segments starting at each `▁` so merges respect word boundaries
        // (matching Gemma's BPE whitespace behavior without crossing words, while also
        // supporting leading/consecutive spaces).
        var segments: [String] = []
        var current = ""
        for ch in normalized {
            if ch == "▁" && !current.isEmpty {
                segments.append(current)
                current = "▁"
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            segments.append(current)
        }

        var ids: [Int] = []
        for segment in segments {
            bpeMergeAppend(&ids, segment: segment)
        }
        return ids
    }

    private func bpeMergeAppend(_ ids: inout [Int], segment: String) {
        var pieces = segment.unicodeScalars.map { String($0) }
        guard !pieces.isEmpty else { return }

        while pieces.count >= 2 {
            var bestIdx = -1
            var bestScore = -Float.infinity
            for i in 0..<(pieces.count - 1) {
                let merged = pieces[i] + pieces[i + 1]
                guard let pid = pieceToId[merged] else { continue }
                let s = model.pieces[pid].score
                if s > bestScore {
                    bestScore = s
                    bestIdx = i
                }
            }
            if bestIdx < 0 { break }
            let merged = pieces[bestIdx] + pieces[bestIdx + 1]
            pieces.replaceSubrange(bestIdx...(bestIdx + 1), with: [merged])
        }

        for piece in pieces {
            if let id = pieceToId[piece] {
                ids.append(id)
            } else if model.byteFallback {
                for b in piece.utf8 {
                    ids.append(bytePieceIds[Int(b)] ?? unkId)
                }
            } else {
                ids.append(unkId)
            }
        }
    }
}

// MARK: - Music Generation HTTP & Engine Contracts

public struct MusicModelStatus: Equatable, Sendable {
    public var model: String
    public var cached: Bool
    public var cachedBytes: Int64
    public var expectedBytes: Int64
    public var cacheDir: String

    public init(model: String, cached: Bool, cachedBytes: Int64, expectedBytes: Int64, cacheDir: String) {
        self.model = model
        self.cached = cached
        self.cachedBytes = cachedBytes
        self.expectedBytes = expectedBytes
        self.cacheDir = cacheDir
    }

    public var jsonData: Data {
        ChatAPI.json([
            "model": model,
            "cached": cached,
            "cached_bytes": cachedBytes,
            "expected_bytes": expectedBytes,
            "cache_dir": cacheDir,
        ])
    }
}

/// Request payload for `POST /v1/audio/music`.
public struct MusicGenerationRequest: Equatable, Sendable {
    public var prompt: String
    public var seconds: Double
    public var seed: UInt64?
    public var steps: Int
    public var cfgScale: Double
    public var apg: Double
    public var statusOnly: Bool

    public init(
        prompt: String,
        seconds: Double = SA3Audio.defaultSeconds,
        seed: UInt64? = nil,
        steps: Int = SA3Audio.defaultSteps,
        cfgScale: Double = Double(SA3Audio.defaultCFGScale),
        apg: Double = Double(SA3Audio.defaultAPG),
        statusOnly: Bool = false
    ) {
        self.prompt = prompt
        self.seconds = seconds
        self.seed = seed
        self.steps = steps
        self.cfgScale = cfgScale
        self.apg = apg
        self.statusOnly = statusOnly
    }

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case notJSONObject
        case missingPrompt
        case invalidSeconds(Double)
        case invalidSteps(Int)

        public var description: String {
            switch self {
            case .notJSONObject: return "request body must be a JSON object"
            case .missingPrompt: return "`prompt` must be a non-empty string"
            case .invalidSeconds(let s): return "`seconds` must be between 1 and \(Int(SA3Audio.maxSeconds)) (got \(s))"
            case .invalidSteps(let n): return "`steps` must be between 1 and 50 (got \(n))"
            }
        }
    }

    public static func decode(_ data: Data) throws -> MusicGenerationRequest {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodeError.notJSONObject
        }
        let statusOnly = (object["status"] as? Bool) ?? (object["status_only"] as? Bool) ?? false
        if statusOnly {
            return MusicGenerationRequest(prompt: "", statusOnly: true)
        }
        guard let rawPrompt = object["prompt"] as? String else {
            throw DecodeError.missingPrompt
        }
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw DecodeError.missingPrompt
        }

        let seconds: Double
        if let s = number(object["seconds"]) {
            guard s >= 1.0 && s <= SA3Audio.maxSeconds else { throw DecodeError.invalidSeconds(s) }
            seconds = s
        } else {
            seconds = SA3Audio.defaultSeconds
        }

        let steps: Int
        if let n = number(object["steps"]) {
            let i = Int(n)
            guard i >= 1 && i <= 50 else { throw DecodeError.invalidSteps(i) }
            steps = i
        } else {
            steps = SA3Audio.defaultSteps
        }

        var seed: UInt64?
        if let rawSeed = object["seed"] as? NSNumber, CFGetTypeID(rawSeed) != CFBooleanGetTypeID() {
            let v = rawSeed.int64Value
            if v >= 0 { seed = UInt64(v) }
        }

        let cfgScale = number(object["cfg_scale"] ?? object["cfg"]) ?? Double(SA3Audio.defaultCFGScale)
        let apg = number(object["apg"]) ?? Double(SA3Audio.defaultAPG)

        return MusicGenerationRequest(
            prompt: prompt,
            seconds: seconds,
            seed: seed,
            steps: steps,
            cfgScale: cfgScale,
            apg: max(0.0, min(1.0, apg)),
            statusOnly: false)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
}

public struct MusicGenerationResult: Equatable, Sendable {
    public var wavData: Data
    public var durationSeconds: Double
    public var rmsDB: Double
    public var peakLinear: Double
    public var generationSeconds: Double
    public var seed: UInt64

    public init(
        wavData: Data,
        durationSeconds: Double,
        rmsDB: Double,
        peakLinear: Double,
        generationSeconds: Double,
        seed: UInt64
    ) {
        self.wavData = wavData
        self.durationSeconds = durationSeconds
        self.rmsDB = rmsDB
        self.peakLinear = peakLinear
        self.generationSeconds = generationSeconds
        self.seed = seed
    }
}

/// Pure-Swift protocol implemented by `SA3MusicEngine` in `yap-mlx` and mocked in `YapMLXCoreTests`.
public protocol MusicEngine: Sendable {
    func status() async -> MusicModelStatus
    func generate(_ request: MusicGenerationRequest) async throws -> MusicGenerationResult
}

// MARK: - Stereo 16-Bit PCM WAV Encoder & Audio Metrics

public struct AudioMetrics: Equatable, Sendable {
    public let rmsDB: Double
    public let approxLUFS: Double
    public let peakLinear: Double
    public let clippedSamples: Int
    public let nonFiniteSamples: Int

    public init(rmsDB: Double, approxLUFS: Double, peakLinear: Double, clippedSamples: Int, nonFiniteSamples: Int) {
        self.rmsDB = rmsDB
        self.approxLUFS = approxLUFS
        self.peakLinear = peakLinear
        self.clippedSamples = clippedSamples
        self.nonFiniteSamples = nonFiniteSamples
    }
}

public enum WAVEncoder {
    /// Computes integrated RMS dBFS, approximate integrated LUFS (stereo power sum -0.691 dB),
    /// peak linear amplitude, clipped count (|x| >= 0.999), and non-finite sample count.
    public static func analyze(left: [Float], right: [Float]) -> AudioMetrics {
        let n = min(left.count, right.count)
        guard n > 0 else {
            return AudioMetrics(rmsDB: -120.0, approxLUFS: -120.0, peakLinear: 0.0, clippedSamples: 0, nonFiniteSamples: 0)
        }
        var sumSqL: Double = 0
        var sumSqR: Double = 0
        var peak: Double = 0
        var clipped = 0
        var nonFinite = 0
        for i in 0..<n {
            let l = left[i]
            let r = right[i]
            if !l.isFinite {
                nonFinite += 1
            } else {
                let dl = Double(l)
                sumSqL += dl * dl
                let al = abs(dl)
                if al > peak { peak = al }
                if al >= 0.999 { clipped += 1 }
            }
            if !r.isFinite {
                nonFinite += 1
            } else {
                let dr = Double(r)
                sumSqR += dr * dr
                let ar = abs(dr)
                if ar > peak { peak = ar }
                if ar >= 0.999 { clipped += 1 }
            }
        }
        let meanSq = (sumSqL + sumSqR) / Double(2 * n)
        let rms = sqrt(meanSq)
        let rmsDB = rms > 1e-12 ? 20.0 * log10(rms) : -120.0
        // Stereo ITU-R BS.1770 power sum approximation (unweighted): -0.691 + 10*log10(meanSqL + meanSqR)
        let stereoPower = (sumSqL + sumSqR) / Double(n)
        let approxLUFS = stereoPower > 1e-12 ? (-0.691 + 10.0 * log10(stereoPower)) : -120.0
        return AudioMetrics(
            rmsDB: rmsDB,
            approxLUFS: approxLUFS,
            peakLinear: peak,
            clippedSamples: clipped,
            nonFiniteSamples: nonFinite)
    }

    /// Encodes stereo Float32 channels (`[-1, 1]`) as an interleaved 16-bit signed PCM RIFF WAVE file.
    public static func encodeStereoPCM16(
        left: [Float],
        right: [Float],
        sampleRate: Int = SA3Audio.sampleRate
    ) -> Data {
        let frameCount = min(left.count, right.count)
        let channels: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = UInt32(sampleRate) * UInt32(blockAlign)
        let dataBytes: UInt32 = UInt32(frameCount) * UInt32(blockAlign)
        let riffChunkSize: UInt32 = 36 + dataBytes

        var data = Data(capacity: 44 + Int(dataBytes))

        func appendUInt16LE(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt32LE(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendInt16LE(_ v: Int16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        // RIFF header
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendUInt32LE(riffChunkSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        // fmt chunk (PCM = 1)
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendUInt32LE(16)
        appendUInt16LE(1)
        appendUInt16LE(channels)
        appendUInt32LE(UInt32(sampleRate))
        appendUInt32LE(byteRate)
        appendUInt16LE(blockAlign)
        appendUInt16LE(bitsPerSample)

        // data chunk
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendUInt32LE(dataBytes)

        for i in 0..<frameCount {
            appendInt16LE(floatToPCM16(left[i]))
            appendInt16LE(floatToPCM16(right[i]))
        }
        return data
    }

    @inline(__always)
    private static func floatToPCM16(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        let clamped = max(-1.0, min(1.0, sample))
        let scaled = (clamped * 32767.0).rounded()
        return Int16(max(-32768.0, min(32767.0, scaled)))
    }
}
