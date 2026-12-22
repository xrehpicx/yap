import Foundation

// `POST /v1/compute/open-loops/resolve`: an iPhone says what its owner has just dictated or sent,
// and the commitments this Mac is keeping that those settle are marked done. The rule is the one
// `OpenLoopCompletionDetector` has for what is said near this Mac: a topic in common, words that
// say it is done, and the local LLM agreeing. A loop closed here is a suggestion like any other,
// and can be reopened on this Mac.

// MARK: - Wire types

struct PhoneSyncOpenLoopRequest: Decodable, Equatable, Sendable {
    struct Message: Decodable, Equatable, Sendable {
        /// SHA-256 of the message, in hex: how the reply refers to it.
        var hash: String
        /// The message, or what it came down to. Without one there is nothing to match, and the
        /// message is only counted.
        var summary: String?
        var sentAt: Double
        /// `dictation` or `keyboard`.
        var source: String?
    }

    var requestId: String?
    var messages: [Message]
}

struct PhoneSyncClosedLoop: Codable, Equatable, Sendable {
    var loopId: String
    var confidence: Double
    /// The message that settled it, and when that was sent.
    var evidenceHash: String
    var evidenceAt: Double
}

struct PhoneSyncOpenLoopResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var closed: [PhoneSyncClosedLoop]
    /// How many messages were compared with this Mac's open loops.
    var checked: Int
    var macName: String
    var elapsedMs: Int
}

// MARK: - The app's side

/// A message fit to be matched.
struct PhoneSyncLoopEvidence: Equatable, Sendable {
    var hash: String
    var text: String
    var sentAt: Date

    /// Names the message where a loop remembers the conversation that settled it. The same
    /// message has the same name, so a loop reopened here is not closed by it again.
    var sessionId: String { "iphone-\(hash.prefix(32))" }
}

struct PhoneSyncLoopMatch: Equatable, Sendable {
    var loopId: String
    var evidenceHash: String
    var confidence: Double
}

struct PhoneSyncOpenLoopHost: Sendable {
    typealias Matcher = @Sendable ([PhoneSyncLoopEvidence], [AmbientOpenLoop]) async throws -> [PhoneSyncLoopMatch]

    var state: PhoneSyncParityState.Provider = { PhoneSyncParityState() }
    var openLoops: @Sendable () async -> [AmbientOpenLoop] = { [] }
    var match: Matcher = { _, _ in [] }
    /// Marks a loop done. False when it was done, reopened or gone already.
    var close: @Sendable (PhoneSyncLoopMatch, PhoneSyncLoopEvidence) async -> Bool = { _, _ in false }
    /// Some loops were closed, so whatever shows them should look again.
    var closedSome: @Sendable () async -> Void = {}
    var now: @Sendable () -> Date = { Date() }

    static func live(
        state: @escaping PhoneSyncParityState.Provider, llmEnabled: @escaping @Sendable () async -> Bool,
        url: URL = AmbientOpenLoopStore.defaultURL,
        confirm: @escaping OpenLoopCompletionDetector.Confirm = OpenLoopCompletionDetector.confirmWithModel,
        closedSome: @escaping @Sendable () async -> Void
    ) -> PhoneSyncOpenLoopHost {
        PhoneSyncOpenLoopHost(
            state: state, openLoops: { AmbientOpenLoopStore.load(from: url) },
            match: { evidence, loops in
                guard await llmEnabled() else { throw PhoneSyncParityError.unavailable }
                return try await detect(evidence, loops: loops, confirm: confirm)
            },
            close: { match, evidence in
                // No quote: what was sent from an iPhone is not written to this Mac's disk.
                AmbientOpenLoopStore.markSuggestedDone(
                    id: match.loopId, sessionId: evidence.sessionId, timestampSeconds: 0, quote: nil,
                    at: evidence.sentAt, in: url) != nil
            },
            closedSome: closedSome)
    }

    /// The most the LLM is asked for one request.
    static let maxConfirmations = 10

    /// Both stages of `OpenLoopCompletionDetector`, one message at a time: it takes neighbouring
    /// turns for one conversation, which two messages are not.
    static func detect(
        _ evidence: [PhoneSyncLoopEvidence], loops: [AmbientOpenLoop], confirm: OpenLoopCompletionDetector.Confirm
    ) async throws -> [PhoneSyncLoopMatch] {
        var matches: [PhoneSyncLoopMatch] = []
        var settled: Set<String> = []
        var asked = 0
        for message in evidence.sorted(by: { $0.sentAt > $1.sentAt }) {
            let candidates = OpenLoopCompletionDetector.findCandidates(
                openLoops: loops.filter { !settled.contains($0.id) }, in: document(message), now: message.sentAt)
            for candidate in candidates {
                guard asked < maxConfirmations else { return matches }
                try Task.checkCancellation()
                asked += 1
                guard let verdict = await confirm(candidate), verdict.done else { continue }
                settled.insert(candidate.loop.id)
                matches.append(PhoneSyncLoopMatch(
                    loopId: candidate.loop.id, evidenceHash: message.hash, confidence: verdict.confidence))
            }
        }
        return matches
    }

