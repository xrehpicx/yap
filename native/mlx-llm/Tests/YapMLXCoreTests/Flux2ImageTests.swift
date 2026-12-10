import Foundation
import Testing
@testable import YapMLXCore

// MARK: - Fake Image Engine for LoopbackServer HTTP Tests

private actor FakeImageEngine: ImageEngine {
    let modelStatus: ImageModelStatus
    var lastRequest: ImageGenerationRequest?
    var shouldFail = false

    init(cached: Bool = true) {
        self.modelStatus = ImageModelStatus(
            model: Flux2BundlePaths.defaultRepoID,
            license: Flux2BundlePaths.license,
            cached: cached,
            sizeBytes: cached ? Flux2BundlePaths.expectedTotalBytes : 0,
            expectedBytes: Flux2BundlePaths.expectedTotalBytes,
            cacheDir: "/tmp/fake-flux2")
    }

    func setShouldFail(_ fail: Bool) {
        shouldFail = fail
    }

    func status() async -> ImageModelStatus {
        modelStatus
    }

    func generate(_ request: ImageGenerationRequest) async throws -> ImageGenerationResult {
        lastRequest = request
        if shouldFail {
            struct FakeError: LocalizedError {
                var errorDescription: String? { "simulated image failure" }
            }
            throw FakeError()
        }
        // Minimal valid 8-byte PNG signature + dummy payload for framing verification.
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        return ImageGenerationResult(
            pngData: fakePNG,
            width: request.width,
            height: request.height,
            steps: request.steps,
            seed: request.seed ?? 42,
            sanitizedPrompt: Flux2PromptGuardrail.sanitize(request.prompt),
            generationSeconds: 2.345,
            peakMemoryGB: 2.78,
            savedPath: request.outputPath)
    }
}

