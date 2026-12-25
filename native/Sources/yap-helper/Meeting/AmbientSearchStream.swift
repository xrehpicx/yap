import AppKit
import AVFoundation
import Carbon.HIToolbox
import FluidAudio

enum AmbientSearchModel {
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FluidAudio/Models/parakeet-eou-streaming/parakeet-eou-streaming/160ms")

    static var installed: Bool {
        ModelNames.ParakeetEOU.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// Speech model downloads are invoked exclusively by the download button.
    static func install() async throws {
        let model = StreamingEouAsrManager(chunkSize: .ms160)
        try await model.loadModels(to: directory.deletingLastPathComponent().deletingLastPathComponent())
    }

    // Give the streaming encoder a quiet leading frame even when the first
    // approved block starts mid-onset. Never read or reuse pre-gate audio.
    static func prime(_ model: StreamingEouAsrManager) async {
        await model.injectSilence(Double(TwoStageSpeechGate.chunkSamples) / 16_000)
    }

    static func partial(_ pcm: [Float], model: StreamingEouAsrManager) async throws -> String {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)),
              let data = buffer.floatChannelData?[0] else { throw CancellationError() }
        buffer.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { data.update(from: $0.baseAddress!, count: pcm.count) }
        _ = try await model.process(audioBuffer: buffer)
        return await model.getPartialTranscript()
    }
}

/// Each stream gets a new search context. Only one task owns the decoder at
/// a time, including the reset after cancellation. No microphone or file sink.
final class AmbientSearchStream {
    struct Block: Sendable {
        let audio: [Float]
        let end: TimeInterval
    }

    struct Gate {
        var after: TimeInterval
        var last: TimeInterval?

        mutating func accepts(end: TimeInterval, now: TimeInterval, count: Int) -> Bool {
            guard count == TwoStageSpeechGate.chunkSamples, end.isFinite, (0..<0.75).contains(now - end),
                  end - Double(count) / 16000 >= after else { return false }
            if let last, !(0.12...0.45).contains(end - last) { return false }
            last = end
            return true
        }
    }

    private let model = StreamingEouAsrManager(chunkSize: .ms160)
    private let owner: MakimaSpeaker?
    private let webEngine: AmbientWebEngine?
    private let includeTopics: Bool
    private let localAnswers: Bool
    private let webAnswers: Bool
    private let allowed: () -> Bool
    private let savedIDs: () -> [String]
    private let status: (String) -> Void
    private let chip = AmbientSearchChip()
    private var gate = Gate(after: ProcessInfo.processInfo.systemUptime)
    private var input: AsyncStream<Block>.Continuation?
    private var worker: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var watchdog: Timer?
    private var generation = 0
    private var quiet = 0
    private var ready = false
    private var lastSpeech = 0.0
    private var proof: MakimaVoiceProof?
    private var dismissedUntil = 0.0
    private var lifetime: Double { chip.expanded ? 25 : 8 }
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(ownerID: String, localAnswers: Bool = false, webEngine: AmbientWebEngine? = nil,
         webAnswers: Bool = false, includeTopics: Bool = false, allowed: @escaping () -> Bool, savedIDs: @escaping () -> [String],
         status: @escaping (String) -> Void, open: @escaping (AmbientSearchHit.Bookmark) -> Void) {
        owner = ownerID.isEmpty ? nil : MakimaSpeaker(ownerID: ownerID)
        self.includeTopics = includeTopics
        self.webEngine = webEngine
        self.webAnswers = webAnswers && webEngine != nil
        self.localAnswers = localAnswers
        self.allowed = allowed
        self.savedIDs = savedIDs
        self.status = status
        chip.onDismiss = { [weak self] in
            guard let self else { return }
            self.dismissedUntil = self.now + 12
            self.chip.hide()
        }
        chip.onOpen = { [weak self] bookmark in
            guard let self else { return }
            guard self.canShow(bookmark) else { self.reset(); return }
            self.reset()
            open(bookmark)
        }
        chip.onSearch = { [weak self] query in
            guard let self, self.ready, self.allowed(), self.webEngine == query.engine,
                  self.chip.current?.prompt == query, self.chip.expanded,
                  self.owner == nil || self.proof?.allows(self.owner) == true,
                  self.now - self.lastSpeech < self.lifetime,
                  let url = query.webURL else { self?.reset(); return }
            self.reset()
            NSWorkspace.shared.open(url)
        }
        chip.canExpand = { [weak self] hit in
            guard let self, self.ready, self.allowed(), self.now - self.lastSpeech < self.lifetime,
                  self.owner == nil || self.proof?.allows(self.owner) == true else { return false }
            if hit.prompt?.automatic == true && !self.webAnswers { return false }
            return hit.bookmark.map(self.canShow) ?? true
        }
        guard AmbientSearchModel.installed else { status("Download the speech model to start."); return }
        status("Preparing the local speech model…")
        loading = Task { @MainActor [weak self, model] in
            do {
                try await model.loadModels(from: AmbientSearchModel.directory)
                guard let self, !Task.isCancelled else { return }
                self.gate.after = self.now
                self.ready = true
                self.status(self.webAnswers ? "Ready · Automatic web answers" : self.owner != nil ? "Ready · Voice ID required" :
                    (self.webEngine == nil ? "Ready · On-device search" : "Ready · Web suggestions"))
            } catch {
                if !Task.isCancelled { self?.status("Model unavailable. Download it again to retry.") }
            }
        }
    }

    static func screenAllowed(excluded: [String]) -> Bool {
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              MakimaFocus.allowed(session: CGSessionCopyCurrentDictionary() as? [String: Any],
                                trusted: true, secureInput: IsSecureEventInputEnabled()),
              let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return MakimaFocus.eligible(bundle: app, excluded: excluded)
    }