    static func document(_ message: PhoneSyncLoopEvidence) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: message.sessionId, title: "", createdAt: ISO8601DateFormatter().string(from: message.sentAt),
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            segments: [MeetingSegment(id: "message", speakerId: "YOU", start: 0, end: 0, text: message.text)])
    }
}

// MARK: - The endpoint

struct PhoneSyncOpenLoopSyncHandler: Sendable {
    static let maxMessages = 40
    static let maxSummaryCharacters = 500
    /// "Recent": an older message is counted and not compared.
    static let window: TimeInterval = 7 * 24 * 60 * 60
    /// How far ahead of this Mac's clock an iPhone's may run.
    static let clockSlack: TimeInterval = 5 * 60
    static let timeout: TimeInterval = 60

    var host: PhoneSyncOpenLoopHost
    var macName: String
    var jobs = PhoneSyncComputeJobs()
    var timeout = Self.timeout

    func respond(to request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        await PhoneSyncParityWorker.answer {
            let started = Date()
            let body = try PhoneSyncParityRequest.decode(
                PhoneSyncOpenLoopRequest.self, from: request, path: PhoneSyncParityRoute.resolveOpenLoops).get()
            let evidence = try Self.evidence(body.messages, now: host.now())

            let worker = PhoneSyncParityWorker(jobs: jobs, state: host.state, policy: .macMemory, timeout: timeout)
            let host = host
            let closed = try await worker.run("compute open loops") {
                guard !evidence.isEmpty else { return [PhoneSyncClosedLoop]() }
                let loops = await host.openLoops().filter { !$0.completed }
                guard !loops.isEmpty else { return [] }
                let matches = Self.accepted(try await host.match(evidence, loops), evidence: evidence, loops: loops)
                // Asked again before anything is changed: matching took a while.
                try Task.checkCancellation()
                if let refusal = PhoneSyncParityPolicy.macMemory.refusalOfAnswer(await host.state()) {
                    throw PhoneSyncParityError(status: 403, message: refusal.message, code: refusal.rawValue)
                }
                var closed: [PhoneSyncClosedLoop] = []
                for (match, message) in matches where await host.close(match, message) {
                    closed.append(PhoneSyncClosedLoop(
                        loopId: match.loopId, confidence: match.confidence, evidenceHash: message.hash,
                        evidenceAt: message.sentAt.timeIntervalSince1970))
                }
                if !closed.isEmpty { await host.closedSome() }
                return closed
            }
            let ms = PhoneSyncComputePipeline.milliseconds(since: started)
            Log.info("phone sync: compute open loops \(evidence.count) messages → \(closed.count) closed in \(ms)ms")
            return .json(200, PhoneSyncOpenLoopResponse(
                requestId: PhoneSyncParityRequest.requestID(body.requestId), closed: closed, checked: evidence.count,
                macName: macName, elapsedMs: ms))
        }
    }

    /// The messages worth comparing: recent, each once, with something to read and no secret in it.
    static func evidence(_ messages: [PhoneSyncOpenLoopRequest.Message], now: Date) throws -> [PhoneSyncLoopEvidence] {
        guard messages.count <= maxMessages else {
            throw PhoneSyncParityError(
                status: 413, message: "A request holds at most \(maxMessages) messages", code: "too_large")
        }
        var seen: Set<String> = []
        return try messages.compactMap { message in
            let hash = message.hash.lowercased()
            guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
            else { throw PhoneSyncParityError.invalid("hash must be a SHA-256 in hex") }
            guard message.sentAt.isFinite, message.sentAt > 0 else {
                throw PhoneSyncParityError.invalid("sentAt must be seconds since 1970")
            }
            if let source = message.source, !["dictation", "keyboard"].contains(source) {
                throw PhoneSyncParityError.invalid("Unsupported source")
            }
            guard let summary = message.summary,
                  summary.contains(where: { !$0.isWhitespace }) else { return nil }
            let text = try PhoneSyncParityRequest.text(summary, field: "summary", limit: maxSummaryCharacters)
            let sentAt = Date(timeIntervalSince1970: message.sentAt)
            guard sentAt > now.addingTimeInterval(-window), sentAt < now.addingTimeInterval(clockSlack),
                  !PhoneSyncParitySecrets.contains(text), seen.insert(hash).inserted
            else { return nil }
            return PhoneSyncLoopEvidence(hash: hash, text: text, sentAt: min(sentAt, now))
        }
    }

    /// The matches to act on: of an open loop and a message that were handed over, sure enough,
    /// and the surest one for each loop.
    static func accepted(
        _ matches: [PhoneSyncLoopMatch], evidence: [PhoneSyncLoopEvidence], loops: [AmbientOpenLoop]
    ) -> [(PhoneSyncLoopMatch, PhoneSyncLoopEvidence)] {
        var taken: Set<String> = []
        let open = Set(loops.map(\.id))
        return matches.sorted { $0.confidence > $1.confidence }.compactMap { match in
            guard match.confidence.isFinite, (OpenLoopCompletionDetector.minimumConfidence...1).contains(match.confidence),
                  open.contains(match.loopId), let message = evidence.first(where: { $0.hash == match.evidenceHash }),
                  taken.insert(match.loopId).inserted
            else { return nil }
            return (match, message)
        }
    }
}
