import Foundation

// This iPhone as a thin client, put together: the plan made before the microphone starts,
// and one stream to a paired Mac from its first piece of audio to its text, or to the
// moment the Mac lets go and this iPhone takes over.
//
// `YapThinClientOffloadPolicy` and `YapAudioStreamChunker` (YapRemoteMacModels.swift,
// YapRemoteMacAPI.swift) decide and cut. What is here joins them to the two switches in
// Settings → Compute & Streaming and runs a stream against whatever carries it, so all of
// it is unit tested with a transport that answers `503 busy` or nothing at all.

// MARK: - The Plan

/// What a dictation, or Ambient Listening, does about a paired Mac before any audio exists.
public struct YapThinClientPlan: Equatable, Sendable {
    public var decision: YapThinClientOffloadDecision
    /// Pieces of audio go to this Mac while the user talks. `nil`: no stream. Either
    /// "Thin-Client Streaming" is off, or no Mac that takes streams is ready.
    public var streamingMacID: UUID?
    /// Leave this iPhone's Core ML speech model unloaded for now. Only ever with
    /// `streamingMacID`: a Mac is in reach, ready and takes streams, and "Skip Eager iPhone
    /// Model Load" is on. The model is still loaded the moment that Mac lets go.
    public var skipsEagerLocalModelLoad: Bool

    public init(
        decision: YapThinClientOffloadDecision,
        streamingMacID: UUID? = nil,
        skipsEagerLocalModelLoad: Bool = false
    ) {
        self.decision = decision
        self.streamingMacID = streamingMacID
        self.skipsEagerLocalModelLoad = skipsEagerLocalModelLoad && streamingMacID != nil
    }

    public var streams: Bool {
        streamingMacID != nil
    }

    /// Nothing is streamed and nothing is skipped: this iPhone goes on as it always has.
    public static func onDevice(_ reason: YapThinClientOffloadDecision.Reason) -> YapThinClientPlan {
        YapThinClientPlan(decision: .onDevice(reason))
    }

    /// - Parameters:
    ///   - preference: Settings → Compute & Streaming. `thinClientStreamingEnabled` is what
    ///     allows a stream at all; `skipEagerLocalModelLoad` what allows the model to wait.
    ///   - pairedMacs: with their tokens filled in.
    ///   - readiness: what the last check of each Mac found (`readiness(probes:macs:)`).
    public static func make(
        preference: YapComputePreference,
        pairedMacs: [YapPairedMac],
        readiness: [UUID: YapThinClientMacReadiness],
        now: Date = Date(),
        lifetime: TimeInterval = YapComputeTiming.knownRouteLifetime
    ) -> YapThinClientPlan {
        let decision = YapThinClientOffloadPolicy.decide(
            preference: preference,
            pairedMacs: pairedMacs,
            readiness: readiness,
            now: now,
            lifetime: lifetime
        )
        guard preference.allowsThinClientStreaming, case .streamToMac(let macID) = decision.execution else {
            return YapThinClientPlan(decision: decision)
        }
        return YapThinClientPlan(
            decision: decision,
            streamingMacID: macID,
            skipsEagerLocalModelLoad: preference.skipsEagerLocalModelLoad
        )
    }

    /// What the Compute screen's checks say about each Mac, as the policy reads it. A Mac
    /// takes streams when its latest answer says so; one that did not answer this time is
    /// not counted on, whatever it said before.
    public static func readiness(
        probes: [UUID: YapMacComputeProbeResult],
        macs: [YapPairedMac]
    ) -> [UUID: YapThinClientMacReadiness] {
        var all: [UUID: YapThinClientMacReadiness] = [:]
        for mac in macs {
            guard let probe = probes[mac.id] else { continue }
            all[mac.id] = YapThinClientMacReadiness(
                probe: probe,
                supportsStreaming: probe.capabilities?.supportsStreaming ?? false
            )
        }
        return all
    }
}