    private func canShow(_ target: AmbientSearchHit.Bookmark) -> Bool {
        owner != nil && allowed() && proof?.allows(owner) == true && target.valid()
    }

    func stop() {
        ready = false
        loading?.cancel()
        reset()
    }

    func reset() {
        generation &+= 1
        gate = Gate(after: now)
        input?.finish()
        input = nil
        worker?.cancel()
        watchdog?.invalidate()
        watchdog = nil
        proof = nil
        quiet = 0
        chip.hide()
    }

    func ingest(_ samples: [Float], speech: Bool, blocked: Bool, captured: Double) {
        guard ready else { return }
        guard !blocked else { reset(); return }
        // A quiet HAL may deliver nothing for minutes. Begin a fresh stream
        // without throwing away the onset. Keep the last privacy cutoff.
        if input == nil, let end = gate.last, captured - end > 0.45 { gate.last = nil }
        guard gate.accepts(end: captured, now: now, count: samples.count) else {
            if input != nil || chip.current != nil { reset() }
            return
        }
        guard input != nil || speech else { return }
        guard allowed() else { reset(); return }
        if speech {
            lastSpeech = now
            quiet = 0
        } else {
            quiet += 1
        }
        if input == nil { start() }
        // Feed just enough trailing silence for the last words. The watchdog
        // also runs when the hardware closes its quiet gate and sends no ticks.
        if quiet <= 3 {
            if case .dropped = input?.yield(Block(audio: samples, end: captured)) { reset() }
        } else if quiet == 4 {
            input?.finish()
            input = nil
        }
    }

    private func check() {
        if !allowed() || now - lastSpeech >= lifetime ||
            (proof != nil && proof?.allows(owner) != true) ||
            (chip.current?.bookmark.map { !$0.valid() } ?? false) {
            reset()
        } else if input != nil, let end = gate.last, now - end > 1 {
            input?.finish()
            input = nil
        }
    }

    private func start() {
        generation &+= 1
        let ticket = generation
        let previous = worker
        previous?.cancel()
        proof = nil
        if chip.current?.bookmark != nil || owner != nil { chip.hide() }
        let (stream, continuation) = AsyncStream<Block>.makeStream(bufferingPolicy: .bufferingOldest(6))
        input = continuation
        if watchdog == nil {
            let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in self?.check() }
            RunLoop.main.add(timer, forMode: .common)
            watchdog = timer
        }
        let ids = owner == nil ? [] : savedIDs()
        worker = Task.detached(priority: .utility) { [weak self, model, owner, webEngine, localAnswers, webAnswers, includeTopics] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                try await Self.run(stream, model: model, owner: owner, ids: ids,
                                   webEngine: webEngine, localAnswers: localAnswers, webAnswers: webAnswers, includeTopics: includeTopics) { [weak self] hit, proof, end in
                    guard let self, ticket == self.generation, !Task.isCancelled else { return }
                    guard self.allowed(), self.now - end < 1.5 else { self.reset(); return }
                    self.proof = proof
                    if let bookmark = hit?.bookmark, !self.canShow(bookmark) { self.reset(); return }
                    if self.now >= self.dismissedUntil { self.chip.update(hit) }
                }
            } catch {
                await MainActor.run { [weak self] in
                    if let self, self.generation == ticket { self.reset() }
                }
            }
            await model.reset()
        }
    }

    static func run(_ stream: AsyncStream<Block>, model: StreamingEouAsrManager, owner: MakimaSpeaker?, ids: [String],
                    webEngine: AmbientWebEngine? = nil, localAnswers: Bool = false, webAnswers: Bool = false,
                    includeTopics: Bool = false, verify: (MakimaSpeaker, [Float]) async -> MakimaSpeakerResult = { owner, pcm in
                        await MakimaSpeakerVerifier.shared.verify(owner, pcm: pcm)
                    },
                    publish: @MainActor (AmbientSearchHit?, MakimaVoiceProof?, Double) -> Void) async throws {
        var search: AmbientLiveSearch?
        var window: [Block] = []
        var proof: MakimaVoiceProof?
        var count = 0
        for await block in stream {
            try Task.checkCancellation()
            window.append(block)
            // Saved matches require fresh, non-overlapping owner checks before
            // any samples in the window go to recognition. Never pad a short tail.
            if let owner {
                guard window.count >= 5 else { continue }
                guard case let .verified(receipt) = await verify(owner, window.flatMap(\.audio)),
                      proof == nil || proof?.revision == receipt.revision else { throw CancellationError() }
                proof = receipt
            }
            try Task.checkCancellation()
            if search == nil {
                guard owner == nil || proof?.allows(owner) == true else { throw CancellationError() }
                // Tune onset recovery for short questions only. Longer topic
                // streams retain their original framing and latency.
                if !includeTopics { await AmbientSearchModel.prime(model) }
                try Task.checkCancellation()
                let saved = owner == nil ? [] : AmbientLiveSearch.saved(ids)
                search = AmbientLiveSearch(passages: AmbientLiveSearch.reference + saved, webEngine: webEngine, localAnswers: localAnswers, webAnswers: webAnswers, includeTopics: includeTopics)
            }
            var hit: AmbientSearchHit?
            for frame in window {
                try Task.checkCancellation()
                let partial = try await AmbientSearchModel.partial(frame.audio, model: model)
                hit = search?.feed(partial, at: frame.end)
                count += 1
            }
            window.removeAll(keepingCapacity: true)
            try Task.checkCancellation()
            await publish(hit, proof, block.end)
            if count >= 120 {
                await model.reset()
                search = nil
                count = 0
            }
        }
    }
}
