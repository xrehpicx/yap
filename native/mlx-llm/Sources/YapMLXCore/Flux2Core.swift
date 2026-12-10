import Foundation

// MARK: - FLUX.2-Klein-4B-4bit Architecture Constants

/// FLUX.2-Klein-4B DiT transformer constants (Apache 2.0, 4-bit MLX quantization, group_size=64).
public enum Flux2KleinDims {
    public static let inChannels = 128
    public static let outChannels = 128
    public static let numDoubleLayers = 5
    public static let numSingleLayers = 20
    public static let numAttentionHeads = 24
    public static let attentionHeadDim = 128
    public static let innerDim = numAttentionHeads * attentionHeadDim   // 3072
    public static let jointAttentionDim = 7680                          // 3 * 2560
    public static let timestepGuidanceChannels = 256
    public static let mlpRatio = 3
    public static let mlpHiddenDim = innerDim * mlpRatio                // 9216
    public static let ropeTheta: Float = 2000.0
    public static let axesDimsRoPE: [Int] = [32, 32, 32, 32]
    public static let layerNormEps: Float = 1e-6
    public static let qkNormEps: Float = 1e-5
    public static let quantizationBits = 4
    public static let quantizationGroupSize = 64
    public static let numLatentChannels = 32
    public static let vaeScaleFactor = 8
    public static let patchSize = 2
}

/// Qwen3-4B 4-bit text encoder constants used by FLUX.2-Klein-4B.
public enum Flux2TextEncoderDims {
    public static let vocabSize = 151_936
    public static let hiddenSize = 2560
    public static let numHiddenLayers = 36
    /// Hidden state indices extracted (0 = embedding output, k = output after layer k-1).
    /// Because the highest needed index is 27, we only need to load and run layers 0..<27.
    public static let extractedLayerIndices: [Int] = [9, 18, 27]
    public static let activeLayerCount = 27
    public static let numAttentionHeads = 32
    public static let numKeyValueHeads = 8
    public static let headDim = 128
    public static let intermediateSize = 9728
    public static let maxSequenceLength = 512
    public static let ropeTheta: Float = 1_000_000.0
    public static let rmsNormEps: Float = 1e-6
    public static let quantizationBits = 4
    public static let quantizationGroupSize = 64

    /// Exact Qwen3 chat template wrapper tokens matching `apply_chat_template(..., add_generation_prompt=True, enable_thinking=False)`:
    /// `<|im_start|>user\n` + prompt + `<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n`
    public static let padTokenID: Int32 = 151_643       // <|endoftext|>
    public static let chatPrefixIDs: [Int32] = [151_644, 872, 198]
    public static let chatSuffixIDs: [Int32] = [151_645, 198, 151_644, 77091, 198, 151_667, 271, 151_668, 271]
}

/// FLUX.2 VAE decoder constants (32-channel latent, 8x spatial upsampling).
public enum Flux2VAEDims {
    public static let latentChannels = 32
    public static let bnFeatures = 128
    public static let bnEps: Float = 1e-4
    public static let blockOutChannels: [Int] = [128, 256, 512, 512]
    public static let layersPerUpBlock = 3
    public static let normGroups = 32
    public static let normEps: Float = 1e-6
    public static let quantizationBits = 4
    public static let quantizationGroupSize = 64
}

/// Default image generation parameters for FLUX.2-Klein-4B-4bit.
public enum Flux2ImageDefaults {
    public static let defaultWidth = 512
    public static let defaultHeight = 512
    public static let minDimension = 128
    public static let maxDimension = 1024
    public static let defaultSteps = 2
    public static let minSteps = 1
    public static let maxSteps = 8
    public static let numTrainTimesteps: Float = 1000.0

    /// Clamps and rounds `dimension` down to a valid multiple of 16.
    public static func sanitizeDimension(_ dimension: Int) -> Int {
        let clamped = max(minDimension, min(maxDimension, dimension))
        return max(16, (clamped / 16) * 16)
    }

