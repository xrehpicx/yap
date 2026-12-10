import Foundation
import MLX
import YapMLXCore

/// Staged sequential Stable Audio 3 Small-Music (INT4) generator.
///
/// Runs the 3 stages sequentially, freeing each component and calling `Memory.clearCache()`
/// immediately after its last use so peak unified memory stays ~2 GB and idle RAM returns to ~0 MB:
///   1. Load T5Gemma (FP16) → encode prompt → free + `Memory.clearCache()`
///   2. Load DiT-Small (INT4) + conditioner → 8-step ping-pong CFG/APG sample → free + `Memory.clearCache()`
///   3. Load SAME-S decoder (FP32) → chunked decode stereo 44.1 kHz → free + `Memory.clearCache()`
actor SA3MusicEngine: MusicEngine {
    private let downloader: SA3Downloader
    private let gpuSemaphore = AsyncSemaphore(permits: 1)

    init(cacheDir: URL = SA3BundlePaths.defaultCacheDir) {
        self.downloader = SA3Downloader(cacheDir: cacheDir)
    }

    func status() async -> MusicModelStatus {
        downloader.status
    }

    func ensureDownloaded(
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> SA3BundlePaths {
        try await downloader.ensureDownloaded(progressHandler: progressHandler)
    }

    func deleteCache() throws {
        try downloader.deleteCache()
    }

    func generate(_ request: MusicGenerationRequest) async throws -> MusicGenerationResult {
        guard !request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SA3Error.invalidRequest("prompt must not be empty")
        }

        let paths = try await downloader.ensureDownloaded()
        await gpuSemaphore.wait()
        defer {
            Task { await gpuSemaphore.signal() }
        }

        return try await Task.detached(priority: .userInitiated) {
            try Self.runStagedPipeline(paths: paths, request: request)
        }.value
    }

    private static func runStagedPipeline(
        paths: SA3BundlePaths,
        request: MusicGenerationRequest
    ) throws -> MusicGenerationResult {
        let totalStart = CFAbsoluteTimeGetCurrent()
        let seed = request.seed ?? UInt64.random(in: 0..<UInt64(UInt32.max))
        let tLat = SA3Audio.computeTLat(seconds: request.seconds)
        let dtype: DType = .float16

        let checkCancel: () throws -> Void = {
            if Task.isCancelled { throw CancellationError() }
        }

        // Stage 1: T5Gemma text encoding (FP16) → free immediately
        try checkCancel()
        let t1 = CFAbsoluteTimeGetCurrent()
        let textEmbeds: MLXArray
        let textMask: MLXArray
        do {
            let t5 = try SA3T5GemmaText.load(weightsURL: paths.t5GemmaWeightsURL)
            let encoded = t5.encode(request.prompt, maxLen: T5GemmaDims.maxPromptTokens)
            textEmbeds = encoded.embeds.asType(dtype)
            textMask = encoded.mask
            eval(textEmbeds, textMask)
        }
        Memory.clearCache()
        let t1ms = Int((CFAbsoluteTimeGetCurrent() - t1) * 1000)

        // Stage 2: DiT-Small (INT4) rectified-flow ping-pong sampling → free immediately
        try checkCancel()
        let t2 = CFAbsoluteTimeGetCurrent()
        let latentsFP32: MLXArray
        do {
            let (dit, paddingEmbedding, secondsEmbedder) = try DiTSmall.load(weightsURL: paths.ditWeightsURL)
            let embedsPadded = applyPromptPadding(
                embeds: textEmbeds,
                mask: textMask,
                paddingEmbedding: paddingEmbedding)
            let secondsEmbed = secondsEmbedder(request.seconds).asType(dtype)           // [1, 1, 768]
            let crossAttn = MLX.concatenated([embedsPadded, secondsEmbed], axis: 1)     // [1, 257, 768]
            let globalCond = secondsEmbed[0..., 0, 0...]                                // [1, 768]
            eval(crossAttn, globalCond)

            let cfgScale = Float(request.cfgScale)
            let apg = Float(request.apg)
            let nullCrossAttn: MLXArray? = (cfgScale == 1.0)
                ? nil
                : MLXArray.zeros(crossAttn.shape, dtype: dtype)

            let initKey = MLXRandom.key(seed)
            let noise = MLXRandom.normal([1, DiTSmallDims.ioChannels, tLat], dtype: dtype, key: initKey)
            eval(noise)

            let sigmas = buildPingPongSchedule(steps: request.steps, sigmaMax: 1.0, useLogSNRShift: true)
            let modelFn: (MLXArray, MLXArray) -> MLXArray = { x, t in
                if cfgScale == 1.0 {
                    return dit(x, t: t, crossAttnCondRaw: crossAttn, globalCondRaw: globalCond, localAddCond: nil)
                }
                let x2 = MLX.concatenated([x, x], axis: 0)
                let t2 = MLX.concatenated([t, t], axis: 0)
                let cross2 = MLX.concatenated([crossAttn, nullCrossAttn!], axis: 0)
                let global2 = MLX.concatenated([globalCond, globalCond], axis: 0)
                let vBatched = dit(x2, t: t2, crossAttnCondRaw: cross2, globalCondRaw: global2, localAddCond: nil)
                let halves = MLX.split(vBatched, parts: 2, axis: 0)
                return guidedFlowVelocity(
                    x: x, t: t, condV: halves[0], uncondV: halves[1],
                    cfgScale: cfgScale, apg: apg)
            }

            let sampled = try sampleFlowPingPong(
                modelFn: modelFn,
                initial: noise,
                sigmas: sigmas,
                seed: seed &+ 1,
                checkCancel: checkCancel)
            latentsFP32 = sampled.asType(.float32)
            eval(latentsFP32)
        }
        Memory.clearCache()
        let t2ms = Int((CFAbsoluteTimeGetCurrent() - t2) * 1000)

        // Stage 3: SAME-S decoder (FP32) → stereo 44.1 kHz PCM → free immediately
        try checkCancel()
        let t3 = CFAbsoluteTimeGetCurrent()
        let left: [Float]
        let right: [Float]
        do {
            let decoder = try SAMESDecoder.load(weightsURL: paths.sameDecoderWeightsURL)
            let patches = try sameSDecodeChunked(
                decoder,
                latents: latentsFP32,
                chunkSize: SAMESDims.defaultDecodeChunk,
                overlap: SAMESDims.defaultDecodeOverlap,
                checkCancel: checkCancel)
            let audio = patchedDecode(patches, patchSize: SA3Audio.patchSize, channels: SA3Audio.channels)
            let requestedSamples = Int((request.seconds * Double(SA3Audio.sampleRate)).rounded(.down))
            let keepSamples = min(audio.dim(2), max(1, requestedSamples))
            let trimmed = MLX.clip(audio[0..., 0..., 0..<keepSamples].asType(.float32), min: -1.0, max: 1.0)
            eval(trimmed)

            left = trimmed[0, 0, 0...].asArray(Float.self)
            right = trimmed[0, 1, 0...].asArray(Float.self)
        }
        Memory.clearCache()
        let t3ms = Int((CFAbsoluteTimeGetCurrent() - t3) * 1000)

        // Stage 4: Metrics & stereo 16-bit PCM WAV encoding
        let metrics = WAVEncoder.analyze(left: left, right: right)
        guard metrics.nonFiniteSamples == 0 else {
            throw SA3Error.nonFiniteAudio(metrics.nonFiniteSamples)
        }
        let wavData = WAVEncoder.encodeStereoPCM16(left: left, right: right, sampleRate: SA3Audio.sampleRate)
        let durationSeconds = Double(left.count) / Double(SA3Audio.sampleRate)
        let genSeconds = CFAbsoluteTimeGetCurrent() - totalStart

        let log = String(
            format: "yap-mlx: sa3 music generated %.2fs stereo WAV in %.2fs (t5=%dms dit=%dms same_s=%dms rms=%.1fdB lufs=%.1f peak=%.3f seed=%llu)\n",
            durationSeconds, genSeconds, t1ms, t2ms, t3ms,
            metrics.rmsDB, metrics.approxLUFS, metrics.peakLinear, seed)
        FileHandle.standardError.write(Data(log.utf8))

        return MusicGenerationResult(
            wavData: wavData,
            durationSeconds: durationSeconds,
            rmsDB: metrics.rmsDB,
            peakLinear: metrics.peakLinear,
            generationSeconds: genSeconds,
            seed: seed)
    }
}
