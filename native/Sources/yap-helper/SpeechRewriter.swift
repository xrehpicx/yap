import Darwin
import Foundation
import os

/// Yap's on-device language model engine, shared by Read Aloud rewording (`Speaker`), Dictation Polish
/// (`DictationRewriter`), meeting titles (`MeetingTitleGenerator`), moments (`MeetingMoments`), and
/// open-loop cleanup (`resolveOpenLoop`).
///
/// Prefers the bundled `yap-mlx` helper running the hardware-tiered `LocalLLMModelChoice` (Qwen 3.5 0.8B,
/// Gemma 4 E2B, or LFM 2.5 8B-A1B on MLX — no Homebrew needed). Falls back to `LFM2.5-1.2B` GGUF on a
/// loopback `llama-server` when the user picks the legacy model or `yap-mlx` is not available. Both speak
/// the same OpenAI-style loopback API, and `yap-mlx` exits on its own when idle so its unified memory
/// goes back to macOS.
///
/// Compute split (see `docs/models.md`): local LLMs intentionally stay on MLX/GPU (and never call external
/// cloud APIs) so interactive token generation stays ~2× faster than ANE and the Apple Neural Engine remains
/// dedicated to latency-critical live dictation (`Parakeet`) and audio models without contention.
///
/// Falls back cleanly to deterministic `SpeechFormatter` when no engine is available.
actor SpeechRewriter {
    /// One shared engine so every feature reuses one warmed model instead of spawning several.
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

    /// Optional expressive markup instructions for TTS engines that understand inline tags or
    /// per-sentence emotions.
    enum ExpressiveStyle: Equatable, Sendable {
        case none
        /// Chatterbox Nano: sprinkle tasteful inline paralinguistic tags (`[chuckle]`, `[sigh]`, `[laugh]`).
        case paralinguisticTags
        /// NeuTTS-2E: prefix sentences whose tone clearly shifts with `[happy]`, `[surprised]`, `[sad]`, `[angry]`, or `[neutral]`.
        case sentenceEmotions

        var promptSuffix: String {
            switch self {
            case .none:
                return ""
            case .paralinguisticTags:
                return " Where genuinely natural for conversational delivery, you may sparingly include inline sound tags like [chuckle], [sigh], or [laugh] (at most once every few sentences; never overuse them)."
            case .sentenceEmotions:
                return " Prefix each sentence with an emotion tag in brackets choosing from [neutral], [happy], [surprised], [sad], or [angry] to match the tone naturally."
            }
        }
    }

    /// Which engine process serves requests.
    enum Backend: Equatable, Sendable {
        case mlx(model: LocalLLMModelChoice, binary: URL)
        case llamaServer(binary: String)

        var label: String {
            switch self {
            case .mlx(let model, _): return "\(model.shortName) (MLX)"
            case .llamaServer: return "LFM2.5-1.2B (llama-server)"
            }
        }
    }

    /// What starting an engine asks of the world outside this actor. Tests hand in their own.
    struct Setup: Sendable {
        var backend: @Sendable () -> Backend? = { SpeechRewriter.currentBackend }
        var isCached: @Sendable (Backend) -> Bool = { SpeechRewriter.isCached($0) }
        var downloadMLX: @Sendable (LocalLLMModelChoice, @escaping @Sendable (Double) -> Void) async -> Bool = {
            await MLXModelDownloads.shared.download($0, progress: $1)
        }
        var downloadGGUF: @Sendable ((@Sendable (String) -> Void)?) async throws -> Void = {
            try await SpeechRewriter.ensureGGUFDownloaded(statusUpdate: $0)
        }
    }

    /// An engine started ahead of time, for work that may never come.
    private struct Prewarm: Sendable {
        /// The engine it was asked for. Another one picked meanwhile is not started in its place.
        let backend: Backend
        let wanted: @MainActor @Sendable () -> Bool
    }

    private let setup: Setup

    init(setup: Setup = Setup()) {
        self.setup = setup
    }

    /// `yap-mlx` exits after this long without requests, returning its ~1.2 GB memory to macOS.
    /// Warm reload takes ~1.4 s off the key-up critical path while active dictation sessions stay warm.
    static let mlxIdleTimeoutSeconds = 180

    private var serverProcess: Process?
    private var serverPort: UInt16 = 0
    private var serverReady = false
    private var runningBackend: Backend?
    private var startupTask: Task<Bool, Never>?
    /// The startup under way is a pre-warm nobody has come to need yet, so it can be called off.
    private var startupIsPrewarm = false
    /// The startup under way may download missing weights. Both are read as it goes along, since
    /// whoever joins it can need more of it than whoever began it.
    private var startupMayDownload = true
    private var nextRetryAfter: Date?
    /// Bumped on every shutdown / model switch so a stale startup can never adopt or kill the new process.
    private var epoch = 0
    private let trackedPID = OSAllocatedUnfairLock<pid_t>(initialState: 0)

    /// Cooldown after a failed engine start so broken environments never spin-spawn.
    private static let failureCooldownSeconds: TimeInterval = 60

    // MARK: - Model selection

    private static let selection = OSAllocatedUnfairLock<LocalLLMModelChoice>(initialState: .auto)

    /// The model picked in Settings (may be `.auto`).
    static var selectedModel: LocalLLMModelChoice { selection.withLock { $0 } }

    /// Applies the Settings choice. Switching restarts the engine in the background (never blocks the UI);
    /// an idle engine just starts with the new model next time it is needed.
    nonisolated static func setPreferredModel(_ choice: LocalLLMModelChoice) {
        let changed = selection.withLock { current -> Bool in
            defer { current = choice }
            return current != choice
        }
        guard changed else { return }
        Task { await shared.selectionChanged() }
    }

    private func selectionChanged() {
        let desired = Self.currentBackend
        let active = isRunning || startupTask != nil
        // A pre-warm alone is no reason to start the newly picked engine, or to download it.
        let needed = isRunning || !startupIsPrewarm
        guard active, desired != runningBackend || startupTask != nil else {
            nextRetryAfter = nil
            return
        }
        Log.info("local llm: switching to \(desired?.label ?? "no engine")")
        shutdown()
        nextRetryAfter = nil
        if needed { warmUpInBackground() }
    }

    /// Resolves the engine for `choice`: MLX whenever `yap-mlx` is available and the model is an MLX one,
    /// else `llama-server` (the legacy GGUF), else nil.
    static func backend(
        for choice: LocalLLMModelChoice,
        mlxBinary: URL?,
        llamaServer: String?,
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Backend? {
        let model = choice.resolved(physicalMemory: physicalMemory)
        if model.engine == .mlx, let mlxBinary {
            return .mlx(model: model, binary: mlxBinary)
        }
        if let llamaServer {
            return .llamaServer(binary: llamaServer)
        }
        return nil
    }

    static var currentBackend: Backend? {
        backend(for: selectedModel, mlxBinary: LocalLLMPaths.mlxBinary(), llamaServer: locateLlamaServer())
    }

    /// True when some local engine can run (bundled `yap-mlx` or Homebrew `llama-server`).
    static var isEngineAvailable: Bool { currentBackend != nil }

    /// True when the active local model weights are already cached on disk (so starting the engine
    /// won't trigger a surprise background download).
    static var isModelCachedOnDisk: Bool {
        currentBackend.map(isCached) ?? false
    }

    static func isCached(_ backend: Backend) -> Bool {
        switch backend {
        case .mlx(let model, _): return LocalLLMPaths.isCached(model)
        case .llamaServer: return isGGUFCached
        }
    }

    static var isLlamaServerInstalled: Bool { locateLlamaServer() != nil }

    static var isMLXHelperAvailable: Bool { LocalLLMPaths.mlxBinary() != nil }

    static var isGGUFCached: Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: modelPath.path),
            let size = attrs[.size] as? NSNumber
        else { return false }
        return size.int64Value > 100_000_000
    }

    var isBinaryAvailable: Bool { Self.isEngineAvailable }

    var isRunning: Bool { serverReady && (serverProcess?.isRunning == true) }

    /// The engine currently serving requests, if any.
    var activeBackend: Backend? { isRunning ? runningBackend : nil }

    // MARK: - Request formatting

    /// Dedicated loopback `URLSession` with zero disk/cookie/shared-pool contention for sub-ms IPC.
    private static let loopbackSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: cfg)
    }()

    /// OpenAI-style request body for the active engine. MLX gets the model id, `enable_thinking: false`,
    /// the empty `<think></think>` prefill for always-thinking models, and optional prompt-lookup /
    /// priority scheduling hints; `llama-server` gets prompt caching.
    static func requestBody(
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double,
        stream: Bool,
        backend: Backend?,
        priority: String? = nil,
        requestGroup: String? = nil,
        requestSeq: Int? = nil,
        draftHint: String? = nil,
        promptLookup: Bool? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": "local",
            "stream": stream,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": messages,
        ]
        switch backend {
        case .mlx(let model, _):
            body["model"] = model.mlxRepoID ?? "local"
            body["enable_thinking"] = false
            if model.requiresNoThinkPrefill {
                body["assistant_prefill"] = LocalLLMModelChoice.noThinkPrefill
            }
            if let priority { body["priority"] = priority }
            if let requestGroup { body["request_group"] = requestGroup }
            if let requestSeq { body["request_seq"] = requestSeq }
            if let draftHint, !draftHint.isEmpty { body["draft_hint"] = draftHint }
            if let promptLookup { body["prompt_lookup"] = promptLookup }
        case .llamaServer, nil:
            body["cache_prompt"] = true
        }
        return body
    }

    // MARK: - Lifecycle

    /// Kicks off background engine warm-up without blocking the caller (respects failure cooldown).
    func warmUpInBackground(statusUpdate: (@Sendable (String) -> Void)? = nil) {
        if isRunning { return }
        if startupTask != nil { return joinStartup(allowDownload: true) }
        if let retryAfter = nextRetryAfter, Date() < retryAfter { return }
        startupTask = makeStartupTask(statusUpdate: statusUpdate)
    }

    /// Starts the engine ahead of work that may come, and returns at once with the startup, or nil
    /// when there is none to begin. It uses only weights that are on disk: it never downloads any,
    /// not even when they vanish on the way. `wanted` is asked right before the engine is launched,
    /// and `cancelPrewarm` calls it off after that, until somebody needs the engine.
    @discardableResult
    func prewarm(while wanted: @escaping @MainActor @Sendable () -> Bool) -> Task<Bool, Never>? {
        guard !isRunning, startupTask == nil else { return nil }
        if let retryAfter = nextRetryAfter, Date() < retryAfter { return nil }
        guard let backend = setup.backend(), setup.isCached(backend) else { return nil }
        let task = makeStartupTask(
            statusUpdate: nil, allowDownload: false, prewarm: Prewarm(backend: backend, wanted: wanted))
        startupTask = task
        return task
    }

    /// Calls off a pre-warm that is still under way and that nobody has come to need. An engine
    /// that is ready stays.
    func cancelPrewarm() {
        guard startupTask != nil, startupIsPrewarm, !isRunning else { return }
        Log.info("local llm: pre-warm called off")
        shutdown()
    }

    /// An engine is on its way.
    var isStarting: Bool { startupTask != nil }

    /// Somebody needs the engine that is on its way: from here on it is no pre-warm.
    private func joinStartup(allowDownload: Bool) {
        startupIsPrewarm = false
        if allowDownload { startupMayDownload = true }
    }

    /// Ends the startup under way without counting it as a failure: the next one is not held back.
    private func withdrawStartup(_ why: String) {
        Log.info("local llm: not started (\(why))")
        epoch += 1
        startupTask = nil
    }

    private func makeStartupTask(
        statusUpdate: (@Sendable (String) -> Void)?, allowDownload: Bool = true, prewarm: Prewarm? = nil
    ) -> Task<Bool, Never> {
        let startEpoch = epoch
        startupIsPrewarm = prewarm != nil
        startupMayDownload = allowDownload
        return Task<Bool, Never>(priority: .userInitiated) { [weak self] in
            guard let self else { return false }
            let ok = await self.startServer(statusUpdate: statusUpdate, epoch: startEpoch, prewarm: prewarm)
            await self.finishStartup(ok: ok, epoch: startEpoch)
            return ok
        }
    }

    private func finishStartup(ok: Bool, epoch startEpoch: Int) {
        guard startEpoch == epoch else { return }
        startupTask = nil
        nextRetryAfter = ok ? nil : Date().addingTimeInterval(Self.failureCooldownSeconds)
    }

    /// Non-streaming chat completion against the shared loopback engine.
    /// Returns `nil` if the engine is not ready, errors, or times out.
    ///
    /// With `systemBridge`, an engine that is not ready is stood in for by the model macOS brings
    /// along (`SystemLanguagePolisher`). Only for a caller that puts the answer past
    /// `DictationRewriter.guarded`.
    func complete(
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double = 0.0,
        timeoutSeconds: Double = 3.0,
        priority: String? = nil,
        requestGroup: String? = nil,
        requestSeq: Int? = nil,
        draftHint: String? = nil,
        promptLookup: Bool? = nil,
        systemBridge: Bool = false
    ) async -> String? {
        if systemBridge, !serverReady || serverPort == 0 {
            return await SystemLanguagePolisher.shared.complete(
                messages: messages, maxTokens: maxTokens, timeoutSeconds: timeoutSeconds)
        }
        return try? await completeDetailed(
            messages: messages, maxTokens: maxTokens, temperature: temperature, timeoutSeconds: timeoutSeconds,
            priority: priority, requestGroup: requestGroup, requestSeq: requestSeq, draftHint: draftHint,
            promptLookup: promptLookup
        ).get()
    }

    /// Why the local model gave no answer. Says nothing about what it was asked.
    enum CompletionFailure: Error, Equatable, Sendable {
        /// No engine is running, or it is still starting.
        case engineCold
        case timeout
        case http(Int)
        case badJSON
        case cancelled
        case connection
    }

    /// `complete`, for a caller that does something else for each way it can fail.
    func completeDetailed(
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double = 0.0,
        timeoutSeconds: Double = 3.0,
        priority: String? = nil,
        requestGroup: String? = nil,
        requestSeq: Int? = nil,
        draftHint: String? = nil,
        promptLookup: Bool? = nil
    ) async -> Result<String, CompletionFailure> {
        guard serverReady, serverPort != 0,
            let url = URL(string: "http://127.0.0.1:\(serverPort)/v1/chat/completions")
        else { return .failure(.engineCold) }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = Self.requestBody(
            messages: messages, maxTokens: maxTokens, temperature: temperature, stream: false,
            backend: runningBackend, priority: priority, requestGroup: requestGroup,
            requestSeq: requestSeq, draftHint: draftHint, promptLookup: promptLookup)
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else { return .failure(.badJSON) }
        request.httpBody = httpBody

        let activityToken = ResourceUsageMonitor.shared.beginActivity(.mlxLLM)
        defer { ResourceUsageMonitor.shared.endActivity(activityToken) }

        do {
            let (data, response) = try await Self.cancellableData(for: request, session: Self.loopbackSession)
            guard let http = response as? HTTPURLResponse else { return .failure(.connection) }
            guard (200..<300).contains(http.statusCode) else { return .failure(.http(http.statusCode)) }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let choices = json["choices"] as? [[String: Any]],
                let message = choices.first?["message"] as? [String: Any],
                let content = message["content"] as? String
            else { return .failure(.badJSON) }
            return .success(content)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure((error as? URLError)?.code == .timedOut ? .timeout : .connection)
        }
    }

    /// `complete`, told what is written so far while it is being written. Hangs up on the engine, which then stops,
    /// when the caller is cancelled. Nil when the engine is not ready or breaks off.
    func completeStreaming(
        messages: [[String: String]], maxTokens: Int, temperature: Double = 0.0, timeoutSeconds: Double = 30, priority: String? = nil,
        onText: @escaping @Sendable (String) -> Void
    ) async -> String? {
        guard serverReady, serverPort != 0, let url = URL(string: "http://127.0.0.1:\(serverPort)/v1/chat/completions") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: Self.requestBody(
            messages: messages, maxTokens: maxTokens, temperature: temperature, stream: true, backend: runningBackend, priority: priority))
        let activityToken = ResourceUsageMonitor.shared.beginActivity(.mlxLLM)
        defer { ResourceUsageMonitor.shared.endActivity(activityToken) }
        do {
            let (bytes, response) = try await Self.loopbackSession.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            var written = ""
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data: ") else { continue }
                let payload = line.dropFirst(6)
                if payload == "[DONE]" { break }
                guard let piece = Self.streamedPiece(String(payload)), !piece.isEmpty else { continue }
                written += piece
                onText(written)
            }
            return written.isEmpty ? nil : written
        } catch { return nil }
    }

    /// The words in one event of a streamed completion.
    static func streamedPiece(_ payload: String) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]], let delta = choices.first?["delta"] as? [String: Any] else { return nil }
        return delta["content"] as? String
    }

    /// The request in flight for one `cancellableData` call, so cancelling the caller can reach
    /// it. Whatever happens, its caller is answered exactly once.
    private final class InFlightRequest: @unchecked Sendable {
        typealias Answer = Result<(Data, URLResponse), Error>

        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        private var cancelled = false

        /// Takes the task and whoever waits for it. False when the caller was cancelled first:
        /// the task is not to be started, and the caller has been told.
        func begin(_ task: URLSessionDataTask, for continuation: CheckedContinuation<(Data, URLResponse), Error>) -> Bool {
            lock.lock()
            self.continuation = continuation
            let late = cancelled
            if !late { self.task = task }
            lock.unlock()
            guard late else { return true }
            task.cancel()
            finish(.failure(CancellationError()))
            return false
        }

        func finish(_ answer: Answer) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            task = nil
            lock.unlock()
            waiting?.resume(with: answer)
        }

        /// Tears the request down. The session then reports it cancelled, which is what
        /// answers the caller.
        func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            self.task = nil
            lock.unlock()
            task?.cancel()
        }
    }

    /// `session.data(for:)` that is torn down the moment the calling task is cancelled: the
    /// `URLSessionDataTask` is cancelled from the task's cancellation handler, which closes the
    /// socket, and the engine stops generating when its caller hangs up. A caller that gives
    /// way (an iPhone's request, when a dictation starts on this Mac) so frees the LLM at once
    /// instead of at its timeout. Throws `CancellationError` when that is what ended it.
    static func cancellableData(for request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        let inFlight = InFlightRequest()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let data, let response {
                        inFlight.finish(.success((data, response)))
                    } else if (error as? URLError)?.code == .cancelled {
                        inFlight.finish(.failure(CancellationError()))
                    } else {
                        inFlight.finish(.failure(error ?? URLError(.unknown)))
                    }
                }
                if inFlight.begin(task, for: continuation) { task.resume() }
            }
        } onCancel: {
            inFlight.cancel()
        }
    }

    /// Pre-computes and pins a static prompt prefix (e.g. `DictationRewriter`'s system + 7-shot header)
    /// into `yap-mlx`'s KV/SSM prefix cache so the very first dictation avoids cold static prefill.
    func warmPrefix(messages: [[String: String]]) async {
        guard serverReady, serverPort != 0, case .mlx = runningBackend,
            let url = URL(string: "http://127.0.0.1:\(serverPort)/v1/warm-prefix")
        else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = Self.requestBody(
            messages: messages, maxTokens: 1, temperature: 0.0, stream: false, backend: runningBackend)
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await Self.loopbackSession.data(for: request)
    }

    /// Ensures the model is present and the local engine is running and warmed.
    /// When `maxWaitSeconds` is set, bounds how long this caller waits without cancelling the shared
    /// background startup (so a cold Metal shader compile or download can finish in the background).
    /// Without `allowDownload` an engine whose weights are not on disk is not started.
    func ensureReady(
        maxWaitSeconds: Double? = nil,
        allowDownload: Bool = true,
        statusUpdate: (@Sendable (String) -> Void)? = nil
    ) async -> Bool {
        if isRunning { return true }
        // Not even waited for when somebody else's download is what it would be waiting for.
        if !allowDownload {
            guard let backend = setup.backend(), setup.isCached(backend) else { return false }
        }
        if startupTask != nil {
            joinStartup(allowDownload: allowDownload)
        } else {
            if let retryAfter = nextRetryAfter, Date() < retryAfter {
                return false
            }
            startupTask = makeStartupTask(statusUpdate: statusUpdate, allowDownload: allowDownload)
        }
        guard let task = startupTask else { return isRunning }
        guard let maxWaitSeconds else {
            return await task.value && isRunning
        }
        if maxWaitSeconds <= 0 {
            return isRunning
        }
        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if isRunning { return true }
            if startupTask == nil { return isRunning }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return isRunning
    }

    /// Background JSON art-direction completion for album covers (`CoverArtDirector`).
    /// Uses `"background"` priority and never cold-starts the model unless explicitly requested,
    /// ensuring zero impact on dictation latency.
    func completeArtDirection(
        messages: [[String: String]],
        maxTokens: Int = 220,
        temperature: Double = 0.45,
        timeoutSeconds: Double = 5.0,
        allowColdStart: Bool = false
    ) async -> String? {
        if !isRunning {
            guard allowColdStart, Self.isModelCachedOnDisk else { return nil }
            guard await ensureReady(maxWaitSeconds: min(timeoutSeconds, 4.0)) else { return nil }
        }
        return await complete(
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            timeoutSeconds: timeoutSeconds,
            priority: "background",
            requestGroup: "cover-art-director"
        )
    }

    // MARK: - Open loops

    /// Turns a vague spoken commitment ("I have to send this to my manager") plus the surrounding turns into
    /// one concrete, self-contained action item ("Send Q4 benchmark deck to manager"). Never starts the engine
    /// unless `allowStartingEngine` is set, so it costs nothing when the model is cold. Returns nil when the
    /// engine is unavailable, slow, or the answer fails validation.
    func resolveOpenLoop(
        rawClause: String,
        contextTurns: [String],
        sessionTitle: String,
        allowStartingEngine: Bool = false,
        timeoutSeconds: Double = 3.0
    ) async -> String? {
        let clause = rawClause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clause.isEmpty else { return nil }
        if !isRunning {
            guard allowStartingEngine, await ensureReady(maxWaitSeconds: 20) else { return nil }
        }
        let messages = Self.openLoopMessages(rawClause: clause, contextTurns: contextTurns, sessionTitle: sessionTitle)
        guard let raw = await complete(
            messages: messages, maxTokens: Self.openLoopMaxTokens, temperature: 0.0, timeoutSeconds: timeoutSeconds)
        else { return nil }
        return Self.sanitizeOpenLoop(raw)
    }

    static let openLoopMaxTokens = 28

    static func openLoopMessages(rawClause: String, contextTurns: [String], sessionTitle: String) -> [[String: String]] {
        let system =
            "Rewrite the spoken commitment as one short, self-contained action item in imperative mood (at most 12 words). "
            + "Use the context to replace vague words like this, that, it, or them with the concrete thing. "
            + "Do not invent details that are not in the context. Output only the action item."
        var user = ""
        let title = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { user += "Conversation: \(title)\n" }
        let turns = contextTurns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(6)
            .map { String($0.prefix(280)) }
        if !turns.isEmpty {
            user += "Context:\n" + turns.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        user += "Commitment: \(String(rawClause.prefix(400)))"
        return [
            ["role": "system", "content": system],
            ["role": "user", "content": user],
        ]
    }

    /// First line, without quotes, bullets, labels, or a trailing period. Rejects empty or rambling output.
    static func sanitizeOpenLoop(_ raw: String) -> String? {
        guard
            var line = raw.components(separatedBy: .newlines)
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty })
        else { return nil }
        let quotes = CharacterSet(charactersIn: "\"'“”‘’`*_ ")
        line = line.trimmingCharacters(in: quotes)
        for label in ["action item:", "action:", "task:", "todo:", "to-do:"] where line.lowercased().hasPrefix(label) {
            line = String(line.dropFirst(label.count)).trimmingCharacters(in: .whitespaces)
        }
        line = String(line.drop(while: { "-*•0123456789.) ".contains($0) }))
        line = line.trimmingCharacters(in: quotes)
        while line.hasSuffix(".") || line.hasSuffix("!") { line.removeLast() }
        line = line.trimmingCharacters(in: .whitespaces)
        let words = line.split(whereSeparator: \.isWhitespace)
        guard !line.isEmpty, words.count <= 18, line.count <= 140 else { return nil }
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    /// Result of Stage 2 local LLM verification for whether a later conversation resolved an open loop.
    struct OpenLoopCompletionVerdict: Equatable, Sendable {
        let done: Bool
        let confidence: Double
        let evidence: String?
    }

    static let openLoopCompletionMaxTokens = 96

    /// Checks whether a later transcript excerpt explicitly confirms an open loop was completed/resolved.
    /// Fails closed (`nil`) when the local engine is unavailable, slow, or returns malformed JSON.
    func confirmOpenLoopCompletion(
        loopText: String,
        withSpeaker: String?,
        sessionTitle: String,
        excerptTurns: [String],
        allowStartingEngine: Bool = false,
        timeoutSeconds: Double = 5.0
    ) async -> OpenLoopCompletionVerdict? {
        let cleanLoop = loopText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLoop.isEmpty, !excerptTurns.isEmpty else { return nil }
        if !isRunning {
            guard allowStartingEngine, Self.isModelCachedOnDisk, await ensureReady(maxWaitSeconds: 20) else { return nil }
        }
        let messages = Self.openLoopCompletionMessages(
            loopText: cleanLoop, withSpeaker: withSpeaker, sessionTitle: sessionTitle, excerptTurns: excerptTurns)
        guard let raw = await complete(
            messages: messages,
            maxTokens: Self.openLoopCompletionMaxTokens,
            temperature: 0.0,
            timeoutSeconds: timeoutSeconds,
            priority: "background"
        ) else { return nil }
        return Self.parseOpenLoopCompletionVerdict(raw)
    }

    static func openLoopCompletionMessages(
        loopText: String,
        withSpeaker: String?,
        sessionTitle: String,
        excerptTurns: [String]
    ) -> [[String: String]] {
        let system =
            "You judge whether a later conversation explicitly confirms that an earlier open loop (action item) has been completed or resolved. "
            + "Return ONLY a single strict JSON object: {\"done\": true|false, \"confidence\": 0.0-1.0, \"evidence\": \"short quote <= 80 chars\"}. "
            + "Set done=true ONLY when the later conversation clearly states the task was already finished, handled, sent, checked, booked, paid, merged, or resolved. "
            + "Set done=false if the task is merely mentioned again, still pending, planned for later, negated (e.g. haven't/didn't/not yet), or unrelated. "
            + "Output ONLY valid JSON with no markdown or extra text."
        var user = "Open loop: \(String(loopText.prefix(240)))\n"
        if let speaker = withSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
            user += "With: \(String(speaker.prefix(80)))\n"
        }
        let title = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            user += "Later conversation: \(String(title.prefix(120)))\n"
        }
        let turns = excerptTurns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(4)
            .map { String($0.prefix(280)) }
        user += "Later turns:\n" + turns.map { "- \($0)" }.joined(separator: "\n")
        return [
            ["role": "system", "content": system],
            ["role": "user", "content": user],
        ]
    }

    private struct RawOpenLoopCompletionVerdict: Decodable {
        let done: Bool
        let confidence: Double
        let evidence: String?
    }

    /// Parses the strict JSON verdict from the local LLM, tolerating surrounding whitespace or
    /// code fences if emitted. Rejects missing fields, wrong types, or out-of-range confidence.
    static func parseOpenLoopCompletionVerdict(_ raw: String) -> OpenLoopCompletionVerdict? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start <= end
        else { return nil }
        let slice = String(trimmed[start...end])
        guard let data = slice.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(RawOpenLoopCompletionVerdict.self, from: data)
        else { return nil }

        let confidence = decoded.confidence
        guard confidence.isFinite, confidence >= 0.0, confidence <= 1.0 else { return nil }

        let rawEvidence = decoded.evidence?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”"))
        let evidence: String? = rawEvidence.flatMap { text in
            guard !text.isEmpty else { return nil }
            return text.count > 80 ? String(text.prefix(79)).trimmingCharacters(in: .whitespaces) + "…" : text
        }
        return OpenLoopCompletionVerdict(done: decoded.done, confidence: confidence, evidence: evidence)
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


    /// Streams rewritten spoken text tokens over SSE, chunking longer text into independent sections so
    /// playback starts immediately on section 1 without summarizing away later details.
    func streamRewrite(
        _ input: String,
        expressiveStyle: ExpressiveStyle = .none
    ) -> AsyncThrowingStream<String, Error> {
        let ready = serverReady
        let port = serverPort
        let backend = runningBackend
        let prompt = Self.systemPrompt + expressiveStyle.promptSuffix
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

                let activityToken = ResourceUsageMonitor.shared.beginActivity(.mlxLLM)
                defer { ResourceUsageMonitor.shared.endActivity(activityToken) }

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
                        let body = Self.requestBody(
                            messages: [
                                ["role": "system", "content": prompt],
                                ["role": "user", "content": chunk],
                            ],
                            maxTokens: maxTokens, temperature: 0.1, stream: true, backend: backend)
                        request.httpBody = try JSONSerialization.data(withJSONObject: body)

                        let (bytes, response) = try await URLSession.shared.bytes(for: request)
                        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                            throw NSError(
                                domain: "SpeechRewriter", code: http.statusCode,
                                userInfo: [NSLocalizedDescriptionKey: "local engine HTTP \(http.statusCode)"])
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
        epoch += 1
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
        runningBackend = nil
    }

    /// Synchronous best-effort cleanup for process exit / signal handlers (avoids orphaned engines).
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

    private func startServer(
        statusUpdate: (@Sendable (String) -> Void)?, epoch startEpoch: Int, prewarm: Prewarm?
    ) async -> Bool {
        if let prewarm {
            let wanted = await prewarm.wanted()
            guard startEpoch == epoch, !Task.isCancelled else { return false }
            // Nothing is waited for between here and the launch, so what holds now holds then.
            // Somebody who needs the engine may have joined meanwhile: then it is any other start.
            if startupIsPrewarm {
                guard wanted else {
                    withdrawStartup("no longer wanted")
                    return false
                }
                guard setup.backend() == prewarm.backend else {
                    withdrawStartup("another model was picked")
                    return false
                }
            }
        }
        guard let backend = setup.backend() else {
            Log.info("local llm: no engine (yap-mlx missing and llama-server not installed); using deterministic SpeechFormatter")
            return false
        }
        switch backend {
        case .mlx(let model, let binary):
            return await startMLX(model: model, binary: binary, statusUpdate: statusUpdate, epoch: startEpoch)
        case .llamaServer(let binary):
            return await startLlamaServer(binary: binary, statusUpdate: statusUpdate, epoch: startEpoch)
        }
    }

    /// Adopts a freshly launched process as the engine, or terminates it when a newer startup won.
    private func adopt(_ process: Process, epoch startEpoch: Int) -> Bool {
        guard startEpoch == epoch, !Task.isCancelled else {
            if process.isRunning { process.terminate() }
            return false
        }
        serverProcess = process
        let launchedPID = process.processIdentifier
        trackedPID.withLock { $0 = launchedPID }
        process.terminationHandler = { [weak self] proc in
            let pid = proc.processIdentifier
            Task { await self?.processExited(pid: pid) }
        }
        return true
    }

    /// Kills `process` and clears engine state, but only when it still belongs to the current epoch.
    private func abandon(_ process: Process, epoch startEpoch: Int) {
        if process.isRunning { process.terminate() }
        guard startEpoch == epoch, serverProcess === process else { return }
        trackedPID.withLock { $0 = 0 }
        serverProcess = nil
        serverReady = false
        serverPort = 0
        runningBackend = nil
    }

    /// `yap-mlx` exits by itself when idle; forget it so the next request starts a fresh one.
    private func processExited(pid: pid_t) {
        guard let proc = serverProcess, proc.processIdentifier == pid else { return }
        if case .mlx(let model, _) = runningBackend {
            Log.info("local llm: \(model.shortName) engine exited (status \(proc.terminationStatus)); memory returned")
        }
        trackedPID.withLock { if $0 == pid { $0 = 0 } }
        serverProcess = nil
        serverReady = false
        serverPort = 0
        runningBackend = nil
    }

    private func startMLX(
        model: LocalLLMModelChoice, binary: URL, statusUpdate: (@Sendable (String) -> Void)?, epoch startEpoch: Int
    ) async -> Bool {
        guard let repo = model.mlxRepoID else { return false }
        let backend = Backend.mlx(model: model, binary: binary)
        if !setup.isCached(backend) {
            guard startupMayDownload else {
                withdrawStartup("its weights are not on disk")
                return false
            }
            statusUpdate?("Downloading \(model.shortName)…")
            Log.info("local llm: downloading \(repo)…")
            let ok = await setup.downloadMLX(model) { fraction in
                statusUpdate?("Downloading \(model.shortName)… \(Int((fraction * 100).rounded()))%")
            }
            guard ok else {
                Log.info("local llm: \(repo) download failed")
                return false
            }
            guard startEpoch == epoch, !Task.isCancelled else { return false }
        }

        let started = Date()
        let process = Process()
        process.executableURL = binary
        process.arguments = [
            "--model", repo,
            "--port", "0",
            "--cache-dir", LocalLLMPaths.mlxCacheDirectory.path,
            "--idle-timeout", "\(Self.mlxIdleTimeoutSeconds)",
            "--parent-pid", "\(getpid())",
        ]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdoutLines = LineCollector()
        let stderrTail = TailBuffer()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { stdoutLines.append(chunk) }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { stderrTail.append(chunk) }
        }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            Log.info("local llm: failed to launch yap-mlx: \(error.localizedDescription)")
            return false
        }
        guard adopt(process, epoch: startEpoch) else { return false }

        // READY 127.0.0.1:<port> arrives in ~50 ms; weights load separately below.
        var port: UInt16?
        for _ in 0..<300 {
            if let found = stdoutLines.readyPort() {
                port = found
                break
            }
            if Task.isCancelled || !process.isRunning || startEpoch != epoch { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard let port, startEpoch == epoch, process.isRunning else {
            if startEpoch == epoch {
                Log.info("local llm: yap-mlx did not become ready (\(stderrTail.lastLine ?? "no output"))")
            }
            abandon(process, epoch: startEpoch)
            return false
        }
        // The helper downloads weights it is told to load and cannot find.
        guard startupMayDownload || setup.isCached(backend) else {
            abandon(process, epoch: startEpoch)
            withdrawStartup("its weights are not on disk")
            return false
        }
        serverPort = port

        // Load weights from disk (first run also compiles Metal kernels).
        let loaded = await Self.post(port: port, path: "/v1/load", timeout: 180)
        guard loaded, startEpoch == epoch, process.isRunning, !Task.isCancelled else {
            if startEpoch == epoch {
                Log.info("local llm: \(model.shortName) failed to load (\(stderrTail.lastLine ?? "no output"))")
            }
            abandon(process, epoch: startEpoch)
            return false
        }
        runningBackend = backend
        serverReady = true
        await warmPrefixCache()
        let ms = Int((Date().timeIntervalSince(started) * 1000).rounded())
        Log.info("local llm: \(model.shortName) (MLX) ready on 127.0.0.1:\(port) in \(ms) ms")
        return true
    }

    private func startLlamaServer(
        binary: String, statusUpdate: (@Sendable (String) -> Void)?, epoch startEpoch: Int
    ) async -> Bool {
        if !setup.isCached(.llamaServer(binary: binary)) {
            guard startupMayDownload else {
                withdrawStartup("its weights are not on disk")
                return false
            }
            do {
                try await setup.downloadGGUF(statusUpdate)
            } catch {
                Log.info("speech rewriter: model download failed: \(error.localizedDescription)")
                return false
            }
        }
        guard startEpoch == epoch, !Task.isCancelled else { return false }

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
        let stderrTail = TailBuffer()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stderrTail.append(chunk)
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
        guard adopt(process, epoch: startEpoch) else { return false }
        serverPort = port

        guard let healthURL = URL(string: "http://127.0.0.1:\(port)/health") else {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            abandon(process, epoch: startEpoch)
            return false
        }

        // Allow up to 60 s on cold start so first-run macOS Metal shader compilation (~15-25 s)
        // always finishes and populates the Metal shader archive instead of getting killed mid-compile.
        let started = Date()
        for _ in 0..<600 {
            if Task.isCancelled || !process.isRunning || startEpoch != epoch {
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                if let lastLine = stderrTail.lastLine {
                    Log.info("speech rewriter: llama-server exited early: \(lastLine)")
                }
                abandon(process, epoch: startEpoch)
                return false
            }
            if let (data, resp) = try? await URLSession.shared.data(from: healthURL),
                let http = resp as? HTTPURLResponse, http.statusCode == 200,
                String(data: data, encoding: .utf8)?.contains("ok") == true
            {
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                guard startEpoch == epoch, process.isRunning else {
                    abandon(process, epoch: startEpoch)
                    return false
                }
                runningBackend = .llamaServer(binary: binary)
                serverReady = true
                await warmPrefixCache()
                let ms = Int((Date().timeIntervalSince(started) * 1000).rounded())
                Log.info("speech rewriter: LFM2.5-1.2B ready on 127.0.0.1:\(port) in \(ms) ms")
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if let lastLine = stderrTail.lastLine {
            Log.info("speech rewriter: timed out waiting for llama-server health check (last stderr: \(lastLine))")
        } else {
            Log.info("speech rewriter: timed out waiting for llama-server health check")
        }
        abandon(process, epoch: startEpoch)
        return false
    }

    private static func post(port: UInt16, path: String, timeout: TimeInterval) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        guard let (_, response) = try? await URLSession.shared.data(for: request),
            let http = response as? HTTPURLResponse
        else { return false }
        return (200..<300).contains(http.statusCode)
    }

    private func warmPrefixCache() async {
        guard serverPort != 0 else { return }
        if case .mlx = runningBackend {
            // Pin DictationRewriter's exact 7-shot prefix KV cache AND run a tiny 1-token pass
            // so Metal shaders and the dictation prefix cache are both hot before the first take.
            await warmPrefix(messages: DictationRewriter.warmPrefixMessages)
            _ = await complete(
                messages: DictationRewriter.warmPrefixMessages, maxTokens: 4, temperature: 0.0,
                timeoutSeconds: 10, priority: "speculative")
            return
        }
        guard let url = URL(string: "http://127.0.0.1:\(serverPort)/v1/chat/completions") else {
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = Self.requestBody(
            messages: [
                ["role": "system", "content": Self.systemPrompt],
                ["role": "user", "content": "ok"],
            ],
            maxTokens: 4, temperature: 0.0, stream: false, backend: runningBackend)
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await Self.loopbackSession.data(for: request)
    }

    /// Downloads the legacy LFM2.5-1.2B GGUF when missing (used by the `llama-server` fallback).
    static func ensureGGUFDownloaded(statusUpdate: (@Sendable (String) -> Void)? = nil) async throws {
        let fm = FileManager.default
        if isGGUFCached { return }
        try fm.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        statusUpdate?("Downloading rewriter…")
        Log.info("speech rewriter: downloading \(modelFileName)…")
        let (tmpURL, response) = try await URLSession.shared.download(from: modelDownloadURL)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "SpeechRewriter", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(modelFileName)"])
        }
        if fm.fileExists(atPath: modelPath.path) {
            try fm.removeItem(at: modelPath)
        }
        try fm.moveItem(at: tmpURL, to: modelPath)
        Log.info("speech rewriter: saved \(modelPath.path)")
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

/// Collects a child's stdout lines (thread-safe) to spot `READY 127.0.0.1:<port>`.
final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var port: UInt16?

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard port == nil else { return }
        buffer.append(data)
        let text = String(decoding: buffer, as: UTF8.self)
        for line in text.components(separatedBy: .newlines) {
            if let found = Self.parseReady(line) {
                port = found
                buffer.removeAll()
                return
            }
        }
        if buffer.count > 16_384 { buffer.removeFirst(buffer.count - 16_384) }
    }

    func readyPort() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return port
    }

    /// Parses `READY 127.0.0.1:<port>`.
    static func parseReady(_ line: String) -> UInt16? {
        let prefix = "READY 127.0.0.1:"
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(prefix) else { return nil }
        guard let port = UInt16(trimmed.dropFirst(prefix.count)), port != 0 else { return nil }
        return port
    }
}

/// Keeps the last 4 KB of a child's stderr for diagnostics.
final class TailBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        if buffer.count > 4096 { buffer.removeFirst(buffer.count - 4096) }
        lock.unlock()
    }

    var lastLine: String? {
        lock.lock()
        let text = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        guard !text.isEmpty else { return nil }
        return text.components(separatedBy: .newlines).last
    }
}
