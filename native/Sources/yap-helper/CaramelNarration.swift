import Darwin
import Foundation
import SwiftUI

/// The voice and style travel separately from the words. Only the planner
/// can insert Caramel's special pause tokens into the text.
enum CaramelNarration {
    struct Phrase: Codable, Equatable {
        enum Tone: String, Codable { case normal, conversational, casual, plain }
        let text: String
        let tone: Tone
        let voice: String
    }

    static func plan(_ input: String, voice: String, automatic: Bool) -> [Phrase] {
        let text = input.replacingOccurrences(of: #"(?i)<p:\s*\d+>"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return [] }
        var phrases: [Phrase] = []
        var group: [String] = []
        var count = 0

        func flush() {
            guard !group.isEmpty else { return }
            var spoken = group.joined(separator: " ")
            var tone = Phrase.Tone.normal
            if automatic {
                // Keep questions matter-of-fact and let punctuation handle most
                // transitions. Caramel's emotional presets tend to drag out a read.
                if spoken.range(of: #"(?i)\b(warning|danger|failed|urgent|caution|error|cannot|couldn['’]t)\b"#,
                                options: .regularExpression) != nil || count <= 5 {
                    tone = .plain
                } else {
                    tone = spoken.hasSuffix("?") ? .conversational : .casual
                }
                if group.count > 1, let last = group.last,
                   last.range(of: #"(?i)^(instead|however|finally)\b"#, options: .regularExpression) != nil {
                    spoken = group.dropLast().joined(separator: " ") + " <p:200> " + last
                }
            }
            phrases.append(Phrase(text: spoken, tone: tone, voice: voice))
            group.removeAll(keepingCapacity: true)
            count = 0
        }

        // Keep short sentences together. Prefer clause breaks on long prose.
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { part, _, _, _ in
            guard let part else { return }
            var words = part.split(whereSeparator: \.isWhitespace)[...]
            while !words.isEmpty {
                if count + words.count > 24 || group.count == 3 { flush() }
                var length = min(words.count, 24)
                if words.count > 24, let i = words.prefix(24).lastIndex(where: { ",;:—".contains($0.last ?? " ") }),
                   words.distance(from: words.startIndex, to: i) >= 7 {
                    length = words.distance(from: words.startIndex, to: i) + 1
                }
                group.append(words.prefix(length).joined(separator: " "))
                count += length
                words = words.dropFirst(length)
                if !words.isEmpty { flush() }
            }
        }
        flush()
        return phrases
    }

    static let root = Paths.support.appendingPathComponent("Caramel-2", isDirectory: true)
    static var python: URL { root.appendingPathComponent(".venv/bin/python") }
    static func resource(_ name: String) -> URL? {
        if let file = Bundle.main.url(forResource: name, withExtension: nil) { return file }
        #if DEBUG
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts")
        let path = scripts.appendingPathComponent(name)
        if FileManager.default.isReadableFile(atPath: path.path) { return path }
        #endif
        return nil
    }

    static var installed: Bool {
        let fm = FileManager.default
        let revision = try? String(contentsOf: root.appendingPathComponent("ready"), encoding: .utf8)
        return revision == "c9d3330b16626cbbf49339387c67386326aed792" &&
            fm.isExecutableFile(atPath: python.path) &&
            ["caramel.py", "model.safetensors", "voices.safetensors", "vocoder.safetensors", "config.json", "tokenizer.json"]
                .allSatisfy { fm.isReadableFile(atPath: root.appendingPathComponent($0).path) }
    }

    static func worker() throws -> MakimaVoice {
        guard installed, let bridge = resource("caramel-voice.py") else { throw SpeakError.caramelUnavailable }
        return MakimaVoice(caramelPython: python.path, bridge: bridge.path, directory: root.path)
    }

    static func requests(_ text: String, voice: SpeakOptions) throws -> [String] {
        let phrases = plan(text, voice: voice.resolvedSpeaker ?? "female", automatic: voice.automaticDelivery)
        guard !phrases.isEmpty else { throw SpeakError.emptyText }
        let encoder = JSONEncoder()
        return try phrases.map { phrase in
            // Refuse oversized unbroken identifiers before scheduling any audio.
            guard phrase.text.utf8.count <= 1024 else { throw SpeakError.caramelUnavailable }
            return String(decoding: try encoder.encode(phrase), as: UTF8.self)
        }
    }
}

enum CaramelInstallStage: String, Codable, Equatable, Sendable {
    case idle
    case venv
    case packages
    case download
    case verify
    case warmup
    case ready
}

struct CaramelInstallProgress: Equatable, Sendable {
    static let prefix = "YAP_PROGRESS "