private struct NoopChatEngine: ChatEngine {
    let modelID = "test/noop"
    func isLoaded() async -> Bool { false }
    func load() async throws {}
    func generate(_ request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func unload() async {}
}

// MARK: - Sigma Schedule Parity Tests (Verified Against mflux FLUX.2-Klein-4B)

@Test func flux2SchedulerMatchesMfluxExact512x512Values() {
    // 1-step schedule
    let s1 = Flux2Scheduler.buildSchedule(width: 512, height: 512, steps: 1)
    #expect(s1.timesteps.count == 1)
    #expect(s1.sigmas.count == 2)
    #expect(abs(s1.timesteps[0] - 1000.0) < 1e-4)
    #expect(abs(s1.sigmas[0] - 1.0) < 1e-6)
    #expect(abs(s1.sigmas[1] - 0.0) < 1e-6)

    // 2-step schedule (default): mflux gives timesteps=[1000.0, 885.439636], sigmas=[1.0, 0.88543963, 0.0]
    let s2 = Flux2Scheduler.buildSchedule(width: 512, height: 512, steps: 2)
    #expect(s2.timesteps.count == 2)
    #expect(s2.sigmas.count == 3)
    #expect(abs(s2.timesteps[0] - 1000.0) < 1e-3)
    #expect(abs(s2.timesteps[1] - 885.439636) < 0.01)
    #expect(abs(s2.sigmas[0] - 1.0) < 1e-5)
    #expect(abs(s2.sigmas[1] - 0.88543963) < 1e-4)
    #expect(abs(s2.sigmas[2] - 0.0) < 1e-6)

    // 4-step schedule: mflux gives [1.0, 0.95808536, 0.88398182, 0.71749657, 0.0]
    let s4 = Flux2Scheduler.buildSchedule(width: 512, height: 512, steps: 4)
    #expect(s4.sigmas.count == 5)
    #expect(abs(s4.sigmas[1] - 0.95808536) < 1e-4)
    #expect(abs(s4.sigmas[2] - 0.88398182) < 1e-4)
    #expect(abs(s4.sigmas[3] - 0.71749657) < 1e-4)
    #expect(abs(s4.sigmas[4] - 0.0) < 1e-6)
}

@Test func flux2DimensionSanitizationRoundsToMultipleOf16() {
    #expect(Flux2ImageDefaults.sanitizeDimension(512) == 512)
    #expect(Flux2ImageDefaults.sanitizeDimension(520) == 512)
    #expect(Flux2ImageDefaults.sanitizeDimension(50) == 128)
    #expect(Flux2ImageDefaults.sanitizeDimension(2048) == 1024)
}

// MARK: - Strict Non-Human Prompt Guardrail Tests

@Test func flux2PromptGuardrailStripsHumanReferences() {
    let raw = "A portrait of a smiling woman and man holding coffee, human hands and faces in a crowd"
    #expect(Flux2PromptGuardrail.containsHumanReference(raw))
    let sanitized = Flux2PromptGuardrail.sanitize(raw)
    let lower = sanitized.lowercased()

    // Ensure affirmative human nouns were replaced (not merely suffixed).
    let beforeSuffix = lower.components(separatedBy: "strictly uninhabited").first ?? lower
    for forbidden in ["portrait", "smiling", "woman", "man", "holding", "human", "hands", "faces", "crowd"] {
        #expect(!beforeSuffix.contains(forbidden), "Expected '\(forbidden)' to be sanitized out of: \(beforeSuffix)")
    }
    #expect(lower.contains("strictly uninhabited"))
    #expect(lower.contains("no people"))
    #expect(lower.contains("no humans"))
    #expect(lower.contains("no faces"))
}

@Test func flux2PromptGuardrailPreservesArchitecturalPromptsAndNegations() {
    let raw = "Fluted travertine concrete wall and brushed bronze shelf in warm morning sunlight, no people, no text"
    #expect(!Flux2PromptGuardrail.containsHumanReference(raw))
    let sanitized = Flux2PromptGuardrail.sanitize(raw)
    #expect(sanitized.contains("Fluted travertine concrete wall"))
    #expect(sanitized.contains("brushed bronze shelf"))
    #expect(sanitized.contains("strictly uninhabited still life"))
    #expect(sanitized.contains("no people"))
}

@Test func flux2PromptGuardrailHandlesEmptyPrompt() {
    let sanitized = Flux2PromptGuardrail.sanitize("   \n  ")
    #expect(sanitized.contains("travertine"))
    #expect(sanitized.contains("no humans"))
}

// MARK: - CLI Flag Parsing Tests

@Test func cliParsesGenerateImageFlags() throws {
    let opts = try CLIOptions.parse([
        "--generate-image",
        "--model", "/tmp/flux2-model",
        "--prompt", "Obsidian crystal pyramid in studio light",
        "--output", "/tmp/out.png",
        "--steps", "2",
        "--width", "512",
        "--height", "512",
        "--seed", "42",
    ])
    #expect(opts.generateImage)
    #expect(opts.isImageCLIMode)
    #expect(opts.imageModelPath?.path == "/tmp/flux2-model")
    #expect(opts.imagePrompt == "Obsidian crystal pyramid in studio light")
    #expect(opts.outputPath?.path == "/tmp/out.png")
    #expect(opts.imageSteps == 2)
    #expect(opts.imageWidth == 512)
    #expect(opts.imageHeight == 512)
    #expect(opts.imageSeed == 42)
}

@Test func cliParsesImageManagementFlagsWithoutModel() throws {
    let statusOpts = try CLIOptions.parse(["--image-status", "--image-cache-dir", "/tmp/img-cache"])
    #expect(statusOpts.imageStatus)
    #expect(statusOpts.imageCacheDir.path == "/tmp/img-cache")

    let dlOpts = try CLIOptions.parse(["--download-image"])
    #expect(dlOpts.downloadImage)

    let delOpts = try CLIOptions.parse(["--delete-image"])
    #expect(delOpts.deleteImage)

    let inlinePromptOpts = try CLIOptions.parse(["--generate-image", "Basalt sea cliffs at twilight"])
    #expect(inlinePromptOpts.generateImage)
    #expect(inlinePromptOpts.imagePrompt == "Basalt sea cliffs at twilight")
    #expect(inlinePromptOpts.imageSteps == 2)
}

@Test func cliRejectsGenerateImageWithoutPromptOrBadSteps() {
    #expect(throws: CLIOptions.ParseError.missingValue("--prompt")) {
        _ = try CLIOptions.parse(["--generate-image", "--output", "/tmp/x.png"])
    }
    #expect(throws: CLIOptions.ParseError.invalidValue("--steps", "20")) {
        _ = try CLIOptions.parse(["--generate-image", "--prompt", "stone cube", "--steps", "20"])
    }
}

