import Foundation
import XCTest

@testable import YapMLXCore

final class CLIOptionsTests: XCTestCase {
    func testParsesAllFlags() throws {
        let o = try CLIOptions.parse([
            "--model", "mlx-community/Qwen3.5-0.8B-4bit", "--port=18500", "--cache-dir", "/tmp/yap-mlx-cache",
            "--idle-timeout", "30", "--parent-pid", "42",
        ])
        XCTAssertEqual(o.model, "mlx-community/Qwen3.5-0.8B-4bit")
        XCTAssertEqual(o.port, 18500)
        XCTAssertEqual(o.cacheDir.path, "/tmp/yap-mlx-cache")
        XCTAssertEqual(o.idleTimeout, 30)
        XCTAssertEqual(o.parentPID, 42)
        XCTAssertFalse(o.downloadOnly)
    }

    func testDefaults() throws {
        let o = try CLIOptions.parse(["--model", "a/b", "--download-only"])
        XCTAssertEqual(o.port, 0)
        XCTAssertEqual(o.idleTimeout, 180)
        XCTAssertTrue(o.downloadOnly)
        XCTAssertTrue(o.cacheDir.path.hasSuffix("Library/Application Support/yap/models/mlx"))
    }

    func testHelpDoesNotNeedModel() throws {
        XCTAssertTrue(try CLIOptions.parse(["--help"]).showHelp)
        XCTAssertTrue(try CLIOptions.parse(["--version"]).showVersion)
    }

    func testRejectsBadInput() {
        XCTAssertThrowsError(try CLIOptions.parse([])) { XCTAssertEqual($0 as? CLIOptions.ParseError, .missingModel) }
        XCTAssertThrowsError(try CLIOptions.parse(["--model"]))
        XCTAssertThrowsError(try CLIOptions.parse(["--model", "../../etc"]))
        XCTAssertThrowsError(try CLIOptions.parse(["--model", "a/b", "--port", "99999"]))
        XCTAssertThrowsError(try CLIOptions.parse(["--model", "a/b", "--idle-timeout", "-1"]))
        XCTAssertThrowsError(try CLIOptions.parse(["--model", "a/b", "--bogus"]))
    }

    func testRepoIDValidation() {
        XCTAssertTrue(CLIOptions.isValidRepoID("mlx-community/gemma-4-e2b-it-4bit"))
        XCTAssertTrue(CLIOptions.isValidRepoID("mlx-community/LFM2.5-8B-A1B-MLX-4bit"))
        XCTAssertFalse(CLIOptions.isValidRepoID("noslash"))
        XCTAssertFalse(CLIOptions.isValidRepoID("a/.."))
        XCTAssertFalse(CLIOptions.isValidRepoID("a/b/c"))
        XCTAssertFalse(CLIOptions.isValidRepoID("a/b c"))
    }

    func testCacheLayout() {
        let dir = ModelCacheLayout.directory(for: "mlx-community/Qwen3.5-0.8B-4bit", in: URL(fileURLWithPath: "/c"))
        XCTAssertEqual(dir.path, "/c/mlx-community/Qwen3.5-0.8B-4bit")
    }
}

final class ChatAPITests: XCTestCase {
    func testDecodesOpenAIRequest() throws {
        let body = """
            {"model":"local","stream":true,"temperature":0.3,"max_tokens":28,
             "assistant_prefill":"<think>\\n</think>\\n","enable_thinking":false,
             "messages":[{"role":"system","content":"S"},
                         {"role":"user","content":[{"type":"text","text":"hello"},{"type":"image_url"}]}]}
            """
        let r = try ChatCompletionRequest.decode(Data(body.utf8))
        XCTAssertTrue(r.stream)
        XCTAssertEqual(r.temperature, 0.3, accuracy: 1e-9)
        XCTAssertEqual(r.maxTokens, 28)
        XCTAssertEqual(r.assistantPrefill, "<think>\n</think>\n")
        XCTAssertEqual(r.enableThinking, false)
        XCTAssertEqual(r.messages, [ChatMessage(role: "system", content: "S"), ChatMessage(role: "user", content: "hello")])
    }