    let stage: CaramelInstallStage
    let detail: String?
    let file: String?
    let fileIndex: Int?
    let fileCount: Int?
    let bytesDownloaded: Int64?
    let totalBytes: Int64?
    let speedBytesPerSec: Double?
    let fraction: Double?

    private struct Payload: Decodable {
        let stage: String
        let detail: String?
        let file: String?
        let fileIndex: Int?
        let fileCount: Int?
        let bytesDownloaded: Int64?
        let totalBytes: Int64?
        let speedBytesPerSec: Double?
        let fraction: Double?
    }

    static func parse(line: String) -> CaramelInstallProgress? {
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        guard trimmed.hasPrefix(prefix) else { return nil }
        let jsonText = trimmed.dropFirst(prefix.count)
        guard let data = jsonText.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let stage = CaramelInstallStage(rawValue: payload.stage) else {
            return nil
        }

        var resolvedFraction: Double?
        if let raw = payload.fraction, raw.isFinite {
            resolvedFraction = min(1.0, max(0.0, raw))
        } else if let downloaded = payload.bytesDownloaded, let total = payload.totalBytes, total > 0 {
            resolvedFraction = min(1.0, max(0.0, Double(downloaded) / Double(total)))
        }

        let resolvedSpeed: Double? = {
            guard let speed = payload.speedBytesPerSec, speed.isFinite, speed >= 0 else { return nil }
            return speed
        }()

        return CaramelInstallProgress(
            stage: stage,
            detail: payload.detail,
            file: payload.file,
            fileIndex: payload.fileIndex,
            fileCount: payload.fileCount,
            bytesDownloaded: payload.bytesDownloaded,
            totalBytes: payload.totalBytes,
            speedBytesPerSec: resolvedSpeed,
            fraction: resolvedFraction
        )
    }
}

private final class RunningInstallProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var pgid: pid_t = 0
    private var exited = false
    private var cancelled = false

    var wasCancelled: Bool {
        lock.withLock { cancelled }
    }

    /// Records the spawned child PID (which equals its process group ID) and
    /// immediately terminates the group if cancellation already occurred.
    func attach(pid: pid_t) {
        let shouldTerminate: Bool = lock.withLock {
            self.pgid = pid
            return self.cancelled
        }
        if shouldTerminate {
            sendTermination(pgid: pid)
        }
    }

    func markExited() {
        lock.withLock { exited = true }
    }

    func terminateGroup() {
        let target: pid_t? = lock.withLock {
            cancelled = true
            guard !exited, pgid > 0 else { return nil }
            return pgid
        }
        if let target {
            sendTermination(pgid: target)
        }
    }

    private func sendTermination(pgid: pid_t) {
        _ = Darwin.kill(-pgid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            let killTarget: pid_t? = self.lock.withLock {
                guard !self.exited, self.pgid == pgid, pgid > 0 else { return nil }
                return pgid
            }
            if let killTarget {
                _ = Darwin.kill(-killTarget, SIGKILL)
            }
        }
    }
}

private enum CaramelInstallOutcome: Sendable {
    case succeeded
    case cancelled
    case failed(String?)
}

@MainActor
final class CaramelInstaller: ObservableObject {
    struct LaunchConfig: Sendable {
        let executablePath: String
        let arguments: [String]
        let environment: [String: String]
    }

    static let shared = CaramelInstaller()

    @Published private(set) var busy = false
    @Published private(set) var failed = false
    @Published private(set) var cancelled = false
    @Published private(set) var ready: Bool
    @Published private(set) var stage: CaramelInstallStage = .idle
    @Published private(set) var statusText = ""
    @Published private(set) var fraction: Double?
    @Published private(set) var errorMessage: String?

