import Foundation
import XCTest

@testable import yap_helper

final class LocalLLMModelChoiceTests: XCTestCase {
    private let gb: UInt64 = 1024 * 1024 * 1024

    func testAutoTiersByPhysicalMemory() {
        XCTAssertEqual(LocalLLMModelChoice.recommended(forPhysicalMemory: 8 * gb), .qwen35_08b)
        XCTAssertEqual(LocalLLMModelChoice.recommended(forPhysicalMemory: 16 * gb - 1), .qwen35_08b)
        XCTAssertEqual(LocalLLMModelChoice.recommended(forPhysicalMemory: 16 * gb), .gemma4_e2b)
        XCTAssertEqual(LocalLLMModelChoice.recommended(forPhysicalMemory: 36 * gb), .gemma4_e2b)
        XCTAssertEqual(LocalLLMModelChoice.recommended(forPhysicalMemory: 128 * gb), .gemma4_e2b)
    }

    func testResolvedKeepsExplicitChoices() {
        XCTAssertEqual(LocalLLMModelChoice.auto.resolved(physicalMemory: 8 * gb), .qwen35_08b)
        XCTAssertEqual(LocalLLMModelChoice.auto.resolved(physicalMemory: 36 * gb), .gemma4_e2b)
        for model in LocalLLMModelChoice.models {
            XCTAssertEqual(model.resolved(physicalMemory: 8 * gb), model)
        }
    }

    func testCatalog() {
        XCTAssertEqual(LocalLLMModelChoice.allCases.count, 5)
        XCTAssertEqual(LocalLLMModelChoice.models, [.qwen35_08b, .gemma4_e2b, .lfm25_8b_moe, .lfm25_12b_gguf])
        XCTAssertEqual(LocalLLMModelChoice.qwen35_08b.mlxRepoID, "mlx-community/Qwen3.5-0.8B-4bit")
        XCTAssertEqual(LocalLLMModelChoice.gemma4_e2b.mlxRepoID, "mlx-community/gemma-4-e2b-it-4bit")
        XCTAssertEqual(LocalLLMModelChoice.lfm25_8b_moe.mlxRepoID, "mlx-community/LFM2.5-8B-A1B-MLX-4bit")
        XCTAssertNil(LocalLLMModelChoice.lfm25_12b_gguf.mlxRepoID)
        XCTAssertNil(LocalLLMModelChoice.auto.mlxRepoID)
        XCTAssertEqual(LocalLLMModelChoice.lfm25_12b_gguf.engine, .llamaServer)
        XCTAssertEqual(LocalLLMModelChoice.gemma4_e2b.engine, .mlx)
        XCTAssertEqual(LocalLLMModelChoice.qwen35_08b.minRAMGB, 8)
        XCTAssertEqual(LocalLLMModelChoice.gemma4_e2b.minRAMGB, 16)
        XCTAssertEqual(LocalLLMModelChoice.lfm25_8b_moe.minRAMGB, 24)
        XCTAssertEqual(LocalLLMModelChoice.qwen35_08b.approxRAMGB, 0.7)
        XCTAssertEqual(LocalLLMModelChoice.gemma4_e2b.approxRAMGB, 2.8)
        XCTAssertEqual(LocalLLMModelChoice.lfm25_8b_moe.approxRAMGB, 5.0)
        XCTAssertEqual(LocalLLMModelChoice.allCases.filter(\.requiresNoThinkPrefill), [.lfm25_8b_moe])
        XCTAssertEqual(LocalLLMModelChoice.gemma4_e2b.displayName, "Gemma 4 E2B (4-bit)")
    }

    func testFitsAndGigabytes() {
        XCTAssertEqual(LocalLLMModelChoice.gigabytes(38_654_705_664), 36)
        XCTAssertTrue(LocalLLMModelChoice.lfm25_8b_moe.fits(physicalMemory: 24 * gb))
        XCTAssertFalse(LocalLLMModelChoice.lfm25_8b_moe.fits(physicalMemory: 16 * gb))
        XCTAssertTrue(LocalLLMModelChoice.qwen35_08b.fits(physicalMemory: 8 * gb))
    }

