import Foundation
import MLX
import YapMLXCore

/// Pure-Swift staged `FLUX.2-Klein-4B-4bit` (`512x512`, 2-step, Apache 2.0, strictly non-human) pipeline.
///
/// Runs the 3 stages sequentially, releasing each component and calling `Memory.clearCache()`
/// immediately after its last use so peak unified GPU RAM stays well under 4 GB (typically ~2.8 GB)
/// and drops back to 0 MB when idle:
///   1. Load Qwen3-4B 4-bit text encoder (layers 0..<27 only) → encode prompt → free + `Memory.clearCache()`
///   2. Load FLUX.2-Klein-4B 4-bit DiT transformer → Euler flow-matching steps → free + `Memory.clearCache()`
///   3. Load FLUX.2 VAE decoder (decoder-only) → BN denorm + unpatchify + decode + PNG encode → free + `Memory.clearCache()`
actor Flux2ImageEngine: ImageEngine {
    private let downloader: Flux2Downloader
    private let gpuSemaphore = AsyncSemaphore(permits: 1)

    init(cacheDir: URL = Flux2BundlePaths.defaultCacheDir) {
        self.downloader = Flux2Downloader(cacheDir: cacheDir)
    }

    func status() async -> ImageModelStatus {
        downloader.status
    }

    func ensureDownloaded(
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> URL {
        try await downloader.ensureDownloaded(progressHandler: progressHandler)
    }

    func deleteCache() throws {
        try downloader.deleteCache()
    }

    func generate(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
        let rawPrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPrompt.isEmpty else {
            throw Flux2Error.invalidRequest("prompt must not be empty")
        }

        // Resolve existing weights (opt-in download: never auto-downloads 4.6 GB silently unless user downloaded it).
        guard let modelDir = downloader.resolveExistingModelDir(overridePath: request.modelPath) else {
            throw Flux2Error.missingFile(
                request.modelPath
                    ?? "FLUX.2-Klein-4B-4bit is not downloaded yet. Download it in Settings → Models or run `yap-mlx --download-image`."
            )
        }

        await gpuSemaphore.wait()
        defer {
            Task { await gpuSemaphore.signal() }
        }

        // Load tokenizer asynchronously before entering the detached GPU stage pipeline.
        let bundle = Flux2BundlePaths(root: modelDir)
        let tokenizer = try await Flux2Qwen3Tokenizer.load(from: bundle.tokenizerDir)

        return try await Task.detached(priority: .userInitiated) {
            try Self.runStagedPipeline(bundle: bundle, tokenizer: tokenizer, request: request)
        }.value
    }

    private static func runStagedPipeline(
        bundle: Flux2BundlePaths,
        tokenizer: Flux2Qwen3Tokenizer,
        request: ImageGenerationRequest
    ) throws -> ImageGenerationResult {
        let totalStart = CFAbsoluteTimeGetCurrent()
        Memory.clearCache()
        Memory.peakMemory = 0

        let width = Flux2ImageDefaults.sanitizeDimension(request.width)
        let height = Flux2ImageDefaults.sanitizeDimension(request.height)
        let steps = Flux2ImageDefaults.sanitizeSteps(request.steps)
        let seed = request.seed ?? UInt64.random(in: 0..<UInt64(UInt32.max))

        // Enforce strict non-human rule (zero exceptions) at the engine boundary.
        let sanitizedPrompt = Flux2PromptGuardrail.sanitize(request.prompt)

        let checkCancel: () throws -> Void = {
            if Task.isCancelled { throw CancellationError() }
        }

        // Stage 1: Qwen3-4B 4-bit text encoding (layers 0..<27) → free immediately
        try checkCancel()
        let t1 = CFAbsoluteTimeGetCurrent()
        let promptEmbeds: MLXArray
        let textIDs: MLXArray
        do {
            let (inputIDs, attentionMask) = tokenizer.tokenize(prompt: sanitizedPrompt)
            let textEncoder = try Flux2Qwen3TextEncoder.load(from: bundle.textEncoderDir)
            let encoded = textEncoder.getPromptEmbeds(inputIDs: inputIDs, attentionMask: attentionMask)
            promptEmbeds = encoded.promptEmbeds
            textIDs = encoded.textIDs
            eval(promptEmbeds, textIDs)
        }
        Memory.clearCache()
        let t1ms = Int((CFAbsoluteTimeGetCurrent() - t1) * 1000)

        // Stage 2: FLUX.2-Klein-4B 4-bit DiT flow-matching denoising → free immediately
        try checkCancel()
        let t2 = CFAbsoluteTimeGetCurrent()
        let latentHeight = height / (Flux2KleinDims.vaeScaleFactor * Flux2KleinDims.patchSize)
        let latentWidth = width / (Flux2KleinDims.vaeScaleFactor * Flux2KleinDims.patchSize)
        var latents: MLXArray
        do {
            // Prepare initial packed noise latents `[1, H_p * W_p, 128]` matching mflux's exact seed layout.
            let key = MLXRandom.key(seed)
            let noise4D = MLXRandom.normal(
                [1, Flux2KleinDims.inChannels, latentHeight, latentWidth],
                key: key
            ).asType(.bfloat16)
            latents = noise4D
                .reshaped([1, Flux2KleinDims.inChannels, latentHeight * latentWidth])
                .transposed(0, 2, 1)

            // Prepare 4D image grid coordinates `[H_p * W_p, 4]`: `(t=0, h, w, layer=0)`.
            let imgIDs = Self.prepareImageGridIDs(height: latentHeight, width: latentWidth)

            let schedule = Flux2Scheduler.buildSchedule(width: width, height: height, steps: steps)
            let transformer = try Flux2Transformer.load(from: bundle.transformerDir)
            let (ropeCos, ropeSin) = transformer.precomputeRoPE(txtIDs: textIDs, imgIDs: imgIDs)
            eval(latents, ropeCos, ropeSin)

            for stepIdx in 0..<steps {
                try checkCancel()
                let noisePred = transformer(
                    hiddenStates: latents,
                    encoderHiddenStates: promptEmbeds,
                    timestep: schedule.timesteps[stepIdx],
                    ropeCos: ropeCos,
                    ropeSin: ropeSin)
                let dt = MLXArray(schedule.sigmas[stepIdx + 1] - schedule.sigmas[stepIdx], dtype: latents.dtype)
                latents = latents + dt * noisePred.asType(latents.dtype)
                eval(latents)
            }
        }
        Memory.clearCache()
        let t2ms = Int((CFAbsoluteTimeGetCurrent() - t2) * 1000)

        // Stage 3: FLUX.2 VAE decoder-only → sRGB 8-bit PNG → free immediately
        try checkCancel()
        let t3 = CFAbsoluteTimeGetCurrent()
        let pngData: Data
        do {
            let vae = try Flux2VAEDecoderOnly.load(from: bundle.vaeDir)
            let decoded = vae.decodePackedLatents(
                latents,
                latentHeight: latentHeight,
                latentWidth: latentWidth)
            eval(decoded)
            pngData = try Flux2PNGEncoder.encodeRGBPNG(decodedNHWC: decoded)
        }
        let peakBytes = Memory.peakMemory
        Memory.clearCache()
        let t3ms = Int((CFAbsoluteTimeGetCurrent() - t3) * 1000)

        let peakGB = Double(peakBytes) / 1_000_000_000.0
        let genSeconds = CFAbsoluteTimeGetCurrent() - totalStart

        var savedPath: String?
        if let outputPath = request.outputPath, !outputPath.isEmpty {
            let url = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try pngData.write(to: url, options: .atomic)
            savedPath = url.path
        }

        let log = String(
            format: "yap-mlx: flux2-klein generated %dx%d (%d-step) PNG in %.2fs (text=%dms dit=%dms vae=%dms peak=%.2fGB seed=%llu)\n",
            width, height, steps, genSeconds, t1ms, t2ms, t3ms, peakGB, seed)
        FileHandle.standardError.write(Data(log.utf8))

        return ImageGenerationResult(
            pngData: pngData,
            width: width,
            height: height,
            steps: steps,
            seed: seed,
            sanitizedPrompt: sanitizedPrompt,
            generationSeconds: genSeconds,
            peakMemoryGB: peakGB,
            savedPath: savedPath)
    }

    fileprivate static func prepareImageGridIDs(height: Int, width: Int) -> MLXArray {
        let hIDs = MLXArray(0..<Int32(height))
        let wIDs = MLXArray(0..<Int32(width))
        let hGrid = MLX.broadcast(hIDs.expandedDimensions(axis: 1), to: [height, width]).reshaped([-1])
        let wGrid = MLX.broadcast(wIDs.expandedDimensions(axis: 0), to: [height, width]).reshaped([-1])
        let zeros = MLXArray.zeros([height * width], dtype: .int32)
        return MLX.stacked([zeros, hGrid, wGrid, zeros], axis: 1)
    }
}

/// Keeps `FLUX.2-Klein-4B-4bit` hot in memory across sequential renders for `yap-mlx --serve-image`,
/// eliminating per-render safetensors/Metal reload overhead (~1.5 s per 512×512 cover) while clearing
/// intermediate GPU caches between renders so peak memory stays bounded.
final class Flux2WarmPipeline: @unchecked Sendable {
    let modelDir: URL
    let loadSeconds: Double
    private let tokenizer: Flux2Qwen3Tokenizer
    private let textEncoder: Flux2Qwen3TextEncoder
    private let transformer: Flux2Transformer
    private let vae: Flux2VAEDecoderOnly

    private init(
        modelDir: URL,
        loadSeconds: Double,
        tokenizer: Flux2Qwen3Tokenizer,
        textEncoder: Flux2Qwen3TextEncoder,
        transformer: Flux2Transformer,
        vae: Flux2VAEDecoderOnly
    ) {
        self.modelDir = modelDir
        self.loadSeconds = loadSeconds
        self.tokenizer = tokenizer
        self.textEncoder = textEncoder
        self.transformer = transformer
        self.vae = vae
    }

    static func load(modelDir: URL) async throws -> Flux2WarmPipeline {
        let start = CFAbsoluteTimeGetCurrent()
        let bundle = Flux2BundlePaths(root: modelDir)
        let tokenizer = try await Flux2Qwen3Tokenizer.load(from: bundle.tokenizerDir)
        return try await Task.detached(priority: .userInitiated) {
            let te = try Flux2Qwen3TextEncoder.load(from: bundle.textEncoderDir)
            let dit = try Flux2Transformer.load(from: bundle.transformerDir)
            let decoder = try Flux2VAEDecoderOnly.load(from: bundle.vaeDir)
            Memory.clearCache()
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            return Flux2WarmPipeline(
                modelDir: modelDir,
                loadSeconds: elapsed,
                tokenizer: tokenizer,
                textEncoder: te,
                transformer: dit,
                vae: decoder
            )
        }.value
    }

    func render(_ request: ImageServeRequest) throws -> ImageGenerationResult {
        defer { Memory.clearCache() }
        return try autoreleasepool {
            let start = CFAbsoluteTimeGetCurrent()
            Memory.peakMemory = 0

            let width = Flux2ImageDefaults.sanitizeDimension(request.width)
            let height = Flux2ImageDefaults.sanitizeDimension(request.height)
            let steps = Flux2ImageDefaults.sanitizeSteps(request.steps)
            let seed = request.seed ?? UInt64.random(in: 0..<UInt64(UInt32.max))
            let sanitizedPrompt = Flux2PromptGuardrail.sanitize(request.prompt)

            let (inputIDs, attentionMask) = tokenizer.tokenize(prompt: sanitizedPrompt)
            let encoded = textEncoder.getPromptEmbeds(inputIDs: inputIDs, attentionMask: attentionMask)
            let promptEmbeds = encoded.promptEmbeds
            let textIDs = encoded.textIDs
            eval(promptEmbeds, textIDs)

            let latentHeight = height / (Flux2KleinDims.vaeScaleFactor * Flux2KleinDims.patchSize)
            let latentWidth = width / (Flux2KleinDims.vaeScaleFactor * Flux2KleinDims.patchSize)
            let key = MLXRandom.key(seed)
            let noise4D = MLXRandom.normal(
                [1, Flux2KleinDims.inChannels, latentHeight, latentWidth],
                key: key
            ).asType(.bfloat16)
            var latents = noise4D
                .reshaped([1, Flux2KleinDims.inChannels, latentHeight * latentWidth])
                .transposed(0, 2, 1)

            let imgIDs = Flux2ImageEngine.prepareImageGridIDs(height: latentHeight, width: latentWidth)
            let schedule = Flux2Scheduler.buildSchedule(width: width, height: height, steps: steps)
            let (ropeCos, ropeSin) = transformer.precomputeRoPE(txtIDs: textIDs, imgIDs: imgIDs)
            eval(latents, ropeCos, ropeSin)

            for stepIdx in 0..<steps {
                let noisePred = transformer(
                    hiddenStates: latents,
                    encoderHiddenStates: promptEmbeds,
                    timestep: schedule.timesteps[stepIdx],
                    ropeCos: ropeCos,
                    ropeSin: ropeSin
                )
                let dt = MLXArray(schedule.sigmas[stepIdx + 1] - schedule.sigmas[stepIdx], dtype: latents.dtype)
                latents = latents + dt * noisePred.asType(latents.dtype)
                eval(latents)
            }

            let decoded = vae.decodePackedLatents(
                latents,
                latentHeight: latentHeight,
                latentWidth: latentWidth
            )
            eval(decoded)
            let pngData = try Flux2PNGEncoder.encodeRGBPNG(decodedNHWC: decoded)

            let peakBytes = max(Memory.peakMemory, Memory.activeMemory)
            Memory.clearCache()

            let url = URL(fileURLWithPath: (request.output as NSString).expandingTildeInPath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try pngData.write(to: url, options: .atomic)

            let elapsed = CFAbsoluteTimeGetCurrent() - start
            let peakGB = Double(peakBytes) / 1_000_000_000.0
            let log = String(
                format: "yap-mlx: warm flux2-klein %dx%d (%d-step) in %.2fs (peak=%.2fGB seed=%llu)\n",
                width, height, steps, elapsed, peakGB, seed
            )
            FileHandle.standardError.write(Data(log.utf8))

            return ImageGenerationResult(
                pngData: pngData,
                width: width,
                height: height,
                steps: steps,
                seed: seed,
                sanitizedPrompt: sanitizedPrompt,
                generationSeconds: elapsed,
                peakMemoryGB: peakGB,
                savedPath: url.path
            )
        }
    }
}
