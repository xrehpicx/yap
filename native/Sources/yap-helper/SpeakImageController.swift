import AppKit
import Foundation
import UniformTypeIdentifiers

/// Orchestrates `⌥⇧I` Speak-an-Image backed by Pure-Swift MLX `FLUX.2-Klein-4B-4bit` (`512×512`, 2-step,
/// strictly non-human, 0 idle RAM).
///
/// Flow:
/// 1. Press `⌥⇧I` -> opens floating matte-dark glass `512×512` card (`SpeakImageOverlay`).
///    If the model isn't downloaded yet, cleanly prompts the user to download in-place or open Settings → Models.
/// 2. Records spoken visual idea via `Recorder` with live level meter and periodic transcript preview.
/// 3. Press `⌥⇧I` again (or click Stop & Render) -> transcribes final speech -> applies strict non-human
///    `Flux2PromptSanitizer` -> renders `512×512` 2-step PNG via `LocalImageGenerator` -> auto-copies PNG
///    and exposes **Copy PNG**, **Save**, and **Regenerate**.
final class SpeakImageController {
    static let maxListeningSeconds: TimeInterval = 18.0
    static let liveTranscriptIntervalSeconds: TimeInterval = 0.65

    private let overlay = SpeakImageOverlay()
    private let recorder = Recorder()
    private let generator: LocalImageGenerator

    var transcribeSamples: (([Float]) async throws -> String?)?
    var playStartSound: (() -> Void)?
    var playStopSound: (() -> Void)?
    var openModelsSettings: (() -> Void)?

    private var sessionToken: UInt64 = 0
    private var currentSeed: UInt64 = 42
    private(set) var isListening = false
    private var lastResult: GeneratedImageResult?
    private var liveTranscriptTask: Task<Void, Never>?
    private var generationTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var levelTimer: Timer?

    var isActive: Bool {
        isListening || overlay.isVisible
    }

    init(generator: LocalImageGenerator = .shared) {
        self.generator = generator
        wireOverlayCallbacks()
    }

    func updateShortcutDisplay(_ display: String) {
        overlay.model.shortcutDisplay = display
    }

    /// Global hotkey entry point (`⌥⇧I`): starts listening, or stops and renders if already listening.
    func trigger() {
        if isListening {
            stopAndGenerate()
            return
        }
        startSession()
    }

    @discardableResult
    func dismissIfActive() -> Bool {
        guard isActive else { return false }
        // Order out before cancelling. Worker teardown can synchronously close pipes.
        overlay.hide()
        cancelSessionInternal()
        lastResult = nil
        overlay.model.previewImage = nil
        return true
    }

    // MARK: - Session Lifecycle

    private func startSession() {
        cancelSessionInternal()
        sessionToken &+= 1
        let token = sessionToken

        overlay.model.copiedFeedback = false
        overlay.model.savedFeedback = false
        overlay.model.isRegenerating = false
        overlay.model.sanitizedNote = nil
        overlay.model.palette = nil

        guard LocalImageGenerator.isCached else {
            overlay.model.prompt = ""
            overlay.model.previewImage = nil
            overlay.model.generationSeconds = nil
            overlay.model.phase = .needsModel
            overlay.show()
            return
        }

        currentSeed = UInt64.random(in: 1...UInt64(UInt32.max))
        lastResult = nil
        overlay.model.prompt = ""
        overlay.model.previewImage = nil
        overlay.model.generationSeconds = nil
        overlay.model.phase = .listening
        overlay.show()

        do {
            try recorder.start()
            isListening = true
            playStartSound?()
            startLevelMeter()
            startLiveTranscriptLoop(token: token)
        } catch {
            Log.info("speak-image: recorder start failed: \(error.localizedDescription)")
            overlay.model.phase = .error("Microphone unavailable: \(error.localizedDescription)")
        }
    }

