import Foundation

/// The on-device language model behind Read Aloud rewording, Dictation Polish, meeting titles,
/// moments, and open-loop cleanup. MLX models run in the bundled `yap-mlx` helper (no Homebrew);
/// the legacy GGUF option keeps the old `llama-server` path.
enum LocalLLMModelChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Picks a model for this Mac's unified memory (see `recommended(forPhysicalMemory:)`).
    case auto
    case qwen35_08b = "qwen3.5-0.8b"
    case gemma4_e2b = "gemma4-e2b"
    case lfm25_8b_moe = "lfm2.5-8b-a1b"
    case lfm25_12b_gguf = "lfm2.5-1.2b-gguf"

    enum Engine: Equatable, Sendable {
        case mlx
        case llamaServer
    }

    var id: String { rawValue }

    /// Every concrete model, smallest first (everything except `.auto`).
    static let models: [LocalLLMModelChoice] = [.qwen35_08b, .gemma4_e2b, .lfm25_8b_moe, .lfm25_12b_gguf]

    /// Below this, Auto picks Qwen 3.5 0.8B; at or above it, Gemma 4 E2B.
    static let gemmaTierThresholdBytes: UInt64 = 16 * 1024 * 1024 * 1024

    static func recommended(forPhysicalMemory bytes: UInt64) -> LocalLLMModelChoice {
        bytes < gemmaTierThresholdBytes ? .qwen35_08b : .gemma4_e2b
    }

    /// The concrete model to run: `.auto` becomes the RAM-tier pick, anything else is itself.
    func resolved(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> LocalLLMModelChoice {
        self == .auto ? Self.recommended(forPhysicalMemory: physicalMemory) : self
    }

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .qwen35_08b: return "Qwen 3.5 0.8B (4-bit)"
        case .gemma4_e2b: return "Gemma 4 E2B (4-bit)"
        case .lfm25_8b_moe: return "LFM 2.5 8B-A1B MoE (4-bit)"
        case .lfm25_12b_gguf: return "LFM 2.5 1.2B (Legacy GGUF)"
        }
    }

    /// Short name for sentences like "Recommended for your 36 GB Mac: Gemma 4 E2B".
    var shortName: String {
        switch self {
        case .auto: return "Auto"
        case .qwen35_08b: return "Qwen 3.5 0.8B"
        case .gemma4_e2b: return "Gemma 4 E2B"
        case .lfm25_8b_moe: return "LFM 2.5 8B-A1B"
        case .lfm25_12b_gguf: return "LFM 2.5 1.2B"
        }
    }

    var summary: String {
        switch self {
        case .auto: return "Picks the best model for this Mac's memory."
        case .qwen35_08b: return "Smallest and quickest. Good for 8 GB Macs. ~170–250 ms rewrites."
        case .gemma4_e2b: return "Best quality for its size. ~260 ms rewrites, ~60 ms titles."
        case .lfm25_8b_moe: return "Largest mixture-of-experts model, run without thinking. ~220–280 ms."
        case .lfm25_12b_gguf: return "The previous engine. Needs llama-server (brew install llama.cpp)."
        }
    }

    /// Hugging Face repo `yap-mlx` downloads; nil for `.auto` and the GGUF option.
    var mlxRepoID: String? {
        switch self {
        case .auto, .lfm25_12b_gguf: return nil
        case .qwen35_08b: return "mlx-community/Qwen3.5-0.8B-4bit"
        case .gemma4_e2b: return "mlx-community/gemma-4-e2b-it-4bit"
        case .lfm25_8b_moe: return "mlx-community/LFM2.5-8B-A1B-MLX-4bit"
        }
    }

    var engine: Engine { self == .lfm25_12b_gguf ? .llamaServer : .mlx }

    /// Approximate peak unified memory while generating, in GB.
    var approxRAMGB: Double {
        switch self {
        case .auto: return Self.auto.resolved().approxRAMGB
        case .qwen35_08b: return 0.7
        case .gemma4_e2b: return 2.8
        case .lfm25_8b_moe: return 5.0
        case .lfm25_12b_gguf: return 1.0
        }
    }

    /// Smallest Mac (GB of unified memory) this model is comfortable on.
    var minRAMGB: Int {
        switch self {
        case .auto, .qwen35_08b, .lfm25_12b_gguf: return 8
        case .gemma4_e2b: return 16
        case .lfm25_8b_moe: return 24
        }
    }

    /// LFM 2.5 8B-A1B always thinks first; an empty `<think></think>` prefill skips straight to the answer.
    var requiresNoThinkPrefill: Bool { self == .lfm25_8b_moe }

    static let noThinkPrefill = "<think>\n</think>\n"

    func fits(physicalMemory: UInt64) -> Bool {
        Self.gigabytes(physicalMemory) >= minRAMGB
    }

    /// Whole GB of unified memory, as Apple advertises it (36 GB, 16 GB, …).
    static func gigabytes(_ bytes: UInt64) -> Int {
        Int((Double(bytes) / 1_073_741_824).rounded())
    }

    static var thisMacGB: Int { gigabytes(ProcessInfo.processInfo.physicalMemory) }
}