    func testCodableRawValues() throws {
        let data = try JSONEncoder().encode([LocalLLMModelChoice.gemma4_e2b, .auto])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"["gemma4-e2b","auto"]"#)
        XCTAssertEqual(try JSONDecoder().decode([LocalLLMModelChoice].self, from: data), [.gemma4_e2b, .auto])
    }

    func testCacheDirectoryLayout() {
        let dir = LocalLLMPaths.mlxDirectory(for: "mlx-community/Qwen3.5-0.8B-4bit")
        XCTAssertTrue(dir.path.hasSuffix("Library/Application Support/yap/models/mlx/mlx-community/Qwen3.5-0.8B-4bit"))
    }
}

final class LocalLLMConfigTests: XCTestCase {
    func testOldConfigWithoutKeyDefaultsToAuto() throws {
        let old = #"{"hotkey":"fn","localPolish":true,"history":false}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(old.utf8))
        XCTAssertEqual(config.localLLMModel, .auto)
        XCTAssertTrue(config.localPolish)
        XCTAssertFalse(config.history)
    }

    func testUnknownModelFallsBackWithoutWipingOtherKeys() throws {
        let json = #"{"localLLMModel":"some-future-model","history":false}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        XCTAssertEqual(config.localLLMModel, .auto)
        XCTAssertFalse(config.history)
    }

    func testRoundTrip() throws {
        var config = Config()
        config.localLLMModel = .lfm25_8b_moe
        let data = try JSONEncoder().encode(config)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["localLLMModel"] as? String, "lfm2.5-8b-a1b")
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: data).localLLMModel, .lfm25_8b_moe)
    }
}

final class SpeechRewriterEngineTests: XCTestCase {
    private let gb: UInt64 = 1024 * 1024 * 1024
    private let mlx = URL(fileURLWithPath: "/Applications/Yap.app/Contents/MacOS/yap-mlx")
    private let messages = [["role": "user", "content": "hi"]]

    func testBackendPrefersMLX() {
        XCTAssertEqual(
            SpeechRewriter.backend(for: .auto, mlxBinary: mlx, llamaServer: "/opt/homebrew/bin/llama-server", physicalMemory: 36 * gb),
            .mlx(model: .gemma4_e2b, binary: mlx))
        XCTAssertEqual(
            SpeechRewriter.backend(for: .auto, mlxBinary: mlx, llamaServer: nil, physicalMemory: 8 * gb),
            .mlx(model: .qwen35_08b, binary: mlx))
    }

    func testBackendFallsBackToLlamaServer() {
        // Explicit legacy pick.
        XCTAssertEqual(
            SpeechRewriter.backend(for: .lfm25_12b_gguf, mlxBinary: mlx, llamaServer: "/usr/local/bin/llama-server"),
            .llamaServer(binary: "/usr/local/bin/llama-server"))
        // No bundled helper.
        XCTAssertEqual(
            SpeechRewriter.backend(for: .gemma4_e2b, mlxBinary: nil, llamaServer: "/usr/local/bin/llama-server"),
            .llamaServer(binary: "/usr/local/bin/llama-server"))
        XCTAssertNil(SpeechRewriter.backend(for: .gemma4_e2b, mlxBinary: nil, llamaServer: nil))
        XCTAssertNil(SpeechRewriter.backend(for: .lfm25_12b_gguf, mlxBinary: mlx, llamaServer: nil))
    }

    func testMLXRequestBody() {
        let body = SpeechRewriter.requestBody(
            messages: messages, maxTokens: 28, temperature: 0, stream: false,
            backend: .mlx(model: .gemma4_e2b, binary: mlx))
        XCTAssertEqual(body["model"] as? String, "mlx-community/gemma-4-e2b-it-4bit")
        XCTAssertEqual(body["enable_thinking"] as? Bool, false)
        XCTAssertEqual(body["max_tokens"] as? Int, 28)
        XCTAssertEqual(body["stream"] as? Bool, false)
        XCTAssertNil(body["assistant_prefill"])
        XCTAssertNil(body["cache_prompt"])
    }

