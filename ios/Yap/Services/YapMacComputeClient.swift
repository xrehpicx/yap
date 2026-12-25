import AVFoundation
import Foundation
import YapCore

/// What the speech service needs of Paired Mac Compute, without knowing how it is done.
struct YapPairedMacComputeHook {
    /// A paired Mac may take the next dictation. `false` for "This iPhone Only" and when no
    /// Mac is paired: the dictation then never leaves the on-device path, with no delay.
    var isWanted: @MainActor () -> Bool
    /// The user has started talking: find the Mac now, so nothing is spent on it later.
    var prewarm: @MainActor () -> Void
    /// The user is still talking: find it again, before what was found is too old to go by.
    var refreshRoutes: @MainActor () -> Void = {}
    /// The captured audio, 16 kHz mono, and how long all of the Macs get between them.
    /// Returns what became of offering it to a Mac, by that deadline at the latest.
    var run: @MainActor ([Float], TimeInterval) async -> YapComputeOffloadOutcome
    /// The dictation in progress was started from the Action Button or the Dynamic Island:
    /// it finishes inside an App Intent's few seconds, wherever Yap happens to be.
    var finishesInsideIntent: @MainActor () -> Bool = { false }
    /// Yap Keyboard waits for the text of the dictation in progress.
    var isForKeyboard: @MainActor () -> Bool = { false }
    /// "Fall back to this iPhone if offline", for a recording that is offered in one piece.
    var fallsBackToDevice: @MainActor () -> Bool = { true }

    // Thin-Client Streaming (Settings → Compute & Streaming)

    /// Opens a live stream to a paired Mac for a dictation, or for one utterance of Ambient
    /// Listening or a meeting. `nil` when nothing is to be streamed: the switch is off, no
    /// Mac that takes streams is ready and in reach, or the one that is was just busy.
    var openStream: @MainActor (YapComputeStreamMode) -> YapThinClientStreamHandle? = { _ in nil }
    /// The Mac a stream opened now would go to, by name. `nil` when none would be opened.
    /// Asking opens nothing.
    var streamTargetName: @MainActor () -> String? = { nil }
    /// A stream is over. With a failure, that Mac is left alone for a moment; without one,
    /// it is known to be there and free.
    var streamEnded: @MainActor (_ macID: UUID, _ failure: YapComputeFailure?) -> Void = { _, _ in }
    /// Ambient Listening is about to hand over an utterance: is what is known of the Macs
    /// still fresh enough to decide where it goes? Checks them again when it is not.
    var refreshReadiness: @MainActor () -> Void = {}
}

/// One live stream to one paired Mac, and what the speech service needs to know about it.
struct YapThinClientStreamHandle {
    let stream: YapThinClientStream
    let macID: UUID
    let macName: String
    /// "Skip Eager iPhone Model Load" applies: this iPhone's speech model is left unloaded
    /// while the stream is alive, and loaded the moment it is not.
    let skipsEagerLocalModelLoad: Bool
    /// "Fall back to this iPhone if offline". Off, a Mac that lets go does not hand the
    /// work to this iPhone silently: the one-shot offload decides, and says so.
    let fallsBackToDevice: Bool
    /// Over Wi-Fi or over Tailscale, as that Mac was last reached.
    let transport: @Sendable () -> YapComputeTransport?
}

/// Paired Mac Compute as the app uses it: checks what a Mac can do, and sends a finished
/// dictation's audio to the Macs the user chose, in order. Which Macs, and what happens
/// when none answers, is decided in YapCore (`YapComputeRouter`, `YapComputeOffloader`);
/// this adds the audio encoding, the memory of where each Mac was last found, and the log.
final class YapMacComputeClient: @unchecked Sendable {
    private let api: YapMacComputeAPI
    private let offloader: YapComputeOffloader
    private let titles: YapMeetingTitleOffloader

    /// Where each Mac answered last, or that it did not (`nil` endpoint), and when.
    private struct Known {
        var endpoint: YapSyncEndpoint?
        var at: Date
    }

    private let lock = NSLock()
    private var known: [UUID: Known] = [:]
    private var warmUp: Task<Void, Never>?

