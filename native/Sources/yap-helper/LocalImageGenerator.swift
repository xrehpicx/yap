import AppKit
import CryptoKit
import Foundation
import ImageIO
import SwiftUI

// MARK: - Strict Non-Human Prompt Guardrail & Surface Prompt Builders

/// Enforces Yap's strict non-human visual rule across every surface (Ambient Day, Meetings, Voice Vibes,
/// and `⌥⇧I` Speak-an-Image). Zero exceptions: strips/replaces any human, face, portrait, hand,
/// silhouette, or figure phrasing with uninhabited architectural/material imagery and appends canonical
/// non-human framing.
enum Flux2PromptSanitizer {
    static let nonHumanSuffix =
        "full-bleed edge-to-edge dark composition, uninhabited, zero text, no people, no humans, no faces, no hands, no silhouettes, no figures, no watermark"

    private static let replacements: [(pattern: String, replacement: String)] = [
        (#"\b(selfie|headshot|portrait|portraits|mugshot)\b"#, "architectural close-up"),
        (#"\b(human|humans|humanoid|people|persons|person|folks|crowd|crowds|audience|spectators|pedestrians)\b"#, "uninhabited dark space"),
        (#"\b(man|men|woman|women|boy|boys|girl|girls|child|children|kid|kids|baby|babies|toddler|infant)\b"#, "sculptural prism"),
        (#"\b(face|faces|facial|eyes|lips|mouth|nose|smile|smiling|grinning|frowning|cheek|chin|forehead|eyebrow|eyelash)\b"#, "carved dark obsidian"),
        (#"\b(hand|hands|finger|fingers|palm|fist|wrist|arm|arms|shoulder|shoulders|torso|chest|body|bodies|skin|leg|legs|foot|feet)\b"#, "brushed brass form"),
        (#"\b(silhouette|silhouettes|figure|figures|figurine|mannequin|statue|bust|character|characters|avatar|avatars)\b"#, "geometric glass lens"),
        (#"\b(ceo|founder|engineer|developer|designer|speaker|speakers|attendee|attendees|team|teammate|teammates|coworker|coworkers|colleague|colleagues|friend|friends|family|couple|lover|musician|singer|dancer|actor|model|worker|pilot|astronaut|samurai|knight|warrior|wizard|angel|girlfriend|boyfriend|husband|wife|mother|father|parent|performer|performers)\b"#, "optical glass element"),
        (#"\b(wearing|dressed in|holding|standing|sitting|walking|running|smiling|laughing|talking|speaking|looking at camera|posing)\b"#, "glowing softly in dark shadow"),
    ]

    /// Framing & scene terms proved to produce borders, isolated studio cutouts, or pedestrians in FLUX.2-Klein.
    private static let bannedFramingReplacements: [(pattern: String, replacement: String)] = [
        (#"\b(vinyl\s+album\s+cover|album\s+cover|vinyl\s+cover|record\s+sleeve)\b"#, ""),
        (#"\b(still[\s-]+life)\b"#, "close-up"),
        (#"\b(studio\s+lighting|studio\s+light|studio\s+plinth|studio\s+backdrop|recording\s+studio|studio)\b"#, "dark chamber"),
        (#"\b(room\s+with\s+furniture|stage\s+with\s+performers)\b"#, "dark atmospheric interior"),
        (#"\b(street|streets|sidewalk|market|marketplace|bazaar)\b"#, "rain-streaked dark glass"),
    ]

    private static let alreadyNegatedPattern =
        #"(?i)\b(?:no|without|zero|never)\s+(?:people|humans?|faces?|hands?|silhouettes?|figures?|portraits?|persons?|performers?|pedestrians?)\b"#

    /// Strips banned framing phrases (`"album cover"`, `"vinyl cover"`, `"still life"`, `"studio"`, `"street"`, etc.)
    /// and any human references from an art-direction clause.
    static func stripBannedFraming(_ raw: String) -> String {
        var working = replacingRegex(raw.trimmingCharacters(in: .whitespacesAndNewlines), pattern: alreadyNegatedPattern, with: "")
        for (pattern, replacement) in bannedFramingReplacements {
            working = replacingRegex(working, pattern: "(?i)\(pattern)", with: replacement)
        }
        for (pattern, replacement) in replacements {
            working = replacingRegex(working, pattern: "(?i)\(pattern)", with: replacement)
        }
        working = replacingRegex(working, pattern: #"\s{2,}"#, with: " ")
        working = replacingRegex(working, pattern: #",\s*,+"#, with: ",")
        return working.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:\n\t"))
    }

    /// Sanitizes any raw prompt into a guaranteed non-human, full-bleed FLUX.2-Klein prompt.
    static func sanitize(_ rawPrompt: String) -> String {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Extreme macro photograph of overlapping sapphire glass lens elements, one warm amber dawn ray crossing dark midnight shadow, deep saturated colour on a dark ground, \(nonHumanSuffix)"
        }

        var working = stripBannedFraming(trimmed)
        if working.isEmpty {
            working = "Extreme macro photograph of overlapping sapphire and cyan optical glass lenses catching one warm amber ray on a dark ground"
        }

        return "\(working), \(nonHumanSuffix)"
    }

    static func containsHumanReference(_ rawPrompt: String) -> Bool {
        let strippedNegations = replacingRegex(rawPrompt, pattern: alreadyNegatedPattern, with: "")
        for (pattern, _) in replacements {
            if let regex = try? NSRegularExpression(pattern: "(?i)\(pattern)"),
               regex.firstMatch(in: strippedNegations, range: NSRange(strippedNegations.startIndex..., in: strippedNegations)) != nil
            {
                return true
            }
        }
        return false
    }

    static func containsBannedFramingTerm(_ rawPrompt: String) -> Bool {
        for (pattern, _) in bannedFramingReplacements {
            if let regex = try? NSRegularExpression(pattern: "(?i)\(pattern)"),
               regex.firstMatch(in: rawPrompt, range: NSRange(rawPrompt.startIndex..., in: rawPrompt)) != nil
            {
                return true
            }
        }
        return false
    }

    private static func replacingRegex(_ input: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }

    // MARK: - Editorial Square Album Art Prompt Builders (Strictly Non-Human, Full-Bleed Dark)

    /// Ambient Timeline per-day square cover prompt via `CoverArtDirector`.
    static func promptForAmbientDay(
        summary: String,
        topics: [String] = [],
        mood: String? = nil,
        localTime: String = CoverArtInput.localTimeString(from: Date()),
        recent: [RecentCoverMotif] = []
    ) -> String {
        let moodMap = mood.map { [$0.lowercased(): 1.0] } ?? ["calm": 1.0]
        let input = CoverArtInput(
            kind: .day,
            id: "day-\(summary.prefix(32))",
            title: summary,
            localTime: localTime,
            durationSeconds: 1200,
            speakers: 2,
            words: 500,
            mood: moodMap,
            topics: topics.isEmpty ? [summary] : topics,
            recent: recent
        )
        return CoverArtDirector.fallbackBrief(for: input).buildFluxPrompt()
    }

    /// Meeting cover square prompt via `CoverArtDirector`.
    static func promptForMeeting(
        title: String,
        summary: String,
        mood: String? = nil,
        localTime: String = CoverArtInput.localTimeString(from: Date()),
        durationSeconds: Double = 600,
        speakers: Int = 2,
        words: Int = 400,
        recent: [RecentCoverMotif] = []
    ) -> String {
        let moodMap = mood.map { [$0.lowercased(): 1.0] } ?? ["focused": 1.0]
        let topics = [title, summary].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let input = CoverArtInput(
            kind: .meeting,
            id: "meeting-\(title)",
            title: title,
            localTime: localTime,
            durationSeconds: durationSeconds,
            speakers: speakers,
            words: words,
            mood: moodMap,
            topics: topics,
            recent: recent
        )
        return CoverArtDirector.fallbackBrief(for: input).buildFluxPrompt()
    }

    /// Voice Vibes / Voice DNA persona square cover prompt via `CoverArtDirector`.
    static func promptForVibePersona(
        title: String,
        tagline: String,
        chillScore: Int,
        dominantMood: String,
        recent: [RecentCoverMotif] = []
    ) -> String {
        let moodKey = chillScore <= 38 ? "intense" : (chillScore >= 72 ? "calm" : dominantMood.lowercased())
        let input = CoverArtInput(
            kind: .persona,
            id: "persona-\(title)",
            title: title,
            localTime: "21:30",
            durationSeconds: 600,
            speakers: 1,
            words: 300,
            mood: [moodKey: 1.0],
            topics: [title, tagline, dominantMood],
            recent: recent
        )
        return CoverArtDirector.fallbackBrief(for: input).buildFluxPrompt()
    }

    /// `⌥⇧I` Speak-an-Image spoken visual idea prompt (sanitizes human references while preserving scene intent).
    static func promptForSpokenIdea(_ spokenText: String) -> String {
        let cleaned = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return sanitize("Misty Pacific basalt sea cliffs at twilight blue hour with tiny warm amber lighthouse beam on the horizon, A24 cinematography, edge-to-edge square framing")
        }
        return sanitize("\(cleaned), cinematic editorial photography, edge-to-edge square framing")
    }

    /// Stable FNV-1a 64-bit seed derived from deterministic string parts.
    static func stableSeed(from parts: [String]) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for part in parts {
            for byte in part.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0xFF
            hash &*= 1_099_511_628_211
        }
        // Keep within UInt32 range for uniform MLX key behavior.
        return max(1, hash % UInt64(UInt32.max))
    }

    /// Short deterministic hex hash for cache file naming.
    static func contentHash(parts: [String]) -> String {
        let joined = parts.joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Image Generation Errors & Result

enum LocalImageGenerationError: LocalizedError, Sendable {
    case binaryUnavailable
    case modelNotDownloaded
    case busyRecording
    case resourceConstrained(String)
    case generationFailed(String)
    case unreadableImage(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .binaryUnavailable:
            return "The MLX helper (`yap-mlx`) is not available in this build."
        case .modelNotDownloaded:
            return "FLUX.2-Klein-4B-4bit is not downloaded yet. Download it in Settings → Models."
        case .busyRecording:
            return "Paused while recording or dictating."
        case .resourceConstrained(let reason):
            return "Deferred due to system load: \(reason)"
        case .generationFailed(let detail):
            return "Image generation failed: \(detail)"
        case .unreadableImage(let detail):
            return "Could not read generated PNG: \(detail)"
        case .cancelled:
            return "Cancelled."
        }
    }
}

struct GeneratedImageResult: Sendable {
    let pngData: Data
    let outputURL: URL
    let width: Int
    let height: Int
    let steps: Int
    let seed: UInt64
    let sanitizedPrompt: String
    let generationSeconds: Double
    let peakMemoryGB: Double

    var nsImage: NSImage? {
        NSImage(data: pngData)
    }
}

// MARK: - Warm Worker JSON-Line Protocol (`yap-mlx --serve-image`)

enum WarmImageWorkerProtocol {
    struct ReadyMessage: Codable, Equatable, Sendable {
        let ready: Bool
        let loadSeconds: Double

        enum CodingKeys: String, CodingKey {
            case ready
            case loadSeconds = "load_seconds"
        }
    }

    struct RenderRequest: Codable, Equatable, Sendable {
        let prompt: String
        let output: String
        let width: Int
        let height: Int
        let steps: Int
        let seed: UInt64
    }

    struct QuitRequest: Codable, Equatable, Sendable {
        let quit: Bool

        init(quit: Bool = true) {
            self.quit = quit
        }
    }

    struct RenderResponse: Codable, Equatable, Sendable {
        let ok: Bool
        let seconds: Double?
        let peakGB: Double?
        let seed: UInt64?
        let sanitizedPrompt: String?
        let error: String?

        enum CodingKeys: String, CodingKey {
            case ok
            case seconds
            case peakGB = "peak_gb"
            case seed
            case sanitizedPrompt = "sanitized_prompt"
            case error
        }
    }

    static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    static func decodeReady(_ line: String) -> ReadyMessage? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ReadyMessage.self, from: data)
    }

    static func decodeResponse(_ line: String) -> RenderResponse? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RenderResponse.self, from: data)
    }
}

enum WarmImageWorkerError: Error, Sendable {
    case unsupportedFlag(String)
    case processExited(Int32, String)
    case invalidProtocol(String)
    case renderFailed(String)
    case cancelled
}

protocol WarmImageWorkerSessionProtocol: AnyObject, Sendable {
    var modelPath: String { get }
    var isRunning: Bool { get }
    func render(_ request: WarmImageWorkerProtocol.RenderRequest) async throws -> WarmImageWorkerProtocol.RenderResponse
    func shutdownGracefully()
    func terminateImmediately()
}

/// Non-blocking newline reader for child process stdout pipes (avoids pinning cooperative pool threads).
private final class PipeLineReader: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var buffer = Data()
    private var pendingLines: [String] = []
    private var waiter: CheckedContinuation<String?, Never>?
    private var isEOF = false

    init(handle: FileHandle) {
        self.handle = handle
        handle.readabilityHandler = { [weak self] fh in
            let chunk = fh.availableData
            self?.ingest(chunk)
        }
    }

    deinit {
        close()
    }

    private func ingest(_ chunk: Data) {
        var toResume: (CheckedContinuation<String?, Never>, String?)?
        lock.lock()
        if chunk.isEmpty {
            isEOF = true
            handle.readabilityHandler = nil
            if let cont = waiter {
                waiter = nil
                toResume = (cont, nil)
            }
        } else {
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<nl]
                buffer.removeSubrange(...nl)
                if let str = String(data: lineData, encoding: .utf8) {
                    pendingLines.append(str.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
                }
            }
            if let cont = waiter, !pendingLines.isEmpty {
                waiter = nil
                toResume = (cont, pendingLines.removeFirst())
            }
        }
        lock.unlock()
        if let (cont, val) = toResume {
            cont.resume(returning: val)
        }
    }

    func nextLine() async -> String? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                lock.lock()
                if !pendingLines.isEmpty {
                    let line = pendingLines.removeFirst()
                    lock.unlock()
                    cont.resume(returning: line)
                    return
                }
                if isEOF || Task.isCancelled {
                    lock.unlock()
                    cont.resume(returning: nil)
                    return
                }
                waiter = cont
                lock.unlock()
            }
        } onCancel: {
            var toResume: CheckedContinuation<String?, Never>?
            lock.lock()
            if let cont = waiter {
                waiter = nil
                toResume = cont
            }
            lock.unlock()
            toResume?.resume(returning: nil)
        }
    }

    func close() {
        var toResume: CheckedContinuation<String?, Never>?
        lock.lock()
        isEOF = true
        handle.readabilityHandler = nil
        if let cont = waiter {
            waiter = nil
            toResume = cont
        }
        lock.unlock()
        toResume?.resume(returning: nil)
    }
}

private final class LockedStderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private let maxChars = 4096

    func append(_ data: Data) {
        guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
        lock.lock()
        text.append(chunk)
        if text.count > maxChars {
            text = String(text.suffix(maxChars))
        }
        lock.unlock()
    }

    var snapshot: String {
        lock.lock()
        defer { lock.unlock() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Real `yap-mlx --serve-image` subprocess keeping `FLUX.2-Klein-4B-4bit` hot across sequential renders.
final class ProcessWarmImageWorkerSession: WarmImageWorkerSessionProtocol, @unchecked Sendable {
    let modelPath: String
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutReader: PipeLineReader
    private let stderrPipe: Pipe
    private let stderrTail = LockedStderrTail()
    private let closeLock = NSLock()
    private var closed = false

    var isRunning: Bool {
        closeLock.lock()
        let isClosed = closed
        closeLock.unlock()
        return !isClosed && process.isRunning
    }

    private init(
        modelPath: String,
        process: Process,
        stdinPipe: Pipe,
        stdoutReader: PipeLineReader,
        stderrPipe: Pipe
    ) {
        self.modelPath = modelPath
        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutReader = stdoutReader
        self.stderrPipe = stderrPipe
    }

    static func launch(binary: URL, modelDir: URL) async throws -> ProcessWarmImageWorkerSession {
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = [
            "--serve-image",
            "--model-dir", modelDir.path,
            "--parent-pid", "\(ProcessInfo.processInfo.processIdentifier)",
        ]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let reader = PipeLineReader(handle: stdoutPipe.fileHandleForReading)
        let session = ProcessWarmImageWorkerSession(
            modelPath: modelDir.standardizedFileURL.path,
            process: proc,
            stdinPipe: stdinPipe,
            stdoutReader: reader,
            stderrPipe: stderrPipe
        )
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak session] fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
            } else {
                session?.stderrTail.append(data)
            }
        }

        try proc.run()

        // Wait for the single ready JSON line `{"ready":true,"load_seconds":...}`.
        let readyLine = await withTaskCancellationHandler {
            await reader.nextLine()
        } onCancel: {
            session.terminateImmediately()
        }

        if Task.isCancelled {
            session.terminateImmediately()
            throw WarmImageWorkerError.cancelled
        }

        guard let readyLine,
              let ready = WarmImageWorkerProtocol.decodeReady(readyLine),
              ready.ready
        else {
            let status = proc.isRunning ? -1 : proc.terminationStatus
            let errText = session.stderrTail.snapshot
            session.terminateImmediately()
            if status == 64 || errText.contains("unknown option: --serve-image") {
                throw WarmImageWorkerError.unsupportedFlag(errText)
            }
            throw WarmImageWorkerError.processExited(status, errText.isEmpty ? "worker failed before ready" : errText)
        }

        Log.info(String(format: "flux2-klein: warm worker ready in %.2fs", ready.loadSeconds))
        return session
    }

    func render(_ request: WarmImageWorkerProtocol.RenderRequest) async throws -> WarmImageWorkerProtocol.RenderResponse {
        guard isRunning else {
            throw WarmImageWorkerError.processExited(process.terminationStatus, stderrTail.snapshot)
        }
        let payload = try WarmImageWorkerProtocol.encodeLine(request)
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: payload)
        } catch {
            terminateImmediately()
            throw WarmImageWorkerError.processExited(process.isRunning ? -1 : process.terminationStatus, error.localizedDescription)
        }

        let responseLine = await withTaskCancellationHandler {
            await stdoutReader.nextLine()
        } onCancel: {
            self.terminateImmediately()
        }

        if Task.isCancelled {
            terminateImmediately()
            throw WarmImageWorkerError.cancelled
        }

        guard let responseLine else {
            let status = process.isRunning ? -1 : process.terminationStatus
            let errText = stderrTail.snapshot
            terminateImmediately()
            throw WarmImageWorkerError.processExited(status, errText.isEmpty ? "worker exited unexpectedly" : errText)
        }

        guard let response = WarmImageWorkerProtocol.decodeResponse(responseLine) else {
            throw WarmImageWorkerError.invalidProtocol(responseLine)
        }
        return response
    }

    func shutdownGracefully() {
        closeLock.lock()
        if closed {
            closeLock.unlock()
            return
        }
        closed = true
        closeLock.unlock()

        if let quitData = try? WarmImageWorkerProtocol.encodeLine(WarmImageWorkerProtocol.QuitRequest()) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: quitData)
        }
        try? stdinPipe.fileHandleForWriting.close()
        stdoutReader.close()
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            let proc = process
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if proc.isRunning { proc.terminate() }
            }
        }
    }

    func terminateImmediately() {
        closeLock.lock()
        if closed {
            closeLock.unlock()
            return
        }
        closed = true
        closeLock.unlock()

        if process.isRunning {
            process.terminate()
        }
        try? stdinPipe.fileHandleForWriting.close()
        stdoutReader.close()
        stderrPipe.fileHandleForReading.readabilityHandler = nil
    }
}

