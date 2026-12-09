import Darwin
import Foundation
import os

/// Runs `LFM2.5-1.2B-Instruct-QAD-Q4_0.gguf` locally via a managed loopback `llama-server`
/// process so dense Markdown, code, URLs, and multi-paragraph text stream into spoken prose
/// in ~15–25 ms TTFT (~290 tok/s on Apple Silicon).
///
/// Falls back cleanly to deterministic `SpeechFormatter` if `llama-server` is not installed.
actor SpeechRewriter {
    /// Shared loopback `llama-server` instance so Read Aloud (`Speaker`) and Dictation Polish
    /// (`DictationRewriter`) share one warmed model in memory instead of spawning two servers.
    static let shared = SpeechRewriter()

    static let modelFileName = "LFM2.5-1.2B-Instruct-QAD-Q4_0.gguf"
    static let modelDownloadURL = URL(
        string:
            "https://huggingface.co/LiquidAI/LFM2.5-1.2B-Instruct-GGUF/resolve/main/LFM2.5-1.2B-Instruct-QAD-Q4_0.gguf"
    )!
    static let modelDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/lfm2.5-1.2b-instruct", isDirectory: true)
    static let modelPath = modelDirectory.appendingPathComponent(modelFileName)

    static let systemPrompt =
        "Rewrite the text into natural spoken English meant to be read aloud, keeping all important details, points, and facts intact without skipping sections or over-summarizing. "
        + "Never output markdown, backticks, bullets, raw URLs, or code blocks—translate code, paths, or links briefly into plain speech. "
        + "Spell out arrows, units, and versions naturally. Output ONLY the spoken sentences."

    private var serverProcess: Process?
    private var serverPort: UInt16 = 0
    private var serverReady = false
    private var startupTask: Task<Bool, Never>?
    private var nextRetryAfter: Date?
    private let trackedPID = OSAllocatedUnfairLock<pid_t>(initialState: 0)

    /// Cooldown after a failed `llama-server` start so broken environments never spin-spawn.
    private static let failureCooldownSeconds: TimeInterval = 60

    static var isLlamaServerInstalled: Bool { locateLlamaServer() != nil }

    var isBinaryAvailable: Bool { Self.locateLlamaServer() != nil }

    var isRunning: Bool { serverReady && (serverProcess?.isRunning == true) }

    /// Kicks off background server warm-up without blocking the caller (respects failure cooldown).
    func warmUpInBackground(statusUpdate: (@Sendable (String) -> Void)? = nil) {
        if isRunning || startupTask != nil { return }
        if let retryAfter = nextRetryAfter, Date() < retryAfter { return }
        let task = Task<Bool, Never>(priority: .userInitiated) { [weak self] in
            guard let self else { return false }
            let ok = await self.startServer(statusUpdate: statusUpdate)
            await self.finishStartup(ok: ok)
            return ok
        }
        startupTask = task
    }

    private func finishStartup(ok: Bool) {
        startupTask = nil
        nextRetryAfter = ok ? nil : Date().addingTimeInterval(Self.failureCooldownSeconds)
    }

    /// Non-streaming chat completion against the shared loopback `llama-server`.
    /// Returns `nil` if the server is not ready, errors, or times out.
    func complete(
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double = 0.0,
        timeoutSeconds: Double = 3.0
    ) async -> String? {
        guard serverReady, serverPort != 0,
            let url = URL(string: "http://127.0.0.1:\(serverPort)/v1/chat/completions")
        else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": "local",
            "stream": false,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "cache_prompt": true,
            "messages": messages,
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        request.httpBody = httpBody

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let choices = json["choices"] as? [[String: Any]],
                let message = choices.first?["message"] as? [String: Any],
                let content = message["content"] as? String
            else { return nil }
            return content
        } catch {
            return nil
        }
    }

    /// Ensures the GGUF model is present and the local loopback `llama-server` is running and warmed.
    /// When `maxWaitSeconds` is set, bounds how long this caller waits without cancelling the shared
    /// background startup (so a cold Metal shader compile can finish and populate the cache).
    func ensureReady(
        maxWaitSeconds: Double? = nil,
        statusUpdate: (@Sendable (String) -> Void)? = nil
    ) async -> Bool {
        if serverReady, let proc = serverProcess, proc.isRunning {
            return true
        }
        if startupTask == nil {
            if let retryAfter = nextRetryAfter, Date() < retryAfter {
                return false
            }
            let task = Task<Bool, Never>(priority: .userInitiated) { [weak self] in
                guard let self else { return false }
                let ok = await self.startServer(statusUpdate: statusUpdate)
                await self.finishStartup(ok: ok)
                return ok
            }
            startupTask = task
        }
        guard let task = startupTask else { return isRunning }
        guard let maxWaitSeconds else {
            return await task.value
        }
        if maxWaitSeconds <= 0 {
            return isRunning
        }
        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while Date() < deadline {
            if isRunning { return true }
            if startupTask == nil { return isRunning }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return isRunning
    }

    /// Splits longer clipboard text into natural paragraph/section chunks (~550 chars target, ~900 chars max)
    /// while keeping fenced code blocks intact, so each section is rewritten faithfully without losing details
    /// and playback begins as soon as the first chunk starts streaming.
    static func splitIntoChunks(_ input: String, targetChars: Int = 550, maxChars: Int = 900) -> [String] {
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        guard normalized.count > maxChars else { return [normalized] }

        // 1) Parse into atomic blocks: fenced code blocks and paragraphs/headings.
        var blocks: [String] = []
        var current: [String] = []
        var inCodeFence = false
        for line in normalized.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if !inCodeFence {
                    if !current.isEmpty {
                        blocks.append(current.joined(separator: "\n"))
                        current.removeAll()
                    }
                    inCodeFence = true
                    current.append(line)
                } else {
                    current.append(line)
                    blocks.append(current.joined(separator: "\n"))
                    current.removeAll()
                    inCodeFence = false
                }
                continue
            }
            if inCodeFence {
                current.append(line)
                continue
            }
            if trimmed.isEmpty {
                if !current.isEmpty {
                    blocks.append(current.joined(separator: "\n"))
                    current.removeAll()
                }
            } else if trimmed.hasPrefix("#") && !current.isEmpty {
                blocks.append(current.joined(separator: "\n"))
                current = [line]
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty {
            blocks.append(current.joined(separator: "\n"))
        }

        // 2) Sub-split any single oversized non-code paragraph on sentence boundaries.
        var units: [String] = []
        for block in blocks {
            if block.count <= maxChars || block.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                units.append(block)
                continue
            }
            var piece = ""
            for sentence in splitSentences(block) {
                if !piece.isEmpty && piece.count + 1 + sentence.count > maxChars {
                    units.append(piece)
                    piece = sentence
                } else {
                    piece = piece.isEmpty ? sentence : (piece + " " + sentence)
                }
            }
            if !piece.isEmpty { units.append(piece) }
        }

        // 3) Pack adjacent units up to `targetChars` (never exceeding `maxChars` unless a single unit is larger).
        var chunks: [String] = []
        var buffer = ""
        for unit in units {
            if buffer.isEmpty {
                buffer = unit
            } else if buffer.count + 2 + unit.count <= targetChars {
                buffer += "\n\n" + unit
            } else {
                chunks.append(buffer)
                buffer = unit
            }
        }
        if !buffer.isEmpty { chunks.append(buffer) }
        return chunks
    }

    private static func splitSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var start = text.startIndex
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            let next = text.index(after: idx)
            if (ch == "." || ch == "!" || ch == "?"),
                next == text.endIndex || text[next].isWhitespace
            {
                let piece = String(text[start...idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { sentences.append(piece) }
                start = next
            }
            idx = next
        }
        if start < text.endIndex {
            let tail = String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { sentences.append(tail) }
        }
        return sentences
    }

    /// Streams rewritten spoken text tokens from `LFM2.5-1.2B` over SSE, chunking longer text into
    /// independent sections so playback starts immediately on section 1 without summarizing away later details.
    func streamRewrite(_ input: String) -> AsyncThrowingStream<String, Error> {
        let ready = serverReady
        let port = serverPort
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard ready, port != 0,
                    let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")
                else {
                    continuation.finish(
                        throwing: NSError(
                            domain: "SpeechRewriter", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Rewriter not ready"]))
                    return
                }

                do {
                    let chunks = Self.splitIntoChunks(input)
                    for (chunkIndex, rawChunk) in chunks.enumerated() {
                        try Task.checkCancellation()
                        let chunk = rawChunk.count > 2_000 ? String(rawChunk.prefix(2_000)) : rawChunk
                        let maxTokens = max(160, min(420, chunk.count / 2 + 80))

                        var request = URLRequest(url: url)
                        request.httpMethod = "POST"
                        request.timeoutInterval = 30
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        let body: [String: Any] = [
                            "model": "local",
                            "stream": true,
                            "temperature": 0.1,
                            "max_tokens": maxTokens,
                            "cache_prompt": true,
                            "messages": [
                                ["role": "system", "content": Self.systemPrompt],
                                ["role": "user", "content": chunk],
                            ],
                        ]
                        request.httpBody = try JSONSerialization.data(withJSONObject: body)

                        let (bytes, response) = try await URLSession.shared.bytes(for: request)
                        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                            throw NSError(
                                domain: "SpeechRewriter", code: http.statusCode,
                                userInfo: [NSLocalizedDescriptionKey: "llama-server HTTP \(http.statusCode)"])
                        }

                        if chunkIndex > 0 {
                            continuation.yield("\n\n")
                        }

                        for try await line in bytes.lines {
                            try Task.checkCancellation()
                            guard line.hasPrefix("data: ") else { continue }
                            let payload = String(line.dropFirst(6))
                            if payload == "[DONE]" { break }
                            guard let data = payload.data(using: .utf8),
                                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                let choices = json["choices"] as? [[String: Any]],
                                let delta = choices.first?["delta"] as? [String: Any],
                                let piece = delta["content"] as? String, !piece.isEmpty
                            else { continue }
                            continuation.yield(piece)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func shutdown() {
        startupTask?.cancel()
        startupTask = nil
        let pid = trackedPID.withLock { current -> pid_t in
            let p = current
            current = 0
            return p
        }
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
        } else if pid > 0 {
            _ = kill(pid, SIGTERM)
        }
        serverProcess = nil
        serverReady = false
        serverPort = 0
    }

    /// Synchronous best-effort cleanup for process exit / signal handlers (avoids orphaned `llama-server`).
    nonisolated func terminateProcessImmediately() {
        let pid = trackedPID.withLock { current -> pid_t in
            let p = current
            current = 0
            return p
        }
        if pid > 0 {
            _ = kill(pid, SIGTERM)
        }
    }

    // MARK: - Server lifecycle

    private func startServer(statusUpdate: (@Sendable (String) -> Void)?) async -> Bool {
        guard let binary = Self.locateLlamaServer() else {
            Log.info("speech rewriter: llama-server not found; using deterministic SpeechFormatter")
            return false
        }

        do {
            try await ensureModelDownloaded(statusUpdate: statusUpdate)
        } catch {
            Log.info("speech rewriter: model download failed: \(error.localizedDescription)")
            return false
        }

        let port = Self.pickUnusedLocalPort() ?? 18421
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "-m", Self.modelPath.path,
            "--host", "127.0.0.1",
            "--port", "\(port)",
            "-ngl", "99",
            "-fa", "on",
            "-c", "4096",
            "--cache-reuse", "16",
            "--parallel", "1",
        ]
        let stderrPipe = Pipe()
        let stderrBuffer = OSAllocatedUnfairLock<Data>(initialState: Data())
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stderrBuffer.withLock { buf in
                buf.append(chunk)
                if buf.count > 4096 {
                    buf.removeFirst(buf.count - 4096)
                }
            }
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            Log.info("speech rewriter: failed to launch llama-server: \(error.localizedDescription)")
            return false
        }

        serverProcess = process
        serverPort = port
        let launchedPID = process.processIdentifier
        trackedPID.withLock { $0 = launchedPID }

        guard let healthURL = URL(string: "http://127.0.0.1:\(port)/health") else {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            shutdown()
            return false
        }

        // Allow up to 60 s on cold start so first-run macOS Metal shader compilation (~15-25 s)
        // always finishes and populates the Metal shader archive instead of getting killed mid-compile.
        let started = Date()
        for _ in 0..<600 {
            if Task.isCancelled || !process.isRunning {
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                let tail = stderrBuffer.withLock { String(data: $0, encoding: .utf8) ?? "" }
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    let lastLine = tail.components(separatedBy: .newlines).last ?? tail
                    Log.info("speech rewriter: llama-server exited early: \(lastLine)")
                }
                shutdown()
                return false
            }
            if let (data, resp) = try? await URLSession.shared.data(from: healthURL),
                let http = resp as? HTTPURLResponse, http.statusCode == 200,
                String(data: data, encoding: .utf8)?.contains("ok") == true
            {
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                serverReady = true
                await warmPrefixCache()
                let ms = Int((Date().timeIntervalSince(started) * 1000).rounded())
                Log.info("speech rewriter: LFM2.5-1.2B ready on 127.0.0.1:\(port) in \(ms) ms")
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        stderrPipe.fileHandleForReading.readabilityHandler = nil
        let tail = stderrBuffer.withLock { String(data: $0, encoding: .utf8) ?? "" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            let lastLine = tail.components(separatedBy: .newlines).last ?? tail
            Log.info("speech rewriter: timed out waiting for llama-server health check (last stderr: \(lastLine))")
        } else {
            Log.info("speech rewriter: timed out waiting for llama-server health check")
        }
        shutdown()
        return false
    }

    private func warmPrefixCache() async {
        guard serverPort != 0, let url = URL(string: "http://127.0.0.1:\(serverPort)/v1/chat/completions") else {
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": "local",
            "temperature": 0.0,
            "max_tokens": 4,
            "cache_prompt": true,
            "messages": [
                ["role": "system", "content": Self.systemPrompt],
                ["role": "user", "content": "ok"],
            ],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    private func ensureModelDownloaded(statusUpdate: (@Sendable (String) -> Void)?) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.modelPath.path),
            let attrs = try? fm.attributesOfItem(atPath: Self.modelPath.path),
            let size = attrs[.size] as? NSNumber, size.int64Value > 100_000_000
        {
            return
        }
        try fm.createDirectory(at: Self.modelDirectory, withIntermediateDirectories: true)
        statusUpdate?("Downloading rewriter…")
        Log.info("speech rewriter: downloading \(Self.modelFileName)…")
        let (tmpURL, response) = try await URLSession.shared.download(from: Self.modelDownloadURL)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "SpeechRewriter", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(Self.modelFileName)"])
        }
        if fm.fileExists(atPath: Self.modelPath.path) {
            try fm.removeItem(at: Self.modelPath)
        }
        try fm.moveItem(at: tmpURL, to: Self.modelPath)
        Log.info("speech rewriter: saved \(Self.modelPath.path)")
    }

    private static func locateLlamaServer() -> String? {
        let candidates = [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
            "/usr/bin/llama-server",
        ]
        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = "\(dir)/llama-server"
                if fm.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }

    private static func pickUnusedLocalPort() -> UInt16? {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { close(sock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &len)
            }
        }
        guard nameResult == 0 else { return nil }
        return UInt16(bigEndian: bound.sin_port)
    }
}