    /// A Mac found out of reach is not waited for again for this long. Short, so walking
    /// back into range is noticed by the next dictation.
    private static let unreachableLifetime: TimeInterval = 20
    /// The check made while the user talks may take this long: over cellular a Tailscale
    /// connection has to come up first. A Mac with a Bonjour name gets longer (`YapProximity`).
    private static let warmUpTimeout: TimeInterval = 2.5

    init(transport: YapSyncTransport = YapPhoneSyncE2EETransport.standard) {
        let api = YapMacComputeAPI(transport: transport)
        self.api = api
        self.offloader = YapComputeOffloader(api: api)
        self.titles = YapMeetingTitleOffloader(api: api)
    }

    // MARK: - Checking a Mac

    /// Finds the fastest address of `mac`, asks what it can do, and times the answer.
    func probeCapabilities(for mac: YapPairedMac) async -> YapMacComputeProbeResult {
        let result = await api.probe(mac)
        remember(mac.id, endpoint: result.endpoint)
        // How it was reached and how fast. Never the address.
        yapLog(.sync, "compute.probe", [
            "transport": result.transport?.rawValue,
            "reachable": result.isReachable,
            "ready": result.isReady,
            "why": result.failure?.logValue,
            "ms": result.latencyMs
        ])
        return result
    }