/// Manages a single short-lived warm `yap-mlx --serve-image` worker with automatic idle shutdown (15 s -> 0 MB RAM)
/// and synchronous zero-latency termination on dictation hotkey / recording start.
actor WarmImageWorkerManager {
    typealias SessionFactory = @Sendable (_ binary: URL, _ modelDir: URL) async throws -> WarmImageWorkerSessionProtocol

    static let defaultIdleTimeoutSeconds: TimeInterval = 15.0

    private let idleTimeoutSeconds: TimeInterval
    private let sessionFactory: SessionFactory
    private let stateLock = NSLock()
    private nonisolated(unsafe) var lockedSession: WarmImageWorkerSessionProtocol?
    private nonisolated(unsafe) var lockedIdleTask: Task<Void, Never>?
    private nonisolated(unsafe) var lockedGeneration: UInt64 = 0
    private var warmUnsupported = false

    init(
        idleTimeoutSeconds: TimeInterval = WarmImageWorkerManager.defaultIdleTimeoutSeconds,
        sessionFactory: @escaping SessionFactory = { binary, modelDir in
            try await ProcessWarmImageWorkerSession.launch(binary: binary, modelDir: modelDir)
        }
    ) {
        self.idleTimeoutSeconds = max(0.05, idleTimeoutSeconds)
        self.sessionFactory = sessionFactory
    }

    nonisolated var hasActiveSession: Bool {
        stateLock.lock()
        let active = lockedSession?.isRunning ?? false
        stateLock.unlock()
        return active
    }

    var isWarmModeSupported: Bool {
        !warmUnsupported
    }

    /// Synchronously terminates the warm worker and cancels any idle timer with 0 ms actor-hop delay.
    @discardableResult
    nonisolated func terminateImmediatelyNow() -> Bool {
        stateLock.lock()
        let session = lockedSession
        lockedSession = nil
        let timer = lockedIdleTask
        lockedIdleTask = nil
        lockedGeneration &+= 1
        stateLock.unlock()

        timer?.cancel()
        guard let session else { return false }
        session.terminateImmediately()
        return true
    }

    /// Renders a request on the warm worker, starting it on demand, retrying once on unexpected worker crash,
    /// and resetting the 15-second idle shutdown timer when done.
    func render(
        binary: URL,
        modelDir: URL,
        request: WarmImageWorkerProtocol.RenderRequest
    ) async throws -> WarmImageWorkerProtocol.RenderResponse {
        guard !warmUnsupported else {
            throw WarmImageWorkerError.unsupportedFlag("warm mode disabled")
        }
        cancelIdleTimer()

        let normalizedModelPath = modelDir.standardizedFileURL.path
        var lastError: Error = WarmImageWorkerError.processExited(-1, "warm render failed")

        for attempt in 0..<2 {
            if Task.isCancelled {
                throw WarmImageWorkerError.cancelled
            }
            let session: WarmImageWorkerSessionProtocol
            do {
                session = try await ensureSession(binary: binary, modelDir: modelDir, normalizedModelPath: normalizedModelPath)
            } catch let err as WarmImageWorkerError {
                if case .unsupportedFlag = err {
                    warmUnsupported = true
                }
                throw err
            }

            do {
                let response = try await session.render(request)
                if !response.ok {
                    scheduleIdleShutdown()
                    throw WarmImageWorkerError.renderFailed(response.error ?? "unknown render error")
                }
                scheduleIdleShutdown()
                return response
            } catch let err as WarmImageWorkerError {
                switch err {
                case .cancelled:
                    _ = terminateImmediatelyNow()
                    throw err
                case .renderFailed:
                    throw err
                case .unsupportedFlag:
                    warmUnsupported = true
                    _ = terminateImmediatelyNow()
                    throw err
                case .processExited, .invalidProtocol:
                    lastError = err
                    _ = terminateImmediatelyNow()
                    if attempt == 0 && !Task.isCancelled {
                        Log.info("flux2-klein: warm worker exited mid-render; restarting once")
                        continue
                    }
                    throw err
                }
            } catch {
                lastError = error
                _ = terminateImmediatelyNow()
                if attempt == 0 && !Task.isCancelled {
                    continue
                }
                throw error
            }
        }
        throw lastError
    }

    private func ensureSession(
        binary: URL,
        modelDir: URL,
        normalizedModelPath: String
    ) async throws -> WarmImageWorkerSessionProtocol {
        let existing = stateLock.withLock { lockedSession }

        if let existing, existing.isRunning, existing.modelPath == normalizedModelPath {
            return existing
        }

        if let existing {
            stateLock.withLock {
                if lockedSession === existing {
                    lockedSession = nil
                }
            }
            existing.shutdownGracefully()
        }

        let launched = try await sessionFactory(binary, modelDir)
        if Task.isCancelled {
            launched.terminateImmediately()
            throw WarmImageWorkerError.cancelled
        }

        stateLock.withLock {
            lockedSession = launched
        }
        return launched
    }

    private func cancelIdleTimer() {
        stateLock.lock()
        let timer = lockedIdleTask
        lockedIdleTask = nil
        lockedGeneration &+= 1
        stateLock.unlock()
        timer?.cancel()
    }

    private func scheduleIdleShutdown() {
        let timeout = idleTimeoutSeconds
        stateLock.lock()
        lockedIdleTask?.cancel()
        lockedGeneration &+= 1
        let expectedGen = lockedGeneration
        let task = Task.detached(priority: .utility) { [weak self] in
            let nanos = UInt64(max(0.05, timeout) * 1_000_000_000.0)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            self.shutdownIfGenerationMatches(expectedGen)
        }
        lockedIdleTask = task
        stateLock.unlock()
    }

    private nonisolated func shutdownIfGenerationMatches(_ expectedGen: UInt64) {
        stateLock.lock()
        guard lockedGeneration == expectedGen else {
            stateLock.unlock()
            return
        }
        let session = lockedSession
        lockedSession = nil
        lockedIdleTask = nil
        stateLock.unlock()
        if let session {
            Log.info("flux2-klein: warm worker idle for \(Int(idleTimeoutSeconds.rounded()))s -> shutting down (0 MB RAM)")
            session.shutdownGracefully()
        }
    }
}

