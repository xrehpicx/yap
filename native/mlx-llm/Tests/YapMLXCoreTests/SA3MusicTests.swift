import Foundation
import XCTest

@testable import YapMLXCore

final class SA3BundleAndCLITests: XCTestCase {
    func testBundlePathsOnlyRequireThreeTextToMusicFiles() throws {
        let paths = SA3BundlePaths.requiredComponents.map(\.relativePath)
        XCTAssertEqual(paths, [
            "dit_sm_music/model.safetensors",
            "same_s_decoder/model.safetensors",
            "t5gemma/model.safetensors",
        ])
        XCTAssertFalse(paths.contains { $0.contains("same_s_encoder") })
        XCTAssertEqual(SA3BundlePaths.expectedTotalBytes, 268_055_943 + 218_069_488 + 567_416_487)
        XCTAssertTrue(SA3BundlePaths.defaultCacheDir.path.hasSuffix("Library/Application Support/yap/models/sa3-small-music"))
    }

    func testBundleCacheStatusAndDeleteLifecycle() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sa3-bundle-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let bundle = SA3BundlePaths(root: tmp)
        XCTAssertFalse(bundle.isCached())
        XCTAssertEqual(bundle.cachedSizeBytes(), 0)

        // Create only 2 of 3 files -> still not cached.
        let payload = Data(repeating: 0xAB, count: 2048)
        for url in [bundle.ditWeightsURL, bundle.sameDecoderWeightsURL] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: url)
        }
        XCTAssertFalse(bundle.isCached())
        XCTAssertEqual(bundle.cachedSizeBytes(), 4096)

        // Add the 3rd file -> now cached.
        try FileManager.default.createDirectory(at: bundle.t5GemmaWeightsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: bundle.t5GemmaWeightsURL)
        XCTAssertTrue(bundle.isCached())
        XCTAssertEqual(bundle.cachedSizeBytes(), 6144)

        let status = bundle.status()
        XCTAssertTrue(status.cached)
        XCTAssertEqual(status.cachedBytes, 6144)
        XCTAssertEqual(status.model, SA3BundlePaths.defaultRepoID)

        // Delete cache -> clean removal.
        try bundle.deleteCache()
        XCTAssertFalse(bundle.isCached())
        XCTAssertEqual(bundle.cachedSizeBytes(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path))
    }

    func testMusicCLIFlagsDoNotRequireModel() throws {
        let dl = try CLIOptions.parse(["--download-music", "--music-cache-dir", "/tmp/sa3-c"])
        XCTAssertTrue(dl.downloadMusic)
        XCTAssertTrue(dl.isMusicCLIMode)
        XCTAssertEqual(dl.musicCacheDir.path, "/tmp/sa3-c")

        let st = try CLIOptions.parse(["--music-status"])
        XCTAssertTrue(st.musicStatus)

        let del = try CLIOptions.parse(["--delete-music"])
        XCTAssertTrue(del.deleteMusic)

        let gen = try CLIOptions.parse([
            "--generate-music", "warm ambient piano",
            "--seconds", "15",
            "--steps", "8",
            "--seed", "42",
            "--cfg", "1.0",
            "--output", "/tmp/out.wav",
        ])
        XCTAssertEqual(gen.generateMusicPrompt, "warm ambient piano")
        XCTAssertEqual(gen.musicSeconds, 15.0, accuracy: 1e-9)
        XCTAssertEqual(gen.musicSteps, 8)
        XCTAssertEqual(gen.musicSeed, 42)
        XCTAssertEqual(gen.musicCFGScale, 1.0, accuracy: 1e-9)
        XCTAssertEqual(gen.outputPath?.path, "/tmp/out.wav")
    }
}