    func testLFMMoEGetsNoThinkPrefill() {
        let body = SpeechRewriter.requestBody(
            messages: messages, maxTokens: 64, temperature: 0.1, stream: true,
            backend: .mlx(model: .lfm25_8b_moe, binary: mlx))
        XCTAssertEqual(body["assistant_prefill"] as? String, "<think>\n</think>\n")
        XCTAssertEqual(body["enable_thinking"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(body))
    }

    func testLlamaServerBodyKeepsPromptCache() {
        let body = SpeechRewriter.requestBody(
            messages: messages, maxTokens: 4, temperature: 0, stream: false,
            backend: .llamaServer(binary: "/opt/homebrew/bin/llama-server"))
        XCTAssertEqual(body["model"] as? String, "local")
        XCTAssertEqual(body["cache_prompt"] as? Bool, true)
        XCTAssertNil(body["assistant_prefill"])
        XCTAssertNil(body["enable_thinking"])
    }

    func testReadyLineParsing() {
        XCTAssertEqual(LineCollector.parseReady("READY 127.0.0.1:58963"), 58963)
        XCTAssertNil(LineCollector.parseReady("READY 0.0.0.0:1"))
        XCTAssertNil(LineCollector.parseReady("READY 127.0.0.1:0"))
        let collector = LineCollector()
        collector.append(Data("yap-mlx starting\nREADY 127.0".utf8))
        XCTAssertNil(collector.readyPort())
        collector.append(Data(".0.1:4242\n".utf8))
        XCTAssertEqual(collector.readyPort(), 4242)
    }

    func testOpenLoopPrompt() {
        let messages = SpeechRewriter.openLoopMessages(
            rawClause: "I have to send this to my manager",
            contextTurns: ["", "Priya: the Q4 benchmark deck is done"],
            sessionTitle: "Q4 planning")
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"], "system")
        let user = messages[1]["content"] ?? ""
        XCTAssertTrue(user.contains("Conversation: Q4 planning"))
        XCTAssertTrue(user.contains("- Priya: the Q4 benchmark deck is done"))
        XCTAssertTrue(user.hasSuffix("Commitment: I have to send this to my manager"))
        XCTAssertEqual(SpeechRewriter.openLoopMaxTokens, 28)
    }

    func testOpenLoopSanitizer() {
        XCTAssertEqual(SpeechRewriter.sanitizeOpenLoop("Send the Q4 benchmark deck to my manager."), "Send the Q4 benchmark deck to my manager")
        XCTAssertEqual(SpeechRewriter.sanitizeOpenLoop("\n\"Action item: send Q4 deck to manager\"\nextra"), "Send Q4 deck to manager")
        XCTAssertEqual(SpeechRewriter.sanitizeOpenLoop("- Book the venue"), "Book the venue")
        XCTAssertNil(SpeechRewriter.sanitizeOpenLoop("   "))
        XCTAssertNil(SpeechRewriter.sanitizeOpenLoop(String(repeating: "word ", count: 30)))
    }

    func testResolveOpenLoopStaysColdWhenEngineIsNotRunning() async {
        // Never starts an engine on its own: returns immediately with nil.
        let started = Date()
        let result = await SpeechRewriter().resolveOpenLoop(
            rawClause: "I have to send this to my manager", contextTurns: [], sessionTitle: "")
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }
}

/// Starting the engine for work that may never come. The "engine" is a shell script that stays up
/// and never says it is ready, so nothing here loads a model or reaches the network.
final class EnginePrewarmTests: XCTestCase {
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _cached = true
        private var _model = LocalLLMModelChoice.gemma4_e2b
        private var _downloads = 0
        private var _wanted = true
        let directory: URL
        var launches: URL { directory.appendingPathComponent("launches") }

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("yap-prewarm-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = "#!/bin/sh\necho \"$2\" >> \"\(launches.path)\"\nexec sleep 20\n"
            try script.write(to: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        }

        var binary: URL { directory.appendingPathComponent("engine") }
        var cached: Bool { get { lock.withLock { _cached } } set { lock.withLock { _cached = newValue } } }
        var model: LocalLLMModelChoice { get { lock.withLock { _model } } set { lock.withLock { _model = newValue } } }
        var wanted: Bool { get { lock.withLock { _wanted } } set { lock.withLock { _wanted = newValue } } }
        var downloads: Int { lock.withLock { _downloads } }
        var launched: Int {
            ((try? String(contentsOf: launches, encoding: .utf8)) ?? "").split(separator: "\n").count
        }

        func engine() -> SpeechRewriter {
            SpeechRewriter(setup: SpeechRewriter.Setup(
                backend: { .mlx(model: self.model, binary: self.binary) },
                isCached: { _ in self.cached },
                downloadMLX: { _, _ in
                    self.lock.withLock { self._downloads += 1 }
                    return false
                },
                downloadGGUF: { _ in self.lock.withLock { self._downloads += 1 } }))
        }
    }