    public static func sanitizeSteps(_ steps: Int) -> Int {
        max(minSteps, min(maxSteps, steps))
    }
}

// MARK: - Flow-Match Euler Discrete Scheduler (Empirical Mu Shift)

/// Pure-Swift replica of `mflux`'s `FlowMatchEulerDiscreteScheduler.get_timesteps_and_sigmas`
/// for FLUX.2-Klein-4B (`requires_sigma_shift = true`).
public enum Flux2Scheduler {
    public struct Schedule: Equatable, Sendable {
        /// Timesteps passed to the transformer (`sigmas[0..<steps] * 1000.0`).
        public let timesteps: [Float]
        /// Sigma trajectory of length `steps + 1`, ending at `0.0`.
        public let sigmas: [Float]

        public init(timesteps: [Float], sigmas: [Float]) {
            self.timesteps = timesteps
            self.sigmas = sigmas
        }
    }

    /// Computes FLUX.2 empirical shift `mu` for a given packed image sequence length and step count.
    public static func computeEmpiricalMu(imageSeqLen: Int, numSteps: Int) -> Double {
        let a1 = 8.73809524e-05
        let b1 = 1.89833333
        let a2 = 0.00016927
        let b2 = 0.45666666
        let seq = Double(imageSeqLen)
        if imageSeqLen > 4300 {
            return a2 * seq + b2
        }
        let m200 = a2 * seq + b2
        let m10 = a1 * seq + b1
        let a = (m200 - m10) / 190.0
        let b = m200 - 200.0 * a
        return a * Double(numSteps) + b
    }

    /// Exponential time shift: `exp(mu) / (exp(mu) + (1/t - 1)^sigmaPower)`.
    public static func timeShiftExponential(mu: Double, sigmaPower: Double = 1.0, t: Double) -> Double {
        if t >= 1.0 { return 1.0 }
        if t <= 0.0 { return 0.0 }
        let expMu = exp(mu)
        return expMu / (expMu + pow((1.0 / t) - 1.0, sigmaPower))
    }

    /// Builds exact timesteps and sigmas for `(width, height, steps)`.
    public static func buildSchedule(
        width: Int,
        height: Int,
        steps: Int,
        numTrainTimesteps: Float = Flux2ImageDefaults.numTrainTimesteps
    ) -> Schedule {
        let n = max(1, steps)
        let w = Flux2ImageDefaults.sanitizeDimension(width)
        let h = Flux2ImageDefaults.sanitizeDimension(height)
        let imageSeqLen = (w / 16) * (h / 16)
        let mu = computeEmpiricalMu(imageSeqLen: imageSeqLen, numSteps: n)

        var shiftedSigmas: [Float] = []
        shiftedSigmas.reserveCapacity(n + 1)

        if n == 1 {
            shiftedSigmas.append(1.0)
        } else {
            let start = 1.0
            let end = 1.0 / Double(n)
            for i in 0..<n {
                let frac = Double(i) / Double(n - 1)
                let lin = start + frac * (end - start)
                let s = timeShiftExponential(mu: mu, sigmaPower: 1.0, t: lin)
                shiftedSigmas.append(Float(s))
            }
        }

        let timesteps = shiftedSigmas.map { $0 * numTrainTimesteps }
        shiftedSigmas.append(0.0)
        return Schedule(timesteps: timesteps, sigmas: shiftedSigmas)
    }
}

// MARK: - Strict Non-Human Prompt Guardrail (Zero Exceptions)

/// Enforces Yap's strict non-human visual rule across every image generation path.
/// Strips/replaces human, face, portrait, hand, silhouette, and figure phrasing with
/// uninhabited architectural/material imagery and appends non-human framing constraints.
public enum Flux2PromptGuardrail {
    public static let nonHumanSuffix =
        "full-bleed edge-to-edge dark composition, uninhabited, zero text, no people, no humans, no faces, no hands, no silhouettes, no figures, no watermark"