    private let makeLaunchConfig: @MainActor () -> LaunchConfig?
    private let checkInstalled: @Sendable () -> Bool
    private var runGeneration: UInt64 = 0
    private var activeProcess: RunningInstallProcess?
    private var activeTask: Task<CaramelInstallOutcome, Never>?
    private var activeTaskGeneration: UInt64 = 0

    static var uv: String? {
        ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", Paths.home.appendingPathComponent(".local/bin/uv").path]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func defaultLaunchConfig() -> LaunchConfig? {
        guard let uv = Self.uv,
              let script = CaramelNarration.resource("install-caramel.sh"),
              let bridge = CaramelNarration.resource("caramel-voice.py") else {
            return nil
        }
        return LaunchConfig(
            executablePath: "/bin/sh",
            arguments: [script.path, CaramelNarration.root.path, uv, bridge.path],
            environment: ProcessInfo.processInfo.environment
        )
    }

    init(
        initialReady: Bool = CaramelNarration.installed,
        makeLaunchConfig: @escaping @MainActor () -> LaunchConfig? = CaramelInstaller.defaultLaunchConfig,
        checkInstalled: @escaping @Sendable () -> Bool = { CaramelNarration.installed }
    ) {
        self.ready = initialReady
        self.makeLaunchConfig = makeLaunchConfig
        self.checkInstalled = checkInstalled
    }

    func install() {
        guard !busy else { return }
        guard let config = makeLaunchConfig() else {
            failed = true
            cancelled = false
            errorMessage = "Installer resources or uv were not found."
            return
        }

        runGeneration &+= 1
        let generation = runGeneration
        let handle = RunningInstallProcess()
        let previousTask = activeTask

        activeProcess = handle
        busy = true
        failed = false
        cancelled = false
        errorMessage = nil
        stage = .venv
        statusText = "Preparing Caramel-2 installer…"
        fraction = nil

        let verifyInstalled = checkInstalled
        let reportProgress: @Sendable (CaramelInstallProgress) -> Void = { [weak self] progress in
            guard let installer = self else { return }
            Task { @MainActor in
                installer.apply(progress, generation: generation)
            }
        }
        let runnerTask = Task.detached(priority: .utility) { () -> CaramelInstallOutcome in
            if let previousTask {
                _ = await previousTask.value
            }
            if handle.wasCancelled {
                return .cancelled
            }
            return Self.runProcess(
                config: config,
                handle: handle,
                verifyInstalled: verifyInstalled,
                onProgress: reportProgress
            )
        }
        activeTask = runnerTask
        activeTaskGeneration = generation

        Task { [weak self] in
            let outcome = await runnerTask.value
            guard let self else { return }
            if self.activeTaskGeneration == generation {
                self.activeTask = nil
            }
            guard self.runGeneration == generation else { return }
            self.activeProcess = nil
            self.busy = false
            self.stage = .idle
            self.fraction = nil
            switch outcome {
            case .succeeded:
                self.ready = true
                self.failed = false
                self.cancelled = false
                self.errorMessage = nil
                self.statusText = ""
            case .cancelled:
                self.ready = verifyInstalled()
                self.failed = false
                self.cancelled = true
                self.errorMessage = nil
                self.statusText = ""
            case .failed(let message):
                self.ready = false
                self.failed = true
                self.cancelled = false
                self.errorMessage = message
                self.statusText = ""
            }
        }
    }

    func cancel() {
        guard busy else { return }
        runGeneration &+= 1
        activeProcess?.terminateGroup()
        activeProcess = nil
        busy = false
        cancelled = true
        failed = false
        errorMessage = nil
        stage = .idle
        statusText = ""
        fraction = nil
    }

    func waitForCurrentProcessExit() async {
        if let task = activeTask {
            _ = await task.value
        }
    }

    func apply(_ progress: CaramelInstallProgress, generation: UInt64? = nil) {
        if let generation, generation != runGeneration { return }
        guard busy || generation == nil else { return }
        stage = progress.stage
        statusText = Self.formatStatus(for: progress)
        switch progress.stage {
        case .idle, .venv, .packages, .warmup:
            fraction = nil
        case .download, .verify:
            fraction = progress.fraction
        case .ready:
            fraction = 1.0
        }
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        let clamped = max(Int64(0), bytes)
        let posix = Locale(identifier: "en_US_POSIX")
        if clamped < 1_000 {
            return "\(clamped) B"
        } else if clamped < 1_000_000 {
            return "\(Int((Double(clamped) / 1_000).rounded())) KB"
        } else if clamped < 10_000_000 {
            return String(format: "%.1f MB", locale: posix, Double(clamped) / 1_000_000)
        } else if clamped < 1_000_000_000 {
            return "\(Int((Double(clamped) / 1_000_000).rounded())) MB"
        } else {
            return String(format: "%.1f GB", locale: posix, Double(clamped) / 1_000_000_000)
        }
    }