// MARK: - LocalImageGenerator (Pure-Swift MLX FLUX.2-Klein-4B-4bit via yap-mlx)

/// On-device `FLUX.2-Klein-4B-4bit` (`512×512`, 2-step, Apache 2.0, strictly non-human) image generator
/// backed natively by `yap-mlx` (0 idle RAM: loads on demand and exits cleanly after writing the PNG).
actor LocalImageGenerator {
    static let shared = LocalImageGenerator()

    static let repoID = "mlx-community/FLUX.2-Klein-4B-4bit"
    static let license = "Apache-2.0"
    static let modelDisplayName = "FLUX.2-Klein-4B (512×512 Album Art)"
    static let approximateDownloadSizeLabel = "4.6 GB"
    static let defaultWidth = 512
    static let defaultHeight = 512
    /// `2:1` landscape dimensions for crown/hero backdrop covers (Home, Ambient, Voice Vibes).
    static let landscapeCoverWidth = 768
    static let landscapeCoverHeight = 384
    static let defaultSteps = 2

    /// Primary Yap-managed model cache directory.
    static var modelCacheDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/models/flux2-klein-4b-4bit", isDirectory: true)
    }

    /// Ambient day cover PNG cache (`~/Library/Application Support/yap/ambient/covers/`).
    static var ambientCoversDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/ambient/covers", isDirectory: true)
    }

    /// Voice Vibes cover PNG cache (`~/Library/Application Support/yap/vibes/covers/`).
    static var vibeCoversDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/vibes/covers", isDirectory: true)
    }

    /// Home `B. Horizon` daily cover PNG cache (`~/Library/Application Support/yap/home/covers/`).
    static var homeCoversDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/home/covers", isDirectory: true)
    }

    /// Required relative paths inside a valid `FLUX.2-Klein-4B-4bit` directory.
    static let requiredRelativeFiles: [String] = [
        "tokenizer/tokenizer.json",
        "tokenizer/tokenizer_config.json",
        "text_encoder/0.safetensors",
        "text_encoder/1.safetensors",
        "transformer/0.safetensors",
        "transformer/1.safetensors",
        "vae/0.safetensors",
    ]

    /// Notification posted whenever the model cache state changes (downloaded / deleted / cancelled).
    static let modelStatusDidChangeNotification = Notification.Name("YapFlux2ModelStatusDidChange")

    /// Notification posted whenever a cover PNG is generated or regenerated (object = file path string).
    static let coverPaletteDidChangeNotification = Notification.Name("YapCoverPaletteDidChange")

    /// Optional recording/dictation activity guard wired by `AppDelegate` so background cover
    /// generation never competes with live dictation or meeting recording.
    nonisolated(unsafe) static var isRecordingOrDictating: @Sendable () -> Bool = { false }

    /// Number of FLUX generations holding the GPU right now (readable from any thread), so other
    /// background GPU work (the mood scan) can step aside instead of contending.
    private static let activityLock = NSLock()
    nonisolated(unsafe) private static var activeGenerations = 0
    nonisolated static var isGeneratingNow: Bool {
        activityLock.lock()
        defer { activityLock.unlock() }
        return activeGenerations > 0
    }
    nonisolated private static func markGenerating(_ delta: Int) {
        activityLock.lock()
        activeGenerations = max(0, activeGenerations + delta)
        activityLock.unlock()
    }

    /// Square cover cache schema version (`v2` for `512×512` Meeting covers).
    static let coverCacheVersion = "v2"
    /// Landscape cover cache schema version (`v3` for `768×384` `2:1` Home, Ambient & Voice Vibes covers;
    /// `v2` files remain readable as instant fallback).
    static let landscapeCoverCacheVersion = "v3"

    private static let hotkeyActivityLock = NSLock()
    private nonisolated(unsafe) static var _lastDictationHotkeyAt: Date = .distantPast
    private nonisolated(unsafe) static var _isDictationHotkeyHeld = false

    nonisolated static func recordDictationHotkeyActivity(held: Bool, at date: Date = Date()) {
        hotkeyActivityLock.lock()
        _lastDictationHotkeyAt = date
        _isDictationHotkeyHeld = held
        hotkeyActivityLock.unlock()
    }

    nonisolated static func secondsSinceLastDictationHotkey(now: Date = Date()) -> TimeInterval {
        hotkeyActivityLock.lock()
        let last = _lastDictationHotkeyAt
        hotkeyActivityLock.unlock()
        return max(0, now.timeIntervalSince(last))
    }

    nonisolated static var isDictationHotkeyCurrentlyHeld: Bool {
        hotkeyActivityLock.lock()
        let held = _isDictationHotkeyHeld
        hotkeyActivityLock.unlock()
        return held
    }

    // MARK: - Static Model Cache Discovery (Safe from Any Thread)

    nonisolated static func isDirectoryComplete(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        for rel in requiredRelativeFiles {
            let resolved = directory.appendingPathComponent(rel).resolvingSymlinksInPath()
            guard let attrs = try? fileManager.attributesOfItem(atPath: resolved.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value > 0
            else { return false }
            if rel.hasSuffix(".safetensors") && size.int64Value < 1_000_000 {
                return false
            }
        }
        return true
    }

    /// Checks whether the user already has a complete HuggingFace Hub snapshot of `FLUX.2-Klein-4B-4bit`.
    nonisolated static func existingHuggingFaceSnapshot(fileManager: FileManager = .default) -> URL? {
        let snapshotsRoot = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--mlx-community--FLUX.2-Klein-4B-4bit/snapshots", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: snapshotsRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return entries.first { isDirectoryComplete($0, fileManager: fileManager) }
    }

    /// Resolves the active model directory (Yap's model folder first, then seamless HF Hub cache fallback).
    nonisolated static func resolvedModelDirectory(
        cacheDir: URL = modelCacheDirectory,
        allowHuggingFaceFallback: Bool = true,
        fileManager: FileManager = .default
    ) -> URL? {
        if isDirectoryComplete(cacheDir, fileManager: fileManager) {
            return cacheDir
        }
        if allowHuggingFaceFallback, let hf = existingHuggingFaceSnapshot(fileManager: fileManager) {
            return hf
        }
        return nil
    }

    nonisolated static var isCached: Bool {
        resolvedModelDirectory() != nil
    }

    nonisolated static var isCachedInYapDirectory: Bool {
        isDirectoryComplete(modelCacheDirectory)
    }

    nonisolated static var isUsingHuggingFaceCache: Bool {
        !isCachedInYapDirectory && existingHuggingFaceSnapshot() != nil
    }

    nonisolated static func cachedSizeBytes(
        cacheDir: URL = modelCacheDirectory,
        allowHuggingFaceFallback: Bool = true,
        fileManager: FileManager = .default
    ) -> Int64? {
        guard let dir = resolvedModelDirectory(
            cacheDir: cacheDir,
            allowHuggingFaceFallback: allowHuggingFaceFallback,
            fileManager: fileManager
        ) else { return nil }
        var total: Int64 = 0
        for rel in requiredRelativeFiles {
            let resolved = dir.appendingPathComponent(rel).resolvingSymlinksInPath()
            if let attrs = try? fileManager.attributesOfItem(atPath: resolved.path),
               let size = attrs[.size] as? NSNumber
            {
                total += size.int64Value
            }
        }
        return total > 0 ? total : nil
    }

    // MARK: - Cover Cache Path Helpers (v2)

    /// Meeting cover path: `cover-v2.png` right beside `transcript.json` (regenerates old `v0.1.44` covers cleanly).
    nonisolated static func meetingCoverURL(meetingDirectory: URL) -> URL {
        meetingDirectory.appendingPathComponent("cover-\(coverCacheVersion).png")
    }

    /// Ambient day cover path under `~/Library/Application Support/yap/ambient/covers/` (`v3` `768×384` landscape).
    nonisolated static func ambientDayCoverURL(dayKey: String, contentHash: String) -> URL {
        ambientCoversDirectory.appendingPathComponent("day-\(dayKey)-\(landscapeCoverCacheVersion)-\(contentHash).png")
    }

    /// Voice Vibe cover path under `~/Library/Application Support/yap/vibes/covers/` (`v3` `768×384` landscape).
    nonisolated static func vibeCoverURL(identifier: String, contentHash: String) -> URL {
        vibeCoversDirectory.appendingPathComponent("vibe-\(identifier)-\(landscapeCoverCacheVersion)-\(contentHash).png")
    }

    nonisolated static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
    }

    nonisolated static let decodedImageCacheCountLimit = 40
    nonisolated static let decodedImageCacheTotalCostLimit = 24 * 1024 * 1024 // 24 MB max decoded cover RAM

    private final class DecodedCover {
        let stamp: String
        let image: NSImage

        init(stamp: String, image: NSImage) {
            self.stamp = stamp
            self.image = image
        }
    }

    private nonisolated(unsafe) static let decodedImageCache: NSCache<NSString, DecodedCover> = {
        let c = NSCache<NSString, DecodedCover>()
        c.countLimit = decodedImageCacheCountLimit
        c.totalCostLimit = decodedImageCacheTotalCostLimit
        return c
    }()

    nonisolated static var decodedImageCacheLimits: (countLimit: Int, totalCostLimit: Int) {
        (decodedImageCache.countLimit, decodedImageCache.totalCostLimit)
    }

    nonisolated static func clearDecodedImageCache() {
        decodedImageLock.withLock { decodedImageEvictions &+= 1 }
        decodedImageCache.removeAllObjects()
    }

    /// Counts the times the cache was cleared, so a decode one of them overtook is not put back:
    /// a cover the Ambient Vault withholds may be mid-decode when it locks.
    private nonisolated static let decodedImageLock = NSLock()
    private nonisolated(unsafe) static var decodedImageEvictions: UInt64 = 0

    nonisolated static var decodedImageEvictionCount: UInt64 { decodedImageLock.withLock { decodedImageEvictions } }

    /// Render-time read. NSCache synchronizes lookups without locking around I/O or decoding.
    nonisolated static func memoryImage(at url: URL) -> NSImage? {
        decodedImageCache.object(forKey: url.path as NSString)?.image
    }

    nonisolated static func imageStamp(at url: URL) -> String? {
        decodedImageCache.object(forKey: url.path as NSString)?.stamp
    }

    /// Worker-only validating read. Force ImageIO to decompress now, before SwiftUI draws the image.
    nonisolated static func loadCachedImage(at url: URL) -> NSImage? {
        let path = url.path as NSString
        let stamp = BlurredCoverBackdropCache.cacheKey(forFileAt: url)
        if let hit = decodedImageCache.object(forKey: path), hit.stamp == stamp { return hit.image }
        decodedImageCache.removeObject(forKey: path)
        let evictions = decodedImageEvictionCount
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else {
            CoverColorPalette.invalidateCache(forImageAt: url)
            return nil
        }
        let image = NSImage(cgImage: cg, size: .zero)
        decodedImageLock.withLock {
            guard decodedImageEvictions == evictions else { return }
            decodedImageCache.setObject(DecodedCover(stamp: stamp, image: image), forKey: path, cost: cg.bytesPerRow * cg.height)
        }
        return image
    }

    // MARK: - Single-Flight & Download State

    private let warmWorker = WarmImageWorkerManager(idleTimeoutSeconds: WarmImageWorkerManager.defaultIdleTimeoutSeconds)
    private var activeProcess: Process?
    private var activeProcessIsBackground = false
    private var backgroundTasks: [String: Task<GeneratedImageResult, Error>] = [:]
    private var downloadProcess: Process?
    private var downloadTask: Task<Void, Error>?
    private var downloadObservers: [UUID: @Sendable (Double) -> Void] = [:]
    private var lastDownloadFraction: Double = 0
    private var inFlightByDestination: [String: Task<GeneratedImageResult, Error>] = [:]
    private var gpuBusy = false
    private var gpuWaiters: [CheckedContinuation<Void, Error>] = []

    /// Immediately terminates any in-flight background cover `yap-mlx` render AND shuts down the warm
    /// worker process when the user presses the dictation hotkey or starts a meeting recording,
    /// guaranteeing 0 ms added latency and 100% unified GPU RAM availability.
    @discardableResult
    func cancelActiveBackgroundCoverRender() -> Bool {
        var didCancel = false
        for (_, task) in backgroundTasks {
            task.cancel()
            didCancel = true
        }
        backgroundTasks.removeAll()
        if activeProcessIsBackground, let proc = activeProcess, proc.isRunning {
            proc.terminate()
            didCancel = true
        }
        if warmWorker.terminateImmediatelyNow() {
            didCancel = true
        }
        return didCancel
    }

    func isDownloading() -> Bool {
        downloadTask != nil
    }

    func currentDownloadProgress() -> Double? {
        downloadTask != nil ? lastDownloadFraction : nil
    }

    // MARK: - Model Download / Cancel / Delete

    func downloadModel(
        cacheDir: URL = LocalImageGenerator.modelCacheDirectory,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        if Self.resolvedModelDirectory(cacheDir: cacheDir) != nil {
            progressHandler?(1.0)
            return
        }

        let observerID = UUID()
        if let progressHandler {
            downloadObservers[observerID] = progressHandler
            if downloadTask != nil {
                progressHandler(lastDownloadFraction)
            }
        }
        defer { downloadObservers.removeValue(forKey: observerID) }

        if let existing = downloadTask {
            try await existing.value
            return
        }

        guard let binary = LocalLLMPaths.mlxBinary() else {
            throw LocalImageGenerationError.binaryUnavailable
        }

        lastDownloadFraction = 0.01
        broadcastDownloadProgress(0.01)

        let task = Task<Void, Error> {
            try await self.runDownloadProcess(binary: binary, cacheDir: cacheDir)
        }
        downloadTask = task
        do {
            try await task.value
            downloadTask = nil
            downloadProcess = nil
            lastDownloadFraction = 1.0
            broadcastDownloadProgress(1.0)
            postModelStatusChanged()
        } catch {
            downloadTask = nil
            downloadProcess = nil
            lastDownloadFraction = 0
            postModelStatusChanged()
            throw error
        }
    }

    func cancelDownload() {
        downloadProcess?.terminate()
        downloadProcess = nil
        downloadTask?.cancel()
        downloadTask = nil
        lastDownloadFraction = 0
        postModelStatusChanged()
    }

    func deleteModel(cacheDir: URL = LocalImageGenerator.modelCacheDirectory) throws {
        cancelDownload()
        if FileManager.default.fileExists(atPath: cacheDir.path) {
            try FileManager.default.removeItem(at: cacheDir)
        }
        postModelStatusChanged()
    }

    private func broadcastDownloadProgress(_ fraction: Double) {
        let clamped = max(0, min(1, fraction))
        lastDownloadFraction = clamped
        for handler in downloadObservers.values {
            handler(clamped)
        }
    }

    private func postModelStatusChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.modelStatusDidChangeNotification, object: nil)
        }
    }

    private func runDownloadProcess(binary: URL, cacheDir: URL) async throws {
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = [
            "--download-image",
            "--image-cache-dir", cacheDir.path,
            "--parent-pid", "\(ProcessInfo.processInfo.processIdentifier)",
        ]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        downloadProcess = proc

        try proc.run()

        var lastError: String?
        let handle = stdoutPipe.fileHandleForReading
        let readTask = Task.detached(priority: .utility) { () -> String? in
            var buffer = Data()
            var errMsg: String?
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<nl]
                    buffer.removeSubrange(...nl)
                    guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          let event = obj["event"] as? String
                    else { continue }
                    if event == "progress",
                       let done = (obj["completed_bytes"] as? NSNumber)?.doubleValue,
                       let total = (obj["total_bytes"] as? NSNumber)?.doubleValue,
                       total > 0
                    {
                        let frac = min(0.99, max(0.01, done / total))
                        await self.broadcastDownloadProgress(frac)
                    } else if event == "failed", let msg = obj["message"] as? String {
                        errMsg = msg
                    }
                }
            }
            return errMsg
        }

        try await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                proc.terminationHandler = { _ in cont.resume() }
            }
        } onCancel: {
            proc.terminate()
        }

        lastError = await readTask.value
        if Task.isCancelled {
            throw LocalImageGenerationError.cancelled
        }
        guard proc.terminationStatus == 0 else {
            let errText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw LocalImageGenerationError.generationFailed(lastError ?? (errText.isEmpty ? "exit \(proc.terminationStatus)" : errText))
        }
    }

    // MARK: - Single-Flight GPU Generation (0 Idle RAM via yap-mlx CLI)

    /// Generates a crisp `512×512` 2-step strictly non-human PNG via `yap-mlx`.
    /// When `backgroundCover` is true, defers cleanly if the user is recording/dictating or the Mac is constrained.
    func generate(
        prompt: String,
        outputURL: URL? = nil,
        width: Int = LocalImageGenerator.defaultWidth,
        height: Int = LocalImageGenerator.defaultHeight,
        steps: Int = LocalImageGenerator.defaultSteps,
        seed: UInt64? = nil,
        backgroundCover: Bool = false
    ) async throws -> GeneratedImageResult {
        if backgroundCover {
            if Self.isRecordingOrDictating() {
                throw LocalImageGenerationError.busyRecording
            }
            let pressure = SystemResourcePressureMonitor.evaluate(
                thermalState: ProcessInfo.processInfo.thermalState,
                isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                load1m: SystemResourcePressureMonitor.currentLoadAverage1m(),
                coreCount: ProcessInfo.processInfo.activeProcessorCount,
                isMigratingMeetings: false
            )
            if let reason = pressure.reason {
                throw LocalImageGenerationError.resourceConstrained(reason)
            }
        }

        guard let modelDir = Self.resolvedModelDirectory() else {
            throw LocalImageGenerationError.modelNotDownloaded
        }
        guard let binary = LocalLLMPaths.mlxBinary() else {
            throw LocalImageGenerationError.binaryUnavailable
        }

        let destination = outputURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-speak-\(UUID().uuidString).png")
        let destKey = destination.standardizedFileURL.path

        // Coalesce duplicate concurrent requests for the exact same destination file.
        if let existing = inFlightByDestination[destKey] {
            return try await existing.value
        }

        let sanitized = Flux2PromptSanitizer.sanitize(prompt)
        let resolvedSeed = seed ?? UInt64.random(in: 1...UInt64(UInt32.max))

        let task = Task<GeneratedImageResult, Error> {
            try Task.checkCancellation()
            try await self.acquireGPUSlot()
            Self.markGenerating(1)
            defer {
                Self.markGenerating(-1)
                self.releaseGPUSlot()
            }

            // Cancellation while queued must release this slot without starting a worker.
            try Task.checkCancellation()
            // Re-check recording gate right after waiting in queue for background covers.
            if backgroundCover && Self.isRecordingOrDictating() {
                throw LocalImageGenerationError.busyRecording
            }

            return try await self.runGenerateProcess(
                binary: binary,
                modelDir: modelDir,
                prompt: sanitized,
                outputURL: destination,
                width: width,
                height: height,
                steps: steps,
                seed: resolvedSeed,
                isBackground: backgroundCover
            )
        }
        inFlightByDestination[destKey] = task
        if backgroundCover {
            backgroundTasks[destKey] = task
        }
        defer {
            inFlightByDestination.removeValue(forKey: destKey)
            backgroundTasks.removeValue(forKey: destKey)
        }
        // An unnamed foreground render has a private UUID destination. A cached
        // cover may have other callers waiting for it, so leave that work shared.
        return try await Self.awaitRender(task, owned: outputURL == nil && !backgroundCover)
    }

    nonisolated static func awaitRender(
        _ task: Task<GeneratedImageResult, Error>, owned: Bool
    ) async throws -> GeneratedImageResult {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            if owned { task.cancel() }
        }
    }

    /// Loads an existing cached PNG at `destinationURL`, or generates and caches it if missing.
    func generateOrLoadCached(
        prompt: String,
        destinationURL: URL,
        seed: UInt64? = nil,
        forceRegenerate: Bool = false,
        backgroundCover: Bool = true
    ) async throws -> GeneratedImageResult {
        if !forceRegenerate,
           FileManager.default.fileExists(atPath: destinationURL.path),
           let data = try? Data(contentsOf: destinationURL),
           !data.isEmpty
        {
            return GeneratedImageResult(
                pngData: data,
                outputURL: destinationURL,
                width: Self.defaultWidth,
                height: Self.defaultHeight,
                steps: Self.defaultSteps,
                seed: seed ?? 0,
                sanitizedPrompt: Flux2PromptSanitizer.sanitize(prompt),
                generationSeconds: 0,
                peakMemoryGB: 0)
        }

        return try await generate(
            prompt: prompt,
            outputURL: destinationURL,
            width: Self.defaultWidth,
            height: Self.defaultHeight,
            steps: Self.defaultSteps,
            seed: seed,
            backgroundCover: backgroundCover)
    }

    /// Optional render override used by tests to exercise QA retries and fallback selection without
    /// spawning the FLUX.2-Klein worker.
    typealias CoverRenderAttempt = @Sendable (
        _ prompt: String,
        _ outputURL: URL,
        _ seed: UInt64
    ) async throws -> GeneratedImageResult

    /// Removes a staging PNG and every sidecar written beside it (`-palette.json`, `-meta.json`).
    static func removeStagingArtifacts(for stagingURL: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: stagingURL)
        try? fm.removeItem(at: CoverColorPalette.sidecarURL(for: stagingURL))
        try? fm.removeItem(at: CoverImageMetadata.sidecarURL(for: stagingURL))
    }

    /// Sweeps `.staging-*` leftovers older than `olderThan` (a crash mid-generation) in `directory`.
    static func removeStaleStagingArtifacts(in directory: URL, olderThan: TimeInterval = 3600, now: Date = Date()) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(".staging-") {
            let url = directory.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? now
            if now.timeIntervalSince(modified) >= olderThan { try? fm.removeItem(at: url) }
        }
    }

    /// Art-directed, QA-gated cover generation:
    /// 1. Generates into a staging PNG so the existing cover stays visible until validation passes.
    /// 2. Evaluates `CoverImageQA` on the 24×24 downsample (< 2 ms).
    /// 3. On QA failure, retries up to 2× with fresh seed + corrective prompt clause while tracking
    ///    the best-scoring usable real FLUX render.
    /// 4. If no attempt passes every QA check, commits the best usable real FLUX render instead of
    ///    overwriting real art with a fake gradient on soft misses (`tooDark` / `lowChroma`). Only
    ///    falls back to `renderFallbackGradientPNG` when every render fails hard fatal bounds
    ///    (`meanL < 0.015` or `meanL > 0.65`) or cannot be decoded.
    /// 5. Atomically commits PNG + palette sidecar + metadata sidecar + recent motif history.
    func generateCoverWithQA(
        brief: CoverArtBrief,
        destinationURL: URL,
        seed: UInt64,
        width: Int = LocalImageGenerator.defaultWidth,
        height: Int = LocalImageGenerator.defaultHeight,
        forceRegenerate: Bool = false,
        backgroundCover: Bool = true,
        version: Int = 1,
        recordHistory: Bool = true,
        minimumChromaFraction: Double? = nil,
        promptBuilder: ((_ correctiveClause: String?) -> String)? = nil,
        renderAttempt: CoverRenderAttempt? = nil
    ) async throws -> GeneratedImageResult {
        let isLandscape = width > height
        if !forceRegenerate,
           FileManager.default.fileExists(atPath: destinationURL.path),
           let data = try? Data(contentsOf: destinationURL),
           !data.isEmpty
        {
            return GeneratedImageResult(
                pngData: data,
                outputURL: destinationURL,
                width: width,
                height: height,
                steps: Self.defaultSteps,
                seed: seed,
                sanitizedPrompt: promptBuilder?(nil) ?? brief.buildFluxPrompt(isLandscape: isLandscape),
                generationSeconds: 0,
                peakMemoryGB: 0
            )
        }

        if backgroundCover {
            if Self.isDictationHotkeyCurrentlyHeld
                || Self.secondsSinceLastDictationHotkey() < AmbientDayCoverEvolution.dictationHotkeyCooldownSeconds
            {
                throw LocalImageGenerationError.busyRecording
            }
        }

        let resolvedChromaFloor: Double = {
            if let explicit = minimumChromaFraction { return explicit }
            if brief.motifKey == CoverArtDirector.SpotifyAesthetic.silverHalideNoir.rawValue {
                return CoverArtDirector.SpotifyAesthetic.silverHalideNoir.qaMinimumChromaFraction
            }
            if brief.motifKey == HomeCoverAesthetic.obsidianContours.rawValue {
                return HomeCoverAesthetic.obsidianContours.qaMinimumChromaFraction
            }
            return CoverImageQA.defaultMinimumChromaFraction
        }()

        struct ScoredCandidate {
            let pngData: Data
            let prompt: String
            let seed: UInt64
            let qa: CoverImageQA.Result
        }

        let maxAttempts = 3 // 1 initial + up to 2 retries
        var corrective: String? = nil
        var acceptedData: Data? = nil
        var bestUsableCandidate: ScoredCandidate? = nil
        var acceptedPrompt = promptBuilder?(nil) ?? brief.buildFluxPrompt(isLandscape: isLandscape)
        var acceptedSeed = seed
        var totalGenSeconds = 0.0
        var peakMem = 0.0

        let stagingURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".staging-\(UUID().uuidString).png")
        Self.removeStaleStagingArtifacts(in: destinationURL.deletingLastPathComponent())
        defer { Self.removeStagingArtifacts(for: stagingURL) }

        for attempt in 0..<maxAttempts {
            let attemptSeed = seed &+ UInt64(attempt) &* 7_919
            let attemptPrompt = promptBuilder?(corrective) ?? brief.buildFluxPrompt(correctiveClause: corrective, isLandscape: isLandscape)
            let result: GeneratedImageResult
            if let renderAttempt {
                result = try await renderAttempt(attemptPrompt, stagingURL, attemptSeed)
            } else {
                result = try await generate(
                    prompt: attemptPrompt,
                    outputURL: stagingURL,
                    width: width,
                    height: height,
                    steps: Self.defaultSteps,
                    seed: attemptSeed,
                    backgroundCover: backgroundCover
                )
            }
            totalGenSeconds += result.generationSeconds
            peakMem = max(peakMem, result.peakMemoryGB)

            guard let qa = CoverImageQA.evaluate(pngData: result.pngData, minimumChromaFraction: resolvedChromaFloor) else {
                let next = attempt + 1 < maxAttempts
                    ? "retrying"
                    : (bestUsableCandidate != nil ? "soft-accepting best" : "falling back")
                Log.info("flux2-klein QA rejected attempt \(attempt + 1)/\(maxAttempts) [unreadable] -> \(next)")
                continue
            }

            if qa.passed {
                acceptedData = result.pngData
                acceptedPrompt = result.sanitizedPrompt
                acceptedSeed = attemptSeed
                break
            }

            if !qa.isHardFatal {
                let candidate = ScoredCandidate(
                    pngData: result.pngData,
                    prompt: result.sanitizedPrompt,
                    seed: attemptSeed,
                    qa: qa
                )
                if bestUsableCandidate == nil || candidate.qa.candidatePenalty < bestUsableCandidate!.qa.candidatePenalty {
                    bestUsableCandidate = candidate
                }
            }

            let reasons = qa.failures.map(\.rawValue).joined(separator: ",")
            let next = attempt + 1 < maxAttempts
                ? "retrying"
                : (bestUsableCandidate != nil ? "soft-accepting best" : "falling back")
            Log.info(String(
                format: "flux2-klein QA rejected attempt %d/%d [%@] (meanL=%.3f p95L=%.3f) -> %@",
                attempt + 1, maxAttempts, reasons, qa.meanLightness, qa.p95Lightness, next
            ))
            corrective = CoverImageQA.correctiveClause(for: qa.failures)
        }

        // Commit passing render, else best usable real FLUX render (never overwrite real art with a
        // fake gradient on soft QA misses), else dark gradient fallback only if all attempts hit
        // hard fatal bounds (dead pitch-black or washed-out white).
        let finalData: Data
        if let acceptedData {
            finalData = acceptedData
        } else if let best = bestUsableCandidate {
            let reasons = best.qa.failures.map(\.rawValue).joined(separator: ",")
            Log.info(String(
                format: "flux2-klein QA soft-accept: committing best real FLUX render for %@ [%@] (meanL=%.3f p95L=%.3f)",
                destinationURL.lastPathComponent, reasons, best.qa.meanLightness, best.qa.p95Lightness
            ))
            finalData = best.pngData
            acceptedPrompt = best.prompt
            acceptedSeed = best.seed
        } else if let gradientPNG = CoverImageQA.renderFallbackGradientPNG(paletteNames: brief.palette, width: width, height: height) {
            Log.info("flux2-klein QA fallback: committing rich gradient tile for \(destinationURL.lastPathComponent) (all attempts fatally unusable)")
            finalData = gradientPNG
        } else {
            throw LocalImageGenerationError.generationFailed("All QA attempts failed and fallback gradient could not render.")
        }

        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try finalData.write(to: destinationURL, options: .atomic)

        let extractedPalette = CoverColorPalette.extractAndCache(forImageAt: destinationURL, pngData: finalData)
        let resolvedHue = extractedPalette?.dominantHueDegrees ?? brief.dominantHue
        CoverImageMetadata.save(
            CoverImageMetadata(
                line: brief.line,
                motifKey: brief.motifKey,
                dominantHue: resolvedHue,
                paletteNames: brief.palette,
                updatedAt: Date(),
                version: version
            ),
            forImageAt: destinationURL
        )
        if recordHistory {
            RecentCoverHistory.shared.record(motif: brief.motifKey, hue: resolvedHue)
        }

        let savedPath = destinationURL.standardizedFileURL.path
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.coverPaletteDidChangeNotification, object: savedPath)
        }

        return GeneratedImageResult(
            pngData: finalData,
            outputURL: destinationURL,
            width: width,
            height: height,
            steps: Self.defaultSteps,
            seed: acceptedSeed,
            sanitizedPrompt: acceptedPrompt,
            generationSeconds: totalGenSeconds,
            peakMemoryGB: peakMem
        )
    }

    private func acquireGPUSlot() async throws {
        if !gpuBusy {
            gpuBusy = true
            return
        }
        try await withCheckedThrowingContinuation { cont in
            gpuWaiters.append(cont)
        }
    }

    private func releaseGPUSlot() {
        while !gpuWaiters.isEmpty {
            let next = gpuWaiters.removeFirst()
            next.resume()
            return
        }
        gpuBusy = false
    }

    private func runGenerateProcess(
        binary: URL,
        modelDir: URL,
        prompt: String,
        outputURL: URL,
        width: Int,
        height: Int,
        steps: Int,
        seed: UInt64,
        isBackground: Bool = false
    ) async throws -> GeneratedImageResult {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)

        // Prefer the short-lived warm `yap-mlx --serve-image` worker (~1.5 s per cover, 15 s idle shutdown).
        // Falls back seamlessly to single-shot `--generate-image` if the binary doesn't support `--serve-image`.
        if await warmWorker.isWarmModeSupported {
            let activityToken = ResourceUsageMonitor.shared.beginActivity(.imageGen)
            let start = CFAbsoluteTimeGetCurrent()
            let peakProbe = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                ResourceUsageMonitor.shared.recordBurst(.imageGen)
            }
            defer {
                peakProbe.cancel()
                ResourceUsageMonitor.shared.endActivity(activityToken, capturePeak: true)
            }

            let req = WarmImageWorkerProtocol.RenderRequest(
                prompt: prompt,
                output: outputURL.path,
                width: width,
                height: height,
                steps: steps,
                seed: seed
            )
            do {
                let response = try await warmWorker.render(binary: binary, modelDir: modelDir, request: req)
                if Task.isCancelled {
                    throw LocalImageGenerationError.cancelled
                }
                guard let pngData = try? Data(contentsOf: outputURL), !pngData.isEmpty else {
                    throw LocalImageGenerationError.unreadableImage(outputURL.path)
                }
                let genSeconds = response.seconds ?? (CFAbsoluteTimeGetCurrent() - start)
                let peakMemGB = response.peakGB ?? 0.0
                let sanitized = response.sanitizedPrompt ?? prompt

                _ = CoverColorPalette.extractAndCache(forImageAt: outputURL, pngData: pngData)
                let savedPath = outputURL.standardizedFileURL.path
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Self.coverPaletteDidChangeNotification, object: savedPath)
                }

                Log.info(String(
                    format: "flux2-klein (warm): rendered %dx%d (%d-step) PNG in %.2fs (peak %.2f GB) -> %@",
                    width, height, steps, genSeconds, peakMemGB, outputURL.lastPathComponent
                ))

                return GeneratedImageResult(
                    pngData: pngData,
                    outputURL: outputURL,
                    width: width,
                    height: height,
                    steps: steps,
                    seed: response.seed ?? seed,
                    sanitizedPrompt: sanitized,
                    generationSeconds: genSeconds,
                    peakMemoryGB: peakMemGB
                )
            } catch WarmImageWorkerError.cancelled {
                throw LocalImageGenerationError.cancelled
            } catch WarmImageWorkerError.unsupportedFlag {
                Log.info("flux2-klein: warm worker unsupported by binary; falling back to single-shot CLI")
            } catch {
                if Task.isCancelled {
                    throw LocalImageGenerationError.cancelled
                }
                if isBackground && Self.isRecordingOrDictating() {
                    throw LocalImageGenerationError.busyRecording
                }
                Log.info("flux2-klein: warm worker fallback to single-shot CLI (\(error))")
            }
        }

        return try await runSingleShotGenerateProcess(
            binary: binary,
            modelDir: modelDir,
            prompt: prompt,
            outputURL: outputURL,
            width: width,
            height: height,
            steps: steps,
            seed: seed,
            isBackground: isBackground
        )
    }

    private func runSingleShotGenerateProcess(
        binary: URL,
        modelDir: URL,
        prompt: String,
        outputURL: URL,
        width: Int,
        height: Int,
        steps: Int,
        seed: UInt64,
        isBackground: Bool = false
    ) async throws -> GeneratedImageResult {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = [
            "--generate-image",
            "--model", modelDir.path,
            "--prompt", prompt,
            "--output", outputURL.path,
            "--width", "\(width)",
            "--height", "\(height)",
            "--steps", "\(steps)",
            "--seed", "\(seed)",
            "--parent-pid", "\(ProcessInfo.processInfo.processIdentifier)",
        ]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        activeProcess = proc
        activeProcessIsBackground = isBackground
        defer {
            activeProcess = nil
            activeProcessIsBackground = false
        }

        let activityToken = ResourceUsageMonitor.shared.beginActivity(.imageGen)
        let start = CFAbsoluteTimeGetCurrent()
        try proc.run()
        let peakProbe = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, proc.isRunning else { return }
            ResourceUsageMonitor.shared.recordBurst(.imageGen)
        }
        defer {
            peakProbe.cancel()
            ResourceUsageMonitor.shared.endActivity(activityToken, capturePeak: true)
        }

        try await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                proc.terminationHandler = { _ in cont.resume() }
            }
        } onCancel: {
            proc.terminate()
        }

        if Task.isCancelled {
            throw LocalImageGenerationError.cancelled
        }

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        guard proc.terminationStatus == 0 else {
            let errText = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(proc.terminationStatus)"
            throw LocalImageGenerationError.generationFailed(errText)
        }

        guard let pngData = try? Data(contentsOf: outputURL), !pngData.isEmpty else {
            throw LocalImageGenerationError.unreadableImage(outputURL.path)
        }

        var genSeconds = elapsed
        var peakMemGB = 0.0
        var sanitized = prompt
        if let line = String(data: stdoutData, encoding: .utf8)?
            .split(separator: "\n")
            .last,
           let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        {
            if let s = (json["gen_seconds"] as? NSNumber)?.doubleValue { genSeconds = s }
            if let p = (json["peak_mem_gb"] as? NSNumber)?.doubleValue { peakMemGB = p }
            if let sp = json["sanitized_prompt"] as? String { sanitized = sp }
        }

        // Extract & persist Apple Music–style 3-stop palette sidecar (< 2 ms) so UI tinting updates immediately.
        _ = CoverColorPalette.extractAndCache(forImageAt: outputURL, pngData: pngData)
        let savedPath = outputURL.standardizedFileURL.path
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.coverPaletteDidChangeNotification, object: savedPath)
        }

        Log.info(String(
            format: "flux2-klein: rendered %dx%d (%d-step) PNG in %.2fs (peak %.2f GB) -> %@",
            width, height, steps, genSeconds, peakMemGB, outputURL.lastPathComponent
        ))

        return GeneratedImageResult(
            pngData: pngData,
            outputURL: outputURL,
            width: width,
            height: height,
            steps: steps,
            seed: seed,
            sanitizedPrompt: sanitized,
            generationSeconds: genSeconds,
            peakMemoryGB: peakMemGB)
    }
}