    private func makeWorld() throws -> World {
        let world = try World()
        addTeardownBlock { try? FileManager.default.removeItem(at: world.directory) }
        return world
    }

    func testAPrewarmNeverDownloadsWeightsThatAreNotThere() async throws {
        let world = try makeWorld()
        world.cached = false
        let engine = world.engine()
        let none = await engine.prewarm(while: { true })
        XCTAssertNil(none)
        let ready = await engine.ensureReady(maxWaitSeconds: 5, allowDownload: false)
        XCTAssertFalse(ready)
        XCTAssertEqual(world.downloads, 0)

        // Somebody who may download still does.
        let asked = await engine.ensureReady(maxWaitSeconds: 5)
        XCTAssertFalse(asked)
        XCTAssertEqual(world.downloads, 1)
        XCTAssertEqual(world.launched, 0)
    }

    func testAPrewarmRefusesToDownloadWeightsThatVanishBeforeItStarts() async throws {
        let world = try makeWorld()
        let engine = world.engine()
        // There when it is asked for, gone by the last look before the launch.
        let task = await engine.prewarm(while: {
            world.cached = false
            return true
        })
        let started = await task?.value
        XCTAssertEqual(started, false)
        XCTAssertEqual(world.downloads, 0)
        XCTAssertEqual(world.launched, 0)

        // It was no failure, so the next one is not held back.
        world.cached = true
        world.wanted = false
        let next = await engine.prewarm(while: { world.wanted })
        XCTAssertNotNil(next)
        _ = await next?.value
    }

    func testAPrewarmIsNotStartedForAnotherModelOrOnceItIsNotWanted() async throws {
        let world = try makeWorld()
        let engine = world.engine()
        let switched = await engine.prewarm(while: {
            world.model = .qwen35_08b
            return true
        })
        let first = await switched?.value
        XCTAssertEqual(first, false)
        let dictating = await engine.prewarm(while: { false })
        let second = await dictating?.value
        XCTAssertEqual(second, false)
        XCTAssertEqual(world.launched, 0)
        XCTAssertEqual(world.downloads, 0)
        let starting = await engine.isStarting
        XCTAssertFalse(starting)
    }

    func testADictationCallsOffAPrewarmNobodyNeedsYet() async throws {
        let world = try makeWorld()
        let engine = world.engine()
        let task = await engine.prewarm(while: { true })
        XCTAssertNotNil(task)
        await engine.cancelPrewarm()
        let started = await task?.value
        XCTAssertEqual(started, false)
        var starting = await engine.isStarting
        XCTAssertFalse(starting)

        // A take that waits for the engine makes it more than a pre-warm: it is left to finish.
        let needed = await engine.prewarm(while: { true })
        XCTAssertNotNil(needed, "calling one off holds nothing back")
        _ = await engine.ensureReady(maxWaitSeconds: 0.05, allowDownload: false)
        await engine.cancelPrewarm()
        starting = await engine.isStarting
        XCTAssertTrue(starting)
        XCTAssertEqual(world.downloads, 0)
        await engine.shutdown()
        _ = await needed?.value
    }
}