/// After a Mac let go of a stream it is left alone for a little while: Ambient Listening
/// hands over an utterance every few seconds, and a Mac that is busy dictating would be
/// asked, and refuse, for each of them.
public struct YapThinClientBackoff: Equatable, Sendable {
    /// How long a Mac is not offered a stream after it failed one.
    public static let pause: TimeInterval = 20
    /// A Mac that says it is busy is dictating itself: that is over sooner.
    public static let busyPause: TimeInterval = 8

    private var until: [UUID: Date] = [:]

    public init() {}

    public mutating func noteFailure(_ failure: YapComputeFailure, macID: UUID, now: Date = Date()) {
        until[macID] = now.addingTimeInterval(failure == .busy ? Self.busyPause : Self.pause)
    }

    public mutating func noteSuccess(macID: UUID) {
        until[macID] = nil
    }

    public func allows(macID: UUID, now: Date = Date()) -> Bool {
        guard let end = until[macID] else { return true }
        return now >= end
    }
}

// MARK: - One Stream

/// One dictation, or one utterance of Ambient Listening, on its way to a paired Mac.
///
/// Audio is fed in as it is captured. Pieces go to the Mac one at a time, in order, and the
/// words it has so far come back with each. `finish()` sends what is left and asks for the
/// text.
///
/// Where the text is depends on what is streamed. A dictation gathers on the Mac, and its
/// text is what `finish` answers. An Ambient or meeting piece is read as it arrives and
/// answered with its own words, and `finish` then answers with none (macOS 0.1.85:
/// `rawText: ""`). So those words are kept here as they come in, piece by piece, and are
/// the stream's text when `finish` has none of its own.
///
/// The first thing that goes wrong ends it, whatever it is: `503 busy` because the Mac's
/// owner started dictating there, a timeout, the network going away, an answer that cannot
/// be read. The Mac is told to drop what it holds, no further piece is sent, and
/// `fallbackSamples` is everything that was fed in, from the first sample: this iPhone's
/// own recognizer reads the whole thing and nothing has to be said again.
public actor YapThinClientStream {
    /// How the three requests are carried. `YapRemoteMacAPI` in the app, a fake in tests.
    public struct Transport: Sendable {
        public var sendChunk: @Sendable (YapComputeStreamChunkRequest) async throws -> YapComputeStreamChunkResponse
        public var finish: @Sendable (YapComputeStreamFinishRequest) async throws -> YapComputeStreamFinishResponse
        public var cancel: @Sendable (_ sessionId: String) async -> Void

        public init(
            sendChunk: @escaping @Sendable (YapComputeStreamChunkRequest) async throws -> YapComputeStreamChunkResponse,
            finish: @escaping @Sendable (YapComputeStreamFinishRequest) async throws -> YapComputeStreamFinishResponse,
            cancel: @escaping @Sendable (_ sessionId: String) async -> Void
        ) {
            self.sendChunk = sendChunk
            self.finish = finish
            self.cancel = cancel
        }
    }

    public enum State: Equatable, Sendable {
        case streaming
        /// The Mac has the last piece and is writing its answer.
        case finishing
        case finished
        /// The Mac let go. This iPhone reads `fallbackSamples`.
        case failed(YapComputeFailure)
        /// The user threw the dictation away.
        case cancelled

        public var isOver: Bool {
            switch self {
            case .streaming, .finishing: return false
            case .finished, .failed, .cancelled: return true
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// The Mac's answer. For Ambient or a meeting `rawText` is what the pieces said, put
        /// together, when `finish` itself carried no text.
        case text(YapComputeStreamFinishResponse)
        /// Read it here: the audio, all of it, and why the Mac did not.
        case fallBack(samples: [Float], failure: YapComputeFailure)
        case cancelled
    }

    /// Where the time between Stop and the Mac's answer went. Counts and milliseconds.
    public struct FinishReport: Equatable, Sendable {
        /// Pieces that had not gone out when the user stopped, and how much audio that was.
        public var queuedPieces = 0
        public var queuedSeconds: Double = 0
        /// The requests they went out in.
        public var sentPieces = 0
        /// Until the Mac had all of the audio, and the last request of it alone.
        public var drainMs = 0
        public var lastPieceMs = 0
        /// From asking for the text to having it.
        public var finishMs: Int?
        public var connectMs: Int?
        public var uploadMs: Int?
        /// The Mac's own account.
        public var mac: YapComputeTimings?

        public init() {}

        /// What of `finishMs` was not the Mac working: the way there and back.
        public var returnMs: Int? {
            guard let finishMs, let total = mac?.total else { return nil }
            return max(0, finishMs - total)
        }

        public var logFields: KeyValuePairs<String, Any?> {
            [
                "queued": queuedPieces, "queued_s": (queuedSeconds * 10).rounded() / 10, "sent": sentPieces,
                "drain_ms": drainMs, "last_piece_ms": lastPieceMs, "finish_ms": finishMs, "connect_ms": connectMs,
                "upload_ms": uploadMs, "mac_wait_ms": mac?.wait, "mac_asr_ms": mac?.asr,
                "mac_neural_ms": mac?.neural, "mac_polish_ms": mac?.polish, "mac_total_ms": mac?.total,
                "return_ms": returnMs
            ]
        }
    }

    public nonisolated let sessionId: String
    public nonisolated let mode: YapComputeStreamMode
    public nonisolated let macID: UUID

    private let transport: Transport
    /// The most of a dictation the Mac holds, in samples. A longer one is not streamed.
    private let maxSamples: Int
    /// Filled in as a stopped dictation goes over.
    public private(set) var finishReport = FinishReport()
    private var chunker: YapAudioStreamChunker
    private var waiting: [YapComputeStreamChunkRequest] = []
    private var sender: Task<Void, Never>?
    private var finisher: Task<YapComputeStreamFinishResponse, Error>?
    /// Telling the Mac to drop the stream. Nothing waits for it but a test.
    private(set) var farewell: Task<Void, Never>?
    public private(set) var state: State = .streaming
    /// The words the Mac has so far.
    public private(set) var liveText = ""
    /// What each piece of an Ambient or meeting stream said, by its number. Only from an answer
    /// that names the piece it was sent for: see `everyPieceAnswered`.
    private var pieceTexts: [Int: String] = [:]
    /// Pieces the Mac took.
    public private(set) var acceptedChunkCount = 0
    /// Every Ambient or meeting piece so far was answered as itself (`answer.seq` is the piece that
    /// was sent) and with a `text`, which is `""` when nobody spoke in it. Otherwise what was in
    /// some piece is not known, unless `finish` says it.
    private var everyPieceAnswered = true

    /// - Parameter maxDictationSeconds: what the Mac says it holds of one dictation
    ///   (`YapMacComputeCapabilities.streamDictationLimit`).
    public init(
        macID: UUID,
        mode: YapComputeStreamMode = .dictation,
        sessionId: String = UUID().uuidString,
        configuration: YapAudioStreamChunker.Configuration? = nil,
        maxDictationSeconds: TimeInterval = YapComputeTiming.oldestStreamLimit,
        transport: Transport
    ) {
        let rate = (configuration ?? .standard(for: mode)).sampleRate
        self.maxSamples = mode.gathers ? Int(max(0, maxDictationSeconds) * Double(rate)) : .max
        self.macID = macID
        self.mode = mode
        self.sessionId = sessionId
        self.transport = transport
        self.chunker = YapAudioStreamChunker(sessionId: sessionId, mode: mode, configuration: configuration)
    }

    // MARK: What This iPhone Keeps

    /// Everything that was fed in, for this iPhone's own recognizer.
    public var fallbackSamples: [Float] {
        chunker.fallbackSamples
    }

    /// `fallbackSamples` starts at the first sample that was captured.
    public var isFallbackComplete: Bool {
        chunker.isFallbackComplete
    }

    public var capturedSeconds: Double {
        chunker.capturedSeconds
    }

    /// Any audio reached the Mac: it is not started over on another one.
    public var hasStreamed: Bool {
        acceptedChunkCount > 0
    }

    public var failure: YapComputeFailure? {
        if case .failed(let failure) = state { return failure }
        return nil
    }

    /// Everything the Mac read of an Ambient or meeting stream so far: what each piece said,
    /// in the order the audio was captured, a space between pieces. Empty for a dictation,
    /// whose pieces are answered with a preview and not with their words.
    public var pieceTranscript: String {
        pieceTexts.keys.sorted().compactMap { pieceTexts[$0] }.joined(separator: " ")
    }

    // MARK: Feeding Audio In

    /// Takes the next audio off the microphone. It is always kept for this iPhone; while
    /// the stream is alive the pieces it completes are queued for the Mac as well.
    ///
    /// Returns at once: sending happens behind it, one piece at a time.
    public func append(_ samples: [Float], isSpeech: Bool = true) {
        let chunks = chunker.append(samples, isSpeech: isSpeech)
        guard state == .streaming, !chunks.isEmpty else { return }
        // The Mac would refuse what does not fit, and could not finish without it.
        guard chunker.totalSampleCount <= maxSamples else { return fail(.tooLong) }
        waiting.append(contentsOf: chunks)
        startSending()
    }

    /// Waits until every piece queued so far has been answered, or the stream has failed.
    public func drain() async {
        while let sender {
            await sender.value
        }
    }

    private func startSending() {
        guard sender == nil else { return }
        sender = Task { [weak self] in
            await self?.sendWaiting()
        }
    }

    private func sendWaiting() async {
        while state == .streaming || state == .finishing, !waiting.isEmpty {
            let chunk = waiting.removeFirst()
            let startedAt = ContinuousClock.now
            do {
                let answer = try await transport.sendChunk(chunk)
                finishReport.lastPieceMs = Self.milliseconds(since: startedAt)
                // Cancelled or failed while this piece was on its way: its answer is not wanted.
                guard state == .streaming || state == .finishing else { break }
                // Another stream's words are not this one's.
                guard answer.sessionId == sessionId else { throw YapComputeFailure.badResponse }
                acceptedChunkCount += 1
                // Nor are another piece's words this one's: they are not kept or shown.
                let isItsOwn = answer.seq == chunk.seq
                if !mode.gathers, !isItsOwn || answer.text == nil { everyPieceAnswered = false }
                if isItsOwn { note(answer) }
            } catch {
                fail(YapMacComputeAPI.failure(for: error))
                break
            }
        }
        sender = nil
    }

    /// Keeps what the Mac said about the piece it was sent.
    private func note(_ answer: YapComputeStreamChunkResponse) {
        guard !mode.gathers else {
            // A dictation: the take so far, read again. The newest reading stands.
            let words = answer.liveText
            if !words.isEmpty {
                liveText = words
            }
            return
        }
        // Ambient or a meeting: `text` is this piece's words and nobody else's. Empty is a
        // piece nobody spoke in.
        let said = (answer.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty else { return }
        pieceTexts[answer.seq] = said
        liveText = pieceTranscript
    }

    /// The answer to hand over. A `finish` that carries text has the last word. One that
    /// carries none, for Ambient or a meeting, is the Mac having said it all already: the
    /// text is what the pieces said. A dictation is never put together from its previews.
    private func settled(_ answer: YapComputeStreamFinishResponse) -> YapComputeStreamFinishResponse {
        guard !mode.gathers,
              answer.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return answer }
        let heard = pieceTranscript
        guard !heard.isEmpty else { return answer }
        var settled = answer
        settled.rawText = heard
        return settled
    }

    /// The Mac let go. It is told to drop what it has, and nothing more is sent.
    private func fail(_ failure: YapComputeFailure) {
        guard !state.isOver else { return }
        state = .failed(failure)
        letGo()
    }

    /// Ends whatever is on its way and tells the Mac, without waiting for either: this iPhone
    /// may have to read the audio itself, and starts now.
    private func letGo() {
        waiting.removeAll()
        sender?.cancel()
        finisher?.cancel()
        let (transport, sessionId) = (transport, sessionId)
        farewell = Task.detached(priority: .utility) { await transport.cancel(sessionId) }
    }

    // MARK: Ending It

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((start.duration(to: .now) / .milliseconds(1)).rounded())
    }

    /// The user stopped. What has not gone out yet is sent, and the Mac is asked for its text.
    ///
    /// Of a dictation that goes in as few requests as it fits in, and the Mac is told not to look
    /// at it before it has all of it: nobody is watching the words come in any more.
    ///
    /// Whatever goes wrong on the way, the answer is `.fallBack` with all of the audio.
    ///
    /// - Parameters:
    ///   - rest: the end of the recording, which was not fed in yet.
    ///   - deadline: how long the caller waits, from now. The Mac is told what is left of it by
    ///     the time it has everything.
    public func finish(
        appending rest: [Float] = [], applyPolish: Bool = true, language: String? = nil,
        within deadline: TimeInterval? = nil
    ) async -> Outcome {
        let startedAt = ContinuousClock.now
        let restPieces = chunker.append(rest)
        switch state {
        case .cancelled:
            return .cancelled
        case .failed(let failure):
            return .fallBack(samples: chunker.fallbackSamples, failure: failure)
        case .finished, .finishing:
            return .fallBack(samples: chunker.fallbackSamples, failure: .badResponse)
        case .streaming:
            break
        }
        state = .finishing
        let left = waiting + restPieces + [chunker.finish()].compactMap { $0 }
        guard chunker.totalSampleCount <= maxSamples else {
            fail(.tooLong)
            return .fallBack(samples: chunker.fallbackSamples, failure: .tooLong)
        }
        waiting = mode.gathers ? YapAudioStreamChunker.merged(left) : left
        finishReport.queuedPieces = left.count
        finishReport.queuedSeconds = left.reduce(0) {
            $0 + Double($1.audioBase64.utf8.count) * 3 / 8 / Double(max(1, $1.sampleRate))
        }
        finishReport.sentPieces = waiting.count
        if !waiting.isEmpty { startSending() }
        await drain()
        finishReport.drainMs = Self.milliseconds(since: startedAt)
        if case .failed(let failure) = state {
            return .fallBack(samples: chunker.fallbackSamples, failure: failure)
        }
        guard state == .finishing else { return .cancelled }
        // A Mac that heard nothing has nothing to write.
        guard acceptedChunkCount > 0 else {
            fail(.badResponse)
            return .fallBack(samples: chunker.fallbackSamples, failure: .badResponse)
        }
        do {
            let budgetMs = deadline.map { max(1, Int($0 * 1000) - Self.milliseconds(since: startedAt)) }
            let request = YapComputeStreamFinishRequest(
                sessionId: sessionId, mode: mode, applyPolish: applyPolish, language: language, budgetMs: budgetMs)
            let askedAt = ContinuousClock.now
            let timer = YapExchangeTimer()
            let finisher = Task { [transport] in
                try await YapExchangeTimer.$current.withValue(timer) { try await transport.finish(request) }
            }
            self.finisher = finisher
            let answer = try await withTaskCancellationHandler {
                try await finisher.value
            } onCancel: {
                finisher.cancel()
            }
            finishReport.finishMs = Self.milliseconds(since: askedAt)
            finishReport.connectMs = timer.connectMs
            finishReport.uploadMs = timer.uploadMs
            finishReport.mac = answer.timingsMs
            guard state == .finishing else { return .cancelled }
            guard answer.sessionId.isEmpty || answer.sessionId == sessionId else { throw YapComputeFailure.badResponse }
            // A piece whose words are missing or under another number, and nothing in `finish` to
            // make up for it: that is not "heard nothing", and the other pieces are not the whole.
            guard everyPieceAnswered || answer.finalText.contains(where: { !$0.isWhitespace }) else {
                throw YapComputeFailure.badResponse
            }
            state = .finished
            return .text(settled(answer))
        } catch {
            // Ended from this side while the Mac was writing: that is why, not the error it caused.
            if state == .cancelled { return .cancelled }
            if case .failed(let why) = state { return .fallBack(samples: chunker.fallbackSamples, failure: why) }
            let failure = YapMacComputeAPI.failure(for: error)
            fail(failure)
            return .fallBack(samples: chunker.fallbackSamples, failure: failure)
        }
    }

    /// The dictation was thrown away, or the session it belonged to ended: the Mac drops
    /// what it holds. Nothing is read anywhere.
    public func cancel() async {
        guard !state.isOver else { return }
        state = .cancelled
        letGo()
    }

    /// Gives up on the Mac from this side, for a reason of this iPhone's own (it took too
    /// long). The same as the Mac failing: it is cancelled there, and the audio is here. Returns
    /// at once, however long the Mac takes to hear of it.
    public func abandon(_ failure: YapComputeFailure = .timeout) async -> [Float] {
        fail(failure)
        return chunker.fallbackSamples
    }
}

/// What came of offering one utterance of Ambient Listening or a meeting to a paired Mac.
public enum YapMacHearing: Equatable, Sendable {
    /// The Mac's words, trimmed. Never empty.
    case words(String)
    /// The Mac answered for every piece it was sent, and there was not a word in any answer.
    case nothing
    /// The Mac did not read it: none was in reach, or it was busy, too slow or gone.
    case unread

    /// Whether this iPhone reads the utterance itself.
    ///
    /// Always when the Mac did not read it. When the Mac found nothing, a second read is a
    /// check on that, since the voice detector heard something. The one case that skips it is
    /// an Ambient clip of traffic with nobody in it (`YapSoundReading.isTrafficAlone`): two
    /// models agree by then, and the second read only costs battery. A meeting always gets it.
    public func needsLocalRead(isMeeting: Bool, sounds: YapSoundReading) -> Bool {
        switch self {
        case .words: return false
        case .unread: return true
        case .nothing: return isMeeting || !sounds.isTrafficAlone
        }
    }
}

public extension YapThinClientStream.Outcome {
    /// What the Mac made of the utterance, with "it heard nothing" and "it did not read it"
    /// told apart.
    var hearing: YapMacHearing {
        guard case .text = self else { return .unread }
        return heardByMac.map(YapMacHearing.words) ?? .nothing
    }

    /// The Mac's words for an utterance of Ambient Listening or a meeting, trimmed.
    ///
    /// `nil` means this iPhone reads the audio itself, for one of two reasons. The Mac let
    /// go (`.fallBack`: `503 busy`, a timeout, the network, an answer that cannot be read)
    /// or the stream was cancelled. Or the Mac answered and there is not a word in it,
    /// neither in `finish` nor in any piece: that is not taken on trust for audio the voice
    /// detector heard speech in, with the one exception `YapMacHearing.needsLocalRead` makes.
    var heardByMac: String? {
        guard case .text(let answer) = self else { return nil }
        let words = answer.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? nil : words
    }
}

public extension YapThinClientStream.Transport {
    /// The stream's three requests against `mac`, over `api`. `finishTimeout` is for a `finish`
    /// that does not say how long it may take. `maySend` is asked before every piece and after
    /// every answer: Privacy Lock coming on ends the stream there, and this iPhone reads the rest.
    static func remoteMac(
        _ mac: YapPairedMac,
        api: YapRemoteMacAPI,
        finishTimeout: TimeInterval = YapComputeTiming.computeBudget,
        maySend: @escaping @Sendable () -> Bool = { true }
    ) -> YapThinClientStream.Transport {
        @Sendable func whileAllowed<Answer>(_ ask: () async throws -> Answer) async throws -> Answer {
            guard maySend() else { throw YapComputeFailure.privacyLocked }
            let answer = try await ask()
            guard maySend() else { throw YapComputeFailure.privacyLocked }
            return answer
        }
        return YapThinClientStream.Transport(
            sendChunk: { chunk in try await whileAllowed { try await api.sendStreamChunk(chunk, to: mac) } },
            finish: { request in
                try await whileAllowed {
                    try await api.finishStream(
                        request, on: mac, timeout: request.budgetMs.map { TimeInterval($0) / 1000 } ?? finishTimeout)
                }
            },
            cancel: { await api.cancelStream(sessionId: $0, on: mac) }
        )
    }
}