    func testClampsAndDefaults() throws {
        let r = try ChatCompletionRequest.decode(
            Data(#"{"messages":[{"role":"user","content":"x"}],"max_tokens":999999,"temperature":9}"#.utf8))
        XCTAssertFalse(r.stream)
        XCTAssertEqual(r.maxTokens, ChatCompletionRequest.maxTokensCeiling)
        XCTAssertEqual(r.temperature, 2)
        XCTAssertNil(r.assistantPrefill)
        XCTAssertNil(r.enableThinking)
        let kw = try ChatCompletionRequest.decode(
            Data(#"{"messages":[{"role":"user","content":"x"}],"chat_template_kwargs":{"enable_thinking":false}}"#.utf8))
        XCTAssertEqual(kw.enableThinking, false)
    }

    func testRejectsInvalidRequests() {
        XCTAssertThrowsError(try ChatCompletionRequest.decode(Data("[]".utf8)))
        XCTAssertThrowsError(try ChatCompletionRequest.decode(Data(#"{"messages":[]}"#.utf8)))
        XCTAssertThrowsError(try ChatCompletionRequest.decode(Data(#"{"messages":[{"role":"user"}]}"#.utf8)))
    }

    func testSSEFraming() throws {
        let chunk = String(decoding: ChatAPI.streamChunk(model: "m", content: "Hi \"there\"", created: 1), as: UTF8.self)
        XCTAssertTrue(chunk.hasPrefix("data: {"))
        XCTAssertTrue(chunk.hasSuffix("}\n\n"))
        let json = try JSONSerialization.jsonObject(with: Data(chunk.dropFirst(6).utf8)) as? [String: Any]
        let delta = ((json?["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any])
        XCTAssertEqual(delta?["content"] as? String, "Hi \"there\"")
        let end = String(decoding: ChatAPI.streamEnd(model: "m", created: 1), as: UTF8.self)
        XCTAssertTrue(end.hasSuffix("data: [DONE]\n\n"))
        XCTAssertTrue(end.contains(#""finish_reason":"stop""#))
    }

    func testHealthJSON() throws {
        let json = try JSONSerialization.jsonObject(with: ChatAPI.health(model: "a/b", loaded: true)) as? [String: Any]
        XCTAssertEqual(json?["status"] as? String, "ok")
        XCTAssertEqual(json?["model"] as? String, "a/b")
        XCTAssertEqual(json?["loaded"] as? Bool, true)
    }

    func testDownloadEventLines() throws {
        let line = DownloadEvent.progress(model: "a/b", completedBytes: 50, totalBytes: 200).jsonLine
        let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        XCTAssertEqual(json?["event"] as? String, "progress")
        XCTAssertEqual(json?["fraction"] as? Double, 0.25)
        XCTAssertFalse(line.contains("\n"))
        XCTAssertTrue(DownloadEvent.done(model: "a/b", path: "/x").jsonLine.contains(#""event":"done""#))
        XCTAssertTrue(DownloadEvent.failed(model: "a/b", message: "nope").jsonLine.contains(#""event":"error""#))
    }

    func testSnapshotPatterns() {
        let p = ["*.safetensors", "*.json", "*.jinja"]
        XCTAssertTrue(SnapshotPatterns.matches("model.safetensors", patterns: p))
        XCTAssertTrue(SnapshotPatterns.matches("chat_template.jinja", patterns: p))
        XCTAssertTrue(SnapshotPatterns.matches("sub/config.json", patterns: p))
        XCTAssertFalse(SnapshotPatterns.matches("README.md", patterns: p))
        XCTAssertFalse(SnapshotPatterns.matches(".gitattributes", patterns: p))
    }
}

final class ThinkFilterTests: XCTestCase {
    private func run(_ pieces: [String]) -> String {
        var f = ThinkFilter()
        var out = pieces.map { f.feed($0) }.joined()
        out += f.finish()
        return out
    }

    func testPassesPlainText() {
        XCTAssertEqual(run(["Send the ", "deck to ", "manager"]), "Send the deck to manager")
    }

    func testStripsReasoningSplitAcrossChunks() {
        XCTAssertEqual(run(["<th", "ink>\nplan", " stuff</thi", "nk>\n\n", "Answer", " here"]), "Answer here")
    }

    func testEmptyPrefilledThinkBlock() {
        XCTAssertEqual(run(["<think>\n</think>\n", "Hi"]), "Hi")
    }

    func testDropsUnterminatedReasoning() {
        XCTAssertEqual(run(["ok ", "<think>never closes"]), "ok ")
    }

    func testKeepsLessThanSigns() {
        XCTAssertEqual(run(["a < b and x <", "y"]), "a < b and x <y")
    }
}

final class HTTPRequestTests: XCTestCase {
    func testParsesCompleteRequest() {
        let raw = "POST /v1/chat/completions?x=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\n\r\n{}"
        guard case .complete(let r) = HTTPRequest.parse(Data(raw.utf8)) else { return XCTFail() }
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/v1/chat/completions")
        XCTAssertEqual(r.headers["host"], "127.0.0.1")
        XCTAssertEqual(r.body, Data("{}".utf8))
    }

    func testIncompleteUntilBodyArrives() {
        XCTAssertEqual(HTTPRequest.parse(Data("GET /health HTTP/1.1\r\n".utf8)), .incomplete)
        XCTAssertEqual(
            HTTPRequest.parse(Data("POST /x HTTP/1.1\r\nContent-Length: 5\r\n\r\nab".utf8)), .incomplete)
    }

    func testRejectsBadRequests() {
        if case .invalid(let s, _) = HTTPRequest.parse(Data("NONSENSE\r\n\r\n".utf8)) { XCTAssertEqual(s, 400) } else { XCTFail() }
        let big = "POST /x HTTP/1.1\r\nContent-Length: \(HTTPRequest.maxBodyBytes + 1)\r\n\r\n"
        if case .invalid(let s, _) = HTTPRequest.parse(Data(big.utf8)) { XCTAssertEqual(s, 413) } else { XCTFail() }
    }

    func testActivityTracker() {
        let t = ActivityTracker()
        let later = Date().addingTimeInterval(100)
        XCTAssertTrue(t.isIdle(for: 10, now: later))
        t.begin()
        XCTAssertFalse(t.isIdle(for: 10, now: later))
        t.end()
        XCTAssertFalse(t.isIdle(for: 10))
        XCTAssertTrue(t.isIdle(for: 10, now: Date().addingTimeInterval(11)))
    }
}

/// Echo engine: replies with `prefill-marker + last user message` split into word pieces.
actor FakeEngine: ChatEngine {
    nonisolated let modelID = "test/fake"
    private var loaded = false
    private(set) var lastRequest: ChatCompletionRequest?

    func isLoaded() -> Bool { loaded }
    func load() async throws { loaded = true }
    func unload() async { loaded = false }

    func generate(_ request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        loaded = true
        lastRequest = request
        let text = (request.assistantPrefill != nil ? "[prefilled] " : "") + (request.messages.last?.content ?? "")
        let words = text.split(separator: " ").map(String.init)
        return AsyncThrowingStream { continuation in
            for (i, w) in words.enumerated() { continuation.yield(i == 0 ? w : " " + w) }
            continuation.finish()
        }
    }
}

final class LoopbackServerTests: XCTestCase {
    private func post(_ port: UInt16, _ path: String, _ body: String) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    func testEndToEnd() async throws {
        let engine = FakeEngine()
        let server = LoopbackServer(engine: engine)
        let port = try await server.start(port: 0)
        defer { server.stop() }
        XCTAssertNotEqual(port, 0)

        // Health before load.
        let (hData, hResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        XCTAssertEqual((hResp as? HTTPURLResponse)?.statusCode, 200)
        var health = try JSONSerialization.jsonObject(with: hData) as? [String: Any]
        XCTAssertEqual(health?["status"] as? String, "ok")
        XCTAssertEqual(health?["model"] as? String, "test/fake")
        XCTAssertEqual(health?["loaded"] as? Bool, false)

        // Non-streaming completion.
        let (status, data) = try await post(
            port, "/v1/chat/completions",
            #"{"messages":[{"role":"user","content":"send the deck"}],"max_tokens":28,"assistant_prefill":"<think>\n</think>\n"}"#)
        XCTAssertEqual(status, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let message = (json?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
        XCTAssertEqual(message?["content"] as? String, "[prefilled] send the deck")
        let seen = await engine.lastRequest
        XCTAssertEqual(seen?.maxTokens, 28)
        XCTAssertEqual(seen?.assistantPrefill, "<think>\n</think>\n")

        // Streaming completion over SSE.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"stream":true,"messages":[{"role":"user","content":"one two three"}]}"#.utf8)
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "text/event-stream")
        var pieces: [String] = []
        var sawDone = false
        for try await line in bytes.lines {
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))
            if payload == "[DONE]" {
                sawDone = true
                break
            }
            let obj = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            let delta = (obj?["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any]
            if let c = delta?["content"] as? String { pieces.append(c) }
        }
        XCTAssertTrue(sawDone)
        XCTAssertEqual(pieces.joined(), "one two three")

        // Unload, then 400 / 404 paths.
        let (uStatus, uData) = try await post(port, "/v1/unload", "")
        XCTAssertEqual(uStatus, 200)
        health = try JSONSerialization.jsonObject(with: uData) as? [String: Any]
        XCTAssertEqual(health?["loaded"] as? Bool, false)
        let (badStatus, _) = try await post(port, "/v1/chat/completions", "{nope")
        XCTAssertEqual(badStatus, 400)
        let (missing, _) = try await post(port, "/nope", "")
        XCTAssertEqual(missing, 404)
    }

    func testSemaphoreSerializes() async {
        let sem = AsyncSemaphore(permits: 1)
        await sem.wait()
        let order = OrderLog()
        let waiter = Task {
            await sem.wait()
            await order.add("second")
            await sem.signal()
        }
        try? await Task.sleep(for: .milliseconds(50))
        await order.add("first")
        await sem.signal()
        await waiter.value
        let entries = await order.entries
        XCTAssertEqual(entries, ["first", "second"])
    }

    func testWarmPrefixEndpoint() async throws {
        let engine = FakeEngine()
        let server = LoopbackServer(engine: engine)
        let port = try await server.start(port: 0)
        defer { server.stop() }
        let (status, data) = try await post(
            port, "/v1/warm-prefix",
            #"{"messages":[{"role":"system","content":"S"},{"role":"user","content":"hello"}]}"#)
        XCTAssertEqual(status, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["status"] as? String, "ok")
        XCTAssertEqual(json?["cached_tokens"] as? Int, 0)
    }
}

final class PromptLookupDrafterTests: XCTestCase {
    func testExtractSourceTextAndCapitalizedVariant() {
        let wrapped = "Clean (technical):\n\"\"\"\ncan you check Formatter.swift today\n\"\"\""
        XCTAssertEqual(PromptLookupDrafter.extractSourceText(from: wrapped), "can you check Formatter.swift today")
        XCTAssertEqual(
            PromptLookupDrafter.capitalizedDraftVariant(of: "can you check Formatter.swift"),
            "Can you check Formatter.swift")
        // Never capitalize code tokens, file names, or slash commands.
        XCTAssertNil(PromptLookupDrafter.capitalizedDraftVariant(of: "camelCase identifier"))
        XCTAssertNil(PromptLookupDrafter.capitalizedDraftVariant(of: "snake_case_var"))
        XCTAssertNil(PromptLookupDrafter.capitalizedDraftVariant(of: "foo.swift"))
        XCTAssertNil(PromptLookupDrafter.capitalizedDraftVariant(of: "/tmp/file"))
        XCTAssertNil(PromptLookupDrafter.capitalizedDraftVariant(of: "Already capitalized"))
    }

    func testRound1AndAlignmentAcrossEdits() {
        // Tokens: [10:"can", 11:" you", 12:" um", 13:" check", 14:" it", 15:"."]
        let cand = PromptLookupDrafter.Candidate(
            tokens: [10, 11, 12, 13, 14, 15],
            normalizedPieces: ["can", "you", "um", "check", "it", ""])
        var drafter = PromptLookupDrafter(candidates: [cand], eosToken: 99)

        // Round 1 proposes whole candidate + EOS.
        XCTAssertEqual(drafter.propose(emitted: [], maxDraft: 16), [10, 11, 12, 13, 14, 15, 99])

        // Model capitalized token 0 -> 110 ("Can"). Normalized alignment maps "Can" -> "can" and proposes rest!
        XCTAssertEqual(
            drafter.propose(emitted: [110], lastEmittedPiece: "Can", maxDraft: 16),
            [11, 12, 13, 14, 15, 99])

        // Model accepted 11 (" you"), skipped 12 (" um"), and emitted 13 (" check").
        // Exact suffix match aligns at 13 and proposes [14, 15, 99]!
        XCTAssertEqual(
            drafter.propose(emitted: [110, 11, 13], lastEmittedPiece: " check", maxDraft: 16),
            [14, 15, 99])

        // Model inserted a comma (token 200) without advancing words: cursor stays at 14!
        XCTAssertEqual(
            drafter.propose(emitted: [110, 11, 13, 200], lastEmittedPiece: ",", maxDraft: 16),
            [14, 15, 99])

        // Model inserted an article (" a", token 250) between " have" (13) and " downloads" (14):
        // insertion-recovery aligns on token 13 and immediately drafts [14, 15, 99]!
        XCTAssertEqual(
            drafter.propose(emitted: [110, 11, 13, 250], lastEmittedPiece: " a", maxDraft: 16),
            [14, 15, 99])

        // Model replaced "." with "?" (token 201) at the end: proposes EOS!
        XCTAssertEqual(
            drafter.propose(emitted: [110, 11, 13, 14, 201], lastEmittedPiece: "?", maxDraft: 16),
            [99])
    }

    func testDecodesAccelerationRequestFields() throws {
        let body = """
            {"messages":[{"role":"user","content":"hi"}],
             "prompt_lookup":false,"draft_hint":"Hi.",
             "priority":"final","request_group":"take-7","request_seq":3}
            """
        let r = try ChatCompletionRequest.decode(Data(body.utf8))
        XCTAssertFalse(r.promptLookup)
        XCTAssertEqual(r.draftHint, "Hi.")
        XCTAssertEqual(r.priority, .final)
        XCTAssertEqual(r.requestGroup, "take-7")
        XCTAssertEqual(r.requestSeq, 3)
    }

    /// "background" used to parse as `.normal`, which put titles and briefs ahead of the
    /// speculative polish of a take in progress.
    func testBackgroundRequestsRunAfterEverythingDictationAsksFor() async throws {
        XCTAssertEqual(RequestPriority(rawLabel: "background"), .background)
        XCTAssertEqual(RequestPriority(rawLabel: "low"), .speculative)
        XCTAssertEqual(RequestPriority(rawLabel: nil), .normal)
        XCTAssertLessThan(RequestPriority.background, .speculative)

        let sched = GPUScheduler()
        let running = try await sched.acquire(priority: .normal)
        let order = OrderLog()
        var tasks: [Task<Void, Error>] = []
        for priority in [RequestPriority.background, .speculative, .normal, .final] {
            tasks.append(Task {
                let lease = try await sched.acquire(priority: priority)
                await order.add("\(priority)")
                await sched.release(lease)
            })
            try? await Task.sleep(for: .milliseconds(20))
        }
        await sched.release(running)
        for task in tasks { try await task.value }
        let entries = await order.entries
        XCTAssertEqual(entries, ["final", "normal", "speculative", "background"])
    }

    func testGPUSchedulerPriorityAndSuperseding() async throws {
        let sched = GPUScheduler()
        let first = try await sched.acquire(priority: .speculative, group: "t1", seq: 1)
        let order = OrderLog()

        // Queue a speculative seq=2 and a final seq=3 (should supersede seq=1 & seq=2!).
        let spec2 = Task {
            do {
                let l = try await sched.acquire(priority: .speculative, group: "t1", seq: 2)
                await order.add("spec2")
                await sched.release(l)
            } catch {
                await order.add("spec2-cancelled")
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(first.cancelFlag.isCancelled, "seq=2 should cancel active seq=1")

        let otherSpec = Task {
            let l = try await sched.acquire(priority: .speculative, group: "t2", seq: 1)
            await order.add("otherSpec")
            await sched.release(l)
        }
        try? await Task.sleep(for: .milliseconds(10))

        let final3 = Task {
            let l = try await sched.acquire(priority: .final, group: "t1", seq: 3)
            await order.add("final3")
            await sched.release(l)
        }
        try? await Task.sleep(for: .milliseconds(20))

        await sched.release(first)
        await spec2.value
        try await final3.value
        try await otherSpec.value

        let entries = await order.entries
        XCTAssertTrue(entries.contains("spec2-cancelled"))
        // final3 must run before otherSpec because .final > .speculative
        let idxFinal = entries.firstIndex(of: "final3") ?? 99
        let idxOther = entries.firstIndex(of: "otherSpec") ?? -1
        XCTAssertLessThan(idxFinal, idxOther)
    }
}

actor OrderLog {
    var entries: [String] = []
    func add(_ s: String) { entries.append(s) }
}