    nonisolated static func formatSpeed(_ bytesPerSec: Double) -> String? {
        guard bytesPerSec.isFinite, bytesPerSec >= 1 else { return nil }
        let posix = Locale(identifier: "en_US_POSIX")
        if bytesPerSec < 1_000 {
            return "\(Int(bytesPerSec.rounded())) B/s"
        } else if bytesPerSec < 1_000_000 {
            return "\(Int((bytesPerSec / 1_000).rounded())) KB/s"
        } else if bytesPerSec < 1_000_000_000 {
            return String(format: "%.1f MB/s", locale: posix, bytesPerSec / 1_000_000)
        } else {
            return String(format: "%.1f GB/s", locale: posix, bytesPerSec / 1_000_000_000)
        }
    }

    nonisolated static func formatStatus(for progress: CaramelInstallProgress) -> String {
        switch progress.stage {
        case .idle:
            return ""
        case .venv:
            return progress.detail ?? "Setting up private Python 3.12 runtime…"
        case .packages:
            return progress.detail ?? "Installing local MLX audio packages…"
        case .download:
            if let downloaded = progress.bytesDownloaded, let total = progress.totalBytes, total > 0 {
                var parts = ["Downloading Caramel-2", "\(formatBytes(downloaded)) / \(formatBytes(total))"]
                if let speed = progress.speedBytesPerSec.flatMap(formatSpeed) {
                    parts.append(speed)
                }
                return parts.joined(separator: " · ")
            }
            return progress.detail ?? "Downloading Caramel-2…"
        case .verify:
            if let detail = progress.detail, !detail.isEmpty {
                return detail
            }
            if let file = progress.file, !file.isEmpty {
                return "Verifying \(file)…"
            }
            return "Verifying downloaded files…"
        case .warmup:
            return progress.detail ?? "Verifying Caramel-2 runtime…"
        case .ready:
            return progress.detail ?? "Caramel-2 is ready."
        }
    }

    nonisolated static func extractErrorMessage(from rawStderr: String) -> String? {
        guard !rawStderr.isEmpty else { return nil }
        let strippedAnsi = rawStderr
            .replacingOccurrences(
                of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]",
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(of: "\r\n", with: "\n")
        let lines = strippedAnsi
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { rawLine -> String? in
                let segments = rawLine.split(separator: "\r", omittingEmptySubsequences: true)
                guard let lastSegment = segments.last else { return nil }
                let trimmed = lastSegment.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        guard !lines.isEmpty else { return nil }

        let errorMarkers = [
            "error:", "curl:", "valueerror:", "oserror:", "runtimeerror:",
            "calledprocesserror", "permissionerror:", "no space left", "could not resolve"
        ]
        let chosen = lines.last { line in
            let lowered = line.lowercased()
            return errorMarkers.contains { lowered.contains($0) }
        } ?? lines.last!

        let collapsed = chosen
            .replacingOccurrences(of: Paths.home.path, with: "~")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count > 160 {
            return String(collapsed.prefix(159)) + "…"
        }
        return collapsed
    }

    nonisolated private static func runProcess(
        config: LaunchConfig,
        handle: RunningInstallProcess,
        verifyInstalled: @Sendable () -> Bool,
        onProgress: @escaping @Sendable (CaramelInstallProgress) -> Void
    ) -> CaramelInstallOutcome {
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let devNull = Darwin.open("/dev/null", O_RDONLY)
        guard devNull >= 0 else {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return .failed("Failed to open /dev/null.")
        }
        defer { Darwin.close(devNull) }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, devNull, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [config.executablePath] + config.arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }

        let envStrings = config.environment.map { "\($0.key)=\($0.value)" }
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer {
            for ptr in cEnv where ptr != nil { free(ptr) }
        }

        var pid: pid_t = 0
        let spawnResult = posix_spawn(&pid, config.executablePath, &fileActions, &attr, cArgs, cEnv)

        // Close write ends in the parent immediately so readers observe EOF when the child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        guard spawnResult == 0 else {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            let errText = String(cString: strerror(spawnResult))
            return .failed("Unable to start installer (\(errText)).")
        }