// MARK: - HTTP Request Decoding & LoopbackServer Endpoint Tests

@Test func imageGenerationRequestDecodesValidAndRejectsInvalidJSON() throws {
    let payload = Data(#"{"prompt":"travertine monolith","size":"512x512","steps":2,"seed":7,"response_format":"png"}"#.utf8)
    let req = try ImageGenerationRequest.decode(payload)
    #expect(req.prompt == "travertine monolith")
    #expect(req.width == 512)
    #expect(req.height == 512)
    #expect(req.steps == 2)
    #expect(req.seed == 7)
    #expect(req.responseFormat == "png")

    let statusOnly = try ImageGenerationRequest.decode(Data(#"{"status_only":true}"#.utf8))
    #expect(statusOnly.statusOnly)

    #expect(throws: ImageGenerationRequest.DecodeError.missingPrompt) {
        _ = try ImageGenerationRequest.decode(Data(#"{"prompt":"  "}"#.utf8))
    }
    #expect(throws: ImageGenerationRequest.DecodeError.invalidJSON) {
        _ = try ImageGenerationRequest.decode(Data("not json".utf8))
    }
}

@Test func loopbackServerServesImageStatusAndGenerations() async throws {
    let fakeImage = FakeImageEngine(cached: true)
    let server = LoopbackServer(engine: NoopChatEngine(), imageEngine: fakeImage)
    let port = try await server.start(port: 0)
    defer { server.stop() }

    // 1. GET /v1/images/status
    let statusURL = URL(string: "http://127.0.0.1:\(port)/v1/images/status")!
    let (statusData, statusResp) = try await URLSession.shared.data(from: statusURL)
    let statusHTTP = try #require(statusResp as? HTTPURLResponse)
    #expect(statusHTTP.statusCode == 200)
    let statusObj = try #require(JSONSerialization.jsonObject(with: statusData) as? [String: Any])
    #expect(statusObj["model"] as? String == Flux2BundlePaths.defaultRepoID)
    #expect(statusObj["license"] as? String == "Apache-2.0")
    #expect(statusObj["cached"] as? Bool == true)

    // 2. POST /v1/images/generations (binary PNG response)
    let genURL = URL(string: "http://127.0.0.1:\(port)/v1/images/generations")!
    var pngReq = URLRequest(url: genURL)
    pngReq.httpMethod = "POST"
    pngReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
    pngReq.httpBody = Data(#"{"prompt":"Brushed bronze monolith","width":512,"height":512,"steps":2,"seed":42}"#.utf8)
    let (pngData, pngResp) = try await URLSession.shared.data(for: pngReq)
    let pngHTTP = try #require(pngResp as? HTTPURLResponse)
    #expect(pngHTTP.statusCode == 200)
    #expect(pngHTTP.value(forHTTPHeaderField: "Content-Type") == "image/png")
    #expect(pngHTTP.value(forHTTPHeaderField: "X-Image-Width") == "512")
    #expect(pngHTTP.value(forHTTPHeaderField: "X-Image-Seed") == "42")
    #expect(pngData.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))

    // 3. POST /v1/images/generations (JSON path metadata response)
    var pathReq = URLRequest(url: genURL)
    pathReq.httpMethod = "POST"
    pathReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
    pathReq.httpBody = Data(#"{"prompt":"Basalt cliff at dusk","output_path":"/tmp/test-cover.png","response_format":"path"}"#.utf8)
    let (pathData, pathResp) = try await URLSession.shared.data(for: pathReq)
    let pathHTTP = try #require(pathResp as? HTTPURLResponse)
    #expect(pathHTTP.statusCode == 200)
    let pathObj = try #require(JSONSerialization.jsonObject(with: pathData) as? [String: Any])
    #expect(pathObj["status"] as? String == "ok")
    #expect(pathObj["path"] as? String == "/tmp/test-cover.png")
    #expect(pathObj["width"] as? Int == 512)
}