    /// Looks for the Macs of a route while the user is still talking. Returns at once.
    ///
    /// - Parameter isRefresh: where they are is known, and only to be confirmed. One that does
    ///   not answer this once is still taken to be there, until that is too old.
    func prewarm(_ macs: [YapPairedMac], isRefresh: Bool = false) {
        guard !macs.isEmpty else { return }
        let api = api
        lock.lock()
        warmUp?.cancel()
        warmUp = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for mac in macs {
                    group.addTask {
                        let candidates = mac.endpointCandidates()
                        let reached = await api.firstReachable(
                            candidates, timeout: YapProximity.budget(Self.warmUpTimeout, reaching: candidates))
                        guard !Task.isCancelled, let self else { return }
                        if isRefresh, reached == nil, self.knownRoutes().endpoints[mac.id] != nil { return }
                        self.remember(mac.id, endpoint: reached?.endpoint)
                    }
                }
            }
        }
        lock.unlock()
    }

    /// Forgets where a Mac was found: its address was edited, or it was unpaired.
    func forget(_ macID: UUID) {
        lock.lock()
        known[macID] = nil
        lock.unlock()
    }

    private func remember(_ macID: UUID, endpoint: YapSyncEndpoint?) {
        lock.lock()
        known[macID] = Known(endpoint: endpoint, at: Date())
        lock.unlock()
    }

    /// What is still worth trusting of where the Macs were found.
    private func knownRoutes(now: Date = Date()) -> (endpoints: [UUID: YapSyncEndpoint], unreachable: Set<UUID>) {
        lock.lock()
        defer { lock.unlock() }
        var endpoints: [UUID: YapSyncEndpoint] = [:]
        var unreachable = Set<UUID>()
        for (id, entry) in known {
            let age = now.timeIntervalSince(entry.at)
            if let endpoint = entry.endpoint {
                if age < YapComputeTiming.knownRouteLifetime { endpoints[id] = endpoint }
            } else if age < Self.unreachableLifetime {
                unreachable.insert(id)
            }
        }
        return (endpoints, unreachable)
    }

    // MARK: - Offloading a Dictation

    /// Sends a finished dictation's audio to a paired Mac to be transcribed and cleaned up.
    ///
    /// The outcome is `.runOnDevice` when this iPhone should do the work: straight away for "This
    /// iPhone Only" or with nothing paired, and otherwise once everything on the route has been
    /// asked and none took it (switched off, busy, out of reach, too slow), or `deadline` has
    /// passed. That is never an error to show. Writes one line to the diagnostic log:
    /// `compute.offload target=2 transport=wifi result=ok ms=412 audio_s=18.4`.
    ///
    /// - Parameter deadline: how long all of the Macs get between them, from now. When it
    ///   passes the request in flight is cancelled and this returns `.runOnDevice`.
    /// - Parameter gate: Privacy Lock as it is saved. Read again before anything is sent, and before
    ///   what comes back is used.
    func offload(
        samples16k: [Float],
        settings: YapSettings,
        preference: YapComputePreference,
        pairedMacs: [YapPairedMac],
        deadline: TimeInterval = YapComputeTiming.foregroundDeadline,
        gate: @escaping @Sendable () -> YapComputeLockGate
    ) async -> YapComputeOffloadReport {
        let route = YapComputeRouter.route(preference: preference, pairedMacs: pairedMacs)
        let audioSeconds = YapComputeAudio.seconds(sampleCount: samples16k.count)
        guard route.usesMac, !samples16k.isEmpty else {
            return YapComputeOffloadReport(outcome: .runOnDevice, audioSeconds: audioSeconds)
        }

        let routes = knownRoutes()
        let report = await offloader.run(
            route: route,
            audioSeconds: audioSeconds,
            settings: settings,
            knownEndpoints: routes.endpoints,
            unreachable: routes.unreachable,
            deadline: deadline,
            maySend: { gate().allows($0) },
            encode: { format in
                await Self.encodeOffMainActor(samples16k, as: format)
            }
        )

        // This iPhone had read it first, or it was thrown away: what the Macs were stopped at
        // says nothing about them.
        guard !Task.isCancelled else {
            yapLog(.sync, "compute.offload_called_off", ["ms": report.ms, "audio_s": audioSeconds])
            return report
        }
        for (macID, endpoint) in report.reachedEndpoints {
            remember(macID, endpoint: endpoint)
        }
        for attempt in report.attempts where attempt.failure == .unreachable {
            remember(attempt.macID, endpoint: nil)
        }
        // How many Macs, how it was reached, what came of it and how long it took. Never
        // an address, a name, or anything that was said.
        yapLog(.sync, "compute.offload", report.logFields)
        return report
    }

    // MARK: - Naming a Meeting

    /// Asks the Macs of a route, in order, for a title for a meeting. Returns what the first
    /// one to answer said, or `nil`: this iPhone then names it itself.
    ///
    /// - Parameters:
    ///   - transcript: `YapMeetingTitle.excerpt` of the meeting.
    ///   - maySend: asked right before the transcript goes out: never with Privacy Lock on.
    func meetingTitle(
        transcript: String,
        route: YapComputeRoute,
        maySend: @escaping @Sendable () async -> Bool
    ) async -> String? {
        guard route.usesMac else { return nil }
        let routes = knownRoutes()
        let report = await titles.run(
            route: route,
            transcript: transcript,
            knownEndpoints: routes.endpoints,
            unreachable: routes.unreachable,
            maySend: maySend
        )
        for (macID, endpoint) in report.reachedEndpoints {
            remember(macID, endpoint: endpoint)
        }
        for attempt in report.attempts where attempt.failure == .unreachable {
            // One that was only remembered as out of reach is not remembered for longer.
            if !routes.unreachable.contains(attempt.macID) { remember(attempt.macID, endpoint: nil) }
        }
        // Never the title, or anything it was made from.
        yapLog(.sync, "compute.meeting_title", [
            "transport": report.transport?.rawValue,
            "result": report.logResult,
            "ms": report.ms
        ])
        return report.title
    }

    // MARK: - Makima

    /// Has the first Mac or server of a route that answers write something, and says which it was. `nil` when none
    /// did: this iPhone then does it itself. The log hears how long it took, and never a word.
    ///
    /// - Parameter gate: Privacy Lock as it is saved. Read again before anything is sent, and before what comes
    ///   back is used.
    /// - Parameter onText: what is written so far, while it is being written. False when nobody wants the rest.
    func chat(
        _ messages: [[String: String]], maxTokens: Int, route: YapComputeRoute, gate: @escaping @Sendable () -> YapComputeLockGate,
        onText: @escaping @Sendable (String) async -> Bool = { _ in true }
    ) async -> (text: String, by: String)? {
        guard route.usesMac else { return nil }
        let routes = knownRoutes(), api = api, body = YapComputeChatRequest(messages: messages, maxTokens: maxTokens)
        let report = await YapComputeTextWalk(api: api).run(
            route: route, knownEndpoints: routes.endpoints, unreachable: routes.unreachable, deadline: YapComputeTiming.makimaDeadline,
            maySend: { route.macs.allSatisfy { gate().allows($0, for: .makima) } }
        ) { endpoint, token, timeout, connectTimeout in
            await api.chat(
                endpoint, token: token, request: body, timeout: timeout, connectTimeout: connectTimeout,
                maySend: { route.macs.allSatisfy { gate().allows($0, for: .makima) } }, onText: onText)
        }
        for (id, endpoint) in report.reachedEndpoints { remember(id, endpoint: endpoint) }
        for attempt in report.attempts where attempt.failure == .unreachable && !routes.unreachable.contains(attempt.macID) {
            remember(attempt.macID, endpoint: nil)
        }
        yapLog(.sync, "compute.makima", [
            "transport": report.transport?.rawValue, "result": report.answer == nil ? report.attempts.last?.failure.logValue ?? "skipped" : "ok",
            "ms": report.ms
        ])
        return report.answer.flatMap { answer in report.node.map { (answer.content, $0.macName) } }
    }

    // MARK: - Audio

    /// Packs the audio off the main actor. `YapComputeAudio.detached` cancels the packing
    /// when `YapComputeOffloader`'s deadline cancels the task that asked for it, and
    /// `m4a` checks for that between one second of audio and the next.
    static func encodeOffMainActor(_ samples: [Float], as format: YapOffloadWireFormat) async -> Data? {
        await YapComputeAudio.detached(priority: .userInitiated) {
            encode(samples, as: format)
        }
    }

    /// The audio as one of the formats a Mac reads. Raw PCM and WAV are only a copy; AAC is
    /// encoded. `nil` when the encoder is not to be had, and the caller sends PCM instead.
    static func encode(_ samples: [Float], as format: YapOffloadWireFormat) -> Data? {
        switch format {
        case .pcm16k: return YapComputeAudio.pcm16(samples)
        case .wav: return YapComputeAudio.wav(samples)
        case .m4a: return m4a(samples)
        }
    }

    /// 16 kHz mono AAC at 32 kbit/s, about 4 KB a second: two minutes of talking is under
    /// half a megabyte. The file it is written through is gone before this returns.
    ///
    /// The audio goes to the encoder a second at a time, and the task is asked between
    /// two of them whether it was cancelled. Handed over in one piece, the encoder could
    /// not be stopped: it would run on, and keep its file, after the deadline had passed
    /// and nobody wanted the result. `nil` when it was cancelled.
    static func m4a(_ samples: [Float]) -> Data? {
        let chunkFrames = YapComputeAudio.sampleRate
        guard !samples.isEmpty,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(YapComputeAudio.sampleRate),
                channels: 1,
                interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(min(samples.count, chunkFrames))
              ),
              let channel = buffer.floatChannelData?[0] else { return nil }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-offload-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Double(YapComputeAudio.sampleRate),
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000
        ]
        do {
            var wasCancelled = false
            // The file is only complete once the writer has let go of it.
            try autoreleasepool {
                let file = try AVAudioFile(
                    forWriting: url,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                var offset = 0
                while offset < samples.count {
                    guard !Task.isCancelled else {
                        wasCancelled = true
                        break
                    }
                    let count = min(chunkFrames, samples.count - offset)
                    samples.withUnsafeBufferPointer { source in
                        if let base = source.baseAddress {
                            channel.update(from: base + offset, count: count)
                        }
                    }
                    buffer.frameLength = AVAudioFrameCount(count)
                    try file.write(from: buffer)
                    offset += count
                }
                if #available(iOS 18.0, *) {
                    file.close()
                }
            }
            guard !wasCancelled else { return nil }
            let data = try Data(contentsOf: url)
            return data.isEmpty ? nil : data
        } catch {
            yapLog(.sync, "compute.encode_failed", ["code": YapDiagnosticLog.code(for: error)])
            return nil
        }
    }
}