    /// Word-boundary replacements mapping human-centric terms to uninhabited architectural/object equivalents.
    private static let replacements: [(pattern: String, replacement: String)] = [
        (#"\b(selfie|headshot|portrait|portraits|mugshot)\b"#, "architectural close-up"),
        (#"\b(human|humans|humanoid|people|persons|person|folks|crowd|crowds|audience|spectators|pedestrians)\b"#, "uninhabited dark space"),
        (#"\b(man|men|woman|women|boy|boys|girl|girls|child|children|kid|kids|baby|babies|toddler|infant)\b"#, "sculptural prism"),
        (#"\b(face|faces|facial|eyes|lips|mouth|nose|smile|smiling|grinning|frowning|cheek|chin|forehead|eyebrow|eyelash)\b"#, "carved obsidian surface"),
        (#"\b(hand|hands|finger|fingers|palm|fist|wrist|arm|arms|shoulder|shoulders|torso|chest|body|bodies|skin|leg|legs|foot|feet)\b"#, "brushed metal form"),
        (#"\b(silhouette|silhouettes|figure|figures|figurine|mannequin|statue|bust|character|characters|avatar|avatars)\b"#, "minimalist geometric monolith"),
        (#"\b(ceo|founder|engineer|developer|designer|speaker|speakers|attendee|attendees|team|teammate|teammates|coworker|coworkers|colleague|colleagues|friend|friends|family|couple|lover|musician|singer|dancer|actor|model|worker|pilot|astronaut|samurai|knight|warrior|wizard|angel|girlfriend|boyfriend|husband|wife|mother|father|parent)\b"#, "minimalist architectural object"),
        (#"\b(wearing|dressed in|holding|standing|sitting|walking|running|smiling|laughing|talking|speaking|looking at camera|posing)\b"#, "glowing softly in dark shadow"),
    ]

    /// Regex patterns that explicitly negate humans (e.g. "no people", "without humans") so we don't
    /// accidentally rewrite the user's own negative constraints into nonsense.
    private static let alreadyNegatedPattern = #"(?i)\b(?:no|without|zero|never)\s+(?:people|humans?|faces?|hands?|silhouettes?|figures?|portraits?|persons?)\b"#

    /// Returns a guaranteed non-human prompt safe for FLUX.2-Klein generation.
    public static func sanitize(_ rawPrompt: String) -> String {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Macro photograph of fractured matte black volcanic basalt inlaid with luminous brushed molten gold seams in dramatic low-key directional light, \(nonHumanSuffix)"
        }

        // First strip any existing "no people / no humans / ..." clauses so replacements don't mangle them;
        // we re-attach the canonical `nonHumanSuffix` cleanly at the end.
        var working = replacingRegex(trimmed, pattern: alreadyNegatedPattern, with: "")

        for (pattern, replacement) in replacements {
            working = replacingRegex(working, pattern: "(?i)\(pattern)", with: replacement)
        }

        // Collapse leftover punctuation / whitespace artifacts.
        working = replacingRegex(working, pattern: #"\s{2,}"#, with: " ")
        working = replacingRegex(working, pattern: #",\s*,+"#, with: ",")
        working = working.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:\n\t"))

        if working.isEmpty {
            working = "Macro photograph of fractured matte obsidian stone and warm brushed brass ridges in dramatic low-key directional light"
        }

        return "\(working), \(nonHumanSuffix)"
    }

    /// Returns true if the raw prompt contains any human-referring term (excluding explicit negations like "no people").
    public static func containsHumanReference(_ rawPrompt: String) -> Bool {
        let strippedNegations = replacingRegex(rawPrompt, pattern: alreadyNegatedPattern, with: "")
        for (pattern, _) in replacements {
            if let regex = try? NSRegularExpression(pattern: "(?i)\(pattern)"),
               regex.firstMatch(in: strippedNegations, range: NSRange(strippedNegations.startIndex..., in: strippedNegations)) != nil
            {
                return true
            }
        }
        return false
    }

    private static func replacingRegex(_ input: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }
}

// MARK: - Bundle Layout & On-Disk Cache Status

/// On-disk layout for `mlx-community/FLUX.2-Klein-4B-4bit` (~4.6 GB, Apache 2.0).
public struct Flux2BundlePaths: Equatable, Sendable {
    public static let defaultRepoID = "mlx-community/FLUX.2-Klein-4B-4bit"
    public static let license = "Apache-2.0"

    public struct ComponentSpec: Equatable, Sendable {
        public let relativePath: String
        public let expectedBytes: Int64

        public init(relativePath: String, expectedBytes: Int64) {
            self.relativePath = relativePath
            self.expectedBytes = expectedBytes
        }
    }

    /// Required files from `mlx-community/FLUX.2-Klein-4B-4bit`.
    public static let requiredComponents: [ComponentSpec] = [
        ComponentSpec(relativePath: "tokenizer/tokenizer.json", expectedBytes: 11_422_650),
        ComponentSpec(relativePath: "tokenizer/tokenizer_config.json", expectedBytes: 376),
        ComponentSpec(relativePath: "tokenizer/chat_template.jinja", expectedBytes: 4_168),
        ComponentSpec(relativePath: "text_encoder/0.safetensors", expectedBytes: 2_135_435_091),
        ComponentSpec(relativePath: "text_encoder/1.safetensors", expectedBytes: 127_582_109),
        ComponentSpec(relativePath: "text_encoder/model.safetensors.index.json", expectedBytes: 51_332),
        ComponentSpec(relativePath: "transformer/0.safetensors", expectedBytes: 2_145_323_701),
        ComponentSpec(relativePath: "transformer/1.safetensors", expectedBytes: 34_727_730),
        ComponentSpec(relativePath: "transformer/model.safetensors.index.json", expectedBytes: 26_908),
        ComponentSpec(relativePath: "vae/0.safetensors", expectedBytes: 165_107_912),
        ComponentSpec(relativePath: "vae/model.safetensors.index.json", expectedBytes: 17_547),
    ]

    public static var expectedTotalBytes: Int64 {
        requiredComponents.reduce(0) { $0 + $1.expectedBytes }
    }

    public static var defaultCacheDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/models/flux2-klein-4b-4bit", isDirectory: true)
    }

    /// Default HuggingFace Hub cache snapshot directory (if the user already downloaded via `mflux` / `hf`).
    public static func existingHuggingFaceSnapshot(fileManager: FileManager = .default) -> URL? {
        let snapshotsRoot = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--mlx-community--FLUX.2-Klein-4B-4bit/snapshots", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: snapshotsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for dir in entries {
            let candidate = Flux2BundlePaths(root: dir)
            if candidate.isCachedLocally(fileManager: fileManager) {
                return dir
            }
        }
        return nil
    }

    public let root: URL

    public init(root: URL = Flux2BundlePaths.defaultCacheDir) {
        self.root = root
    }

    public var tokenizerDir: URL { root.appendingPathComponent("tokenizer", isDirectory: true) }
    public var textEncoderDir: URL { root.appendingPathComponent("text_encoder", isDirectory: true) }
    public var transformerDir: URL { root.appendingPathComponent("transformer", isDirectory: true) }
    public var vaeDir: URL { root.appendingPathComponent("vae", isDirectory: true) }

    /// Resolves to `root` if locally complete, otherwise falls back to an already-complete HF Hub snapshot
    /// when `allowHuggingFaceFallback` is true.
    public func resolvedRoot(allowHuggingFaceFallback: Bool = true, fileManager: FileManager = .default) -> URL? {
        if isCachedLocally(fileManager: fileManager) {
            return root
        }
        if allowHuggingFaceFallback, let hf = Self.existingHuggingFaceSnapshot(fileManager: fileManager) {
            return hf
        }
        return nil
    }

    /// True only when `root` itself contains all required files (resolving HF Hub symlinks).
    public func isCachedLocally(fileManager: FileManager = .default) -> Bool {
        for spec in Self.requiredComponents {
            let url = root.appendingPathComponent(spec.relativePath).resolvingSymlinksInPath()
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value > 0
            else {
                return false
            }
            // Reject truncated safetensors files (< 1 MB).
            if spec.relativePath.hasSuffix(".safetensors") && size.int64Value < 1_000_000 {
                return false
            }
        }
        return true
    }

    /// True when weights are ready either in `root` or in the standard HF Hub cache.
    public func isCached(allowHuggingFaceFallback: Bool = true, fileManager: FileManager = .default) -> Bool {
        resolvedRoot(allowHuggingFaceFallback: allowHuggingFaceFallback, fileManager: fileManager) != nil
    }

    public func cachedSizeBytes(allowHuggingFaceFallback: Bool = true, fileManager: FileManager = .default) -> Int64 {
        let base = resolvedRoot(allowHuggingFaceFallback: allowHuggingFaceFallback, fileManager: fileManager) ?? root
        var total: Int64 = 0
        for spec in Self.requiredComponents {
            let url = base.appendingPathComponent(spec.relativePath).resolvingSymlinksInPath()
            if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber
            {
                total += size.int64Value
            }
        }
        return total
    }

    public func status(allowHuggingFaceFallback: Bool = true, fileManager: FileManager = .default) -> ImageModelStatus {
        let resolved = resolvedRoot(allowHuggingFaceFallback: allowHuggingFaceFallback, fileManager: fileManager)
        return ImageModelStatus(
            model: Self.defaultRepoID,
            license: Self.license,
            cached: resolved != nil,
            sizeBytes: cachedSizeBytes(allowHuggingFaceFallback: allowHuggingFaceFallback, fileManager: fileManager),
            expectedBytes: Self.expectedTotalBytes,
            cacheDir: (resolved ?? root).path)
    }

    public func deleteCache(fileManager: FileManager = .default) throws {
        if fileManager.fileExists(atPath: root.path) {
            try fileManager.removeItem(at: root)
        }
    }
}

// MARK: - HTTP API Request / Response Types & Engine Protocol

/// Status payload returned by `GET /v1/images/status` and `yap-mlx --image-status`.
public struct ImageModelStatus: Equatable, Sendable {
    public let model: String
    public let license: String
    public let cached: Bool
    public let sizeBytes: Int64
    public let expectedBytes: Int64
    public let cacheDir: String

    public init(
        model: String,
        license: String = Flux2BundlePaths.license,
        cached: Bool,
        sizeBytes: Int64,
        expectedBytes: Int64,
        cacheDir: String
    ) {
        self.model = model
        self.license = license
        self.cached = cached
        self.sizeBytes = sizeBytes
        self.expectedBytes = expectedBytes
        self.cacheDir = cacheDir
    }

    public var jsonData: Data {
        ChatAPI.json([
            "model": model,
            "license": license,
            "cached": cached,
            "size_bytes": sizeBytes,
            "expected_bytes": expectedBytes,
            "cache_dir": cacheDir,
        ])
    }
}

/// Request payload for `POST /v1/images/generations` and `yap-mlx --generate-image`.
public struct ImageGenerationRequest: Equatable, Sendable {
    public var prompt: String
    public var width: Int
    public var height: Int
    public var steps: Int
    public var seed: UInt64?
    /// Optional local model directory override (e.g. an HF snapshot path).
    public var modelPath: String?
    /// Optional path to write the PNG directly on disk.
    public var outputPath: String?
    /// `"png"` (binary image/png body, default) or `"path"` (JSON with saved file path + timing metadata).
    public var responseFormat: String
    /// When `true`, returns `ImageModelStatus` JSON without generating.
    public var statusOnly: Bool

    public init(
        prompt: String,
        width: Int = Flux2ImageDefaults.defaultWidth,
        height: Int = Flux2ImageDefaults.defaultHeight,
        steps: Int = Flux2ImageDefaults.defaultSteps,
        seed: UInt64? = nil,
        modelPath: String? = nil,
        outputPath: String? = nil,
        responseFormat: String = "png",
        statusOnly: Bool = false
    ) {
        self.prompt = prompt
        self.width = Flux2ImageDefaults.sanitizeDimension(width)
        self.height = Flux2ImageDefaults.sanitizeDimension(height)
        self.steps = Flux2ImageDefaults.sanitizeSteps(steps)
        self.seed = seed
        self.modelPath = modelPath
        self.outputPath = outputPath
        self.responseFormat = responseFormat
        self.statusOnly = statusOnly
    }

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case invalidJSON
        case missingPrompt
        case invalidField(String)

        public var description: String {
            switch self {
            case .invalidJSON: return "body must be a JSON object"
            case .missingPrompt: return "prompt must be a non-empty string"
            case .invalidField(let detail): return detail
            }
        }
    }

    public static func decode(_ data: Data) throws -> ImageGenerationRequest {
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any]
        else {
            throw DecodeError.invalidJSON
        }

        if let statusOnly = object["status_only"] as? Bool, statusOnly {
            return ImageGenerationRequest(prompt: "", statusOnly: true)
        }

        guard let prompt = (object["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty
        else {
            throw DecodeError.missingPrompt
        }

        var width = Flux2ImageDefaults.defaultWidth
        var height = Flux2ImageDefaults.defaultHeight
        if let size = object["size"] as? String {
            let parts = size.lowercased().split(separator: "x")
            guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else {
                throw DecodeError.invalidField("size must be WIDTHxHEIGHT (e.g. 512x512)")
            }
            width = w
            height = h
        }
        if let rawW = object["width"] {
            guard let w = (rawW as? NSNumber)?.intValue, w >= Flux2ImageDefaults.minDimension, w <= Flux2ImageDefaults.maxDimension else {
                throw DecodeError.invalidField("width must be between \(Flux2ImageDefaults.minDimension) and \(Flux2ImageDefaults.maxDimension)")
            }
            width = w
        }
        if let rawH = object["height"] {
            guard let h = (rawH as? NSNumber)?.intValue, h >= Flux2ImageDefaults.minDimension, h <= Flux2ImageDefaults.maxDimension else {
                throw DecodeError.invalidField("height must be between \(Flux2ImageDefaults.minDimension) and \(Flux2ImageDefaults.maxDimension)")
            }
            height = h
        }

        var steps = Flux2ImageDefaults.defaultSteps
        if let rawSteps = object["steps"] {
            guard let s = (rawSteps as? NSNumber)?.intValue, s >= Flux2ImageDefaults.minSteps, s <= Flux2ImageDefaults.maxSteps else {
                throw DecodeError.invalidField("steps must be between \(Flux2ImageDefaults.minSteps) and \(Flux2ImageDefaults.maxSteps)")
            }
            steps = s
        }

        var seed: UInt64?
        if let rawSeed = object["seed"], !(rawSeed is NSNull) {
            guard let n = rawSeed as? NSNumber, n.int64Value >= 0 else {
                throw DecodeError.invalidField("seed must be a non-negative integer")
            }
            seed = n.uint64Value
        }

        let modelPath = (object["model_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let outputPath = (object["output_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let responseFormat = ((object["response_format"] as? String)?.lowercased())
            ?? (outputPath != nil ? "path" : "png")
        guard responseFormat == "png" || responseFormat == "path" else {
            throw DecodeError.invalidField("response_format must be 'png' or 'path'")
        }

        return ImageGenerationRequest(
            prompt: prompt,
            width: width,
            height: height,
            steps: steps,
            seed: seed,
            modelPath: (modelPath?.isEmpty == false) ? modelPath : nil,
            outputPath: (outputPath?.isEmpty == false) ? outputPath : nil,
            responseFormat: responseFormat,
            statusOnly: false)
    }
}

/// Output produced by an `ImageEngine`.
public struct ImageGenerationResult: Sendable {
    public let pngData: Data
    public let width: Int
    public let height: Int
    public let steps: Int
    public let seed: UInt64
    public let sanitizedPrompt: String
    public let generationSeconds: Double
    public let peakMemoryGB: Double
    public let savedPath: String?

    public init(
        pngData: Data,
        width: Int,
        height: Int,
        steps: Int,
        seed: UInt64,
        sanitizedPrompt: String,
        generationSeconds: Double,
        peakMemoryGB: Double,
        savedPath: String? = nil
    ) {
        self.pngData = pngData
        self.width = width
        self.height = height
        self.steps = steps
        self.seed = seed
        self.sanitizedPrompt = sanitizedPrompt
        self.generationSeconds = generationSeconds
        self.peakMemoryGB = peakMemoryGB
        self.savedPath = savedPath
    }
}

/// Pluggable on-device image generation backend. `yap-mlx` plugs in `Flux2ImageEngine`; tests plug in a fake.
public protocol ImageEngine: Sendable {
    func status() async -> ImageModelStatus
    func generate(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult
}

// MARK: - Warm Worker JSON-Line Protocol (`yap-mlx --serve-image`)

public struct ImageServeRequest: Equatable, Sendable {
    public let quit: Bool
    public let prompt: String
    public let output: String
    public let width: Int
    public let height: Int
    public let steps: Int
    public let seed: UInt64?

    public init(
        quit: Bool = false,
        prompt: String = "",
        output: String = "",
        width: Int = Flux2ImageDefaults.defaultWidth,
        height: Int = Flux2ImageDefaults.defaultHeight,
        steps: Int = Flux2ImageDefaults.defaultSteps,
        seed: UInt64? = nil
    ) {
        self.quit = quit
        self.prompt = prompt
        self.output = output
        self.width = Flux2ImageDefaults.sanitizeDimension(width)
        self.height = Flux2ImageDefaults.sanitizeDimension(height)
        self.steps = Flux2ImageDefaults.sanitizeSteps(steps)
        self.seed = seed
    }

    public static func decodeLine(_ line: String) throws -> ImageServeRequest {
        guard let data = line.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let obj = raw as? [String: Any]
        else {
            throw ImageGenerationRequest.DecodeError.invalidJSON
        }

        if let quit = obj["quit"] as? Bool, quit {
            return ImageServeRequest(quit: true)
        }

        guard let prompt = (obj["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty
        else {
            throw ImageGenerationRequest.DecodeError.missingPrompt
        }

        let outputRaw = (obj["output"] as? String) ?? (obj["output_path"] as? String) ?? ""
        let output = outputRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else {
            throw ImageGenerationRequest.DecodeError.invalidField("output must be a non-empty file path")
        }

        let width = (obj["width"] as? NSNumber)?.intValue ?? Flux2ImageDefaults.defaultWidth
        let height = (obj["height"] as? NSNumber)?.intValue ?? Flux2ImageDefaults.defaultHeight
        let steps = (obj["steps"] as? NSNumber)?.intValue ?? Flux2ImageDefaults.defaultSteps
        var seed: UInt64?
        if let rawSeed = obj["seed"], !(rawSeed is NSNull) {
            guard let n = rawSeed as? NSNumber, n.int64Value >= 0 else {
                throw ImageGenerationRequest.DecodeError.invalidField("seed must be a non-negative integer")
            }
            seed = n.uint64Value
        }

        return ImageServeRequest(
            quit: false,
            prompt: prompt,
            output: output,
            width: width,
            height: height,
            steps: steps,
            seed: seed
        )
    }
}