final class SA3SentencePieceTests: XCTestCase {
    /// Builds a valid minimal SentencePiece `ModelProto` binary blob for testing the protobuf reader.
    private func encodeProto(
        pieces: [(text: String, score: Float, type: Int)],
        byteFallback: Bool = true,
        unkId: Int = 3,
        addDummyPrefix: Bool = false
    ) -> Data {
        func varint(_ value: UInt64) -> [UInt8] {
            var v = value
            var out: [UInt8] = []
            repeat {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                out.append(byte)
            } while v != 0
            return out
        }
        func tag(_ field: Int, _ wire: Int) -> [UInt8] {
            varint(UInt64((field << 3) | wire))
        }
        func lengthDelimited(_ field: Int, _ payload: [UInt8]) -> [UInt8] {
            tag(field, 2) + varint(UInt64(payload.count)) + payload
        }
        func float32LE(_ value: Float) -> [UInt8] {
            var v = value
            return withUnsafeBytes(of: &v) { Array($0) }
        }

        var root: [UInt8] = []
        for p in pieces {
            var msg: [UInt8] = []
            msg += lengthDelimited(1, Array(p.text.utf8))
            msg += tag(2, 5) + float32LE(p.score)
            msg += tag(3, 0) + varint(UInt64(p.type))
            root += lengthDelimited(1, msg)
        }

        // TrainerSpec (field 2): byte_fallback (35), unk_id (40)
        var trainer: [UInt8] = []
        trainer += tag(35, 0) + varint(byteFallback ? 1 : 0)
        trainer += tag(40, 0) + varint(UInt64(unkId))
        root += lengthDelimited(2, trainer)

        // NormalizerSpec (field 3): add_dummy_prefix (3)
        var normalizer: [UInt8] = []
        normalizer += tag(3, 0) + varint(addDummyPrefix ? 1 : 0)
        root += lengthDelimited(3, normalizer)

        return Data(root)
    }

    func testProtobufDecodeAndBPETokenization() throws {
        let proto = encodeProto(
            pieces: [
                ("<pad>", 0.0, 3),         // 0
                ("<eos>", 0.0, 3),         // 1
                ("<bos>", 0.0, 3),         // 2
                ("<unk>", 0.0, 2),         // 3
                ("w", -100.0, 1),          // 4
                ("a", -100.0, 1),          // 5
                ("r", -100.0, 1),          // 6
                ("m", -100.0, 1),          // 7
                ("wa", -10.0, 1),          // 8
                ("war", -5.0, 1),          // 9
                ("warm", -2.0, 1),         // 10
                ("▁", -100.0, 1),          // 11
                ("p", -100.0, 1),          // 12
                ("▁p", -15.0, 1),          // 13
                ("a", -999.0, 1),          // 14 (dup ignored in map or overwritten; avoid dup below)
                ("d", -100.0, 1),          // 15
                ("▁pa", -8.0, 1),          // 16
                ("▁pad", -1.0, 1),         // 17
                ("<0x21>", -50.0, 6),      // 18 ('!' = 0x21 byte fallback)
            ].filter { $0.score != -999.0 },
            byteFallback: true,
            unkId: 3,
            addDummyPrefix: false
        )

        let model = try SA3SentencePieceModel(data: proto)
        XCTAssertEqual(model.pieces.count, 18)
        XCTAssertTrue(model.byteFallback)
        XCTAssertEqual(model.unkId, 3)
        XCTAssertFalse(model.addDummyPrefix)
        XCTAssertEqual(model.pieces[10].text, "warm")
        XCTAssertEqual(model.pieces[10].score, -2.0, accuracy: 1e-6)
        XCTAssertEqual(model.pieces[17].type, .byte)

        let tokenizer = SA3SentencePieceTokenizer(model: model)
        // "warm pad!" -> ["warm"(10), "▁pad"(16), "<0x21>"(17)]
        XCTAssertEqual(tokenizer.encodeAsIds("warm pad!"), [10, 16, 17])
        XCTAssertEqual(tokenizer.encodeAsIds(""), [])
    }

    func testRejectsTruncatedProtobuf() {
        let bad = Data([0x0A, 0x10, 0x01, 0x02]) // field 1 length=16, only 2 bytes present
        XCTAssertThrowsError(try SA3SentencePieceModel(data: bad)) { err in
            XCTAssertEqual(err as? SA3SentencePieceModel.ParseError, .unexpectedEnd)
        }
    }
}