/// Where model weights and the `yap-mlx` helper live.
enum LocalLLMPaths {
    /// Mirrors `CLIOptions.defaultCacheDir` / `ModelCacheLayout` in `native/mlx-llm`.
    static let mlxCacheDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/yap/models/mlx", isDirectory: true)
    static let completeMarker = ".yap-complete"

    static func mlxDirectory(for repoID: String) -> URL {
        repoID.split(separator: "/").reduce(mlxCacheDirectory) {
            $0.appendingPathComponent(String($1), isDirectory: true)
        }
    }

    static func isCached(_ choice: LocalLLMModelChoice) -> Bool {
        let model = choice.resolved()
        switch model.engine {
        case .llamaServer:
            return SpeechRewriter.isGGUFCached
        case .mlx:
            guard let repo = model.mlxRepoID else { return false }
            return FileManager.default.fileExists(
                atPath: mlxDirectory(for: repo).appendingPathComponent(completeMarker).path)
        }
    }

    /// Bytes on disk for a cached model, or nil when not downloaded.
    static func cachedBytes(_ choice: LocalLLMModelChoice) -> Int64? {
        let model = choice.resolved()
        guard isCached(model) else { return nil }
        let root: URL
        switch model.engine {
        case .llamaServer: root = SpeechRewriter.modelPath
        case .mlx: root = mlxDirectory(for: model.mlxRepoID ?? "")
        }
        return directorySize(root)
    }

    static func deleteCache(_ choice: LocalLLMModelChoice) throws {
        let model = choice.resolved()
        switch model.engine {
        case .llamaServer:
            if FileManager.default.fileExists(atPath: SpeechRewriter.modelPath.path) {
                try FileManager.default.removeItem(at: SpeechRewriter.modelPath)
            }
        case .mlx:
            guard let repo = model.mlxRepoID else { return }
            let dir = mlxDirectory(for: repo)
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
        }
    }