        handle.attach(pid: pid)

        let ioGroup = DispatchGroup()
        let stdoutFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let stderrFD = stderrPipe.fileHandleForReading.fileDescriptor

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { ioGroup.leave() }
            var lineBuffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(stdoutFD, &chunk, chunk.count)
                if count > 0 {
                    lineBuffer.append(chunk, count: count)
                    while let newlineIndex = lineBuffer.firstIndex(of: 0x0A) {
                        let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<newlineIndex)
                        lineBuffer.removeSubrange(lineBuffer.startIndex...newlineIndex)
                        let line = String(decoding: lineData, as: UTF8.self)
                        if let progress = CaramelInstallProgress.parse(line: line) {
                            onProgress(progress)
                        }
                    }
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            if !lineBuffer.isEmpty {
                let line = String(decoding: lineBuffer, as: UTF8.self)
                if let progress = CaramelInstallProgress.parse(line: line) {
                    onProgress(progress)
                }
            }
        }

        final class StderrCapture: @unchecked Sendable {
            private let maxBytes = 65_536
            private var data = Data()
            func append(_ bytes: [UInt8], count: Int) {
                data.append(bytes, count: count)
                if data.count > maxBytes {
                    data.removeFirst(data.count - maxBytes)
                }
            }
            var text: String { String(decoding: data, as: UTF8.self) }
        }
        let stderrCapture = StderrCapture()

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { ioGroup.leave() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(stderrFD, &chunk, chunk.count)
                if count > 0 {
                    stderrCapture.append(chunk, count: count)
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }

        var waitStatus: Int32 = 0
        while true {
            let waited = Darwin.waitpid(pid, &waitStatus, 0)
            if waited == -1 && errno == EINTR {
                continue
            }
            break
        }
        handle.markExited()
        ioGroup.wait()

        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()

        if handle.wasCancelled {
            return .cancelled
        }

        let exitedNormally = (waitStatus & 0x7f) == 0
        let exitCode = (waitStatus >> 8) & 0xff
        if exitedNormally && exitCode == 0 && verifyInstalled() {
            return .succeeded
        }
        return .failed(extractErrorMessage(from: stderrCapture.text))
    }
}

struct CaramelVoiceRow: View {
    @ObservedObject private var installer = CaramelInstaller.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                if installer.busy {
                    HStack(spacing: 8) {
                        if let fraction = installer.fraction {
                            Text("\(Int((fraction * 100).rounded()))%")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 32, alignment: .trailing)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Button("Cancel") { installer.cancel() }
                    }
                } else if installer.ready {
                    Label("Installed", systemImage: "checkmark.circle")
                } else if CaramelInstaller.uv == nil {
                    Link("Get uv", destination: URL(string: "https://docs.astral.sh/uv/getting-started/installation/")!)
                } else {
                    Button(installer.cancelled ? "Resume" : (installer.failed ? "Retry" : "Download")) {
                        installer.install()
                    }
                }
            } label: {
                Text("Caramel-2 by Cloudy")
                if installer.busy {
                    Text(installer.statusText.isEmpty ? "Preparing Caramel-2 installer…" : installer.statusText)
                        .monospacedDigit()
                } else if installer.cancelled {
                    Text("Download paused. Resume anytime — already downloaded files are kept.")
                } else if installer.failed {
                    if let error = installer.errorMessage, !error.isEmpty {
                        Text("Installation failed: \(error)")
                    } else {
                        Text("Installation failed. Check your connection and free space, then retry.")
                    }
                } else if installer.ready {
                    Text("Runs offline. The voice may take a few seconds to start after being idle.")
                } else {
                    Text("Requires uv and about 4 GB free. Downloads a private Python environment and 2.4 GB of voice files. Yap uses Phonon until ready.")
                }
            }

            if installer.busy, let fraction = installer.fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .accessibilityLabel("Caramel-2 download progress")
            }
        }
    }
}