final class SA3MusicAPIAndWAVTests: XCTestCase {
    func testDecodesMusicRequestAndDefaults() throws {
        let req = try MusicGenerationRequest.decode(
            Data(#"{"prompt":"soft ambient cello","seconds":15,"seed":1234,"steps":8}"#.utf8))
        XCTAssertEqual(req.prompt, "soft ambient cello")
        XCTAssertEqual(req.seconds, 15.0, accuracy: 1e-9)
        XCTAssertEqual(req.seed, 1234)
        XCTAssertEqual(req.steps, 8)
        XCTAssertEqual(req.cfgScale, 1.0, accuracy: 1e-9)
        XCTAssertFalse(req.statusOnly)

        let defaults = try MusicGenerationRequest.decode(Data(#"{"prompt":"lo-fi Rhodes"}"#.utf8))
        XCTAssertEqual(defaults.seconds, SA3Audio.defaultSeconds)
        XCTAssertEqual(defaults.steps, SA3Audio.defaultSteps)
        XCTAssertNil(defaults.seed)

        let statusReq = try MusicGenerationRequest.decode(Data(#"{"status":true}"#.utf8))
        XCTAssertTrue(statusReq.statusOnly)
    }

    func testRejectsInvalidMusicRequests() {
        XCTAssertThrowsError(try MusicGenerationRequest.decode(Data("[]".utf8)))
        XCTAssertThrowsError(try MusicGenerationRequest.decode(Data(#"{"prompt":"   "}"#.utf8)))
        XCTAssertThrowsError(try MusicGenerationRequest.decode(Data(#"{"prompt":"ok","seconds":0.2}"#.utf8)))
        XCTAssertThrowsError(try MusicGenerationRequest.decode(Data(#"{"prompt":"ok","seconds":999}"#.utf8)))
        XCTAssertThrowsError(try MusicGenerationRequest.decode(Data(#"{"prompt":"ok","steps":0}"#.utf8)))
    }

    func testWAVEncodingHeaderAndMetrics() throws {
        let sampleRate = SA3Audio.sampleRate
        let frames = 4410 // 0.1s
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let phase = 2.0 * Float.pi * 440.0 * Float(i) / Float(sampleRate)
            left[i] = 0.5 * sin(phase)
            right[i] = 0.5 * cos(phase)
        }

        let metrics = WAVEncoder.analyze(left: left, right: right)
        XCTAssertEqual(metrics.nonFiniteSamples, 0)
        XCTAssertEqual(metrics.clippedSamples, 0)
        XCTAssertEqual(metrics.peakLinear, 0.5, accuracy: 1e-3)
        // RMS of amplitude 0.5 sine/cosine is 0.5 / sqrt(2) ~= 0.35355 -> -9.03 dBFS
        XCTAssertEqual(metrics.rmsDB, -9.03, accuracy: 0.1)

        let wav = WAVEncoder.encodeStereoPCM16(left: left, right: right, sampleRate: sampleRate)
        XCTAssertEqual(wav.count, 44 + frames * 4)
        XCTAssertEqual(String(decoding: wav[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: wav[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(String(decoding: wav[36..<40], as: UTF8.self), "data")

        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(wav[offset]) | (UInt16(wav[offset + 1]) << 8)
        }
        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(wav[offset])
                | (UInt32(wav[offset + 1]) << 8)
                | (UInt32(wav[offset + 2]) << 16)
                | (UInt32(wav[offset + 3]) << 24)
        }

        XCTAssertEqual(readUInt32LE(4), UInt32(36 + frames * 4))
        XCTAssertEqual(readUInt16LE(20), 1)                  // PCM format
        XCTAssertEqual(readUInt16LE(22), 2)                  // stereo
        XCTAssertEqual(readUInt32LE(24), UInt32(sampleRate)) // 44100 Hz
        XCTAssertEqual(readUInt32LE(28), UInt32(sampleRate * 4))
        XCTAssertEqual(readUInt16LE(32), 4)                  // block align
        XCTAssertEqual(readUInt16LE(34), 16)                 // bits per sample
        XCTAssertEqual(readUInt32LE(40), UInt32(frames * 4))
    }

    func testArchitectureConfigAndShapeSanity() {
        // DiT-Small dims
        XCTAssertEqual(DiTSmallDims.numHeads * DiTSmallDims.headDim, DiTSmallDims.embedDim)
        XCTAssertEqual(DiTSmallDims.embedDim, 1024)
        XCTAssertEqual(DiTSmallDims.depth, 20)
        XCTAssertEqual(DiTSmallDims.ffInner, 4096)
        XCTAssertEqual(DiTSmallDims.embedDim % DiTSmallDims.quantizationGroupSize, 0)
        XCTAssertEqual(DiTSmallDims.ffInner % DiTSmallDims.quantizationGroupSize, 0)
        XCTAssertEqual(DiTSmallDims.ioChannels % DiTSmallDims.quantizationGroupSize, 0)
        // localAddCondDim = 257 is NOT divisible by 64 -> stays FP16 Linear
        XCTAssertNotEqual(DiTSmallDims.localAddCondDim % DiTSmallDims.quantizationGroupSize, 0)

        // SAME-S decoder dims (verified against Stability-AI same_s_decoder.py)
        XCTAssertEqual(SAMESDims.numHeads * SAMESDims.headDim, SAMESDims.dim)
        XCTAssertEqual(SAMESDims.dim, 768)
        XCTAssertEqual(SAMESDims.numBlocks, 6)
        XCTAssertEqual(SAMESDims.ffInner, 2304)
        XCTAssertEqual(SAMESDims.sinusoidalBlocks, 0)
        for idx in 0..<SAMESDims.numBlocks {
            XCTAssertFalse(SAMESDims.useSinusoidalGate(blockIndex: idx))
        }
        XCTAssertEqual(SAMESDims.effectiveChunk, 34)
        XCTAssertEqual(SAMESDims.shift, 17)
        XCTAssertEqual(SAMESDims.mappingKernelSize, 3)
        XCTAssertEqual((SAMESDims.defaultDecodeChunk + 2 * SAMESDims.defaultDecodeOverlap) % 2, 0)

        // Audio / latent math
        XCTAssertEqual(SA3Audio.computeTLat(seconds: 15.0), 162) // ceil(15 * 44100 / 4096) = ceil(161.499) = 162
        XCTAssertEqual(SA3Audio.computeTLat(seconds: 30.0), 323) // ceil(30 * 44100 / 4096) = ceil(322.998) = 323
        XCTAssertEqual(SAMESDims.outChannels, SA3Audio.channels * SA3Audio.patchSize)
    }

    func testLoopbackServerMusicEndpointEndToEnd() async throws {
        let chatEngine = FakeEngine()
        let musicEngine = FakeMusicEngine()
        let server = LoopbackServer(engine: chatEngine, musicEngine: musicEngine)
        let port = try await server.start(port: 0)
        defer { server.stop() }

        // GET /v1/audio/music -> JSON status
        let (stData, stResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/v1/audio/music")!)
        XCTAssertEqual((stResp as? HTTPURLResponse)?.statusCode, 200)
        let stJSON = try JSONSerialization.jsonObject(with: stData) as? [String: Any]
        XCTAssertEqual(stJSON?["cached"] as? Bool, true)

        // POST /v1/audio/music with status:true -> JSON status
        var statusReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/audio/music")!)
        statusReq.httpMethod = "POST"
        statusReq.httpBody = Data(#"{"status":true}"#.utf8)
        let (pstData, pstResp) = try await URLSession.shared.data(for: statusReq)
        XCTAssertEqual((pstResp as? HTTPURLResponse)?.statusCode, 200)
        let pstJSON = try JSONSerialization.jsonObject(with: pstData) as? [String: Any]
        XCTAssertEqual(pstJSON?["model"] as? String, SA3BundlePaths.defaultRepoID)

        // POST /v1/audio/music -> audio/wav + metadata headers
        var genReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/audio/music")!)
        genReq.httpMethod = "POST"
        genReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        genReq.httpBody = Data(#"{"prompt":"ambient synth pad","seconds":2,"seed":7,"steps":4}"#.utf8)
        let (wavData, wavResp) = try await URLSession.shared.data(for: genReq)
        let http = try XCTUnwrap(wavResp as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), "audio/wav")
        XCTAssertEqual(http.value(forHTTPHeaderField: "X-Audio-Duration"), "2.000")
        XCTAssertEqual(http.value(forHTTPHeaderField: "X-Audio-RMS-DB"), "-18.50")
        XCTAssertNotNil(http.value(forHTTPHeaderField: "X-Gen-Seconds"))
        XCTAssertEqual(http.value(forHTTPHeaderField: "X-Audio-Seed"), "7")
        XCTAssertEqual(String(decoding: wavData.prefix(4), as: UTF8.self), "RIFF")
    }
}

actor FakeMusicEngine: MusicEngine {
    func status() async -> MusicModelStatus {
        MusicModelStatus(
            model: SA3BundlePaths.defaultRepoID,
            cached: true,
            cachedBytes: SA3BundlePaths.expectedTotalBytes,
            expectedBytes: SA3BundlePaths.expectedTotalBytes,
            cacheDir: "/tmp/fake-sa3")
    }

    func generate(_ request: MusicGenerationRequest) async throws -> MusicGenerationResult {
        let frames = Int(request.seconds * Double(SA3Audio.sampleRate))
        let wav = WAVEncoder.encodeStereoPCM16(
            left: [Float](repeating: 0.1, count: min(frames, 1024)),
            right: [Float](repeating: -0.1, count: min(frames, 1024)))
        return MusicGenerationResult(
            wavData: wav,
            durationSeconds: request.seconds,
            rmsDB: -18.5,
            peakLinear: 0.1,
            generationSeconds: 0.42,
            seed: request.seed ?? 99)
    }
}