    /// The `yap-mlx` helper: beside Yap's executable in `Yap.app/Contents/MacOS`, then `YAP_MLX_PATH`,
    /// then the cached local dev build. Requires its Metal library: `mlx.metallib` beside the binary (dev
    /// builds), or `Contents/Resources/mlx-swift_Cmlx.bundle` in the app (a bare metallib inside
    /// `Contents/MacOS` would break `codesign --verify --strict` and notarization).
    static func mlxBinary() -> URL? {
        var candidates: [URL] = []
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            candidates.append(exe.deletingLastPathComponent().appendingPathComponent("yap-mlx"))
        }
        if let env = ProcessInfo.processInfo.environment["YAP_MLX_PATH"], !env.isEmpty {
            candidates.append(URL(fileURLWithPath: (env as NSString).expandingTildeInPath))
        }
        candidates.append(
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/yap/mlx-build/products/yap-mlx"))
        let fm = FileManager.default
        return candidates.first { url in
            guard fm.isExecutableFile(atPath: url.path) else { return false }
            let dir = url.deletingLastPathComponent()
            return [
                dir.appendingPathComponent("mlx.metallib"),
                dir.appendingPathComponent("../Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"),
            ].contains { fm.fileExists(atPath: $0.standardizedFileURL.path) }
        }
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let file as URL in e {
                total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }
}

/// Runs `yap-mlx --download-only` for MLX weights, sharing one download per model between Settings and
/// the engine, and fanning its JSON progress lines out to every observer.
actor MLXModelDownloads {
    static let shared = MLXModelDownloads()

    private var tasks: [String: Task<Bool, Never>] = [:]
    private var observers: [String: [UUID: @Sendable (Double) -> Void]] = [:]
    private var processes: [String: Process] = [:]

    func isDownloading(_ model: LocalLLMModelChoice) -> Bool {
        guard let repo = model.resolved().mlxRepoID else { return false }
        return tasks[repo] != nil
    }

    /// Downloads `model` if needed. Returns true once its weights are fully cached.
    func download(_ model: LocalLLMModelChoice, progress: (@Sendable (Double) -> Void)? = nil) async -> Bool {
        let model = model.resolved()
        guard let repo = model.mlxRepoID else { return false }
        if LocalLLMPaths.isCached(model) { return true }
        guard let binary = LocalLLMPaths.mlxBinary() else {
            Log.info("local llm: yap-mlx is not available to download \(repo)")
            return false
        }
        let token = UUID()
        if let progress { observers[repo, default: [:]][token] = progress }
        let task: Task<Bool, Never>
        if let running = tasks[repo] {
            task = running
        } else {
            task = Task { await self.run(binary: binary, repo: repo, model: model) }
            tasks[repo] = task
        }
        let ok = await task.value
        observers[repo]?[token] = nil
        if tasks[repo] == task { tasks[repo] = nil }
        return ok
    }

    func cancel(_ model: LocalLLMModelChoice) {
        guard let repo = model.resolved().mlxRepoID else { return }
        processes[repo]?.terminate()
    }

    private func report(_ repo: String, _ fraction: Double) {
        for observer in (observers[repo] ?? [:]).values { observer(fraction) }
    }

    private func run(binary: URL, repo: String, model: LocalLLMModelChoice) async -> Bool {
        let process = Process()
        process.executableURL = binary
        process.arguments = [
            "--model", repo, "--download-only", "--cache-dir", LocalLLMPaths.mlxCacheDirectory.path,
        ]
        let stdout = Pipe()
        let lines = JSONLineReader { [weak self] object in
            guard let self else { return }
            if object["event"] as? String == "progress", let fraction = object["fraction"] as? Double {
                Task { await self.report(repo, fraction) }
            } else if object["event"] as? String == "error", let message = object["message"] as? String {
                Log.info("local llm: download \(repo) failed: \(message)")
            }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { lines.append(chunk) }
        }
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let exited = AsyncExit()
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            Log.info("local llm: could not start yap-mlx download: \(error.localizedDescription)")
            return false
        }
        processes[repo] = process
        await exited.wait()
        processes[repo] = nil
        stdout.fileHandleForReading.readabilityHandler = nil
        let ok = process.terminationStatus == 0 && LocalLLMPaths.isCached(model)
        if ok {
            report(repo, 1)
            Log.info("local llm: downloaded \(repo)")
        }
        return ok
    }
}

/// Splits a byte stream into JSON-object lines.
final class JSONLineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let onObject: @Sendable ([String: Any]) -> Void

    init(onObject: @escaping @Sendable ([String: Any]) -> Void) {
        self.onObject = onObject
    }

    func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var objects: [[String: Any]] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
                objects.append(object)
            }
        }
        lock.unlock()
        objects.forEach(onObject)
    }
}

/// Lets async code await a `Process` termination handler.
final class AsyncExit: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        done = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if done {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}