    private func stopAndGenerate() {
        guard isListening else { return }
        isListening = false
        liveTranscriptTask?.cancel()
        liveTranscriptTask = nil
        stopLevelMeter()
        playStopSound?()

        let rawSegments = recorder.stopRaw()
        let samples16k = Recorder.resample(rawSegments)
        let token = sessionToken
        overlay.model.phase = .generating

        generationTask?.cancel()
        generationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let spokenPrompt: String
            if samples16k.count >= Int(Recorder.targetSampleRate * 0.25),
               let transcribed = try? await self.transcribeSamples?(samples16k),
               !transcribed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                spokenPrompt = Self.cleanSpokenPrompt(transcribed)
            } else {
                spokenPrompt = self.overlay.model.prompt
            }

            guard token == self.sessionToken else { return }
            let trimmed = spokenPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                self.overlay.model.phase = .error("Didn't catch a description. Press \(self.overlay.model.shortcutDisplay) to try again.")
                return
            }

            self.overlay.model.prompt = trimmed
            if Flux2PromptSanitizer.containsHumanReference(trimmed) {
                self.overlay.model.sanitizedNote = "Adjusted to strictly non-human architectural / object imagery."
            } else {
                self.overlay.model.sanitizedNote = nil
            }

            await self.renderPrompt(trimmed, seed: self.currentSeed, token: token, isRegenerate: false)
        }
    }

    @MainActor
    private func renderPrompt(_ spokenPrompt: String, seed: UInt64, token: UInt64, isRegenerate: Bool) async {
        guard token == sessionToken, !Task.isCancelled else { return }
        let fullPrompt = Flux2PromptSanitizer.promptForSpokenIdea(spokenPrompt)
        do {
            let result = try await generator.generate(
                prompt: fullPrompt,
                width: LocalImageGenerator.defaultWidth,
                height: LocalImageGenerator.defaultHeight,
                steps: LocalImageGenerator.defaultSteps,
                seed: seed,
                backgroundCover: false
            )
            guard token == sessionToken else { return }
            lastResult = result
            overlay.model.previewImage = result.nsImage
            overlay.model.palette = CoverColorPalette.loadOrExtract(forImageAt: result.outputURL)
                ?? CoverColorPalette.extract(fromPNGData: result.pngData)
            overlay.model.imageRevision &+= 1
            overlay.model.generationSeconds = result.generationSeconds
            overlay.model.isRegenerating = false
            overlay.model.phase = .ready
            copyToPasteboard(result.pngData, showFeedback: false)
        } catch {
            guard token == sessionToken else { return }
            overlay.model.isRegenerating = false
            if !isRegenerate {
                overlay.model.phase = .error(error.localizedDescription)
            }
        }
    }

    // MARK: - Live Transcript Preview & Audio Meter

    private func startLiveTranscriptLoop(token: UInt64) {
        liveTranscriptTask?.cancel()
        liveTranscriptTask = Task { @MainActor [weak self] in
            let startedAt = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.liveTranscriptIntervalSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled, token == self.sessionToken, self.isListening else { break }

                if Date().timeIntervalSince(startedAt) >= Self.maxListeningSeconds {
                    self.stopAndGenerate()
                    break
                }

                let snap = self.recorder.snapshotRaw()
                let samples16k = Recorder.resample(snap.segments)
                guard samples16k.count >= Int(Recorder.targetSampleRate * 0.4) else { continue }

                if let rawText = try? await self.transcribeSamples?(samples16k),
                   !Task.isCancelled, token == self.sessionToken, self.isListening
                {
                    let candidate = Self.cleanSpokenPrompt(rawText)
                    if !candidate.isEmpty {
                        self.overlay.model.prompt = candidate
                    }
                }
            }
        }
    }

    private func startLevelMeter() {
        stopLevelMeter()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                let level = self.recorder.level
                let shown = min(1.0, max(0.0, level * 2.2))
                if self.overlay.model.level.value != shown { self.overlay.model.level.value = shown }
            }
        }
    }

    private func stopLevelMeter() {
        levelTimer?.invalidate()
        levelTimer = nil
        if overlay.model.level.value != 0 { overlay.model.level.value = 0 }
    }

    private func cancelSessionInternal() {
        sessionToken &+= 1
        liveTranscriptTask?.cancel()
        liveTranscriptTask = nil
        let render = generationTask
        generationTask = nil
        if let render { Task.detached(priority: .userInitiated) { render.cancel() } }
        // Detach our observer without interrupting downloads shared with Settings.
        downloadTask?.cancel()
        downloadTask = nil
        stopLevelMeter()
        if isListening {
            isListening = false
            _ = recorder.stopRaw()
        }
    }

    // MARK: - Overlay Callbacks

    private func wireOverlayCallbacks() {
        overlay.model.onStopListening = { [weak self] in
            self?.stopAndGenerate()
        }
        overlay.model.onDismiss = { [weak self] in
            self?.dismissIfActive()
        }
        overlay.model.onSpeakAgain = { [weak self] in
            self?.startSession()
        }
        overlay.model.onCopyPNG = { [weak self] in
            guard let self, let data = self.lastResult?.pngData else { return }
            self.copyToPasteboard(data, showFeedback: true)
        }
        overlay.model.onSavePNG = { [weak self] in
            self?.savePNGToDesktop()
        }
        overlay.model.onRegenerate = { [weak self] in
            self?.regenerateCurrentPrompt()
        }
        overlay.model.onDownloadModel = { [weak self] in
            self?.startInOverlayDownload()
        }
        overlay.model.onCancelDownload = { [weak self] in
            self?.cancelInOverlayDownload()
        }
        overlay.model.onOpenModelsSettings = { [weak self] in
            self?.dismissIfActive()
            self?.openModelsSettings?()
        }
    }

    private func regenerateCurrentPrompt() {
        let prompt = overlay.model.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !overlay.model.isRegenerating else { return }
        overlay.model.isRegenerating = true
        overlay.model.copiedFeedback = false
        overlay.model.savedFeedback = false
        currentSeed = UInt64.random(in: 1...UInt64(UInt32.max))
        let token = sessionToken
        let seed = currentSeed

        generationTask?.cancel()
        generationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.renderPrompt(prompt, seed: seed, token: token, isRegenerate: true)
        }
    }

    private func copyToPasteboard(_ pngData: Data, showFeedback: Bool) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(pngData, forType: .png)
        if let image = NSImage(data: pngData), let tiff = image.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }
        if showFeedback {
            overlay.model.copiedFeedback = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.overlay.model.copiedFeedback = false
            }
        }
    }

    private func savePNGToDesktop() {
        guard let data = lastResult?.pngData else { return }
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let stamp = Int(Date().timeIntervalSince1970)
        let slug = overlay.model.prompt
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(4)
            .joined(separator: "-")
        let name = slug.isEmpty ? "yap-image-\(stamp).png" : "yap-\(slug)-\(stamp).png"
        let dest = desktop.appendingPathComponent(name)
        do {
            try data.write(to: dest, options: .atomic)
            overlay.model.savedFeedback = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                self?.overlay.model.savedFeedback = false
            }
        } catch {
            Log.info("speak-image: save PNG failed: \(error.localizedDescription)")
        }
    }

    private func startInOverlayDownload() {
        guard downloadTask == nil else { return }
        let token = sessionToken
        overlay.model.phase = .downloading(progress: 0.01)
        downloadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.sessionToken == token else { return }
            do {
                try await self.generator.downloadModel { fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionToken == token else { return }
                        if case .downloading = self.overlay.model.phase {
                            self.overlay.model.phase = .downloading(progress: fraction)
                        }
                    }
                }
                guard !Task.isCancelled, self.sessionToken == token else { return }
                self.downloadTask = nil
                self.startSession()
            } catch {
                guard !Task.isCancelled, self.sessionToken == token else { return }
                self.downloadTask = nil
                if case .cancelled = (error as? LocalImageGenerationError) {
                    self.overlay.model.phase = .needsModel
                } else {
                    self.overlay.model.phase = .error(error.localizedDescription)
                }
            }
        }
    }

    private func cancelInOverlayDownload() {
        sessionToken &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        Task { await generator.cancelDownload() }
        overlay.model.phase = .needsModel
    }

    static func cleanSpokenPrompt(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "generate an image of ", "generate a picture of ", "create an image of ",
            "draw an image of ", "draw ", "make an image of ", "image of ", "picture of ",
        ]
        let lower = text.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