// MARK: - Apple Music–Style Album Art Color Extraction & Adaptive UI Tinting

/// Fast (< 2 ms) 3-stop sRGB palette extracted from any `512×512` cover PNG via `24×24` `CGContext`
/// downsampling and saturation/luminance-weighted clustering, with dark/light legibility clamping
/// and WCAG AA contrast guarantees for accents.
struct CoverColorPalette: Codable, Equatable, Sendable {
    struct RGBColor: Codable, Equatable, Sendable {
        let r: Double
        let g: Double
        let b: Double

        init(r: Double, g: Double, b: Double) {
            self.r = Self.clamp01(r)
            self.g = Self.clamp01(g)
            self.b = Self.clamp01(b)
        }

        init?(hex: String) {
            let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "#", with: "")
            guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return nil }
            self.r = Double((val >> 16) & 0xFF) / 255.0
            self.g = Double((val >> 8) & 0xFF) / 255.0
            self.b = Double(val & 0xFF) / 255.0
        }

        var hex: String {
            let ri = Int((r * 255.0).rounded())
            let gi = Int((g * 255.0).rounded())
            let bi = Int((b * 255.0).rounded())
            return String(format: "#%02X%02X%02X", max(0, min(255, ri)), max(0, min(255, gi)), max(0, min(255, bi)))
        }

        var swiftUIColor: Color {
            Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        }

        /// WCAG 2.1 relative luminance in `[0, 1]`.
        var relativeLuminance: Double {
            func linearize(_ c: Double) -> Double {
                c <= 0.03928 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        /// WCAG 2.1 contrast ratio in `[1, 21]`.
        func contrastRatio(against other: RGBColor) -> Double {
            let l1 = max(relativeLuminance, other.relativeLuminance)
            let l2 = min(relativeLuminance, other.relativeLuminance)
            return (l1 + 0.05) / (l2 + 0.05)
        }

        /// Converts sRGB to `(h, s, l)` in `[0, 1]`.
        var hsl: (h: Double, s: Double, l: Double) {
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let l = (maxC + minC) * 0.5
            guard delta > 1e-6 else { return (0, 0, l) }
            let s = delta / (1.0 - abs(2.0 * l - 1.0))
            var h: Double
            if maxC == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
            } else if maxC == g {
                h = (b - r) / delta + 2.0
            } else {
                h = (r - g) / delta + 4.0
            }
            h /= 6.0
            if h < 0 { h += 1.0 }
            return (h, Self.clamp01(s), Self.clamp01(l))
        }

        static func fromHSL(h: Double, s: Double, l: Double) -> RGBColor {
            let hh = ((h.truncatingRemainder(dividingBy: 1.0)) + 1.0).truncatingRemainder(dividingBy: 1.0)
            let ss = clamp01(s)
            let ll = clamp01(l)
            let c = (1.0 - abs(2.0 * ll - 1.0)) * ss
            let x = c * (1.0 - abs((hh * 6.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
            let m = ll - c * 0.5
            let (r1, g1, b1): (Double, Double, Double)
            switch hh * 6.0 {
            case 0..<1: (r1, g1, b1) = (c, x, 0)
            case 1..<2: (r1, g1, b1) = (x, c, 0)
            case 2..<3: (r1, g1, b1) = (0, c, x)
            case 3..<4: (r1, g1, b1) = (0, x, c)
            case 4..<5: (r1, g1, b1) = (x, 0, c)
            default: (r1, g1, b1) = (c, 0, x)
            }
            return RGBColor(r: r1 + m, g: g1 + m, b: b1 + m)
        }

        func distance(to other: RGBColor) -> Double {
            let dr = r - other.r
            let dg = g - other.g
            let db = b - other.b
            return sqrt(dr * dr + dg * dg + db * db)
        }

        func blended(with other: RGBColor, fraction: Double) -> RGBColor {
            let f = Self.clamp01(fraction)
            return RGBColor(
                r: r + (other.r - r) * f,
                g: g + (other.g - g) * f,
                b: b + (other.b - b) * f
            )
        }

        private static func clamp01(_ v: Double) -> Double {
            v.isFinite ? max(0.0, min(1.0, v)) : 0.0
        }
    }

    let dominant: RGBColor
    let secondary: RGBColor
    let accent: RGBColor

    /// Canonical matte dark & light canvas references used for WCAG contrast clamping.
    static let darkCanvasReference = RGBColor(r: 0.085, g: 0.088, b: 0.098)   // ~#161619
    static let lightCanvasReference = RGBColor(r: 0.965, g: 0.965, b: 0.972)  // ~#F6F6F8

    // MARK: - Legibility Clamping & Adaptive Surface Tokens

    /// Clamps the wash stop RGB so dark backdrops stay deep/atmospheric and light backdrops stay airy.
    func clampedWashRGB(_ color: RGBColor, isDark: Bool) -> RGBColor {
        let (h, s, l) = color.hsl
        if isDark {
            let clampedL = max(0.14, min(0.42, l))
            let clampedS = min(0.72, s < 0.06 ? s : max(0.20, s))
            return RGBColor.fromHSL(h: h, s: clampedS, l: clampedL)
        } else {
            let clampedL = max(0.42, min(0.76, l))
            let clampedS = min(0.62, s < 0.06 ? s : max(0.18, s))
            return RGBColor.fromHSL(h: h, s: clampedS, l: clampedL)
        }
    }

    /// Background wash opacity strictly clamped to `[0.12, 0.18]` in dark mode and `[0.08, 0.12]` in light mode.
    func washOpacity(isDark: Bool, prominence: Double = 1.0) -> Double {
        let p = max(0.0, min(1.0, prominence))
        if isDark {
            return 0.12 + 0.06 * p // 12%..18%
        } else {
            return 0.08 + 0.04 * p // 8%..12%
        }
    }

    /// Clamps the accent color so it meets WCAG AA contrast (`>= 4.5:1`) on both dark and light surfaces.
    func clampedAccentRGB(isDark: Bool, minimumContrast: Double = 4.5) -> RGBColor {
        let surface = isDark ? Self.darkCanvasReference : Self.lightCanvasReference
        let (h, s, l) = accent.hsl
        // Give very desaturated/neutral covers a subtle warm-slate readability lift while keeping chromatic ones vivid.
        let targetSat = s < 0.08 ? s : max(0.32, min(0.84, s))
        let initialL = isDark ? max(0.56, min(0.84, l)) : max(0.22, min(0.46, l))
        var candidate = RGBColor.fromHSL(h: h, s: targetSat, l: initialL)

        if candidate.contrastRatio(against: surface) >= minimumContrast {
            return candidate
        }

        // Binary-search luminance toward maximum contrast (lighter in dark mode, darker in light mode).
        var lo = isDark ? initialL : 0.04
        var hi = isDark ? 0.96 : initialL
        for _ in 0..<14 {
            let mid = (lo + hi) * 0.5
            let probe = RGBColor.fromHSL(h: h, s: targetSat, l: mid)
            if probe.contrastRatio(against: surface) >= minimumContrast {
                candidate = probe
                if isDark { hi = mid } else { lo = mid }
            } else {
                if isDark { lo = mid } else { hi = mid }
            }
        }
        if candidate.contrastRatio(against: surface) < minimumContrast {
            // Final fallback guaranteeing WCAG contrast even on extreme hues (e.g. pure yellow/blue).
            candidate = RGBColor.fromHSL(h: h, s: min(targetSat, 0.45), l: isDark ? 0.86 : 0.24)
        }
        return candidate
    }

    /// SwiftUI adaptive accent color guaranteed legible in dark & light mode.
    func accentColor(for scheme: ColorScheme) -> Color {
        clampedAccentRGB(isDark: scheme == .dark).swiftUIColor
    }

    /// Secondary accent color (for scrubber cue ticks and mood bar second stop), clamped for legibility.
    func secondaryAccentColor(for scheme: ColorScheme) -> Color {
        let isDark = scheme == .dark
        let (h, s, l) = secondary.hsl
        let sat = max(0.38, min(0.84, s))
        let lig = isDark ? max(0.58, min(0.76, l)) : max(0.28, min(0.46, l))
        return RGBColor.fromHSL(h: h, s: sat, l: lig).swiftUIColor
    }

    /// Dominant hue in degrees `[0, 360)`.
    var dominantHueDegrees: Double {
        let (h, s, _) = dominant.hsl
        if s >= 0.12 { return h * 360.0 }
        return accent.hsl.h * 360.0
    }

    /// Shortest angular distance between two hues in degrees `[0, 180]`.
    static func hueDistanceDegrees(_ a: Double, _ b: Double) -> Double {
        let diff = abs((a - b).truncatingRemainder(dividingBy: 360.0))
        return min(diff, 360.0 - diff)
    }

    /// Yap caret orange hue (`#FF5A1F` ≈ `16°`). Non-You speaker lanes stay strictly outside `±30°` of this
    /// (also clearing `±28°` around `18°`), spanning the safe `300°` arc `[46°, 346°]`.
    static let yapOrangeHueDegrees: Double = 16.0
    static let yapOrangeExclusionHalfWidthDegrees: Double = 30.0
    /// Hue step inside the safe `300°` arc: guarantees `>= 70°` separation for the first 3 non-You speakers
    /// and `>= 45°` pairwise separation across the first 5 non-You speakers for any cover color.
    static let speakerHueStepDegrees: Double = 115.0

    /// Meeting multitrack speaker lane sRGB color for non-"You" speakers (`slot = 0, 1, 2, ...`):
    /// anchors `slot 0` to the cover's first chromatic hue outside Yap orange's exclusion zone (`[46°, 346°]`),
    /// then steps cleanly around the safe `300°` arc by `115°` so 3–5 non-You speakers stay immediately distinct
    /// even when derived from a monochromatic magenta/violet or orange cover.
    func speakerLaneRGB(slot: Int, isDark: Bool) -> RGBColor {
        let safeStart = (Self.yapOrangeHueDegrees + Self.yapOrangeExclusionHalfWidthDegrees)
            .truncatingRemainder(dividingBy: 360.0) // 46°
        let safeSpan = 360.0 - 2.0 * Self.yapOrangeExclusionHalfWidthDegrees // 300°

        func isSafeHue(_ hueDeg: Double) -> Bool {
            Self.hueDistanceDegrees(hueDeg, Self.yapOrangeHueDegrees) >= Self.yapOrangeExclusionHalfWidthDegrees
        }

        // 1. Choose a cover-harmonized anchor stop outside the Yap-orange zone.
        let ordered = [dominant, secondary, accent]
        let anchorStop: RGBColor? = ordered.first { rgb in
            let (h, s, _) = rgb.hsl
            return s >= 0.14 && isSafeHue(h * 360.0)
        }

        let anchorHueDeg: Double
        let baseSat: Double
        let baseLig: Double
        if let stop = anchorStop {
            let (h, s, l) = stop.hsl
            anchorHueDeg = h * 360.0
            baseSat = s
            baseLig = l
        } else if let chromaticOrange = ordered.first(where: { $0.hsl.s >= 0.14 }) {
            // All chromatic cover stops sit in the Yap-orange family: complement cleanly across the wheel.
            let (h, s, l) = chromaticOrange.hsl
            let shifted = (h * 360.0 + 180.0).truncatingRemainder(dividingBy: 360.0)
            anchorHueDeg = isSafeHue(shifted) ? shifted : 202.0
            baseSat = max(0.50, s)
            baseLig = l
        } else {
            // Achromatic/monochrome cover (e.g. Silver Halide Noir): start on crisp sapphire blue.
            anchorHueDeg = 212.0
            baseSat = 0.56
            baseLig = isDark ? 0.52 : 0.44
        }

        // 2. Map anchor hue into [0, safeSpan) inside [safeStart, safeStart + safeSpan] and step by 115°.
        let normalizedAnchor = ((anchorHueDeg - safeStart).truncatingRemainder(dividingBy: 360.0) + 360.0)
            .truncatingRemainder(dividingBy: 360.0)
        let clampedArcOffset = min(safeSpan - 1e-6, normalizedAnchor)
        let idx = max(0, slot)
        let steppedOffset = (clampedArcOffset + Double(idx) * Self.speakerHueStepDegrees)
            .truncatingRemainder(dividingBy: safeSpan)
        let finalHueDeg = (safeStart + steppedOffset).truncatingRemainder(dividingBy: 360.0)

        let clampedS = max(0.46, min(0.76, baseSat < 0.14 ? 0.56 : baseSat))
        let clampedL = isDark ? max(0.44, min(0.56, baseLig)) : max(0.38, min(0.50, baseLig))
        return RGBColor.fromHSL(h: finalHueDeg / 360.0, s: clampedS, l: clampedL)
    }

    /// Meeting multitrack speaker lane color for non-"You" speakers (`slot = 0, 1, 2, ...`).
    func speakerLaneColor(slot: Int, scheme: ColorScheme) -> Color {
        speakerLaneRGB(slot: slot, isDark: scheme == .dark).swiftUIColor
    }

    /// Play/pause glyph color inside the cover-accent play button: accent's 12% lightness shade
    /// (ensures crisp high contrast on bright cover accents, per Fable 5.2 spec).
    func playGlyphColor(for scheme: ColorScheme) -> Color {
        let accentRGB = clampedAccentRGB(isDark: scheme == .dark)
        if scheme == .dark {
            let (h, s, _) = accentRGB.hsl
            return RGBColor.fromHSL(h: h, s: min(0.65, s), l: 0.12).swiftUIColor
        } else {
            return .white
        }
    }

    /// Deterministic fallback palette derived from palette hue names (used before a cover PNG renders).
    static func fromPaletteNames(_ names: [String]) -> CoverColorPalette {
        let primary = CoverArtDirector.rgb(forColorName: names.first ?? "sapphire")
        let secondary = CoverArtDirector.rgb(forColorName: names.dropFirst().first ?? "cyan")
        let accent = CoverArtDirector.rgb(forColorName: names.last ?? "amber")
        return CoverColorPalette(dominant: primary, secondary: secondary, accent: accent)
    }

    /// Soft 3-stop atmospheric wash colors (dominant top → secondary mid → clear fade) for Apple Music–style backdrops.
    func washGradientColors(for scheme: ColorScheme) -> [Color] {
        let isDark = scheme == .dark
        let topRGB = clampedWashRGB(dominant, isDark: isDark)
        let midRGB = clampedWashRGB(secondary, isDark: isDark)
        let topOp = washOpacity(isDark: isDark, prominence: 1.0)
        let midOp = washOpacity(isDark: isDark, prominence: 0.25)
        return [
            topRGB.swiftUIColor.opacity(topOp),
            midRGB.swiftUIColor.opacity(midOp),
            Color.clear,
        ]
    }

    /// Subtle tinted hairline border color derived from the cover's accent & dominant tones.
    func hairlineColor(for scheme: ColorScheme) -> Color {
        let isDark = scheme == .dark
        let accentRGB = clampedAccentRGB(isDark: isDark)
        return accentRGB.swiftUIColor.opacity(isDark ? 0.24 : 0.20)
    }

    /// Soft edge halo color for floating overlays (e.g. `⌥⇧I` Speak-an-Image).
    func haloColor(for scheme: ColorScheme) -> Color {
        let isDark = scheme == .dark
        let accentRGB = clampedAccentRGB(isDark: isDark)
        return accentRGB.swiftUIColor.opacity(isDark ? 0.28 : 0.16)
    }

    // MARK: - Fast < 2 ms CGContext 24×24 Extractor

    private static let sampleDimension = 24

    /// Extracts a 3-stop `CoverColorPalette` from a `CGImage` in `< 2 ms`.
    static func extract(from cgImage: CGImage) -> CoverColorPalette? {
        let dim = sampleDimension
        let bytesPerPixel = 4
        let bytesPerRow = dim * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: dim * dim * bytesPerPixel)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: dim,
                  height: dim,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else { return nil }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        // Quantize into a 6×6×6 RGB color cube (216 buckets) with saturation & mid-luminance weighting.
        struct Bucket {
            var sumR: Double = 0
            var sumG: Double = 0
            var sumB: Double = 0
            var count: Double = 0
            var dominantWeight: Double = 0
            var accentWeight: Double = 0
        }

        var buckets = [Bucket](repeating: Bucket(), count: 216)
        var nonEmptyIndices: [Int] = []
        nonEmptyIndices.reserveCapacity(64)

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = Double(pixels[i + 3]) / 255.0
            if a < 0.25 { continue }
            let invA = a < 0.999 ? (1.0 / a) : 1.0
            let r = min(1.0, (Double(pixels[i]) / 255.0) * invA)
            let g = min(1.0, (Double(pixels[i + 1]) / 255.0) * invA)
            let b = min(1.0, (Double(pixels[i + 2]) / 255.0) * invA)

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let sat = maxC > 1e-5 ? (delta / maxC) : 0.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b

            // Dominant weight favors coverage + modest preference for non-clipped midtones & saturation.
            let midToneFactor = 1.0 - abs(luma - 0.45) * 0.45
            let domW = a * (0.65 + 0.35 * midToneFactor) * (1.0 + 0.45 * sat)

            // Accent weight strongly rewards chromatic saturation + usable luminance.
            let accentLumaFactor = max(0.12, 1.0 - abs(luma - 0.52) * 1.35)
            let accW = a * (0.05 + sat * sat * 3.5) * accentLumaFactor

            let ri = min(5, Int(r * 5.999))
            let gi = min(5, Int(g * 5.999))
            let bi = min(5, Int(b * 5.999))
            let idx = (ri * 6 + gi) * 6 + bi

            if buckets[idx].count == 0 {
                nonEmptyIndices.append(idx)
            }
            buckets[idx].sumR += r
            buckets[idx].sumG += g
            buckets[idx].sumB += b
            buckets[idx].count += 1
            buckets[idx].dominantWeight += domW
            buckets[idx].accentWeight += accW
        }

        guard !nonEmptyIndices.isEmpty else { return nil }

        struct Candidate {
            let color: RGBColor
            let count: Double
            let dominantWeight: Double
            let accentWeight: Double
            let sat: Double
        }

        var candidates: [Candidate] = nonEmptyIndices.map { idx in
            let bk = buckets[idx]
            let inv = 1.0 / max(1.0, bk.count)
            let col = RGBColor(r: bk.sumR * inv, g: bk.sumG * inv, b: bk.sumB * inv)
            return Candidate(
                color: col,
                count: bk.count,
                dominantWeight: bk.dominantWeight,
                accentWeight: bk.accentWeight,
                sat: col.hsl.s
            )
        }

        // Merge nearby buckets (distance < 0.14) into the heavier neighbor for clean cluster centroids.
        candidates.sort { $0.dominantWeight > $1.dominantWeight }
        var clusters: [Candidate] = []
        for cand in candidates {
            if let existingIdx = clusters.firstIndex(where: { $0.color.distance(to: cand.color) < 0.14 }) {
                let ex = clusters[existingIdx]
                let totalCount = ex.count + cand.count
                let mergedColor = RGBColor(
                    r: (ex.color.r * ex.count + cand.color.r * cand.count) / totalCount,
                    g: (ex.color.g * ex.count + cand.color.g * cand.count) / totalCount,
                    b: (ex.color.b * ex.count + cand.color.b * cand.count) / totalCount
                )
                clusters[existingIdx] = Candidate(
                    color: mergedColor,
                    count: totalCount,
                    dominantWeight: ex.dominantWeight + cand.dominantWeight,
                    accentWeight: ex.accentWeight + cand.accentWeight,
                    sat: mergedColor.hsl.s
                )
            } else {
                clusters.append(cand)
            }
        }

        clusters.sort { $0.dominantWeight > $1.dominantWeight }
        let dominant = clusters[0].color

        // Secondary: highest dominantWeight cluster meaningfully separated from dominant (distance >= 0.18).
        let secondary: RGBColor
        if let distinct = clusters.dropFirst().first(where: { $0.color.distance(to: dominant) >= 0.18 }) {
            secondary = distinct.color
        } else if clusters.count > 1 {
            secondary = clusters[1].color
        } else {
            // Solid/monochrome cover: build a subtle analogous/tonal harmonic stop.
            let (h, s, l) = dominant.hsl
            let shiftedL = l < 0.5 ? min(0.82, l + 0.14) : max(0.18, l - 0.14)
            secondary = RGBColor.fromHSL(h: h + 0.04, s: max(0.0, s * 0.88), l: shiftedL)
        }

        // Accent: highest saturation-weighted cluster (preferring separation from dominant when available).
        let byAccent = clusters.sorted { $0.accentWeight > $1.accentWeight }
        let accent: RGBColor
        if let vividDistinct = byAccent.first(where: { $0.sat >= 0.16 && $0.color.distance(to: dominant) >= 0.18 }) {
            accent = vividDistinct.color
        } else if let bestChromatic = byAccent.first(where: { $0.sat >= 0.12 }) {
            accent = bestChromatic.color
        } else if secondary.distance(to: dominant) >= 0.18 {
            accent = secondary
        } else {
            // Pure monochrome/achromatic cover: lift/tint subtly from dominant.
            let (h, s, l) = dominant.hsl
            accent = RGBColor.fromHSL(h: h, s: max(s, 0.06), l: l < 0.5 ? min(0.78, l + 0.26) : max(0.28, l - 0.24))
        }

        return CoverColorPalette(dominant: dominant, secondary: secondary, accent: accent)
    }

    static func extract(from nsImage: NSImage) -> CoverColorPalette? {
        var rect = CGRect(origin: .zero, size: nsImage.size)
        guard let cgImage = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }
        return extract(from: cgImage)
    }

    static func extract(fromPNGData data: Data) -> CoverColorPalette? {
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  pngDataProviderSource: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else {
            if let nsImage = NSImage(data: data) {
                return extract(from: nsImage)
            }
            return nil
        }
        return extract(from: cgImage)
    }

    // MARK: - Memory + Sidecar (`cover-palette.json`) Cache

    private final class CacheEntry {
        let mtime: TimeInterval
        let fileSize: Int64
        let inode: UInt64
        let palette: CoverColorPalette

        init(mtime: TimeInterval, fileSize: Int64, inode: UInt64, palette: CoverColorPalette) {
            self.mtime = mtime
            self.fileSize = fileSize
            self.inode = inode
            self.palette = palette
        }
    }

    private static let cacheLock = NSLock()
    private static let memoryCache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        cache.countLimit = 256
        return cache
    }()

    static func memoryPalette(at url: URL) -> CoverColorPalette? {
        cacheLock.withLock { memoryCache.object(forKey: url.path as NSString)?.palette }
    }

    /// Returns `cover-palette.json` right beside `cover.png`, or `<stem>-palette.json` for shared cover folders.
    static func sidecarURL(for imageURL: URL) -> URL {
        if imageURL.lastPathComponent == "cover.png" {
            return imageURL.deletingLastPathComponent().appendingPathComponent("cover-palette.json")
        }
        let stem = imageURL.deletingPathExtension().lastPathComponent
        return imageURL.deletingLastPathComponent().appendingPathComponent("\(stem)-palette.json")
    }

    /// Loads the cached palette for an image on disk (memory -> `cover-palette.json` -> fast < 2 ms extraction + save).
    static func loadOrExtract(forImageAt imageURL: URL) -> CoverColorPalette? {
        let key = imageURL.path
        let fm = FileManager.default
        guard let imgAttrs = try? fm.attributesOfItem(atPath: key),
              let imgMod = (imgAttrs[.modificationDate] as? Date)?.timeIntervalSince1970
        else { return nil }
        let imgSize = (imgAttrs[.size] as? NSNumber)?.int64Value ?? 0

        let inode = (imgAttrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        // Also detect an atomic replacement with the same mtime and size.
        cacheLock.lock()
        let memHit = memoryCache.object(forKey: key as NSString)
        cacheLock.unlock()
        if let memHit, memHit.mtime == imgMod, memHit.fileSize == imgSize, memHit.inode == inode {
            return memHit.palette
        }

        // 2. Persistent sidecar (`cover-palette.json`) hit if newer than or equal to the PNG.
        let sidecar = sidecarURL(for: imageURL)
        if memHit == nil, let scAttrs = try? fm.attributesOfItem(atPath: sidecar.path),
           let scMod = (scAttrs[.modificationDate] as? Date)?.timeIntervalSince1970,
           scMod + 0.01 >= imgMod,
           let scData = try? Data(contentsOf: sidecar),
           let decoded = try? JSONDecoder().decode(CoverColorPalette.self, from: scData)
        {
            cacheLock.lock()
            memoryCache.setObject(CacheEntry(mtime: imgMod, fileSize: imgSize, inode: inode, palette: decoded), forKey: key as NSString)
            cacheLock.unlock()
            return decoded
        }

        // 3. Extract from PNG (< 2 ms), write sidecar atomically, cache in memory.
        guard let pngData = try? Data(contentsOf: imageURL) else { return nil }
        return extractAndCache(forImageAt: imageURL, pngData: pngData)
    }

    /// Extracts and writes both memory cache and `cover-palette.json` sidecar for freshly generated PNG data.
    @discardableResult
    static func extractAndCache(forImageAt imageURL: URL, pngData: Data) -> CoverColorPalette? {
        guard let palette = extract(fromPNGData: pngData) else { return nil }
        let key = imageURL.path
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: key)
        let mtime = ((attrs?[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? Int64(pngData.count)

        if let encoded = try? JSONEncoder().encode(palette) {
            try? encoded.write(to: sidecarURL(for: imageURL), options: .atomic)
        }
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        cacheLock.lock()
        memoryCache.setObject(CacheEntry(mtime: mtime, fileSize: fileSize, inode: inode, palette: palette), forKey: key as NSString)
        cacheLock.unlock()
        return palette
    }

    static func invalidateCache(forImageAt imageURL: URL) {
        let key = imageURL.path
        cacheLock.lock()
        memoryCache.removeObject(forKey: key as NSString)
        cacheLock.unlock()
    }
}
