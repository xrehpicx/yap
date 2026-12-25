import Foundation

// The requests of Paired Mac Compute, and the order in which Macs are asked.
//
// A dictation is offered to each Mac of the route in turn. A Mac that is switched off for
// compute (`403 disabled`), busy (`503 busy`), without its speech model (`503 unavailable`),
// out of reach or too slow hands on to the next; after the last one this iPhone does the
// work itself. Nothing here is ever shown as an error: the worst case is a dictation that
// was transcribed on the iPhone.
//
// All of the Macs together get one deadline (`YapComputeTiming.deadline`). Each Mac's own
// time is cut to what is left of it, and when it has passed the request in flight is
// cancelled and this iPhone takes over, however many Macs had not been asked yet.
//
// A meeting's title is asked for the same way, with an excerpt of its transcript in place of
// audio (`YapMeetingTitleOffloader`). That one is never sent while Privacy Lock is on.
//
// What is sent is the dictation's audio, and it goes only to a Mac or a Linux server the user
// paired, over their own network. With This iPhone Only nothing in this file is ever reached.
// While Privacy Lock is on nothing is sent either, except to what the user allowed for that
// (`YapComputeLockGate`): asked right before the audio goes out, and again when the text is back.

// MARK: - Failures

/// Why one Mac did not process a dictation.
public enum YapComputeFailure: Error, Equatable, Sendable {
    /// `403`: "Let paired iPhones use this Mac" is off there.
    case disabled
    /// `503` with `code: "busy"`: the Mac is in the middle of something else.
    case busy
    /// `503` with `code: "unavailable"`: the Mac's speech model is not loaded.
    case unavailable
    /// The request went out and no answer came back in time.
    case timeout
    /// No address answered.
    case unreachable
    /// `401`: the Mac no longer accepts this iPhone's token.
    case unauthorized
    /// `404`: a Mac from before Paired Mac Compute.
    case unsupported
    case badResponse
    case server(Int)
    /// The dictation is longer than this Mac takes as a stream. Nothing is wrong with the Mac: it
    /// may still have the recording whole.
    case tooLong
    /// Privacy Lock is on, and does not allow this one. Nothing was sent, or what came back was dropped.
    case privacyLocked

    /// What the diagnostic log shows.
    public var logValue: String {
        switch self {
        case .disabled: return "disabled"
        case .busy: return "busy"
        case .unavailable: return "unavailable"
        case .timeout: return "timeout"
        case .unreachable: return "unreachable"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .badResponse: return "bad_response"
        case .server(let status): return "http_\(status)"
        case .tooLong: return "too_long"
        case .privacyLocked: return "privacy_lock"
        }
    }

    /// A few words for the Compute screen.
    public var summary: String {
        switch self {
        case .disabled: return "Compute is off on this Mac"
        case .busy: return "Busy"
        case .unavailable: return "Speech model not loaded"
        case .timeout: return "Didn't answer in time"
        case .unreachable: return "Offline"
        case .unauthorized: return "Pair again"
        case .unsupported: return "Update Yap on this Mac"
        case .badResponse, .server, .tooLong: return "Not available"
        case .privacyLocked: return "Off while Privacy Lock is on"
        }
    }

    /// The same where the Mac has to be named: "Speech model not loaded on Mac Studio".
    /// Every other reason already reads right beside the Mac's name.
    public func summary(on macName: String) -> String {
        let name = macName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard self == .unavailable, !name.isEmpty else { return summary }
        return "\(summary) on \(name)"
    }
}

// MARK: - Transport

/// How a Mac was reached.
public enum YapComputeTransport: String, Codable, Equatable, Sendable {
    case wifi
    case tailscale

    /// "Wi-Fi", "Tailscale".
    public var label: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .tailscale: return "Tailscale"
        }
    }

    /// A Bonjour service and a private address are the local network. A `.ts.net` name, an
    /// address in Tailscale's range, or a name typed for "Away From This Wi-Fi" is Tailscale.
    public static func classify(_ endpoint: YapSyncEndpoint, mac: YapPairedMac? = nil) -> YapComputeTransport {
        guard endpoint.kind == .host else { return .wifi }
        let host = endpoint.name.lowercased()
        if host.hasSuffix(".ts.net") || host.hasPrefix("fd7a:115c:a1e0") { return .tailscale }
        if let octets = ipv4(host) {
            // 100.64.0.0/10, the range Tailscale hands out.
            return (octets[0] == 100 && (64...127).contains(octets[1])) ? .tailscale : .wifi
        }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.contains(":") {
            return .wifi
        }
        if let mac {
            let away = [mac.autoFilledTailscaleHost, mac.manualHost].compactMap { $0?.lowercased() }
            if away.contains(host) { return .tailscale }
        }
        return .wifi
    }

    private static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return octets
    }
}

// MARK: - Timing

public enum YapComputeTiming {
    /// How long an address gets to accept a connection before the next Mac is asked.
    public static let connectTimeout: TimeInterval = 1.0
    /// How long a Mac gets to transcribe and polish a short dictation.
    public static let computeBudget: TimeInterval = 8.0
    public static let maximumBudget: TimeInterval = 30.0
    /// How long finding a Mac may take when nothing is known about where it is.
    public static let reachTimeout: TimeInterval = 1.0
    /// A check of what a Mac can do, from the Compute screen.
    public static let probeTimeout: TimeInterval = 3.0
    /// What a check found is trusted for this long.
    public static let knownRouteLifetime: TimeInterval = 90

    /// Everything spent on paired Macs for one dictation made with Yap in front, however
    /// many of them are asked.
    public static let foregroundDeadline: TimeInterval = 12.0
    /// The same for a dictation that finishes in the background: from the Action Button or
    /// the Dynamic Island, where an App Intent keeps Yap awake for
    /// `YapIslandDictationTiming.finishSafetyCap` and no longer. Half of that is left for
    /// this iPhone's own recognizer and clean-up when no Mac answers.
    public static let backgroundDeadline: TimeInterval = 6.0
    /// With less than this left of the deadline, the next Mac is not asked at all: it could
    /// not connect, take the audio and answer in the time.
    public static let minimumAttempt: TimeInterval = 0.8

    /// Everything spent on paired Macs for one meeting's title. Nobody is waiting for it, and
    /// a Mac may have to load its language model first; but it is made as the meeting is
    /// saved, and of the half minute iOS gives Yap for that, some is left for this iPhone.
    public static let meetingTitleDeadline: TimeInterval = 18.0
    /// How long the Macs and servers get between them for an answer of Makima's. A cold model has to load first.
    public static let makimaDeadline: TimeInterval = 40.0
    /// How long finding a Mac may take for a title.
    public static let meetingTitleReachTimeout: TimeInterval = 2.5

    /// How long the paired Macs get between them for one dictation.
    public static func deadline(inBackground: Bool) -> TimeInterval {
        inBackground ? backgroundDeadline : foregroundDeadline
    }

    /// The same for a dictation of `audioSeconds` made on Yap Keyboard. Yap is kept awake by its
    /// microphone there and not by an intent, and this iPhone does not wait for the end of it to
    /// begin reading (`hedgeDelay`), so a long one gets the time it takes.
    public static func keyboardDeadline(audioSeconds: Double) -> TimeInterval {
        min(9.0, 5.0 + 0.04 * max(0, audioSeconds))
    }

    /// Which of the three it is. Inside an App Intent nothing else counts.
    public static func deadline(
        insideIntent: Bool, forKeyboard: Bool, inBackground: Bool, audioSeconds: Double
    ) -> TimeInterval {
        if insideIntent { return backgroundDeadline }
        if forKeyboard { return keyboardDeadline(audioSeconds: audioSeconds) }
        return deadline(inBackground: inBackground)
    }

    /// A Mac that has not answered a keyboard dictation by now is still waited for, but no longer
    /// alone: this iPhone starts to read it as well, and the first to have the text gives it.
    public static let hedgeDelay: TimeInterval = 3.0

    /// This iPhone's own polish is left out once a Mac took this long and came to nothing: the
    /// user has waited enough. One that refused at once, or is known to be away, costs nothing
    /// and changes nothing. Longer than `reachTimeout`, which is all that a Mac that is not there
    /// takes.
    public static let missThatSkipsPolish: TimeInterval = 1.5

    /// Where the Macs are is asked again this often while the user talks, so that it is known
    /// (`knownRouteLifetime`) when a long note is stopped.
    public static let routeRefreshInterval: TimeInterval = 45

    /// What a Mac holds of one dictation stream when it does not say. Those from before it did
    /// all hold this much.
    public static let oldestStreamLimit: TimeInterval = 60

    /// What of an attempt's time goes on getting a whole recording to a Mac, as far as a Mac is
    /// told how long this iPhone waits.
    static let uploadAllowance: TimeInterval = 0.5

    /// How long the next Mac may take, with `remaining` left of the shared deadline: its
    /// own `budget` or what is left, whichever is less. `nil` when too little is left to
    /// ask it at all.
    public static func attemptBudget(
        remaining: TimeInterval,
        budget: TimeInterval,
        minimum: TimeInterval = minimumAttempt
    ) -> TimeInterval? {
        guard remaining >= minimum else { return nil }
        return min(budget, remaining)
    }

    /// The compute budget for `audioSeconds` of audio: eight seconds, and a little more for
    /// every second past the first fifteen.
    public static func budget(audioSeconds: Double) -> TimeInterval {
        min(maximumBudget, computeBudget + max(0, audioSeconds - 15) * 0.2)
    }
}

// MARK: - Two Readers

/// One recording, read by a paired Mac and, if that takes a while, by this iPhone as well.
public enum YapHedgedRead {
    public enum Winner<Primary: Sendable, Backup: Sendable>: Sendable {
        case primary(Primary)
        case backup(Backup)
        /// Neither had anything, or whoever asked was cancelled.
        case neither

        public var isPrimary: Bool {
            if case .primary = self { return true }
            return false
        }
    }

    private enum Event<Primary: Sendable, Backup: Sendable>: Sendable {
        case primary(Primary?)
        case backup(Backup?)
        case delayPassed
    }

    /// Runs `primary`, and `backup` once `delay` has passed without an answer, or as soon as
    /// `primary` comes to nothing (`nil`). With no `delay` only the latter. The first answer is
    /// returned, once; the other is cancelled, and whatever it still says goes nowhere.
    ///
    /// `backup` is begun at most once. One that comes to nothing leaves `primary` its time.
    public static func run<Primary: Sendable, Backup: Sendable>(
        hedgeAfter delay: TimeInterval?,
        primary: @escaping @Sendable () async -> Primary?,
        backup: @escaping @Sendable () async -> Backup?
    ) async -> Winner<Primary, Backup> {
        let (events, feed) = AsyncStream.makeStream(of: Event<Primary, Backup>.self)
        let first = Task { _ = feed.yield(.primary(await primary())) }
        var second: Task<Void, Never>?
        let timer = delay.map { delay in
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                if !Task.isCancelled { feed.yield(.delayPassed) }
            }
        }
        defer {
            first.cancel()
            second?.cancel()
            timer?.cancel()
            feed.finish()
        }
        func startBackup() {
            guard second == nil else { return }
            second = Task { _ = feed.yield(.backup(await backup())) }
        }
        var primaryMissed = false, backupMissed = false
        // Ends by itself when the caller is cancelled.
        for await event in events {
            switch event {
            case .primary(let answer?):
                return .primary(answer)
            case .backup(let answer?):
                return .backup(answer)
            case .delayPassed:
                startBackup()
            case .primary(nil):
                if backupMissed { return .neither }
                primaryMissed = true
                startBackup()
            case .backup(nil):
                if primaryMissed { return .neither }
                backupMissed = true
            }
        }
        return .neither
    }
}

// MARK: - Where the Time Went

/// How long one request took to connect and to be handed to the network. Set around a request
/// (`$current`), and filled in by whatever carries it. Times and nothing else.
public final class YapExchangeTimer: @unchecked Sendable {
    @TaskLocal public static var current: YapExchangeTimer?

    private let lock = NSLock()
    private var connect: Int?
    private var upload: Int?

    public init() {}

    /// A request that needed more than one connection adds them up.
    public func noteConnected(ms: Int) {
        lock.withLock { connect = (connect ?? 0) + max(0, ms) }
    }

    /// The network took all of the request. The Mac has it a moment later.
    public func noteUploaded(ms: Int) {
        lock.withLock { upload = (upload ?? 0) + max(0, ms) }
    }

    public var connectMs: Int? { lock.withLock { connect } }
    public var uploadMs: Int? { lock.withLock { upload } }
}

// MARK: - Requests

/// The HTTP side of Paired Mac Compute, over the same transport as Yap Sync.
public struct YapMacComputeAPI: Sendable {
    private let transport: YapSyncTransport
    /// For what is never sent in the clear, however old the pairing is: what was said, for Makima.
    private let sealed: YapSyncTransport

    public init(transport: YapSyncTransport) {
        self.transport = transport
        // Anything else is a test's, which stands in for the Mac itself.
        sealed = (transport as? YapPhoneSyncE2EETransport)?.requiringEncryption ?? transport
    }

    public static func capabilitiesRequest(token: String) -> YapHTTPRequest {
        YapHTTPRequest(method: "GET", path: "/v1/compute/capabilities", headers: ["Authorization": "Bearer \(token)"])
    }

    public static func transcribeRequest(token: String, body: YapComputeTranscribeRequest) throws -> YapHTTPRequest {
        YapHTTPRequest(
            method: "POST",
            path: "/v1/compute/transcribe",
            headers: ["Authorization": "Bearer \(token)"],
            body: try JSONEncoder().encode(body)
        )
    }

    public static func polishRequest(token: String, body: YapComputePolishRequest) throws -> YapHTTPRequest {
        YapHTTPRequest(
            method: "POST",
            path: "/v1/compute/polish",
            headers: ["Authorization": "Bearer \(token)"],
            body: try JSONEncoder().encode(body)
        )
    }

    public static func meetingTitleRequest(token: String, body: YapComputeMeetingTitleRequest) throws -> YapHTTPRequest {
        YapHTTPRequest(
            method: "POST",
            path: "/v1/compute/meeting-title",
            headers: ["Authorization": "Bearer \(token)"],
            body: try JSONEncoder().encode(body)
        )
    }

    public static func chatRequest(token: String, body: YapComputeChatRequest) throws -> YapHTTPRequest {
        YapHTTPRequest(
            method: "POST",
            path: "/v1/compute/chat",
            headers: ["Authorization": "Bearer \(token)"],
            body: try JSONEncoder().encode(body)
        )
    }

    static func chatProgressRequest(token: String, body: YapComputeChatProgressRequest) throws -> YapHTTPRequest {
        YapHTTPRequest(
            method: "POST", path: "/v1/compute/chat/progress", headers: ["Authorization": "Bearer \(token)"], body: try JSONEncoder().encode(body))
    }

    /// What a status other than `2xx` means. `nil` for an answer worth reading.
    public static func failure(for response: YapHTTPResponse) -> YapComputeFailure? {
        guard !(200..<300).contains(response.status) else { return nil }
        let code = errorCode(in: response.body)
        switch (response.status, code) {
        case (_, "disabled"): return .disabled
        case (_, "busy"): return .busy
        // The Mac is free, but has no speech model to transcribe with: not the same as busy.
        case (503, "unavailable"): return .unavailable
        case (401, _): return .unauthorized
        case (403, _): return .disabled
        case (503, _), (429, _): return .busy
        case (404, _), (405, _), (501, _): return .unsupported
        case (408, _), (504, _): return .timeout
        default: return .server(response.status)
        }
    }

    private static func errorCode(in body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return (object["code"] as? String)?.lowercased()
    }

    public static func decode<Answer: Decodable>(
        _ type: Answer.Type,
        from response: YapHTTPResponse
    ) -> Result<Answer, YapComputeFailure> {
        if let failure = failure(for: response) {
            return .failure(failure)
        }
        guard let answer = try? JSONDecoder().decode(type, from: response.body) else {
            return .failure(.badResponse)
        }
        return .success(answer)
    }

    /// `.timeout` only when the request reached the Mac and went unanswered.
    public static func failure(for error: Error) -> YapComputeFailure {
        if let failure = error as? YapComputeFailure { return failure }
        guard let error = error as? YapPeerSyncError else { return .unreachable }
        switch error {
        case .timedOut: return .timeout
        case .unauthorized: return .unauthorized
        // Not `.unauthorized`: nobody has shown that it was the Mac that said so.
        case .badResponse, .notYap, .unauthenticatedRefusal: return .badResponse
        case .server(let status, _): return .server(status)
        case .updateRequired: return .server(426)
        case .unreachable, .invalidEndpoint, .notPaired, .pairingNotActive: return .unreachable
        }
    }

    private func send<Answer: Decodable>(
        _ request: YapHTTPRequest,
        over other: YapSyncTransport? = nil,
        to endpoint: YapSyncEndpoint,
        timeout: TimeInterval,
        connectTimeout: TimeInterval,
        as type: Answer.Type
    ) async -> Result<Answer, YapComputeFailure> {
        do {
            let response = try await (other ?? transport).send(
                request,
                to: endpoint,
                timeout: timeout,
                connectTimeout: min(timeout, connectTimeout)
            )
            return Self.decode(type, from: response)
        } catch {
            return .failure(Self.failure(for: error))
        }
    }

    /// `GET /v1/compute/capabilities`.
    public func capabilities(
        _ endpoint: YapSyncEndpoint,
        token: String,
        timeout: TimeInterval = YapComputeTiming.probeTimeout
    ) async -> Result<YapMacComputeCapabilities, YapComputeFailure> {
        await send(
            Self.capabilitiesRequest(token: token),
            to: endpoint,
            timeout: timeout,
            connectTimeout: timeout,
            as: YapMacComputeCapabilities.self
        )
    }

    /// `POST /v1/compute/transcribe`: audio in, raw and cleaned-up text out.
    public func transcribe(
        _ endpoint: YapSyncEndpoint,
        token: String,
        request: YapComputeTranscribeRequest,
        timeout: TimeInterval = YapComputeTiming.computeBudget,
        connectTimeout: TimeInterval = YapComputeTiming.connectTimeout
    ) async -> Result<YapComputeTranscribeResponse, YapComputeFailure> {
        guard let http = try? Self.transcribeRequest(token: token, body: request) else {
            return .failure(.badResponse)
        }
        return await send(http, to: endpoint, timeout: timeout, connectTimeout: connectTimeout, as: YapComputeTranscribeResponse.self)
    }

    /// `POST /v1/compute/polish`: text in, the Mac's language model's polish out.
    public func polish(
        _ endpoint: YapSyncEndpoint,
        token: String,
        request: YapComputePolishRequest,
        timeout: TimeInterval = YapComputeTiming.computeBudget,
        connectTimeout: TimeInterval = YapComputeTiming.connectTimeout
    ) async -> Result<YapComputePolishResponse, YapComputeFailure> {
        guard let http = try? Self.polishRequest(token: token, body: request) else {
            return .failure(.badResponse)
        }
        return await send(http, to: endpoint, timeout: timeout, connectTimeout: connectTimeout, as: YapComputePolishResponse.self)
    }

    /// `POST /v1/compute/meeting-title`: a transcript in, the Mac's language model's title out.
    public func meetingTitle(
        _ endpoint: YapSyncEndpoint,
        token: String,
        request: YapComputeMeetingTitleRequest,
        timeout: TimeInterval,
        connectTimeout: TimeInterval = YapComputeTiming.connectTimeout
    ) async -> Result<YapComputeMeetingTitleResponse, YapComputeFailure> {
        guard let http = try? Self.meetingTitleRequest(token: token, body: request) else {
            return .failure(.badResponse)
        }
        return await send(http, to: endpoint, timeout: timeout, connectTimeout: connectTimeout, as: YapComputeMeetingTitleResponse.self)
    }

    /// `POST /v1/compute/chat`: Makima's question with the lines found for it in, what the language model of a Mac
    /// or a server writes out. Neither keeps any of it. Sealed, or not sent.
    public func chat(
        _ endpoint: YapSyncEndpoint, token: String, request: YapComputeChatRequest, timeout: TimeInterval, connectTimeout: TimeInterval
    ) async -> Result<YapComputeChatResponse, YapComputeFailure> {
        guard let http = try? Self.chatRequest(token: token, body: request) else { return .failure(.badResponse) }
        return await send(http, over: sealed, to: endpoint, timeout: timeout, connectTimeout: connectTimeout, as: YapComputeChatResponse.self)
    }

    /// The same, told what is written so far while it is being written. A Mac from before it could say, and a server,
    /// say nothing in between: then it comes in one piece.
    ///
    /// The Mac is hung up on as soon as nobody may have the rest, or wants it: it stops writing then.
    ///
    /// - Parameter maySend: Privacy Lock, asked before anything is sent, all the while it is being written, and before
    ///   what came of it is handed on.
    public func chat(
        _ endpoint: YapSyncEndpoint, token: String, request: YapComputeChatRequest, timeout: TimeInterval, connectTimeout: TimeInterval,
        maySend: @escaping @Sendable () -> Bool, onText: @escaping @Sendable (String) async -> Bool
    ) async -> Result<YapComputeChatResponse, YapComputeFailure> {
        guard maySend() else { return .failure(.privacyLocked) }
        var request = request
        let id = UUID().uuidString
        request.streamId = id
        return await withTaskGroup(of: Result<YapComputeChatResponse, YapComputeFailure>?.self) { [request] group in
            group.addTask { await chat(endpoint, token: token, request: request, timeout: timeout, connectTimeout: connectTimeout) }
            group.addTask {
                await follow(id, endpoint, token: token, connectTimeout: connectTimeout, maySend: maySend, onText: onText).map { .failure($0) }
            }
            // A look may wait a second for the next word, and an old Mac cannot be looked at.
            group.addTask {
                while !Task.isCancelled {
                    guard maySend() else { return .failure(.privacyLocked) }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                return nil
            }
            defer { group.cancelAll() }
            while let next = await group.next() { if let next { return next } }
            return .failure(.timeout)
        }
    }

    /// Why the answer is given up. Nil when there is only nothing more to be told of it.
    private func follow(
        _ id: String, _ endpoint: YapSyncEndpoint, token: String, connectTimeout: TimeInterval, maySend: @Sendable () -> Bool,
        onText: @Sendable (String) async -> Bool
    ) async -> YapComputeFailure? {
        var have = 0, misses = 0
        while !Task.isCancelled {
            guard maySend() else { return .privacyLocked }
            guard let http = try? Self.chatProgressRequest(token: token, body: .init(streamId: id, have: have)) else { return nil }
            switch await send(http, over: sealed, to: endpoint, timeout: 5, connectTimeout: connectTimeout, as: YapComputeChatProgress.self) {
            case .success(let now):
                misses = 0
                guard !Task.isCancelled else { return nil }
                guard maySend() else { return .privacyLocked }
                if now.content.utf8.count > have {
                    have = now.content.utf8.count
                    guard await onText(now.content) else { return .privacyLocked }
                }
                if now.isDone { return nil }
            // It cannot say, or has not begun yet. Nobody waits for this one.
            case .failure(.unsupported): return nil
            case .failure:
                misses += 1
                guard misses < 5 else { return nil }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        return nil
    }

    /// Asks every address at once whether the Mac is there (`GET /v1/ping`) and returns the
    /// first that says yes, or `nil` when none does within `timeout`. Racing the small ping
    /// instead of the audio means the audio is sent once, over the route that answered.
    public func firstReachable(
        _ candidates: [YapSyncEndpoint],
        timeout: TimeInterval = YapComputeTiming.reachTimeout
    ) async -> (endpoint: YapSyncEndpoint, ping: YapSyncPing)? {
        guard !candidates.isEmpty else { return nil }
        let transport = self.transport
        typealias Reached = (endpoint: YapSyncEndpoint, ping: YapSyncPing)
        return await withTaskGroup(of: Reached?.self) { group -> Reached? in
            for candidate in candidates {
                group.addTask {
                    guard let response = try? await transport.send(
                        YapHTTPRequest(method: "GET", path: "/v1/ping"),
                        to: candidate,
                        timeout: timeout,
                        connectTimeout: timeout
                    ), (200..<300).contains(response.status),
                          let ping = try? JSONDecoder().decode(YapSyncPing.self, from: response.body),
                          ping.isYap else { return nil }
                    return (candidate, ping)
                }
            }
            for await reached in group {
                if let reached {
                    group.cancelAll()
                    return reached
                }
            }
            return nil
        }
    }
}

// MARK: - Checking a Mac

/// What a check of one Mac found: whether it answers, how fast, over what, and with which models.
public struct YapMacComputeProbeResult: Equatable, Sendable {
    public var macID: UUID
    public var macName: String
    /// The address that answered. `nil` when none did.
    public var endpoint: YapSyncEndpoint?
    public var transport: YapComputeTransport?
    /// Round trip of the capabilities request, in milliseconds.
    public var latencyMs: Int?
    public var capabilities: YapMacComputeCapabilities?
    /// Why the Mac cannot be used for compute right now. `nil` when it can.
    public var failure: YapComputeFailure?
    public var checkedAt: Date

    public init(
        macID: UUID,
        macName: String,
        endpoint: YapSyncEndpoint? = nil,
        transport: YapComputeTransport? = nil,
        latencyMs: Int? = nil,
        capabilities: YapMacComputeCapabilities? = nil,
        failure: YapComputeFailure? = nil,
        checkedAt: Date = Date()
    ) {
        self.macID = macID
        self.macName = macName
        self.endpoint = endpoint
        self.transport = transport
        self.latencyMs = latencyMs
        self.capabilities = capabilities
        self.failure = failure
        self.checkedAt = checkedAt
    }

    /// An address answered, whatever it said about compute.
    public var isReachable: Bool {
        endpoint != nil
    }

    /// Reachable, switched on, and its speech model is loaded: a dictation can be sent
    /// here, even if this very moment it would have to wait its turn.
    public var isUsable: Bool {
        isReachable && failure == nil && (capabilities?.isUsable ?? false)
    }

    /// The Mac said it is dictating, or working for another iPhone, when it was asked.
    public var isBusy: Bool {
        failure == .busy || (isReachable && failure == nil && capabilities?.busy == true)
    }

    /// Usable, and free right now.
    public var isReady: Bool {
        isUsable && !isBusy
    }

    /// "Wi-Fi · 18 ms", "Tailscale · 44 ms", "Offline".
    public var pill: String {
        guard isReachable, let transport else { return "Offline" }
        guard let latencyMs else { return transport.label }
        return "\(transport.label) · \(latencyMs) ms"
    }

    /// "Ready", "Busy", "Compute is off on this Mac", "Speech model not loaded", "Offline".
    public var status: String {
        if isReady { return "Ready" }
        if let failure { return failure.summary }
        guard let capabilities else { return isReachable ? "Not available" : "Offline" }
        if !capabilities.enabled { return YapComputeFailure.disabled.summary }
        if !capabilities.asrReady { return YapComputeFailure.unavailable.summary }
        return isBusy ? YapComputeFailure.busy.summary : "Not available"
    }

    /// Why this Mac is not ready, as `YapComputeFailure` puts it. `nil` when it is, or when
    /// nothing more is known than that it is not.
    public var reason: YapComputeFailure? {
        if let failure { return failure }
        guard isReachable, let capabilities else { return nil }
        if !capabilities.enabled { return .disabled }
        if !capabilities.asrReady { return .unavailable }
        return isBusy ? .busy : nil
    }

    /// The word to show beside how the Mac is reached, when it is not simply ready:
    /// "Busy". `nil` otherwise.
    public var statePill: String? {
        isBusy ? YapComputeFailure.busy.summary : nil
    }

    /// "Mac Studio · Ready · 28 ms · Gemma 4 E2B (MLX)", "Mac Studio · Busy · 28 ms",
    /// "Speech model not loaded on Mac Studio · 28 ms".
    public var readout: String {
        var parts = reason == .unavailable
            ? [YapComputeFailure.unavailable.summary(on: macName)]
            : [macName, status]
        if isReachable, let latencyMs {
            parts.append("\(latencyMs) ms")
        }
        if isReady, let capabilities, !capabilities.modelSummary.isEmpty {
            // The polish model when this Mac polishes; otherwise its speech model, and that
            // its polish is off.
            parts.append(capabilities.polishModel ?? capabilities.modelSummary)
        }
        return parts.joined(separator: " · ")
    }
}

public extension YapMacComputeAPI {
    /// Finds the fastest address of `mac`, then asks what it can do and times the answer.
    func probe(
        _ mac: YapPairedMac,
        reachTimeout: TimeInterval = YapComputeTiming.probeTimeout,
        now: @Sendable () -> Date = { Date() }
    ) async -> YapMacComputeProbeResult {
        var result = YapMacComputeProbeResult(macID: mac.id, macName: mac.macName, checkedAt: now())
        guard !mac.token.isEmpty else {
            result.failure = .unauthorized
            return result
        }
        let candidates = mac.endpointCandidates()
        guard let reached = await firstReachable(candidates, timeout: reachTimeout) else {
            result.failure = .unreachable
            return result
        }
        result.endpoint = reached.endpoint
        result.transport = YapComputeTransport.classify(reached.endpoint, mac: mac)
        if !reached.ping.macName.isEmpty {
            result.macName = reached.ping.macName
        }

        let startedAt = now()
        let answer = await capabilities(reached.endpoint, token: mac.token, timeout: reachTimeout)
        result.latencyMs = max(1, Int((now().timeIntervalSince(startedAt) * 1000).rounded()))
        result.checkedAt = now()
        switch answer {
        case .success(let capabilities):
            result.capabilities = capabilities
            if !capabilities.enabled {
                result.failure = .disabled
            }
        case .failure(let failure):
            result.failure = failure
        }
        return result
    }
}

// MARK: - Offloading a Dictation

/// A dictation a paired Mac transcribed and cleaned up.
public struct YapRemoteComputeResult: Equatable, Sendable {
    public var rawText: String
    public var formattedText: String
    public var macID: UUID
    public var macName: String
    public var asrModel: String?
    public var llmModel: String?
    public var polishApplied: Bool
    public var audioSeconds: Double
    public var timings: YapComputeTimings?
    public var transport: YapComputeTransport
    /// The whole round trip as this iPhone saw it, in milliseconds.
    public var roundTripMs: Int
    /// "Mac Studio · Gemma 4 E2B": kept with the dictation.
    public var processedBy: String
    /// A Linux server has no vocabulary, no learned corrections and no formatter: the rest is done here.
    public var needsLocalFormatting = false

    public init(
        rawText: String,
        formattedText: String,
        macID: UUID,
        macName: String,
        asrModel: String? = nil,
        llmModel: String? = nil,
        polishApplied: Bool = false,
        audioSeconds: Double = 0,
        timings: YapComputeTimings? = nil,
        transport: YapComputeTransport = .wifi,
        roundTripMs: Int = 0,
        processedBy: String
    ) {
        self.rawText = rawText
        self.formattedText = formattedText
        self.macID = macID
        self.macName = macName
        self.asrModel = asrModel
        self.llmModel = llmModel
        self.polishApplied = polishApplied
        self.audioSeconds = audioSeconds
        self.timings = timings
        self.transport = transport
        self.roundTripMs = roundTripMs
        self.processedBy = processedBy
    }
}

/// What became of offering a dictation to the paired Macs.
public enum YapComputeOffloadOutcome: Equatable, Sendable {
    case processed(YapRemoteComputeResult)
    /// No Mac took it (or none was asked): this iPhone runs its own pipeline.
    case runOnDevice
    /// The one Mac that was chosen did not take it, and "Fall back to this iPhone" is off.
    case unavailable(macName: String)

    public var result: YapRemoteComputeResult? {
        if case .processed(let result) = self { return result }
        return nil
    }
}

/// One Mac that was asked and did not process the dictation.
public struct YapComputeAttempt: Equatable, Sendable {
    public var macID: UUID
    public var failure: YapComputeFailure
    public var transport: YapComputeTransport?
    public var ms: Int

    public init(macID: UUID, failure: YapComputeFailure, transport: YapComputeTransport? = nil, ms: Int = 0) {
        self.macID = macID
        self.failure = failure
        self.transport = transport
        self.ms = ms
    }
}

/// The outcome and what led to it, for the diagnostic log. Nothing here is, or contains,
/// anything that was said.
public struct YapComputeOffloadReport: Equatable, Sendable {
    public var outcome: YapComputeOffloadOutcome
    /// Macs that were asked and did not take it, in order.
    public var attempts: [YapComputeAttempt]
    /// How many Macs the route named.
    public var targetCount: Int
    public var ms: Int
    public var audioSeconds: Double
    /// A Mac that no longer accepts this iPhone's token.
    public var unauthorizedMacIDs: [UUID]
    /// The address each Mac that answered was reached at.
    public var reachedEndpoints: [UUID: YapSyncEndpoint]
    /// The time all of the Macs had between them ran out: the request in flight was
    /// cancelled, and any Mac not asked yet was never asked.
    public var deadlineReached: Bool
    /// Packing the audio, and how long the last request took to connect and to be sent.
    public var encodeMs: Int?
    public var connectMs: Int?
    public var uploadMs: Int?

    public init(
        outcome: YapComputeOffloadOutcome,
        attempts: [YapComputeAttempt] = [],
        targetCount: Int = 0,
        ms: Int = 0,
        audioSeconds: Double = 0,
        unauthorizedMacIDs: [UUID] = [],
        reachedEndpoints: [UUID: YapSyncEndpoint] = [:],
        deadlineReached: Bool = false
    ) {
        self.outcome = outcome
        self.attempts = attempts
        self.targetCount = targetCount
        self.ms = ms
        self.audioSeconds = audioSeconds
        self.unauthorizedMacIDs = unauthorizedMacIDs
        self.reachedEndpoints = reachedEndpoints
        self.deadlineReached = deadlineReached
    }

    /// `ok`, or why the iPhone did the work: `disabled`, `busy`, `unavailable`, `timeout`
    /// (one Mac's own, or the deadline they share), and `fallback_local` for a Mac that
    /// was simply not there.
    public var logResult: String {
        if case .processed = outcome { return "ok" }
        if deadlineReached { return "timeout" }
        switch attempts.last?.failure {
        case .disabled?: return "disabled"
        case .busy?: return "busy"
        case .unavailable?: return "unavailable"
        case .timeout?: return "timeout"
        default: return "fallback_local"
        }
    }

    /// `wifi` or `tailscale`: how the Mac that answered, or the last one tried, was reached.
    public var logTransport: String? {
        if case .processed(let result) = outcome { return result.transport.rawValue }
        return attempts.last(where: { $0.transport != nil })?.transport?.rawValue
    }

    /// `compute.offload target=2 transport=wifi result=ok ms=412 audio_s=18.4`.
    public var logFields: KeyValuePairs<String, Any?> {
        [
            "target": targetCount,
            "transport": logTransport,
            "result": logResult,
            "ms": ms,
            "audio_s": (audioSeconds * 10).rounded() / 10,
            "tried": attempts.count + (outcome.result == nil ? 0 : 1),
            "fallback": outcome == .runOnDevice,
            "deadline": deadlineReached,
            "encode_ms": encodeMs,
            "connect_ms": connectMs,
            "upload_ms": uploadMs,
            "mac_decode_ms": outcome.result?.timings?.decode,
            "mac_asr_ms": outcome.result?.timings?.asr,
            "mac_neural_ms": outcome.result?.timings?.neural,
            "mac_polish_ms": outcome.result?.timings?.polish,
            "mac_total_ms": outcome.result?.timings?.total
        ]
    }
}

/// Offers one dictation to the Macs of a route, in order, inside one deadline.
public struct YapComputeOffloader: Sendable {
    private let api: YapMacComputeAPI
    private let connectTimeout: TimeInterval
    private let reachTimeout: TimeInterval
    private let minimumAttempt: TimeInterval

    public init(
        api: YapMacComputeAPI,
        connectTimeout: TimeInterval = YapComputeTiming.connectTimeout,
        reachTimeout: TimeInterval = YapComputeTiming.reachTimeout,
        minimumAttempt: TimeInterval = YapComputeTiming.minimumAttempt
    ) {
        self.api = api
        self.connectTimeout = connectTimeout
        self.reachTimeout = reachTimeout
        self.minimumAttempt = minimumAttempt
    }

    /// - Parameters:
    ///   - knownEndpoints: where a Mac answered a moment ago (the check made while the user
    ///     was still talking), so finding it again costs nothing.
    ///   - unreachable: Macs that same check found out of reach. They are not waited for.
    ///   - budget: how long one Mac may take. It is never more than what is left of
    ///     `deadline`.
    ///   - deadline: how long all of the Macs get between them, from now. When it passes,
    ///     whatever is in flight is cancelled and this returns, so the caller can run the
    ///     dictation on this iPhone. See `YapComputeTiming.deadline(inBackground:)`.
    ///   - maySend: whether Privacy Lock allows this one, as it is at that moment.
    ///   - encode: packs the audio in a format. `nil` when that format cannot be made, in
    ///     which case raw PCM is sent instead.
    public func run(
        route: YapComputeRoute,
        audioSeconds: Double,
        settings: YapSettings,
        style: YapDictationStyle = .standard,
        requestID: UUID = UUID(),
        knownEndpoints: [UUID: YapSyncEndpoint] = [:],
        unreachable: Set<UUID> = [],
        budget: TimeInterval? = nil,
        deadline: TimeInterval = YapComputeTiming.foregroundDeadline,
        maySend: @escaping @Sendable (YapPairedMac) -> Bool = { _ in true },
        encode: @escaping @Sendable (YapOffloadWireFormat) async -> Data?
    ) async -> YapComputeOffloadReport {
        let startedAt = Date()
        let clock = ContinuousClock()
        let deadlineAt = clock.now.advanced(by: .milliseconds(Int((max(0, deadline) * 1000).rounded())))
        var report = YapComputeOffloadReport(
            outcome: .runOnDevice,
            targetCount: route.macs.count,
            audioSeconds: audioSeconds
        )
        func elapsed(since date: Date = startedAt) -> Int {
            Int((Date().timeIntervalSince(date) * 1000).rounded())
        }
        /// Seconds left of the deadline every Mac shares.
        func remaining() -> TimeInterval {
            let left = clock.now.duration(to: deadlineAt)
            return max(0, Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18)
        }
        guard route.usesMac else { return report }

        var encoded: [YapOffloadWireFormat: Data] = [:]
        let computeBudget = budget ?? YapComputeTiming.budget(audioSeconds: audioSeconds)
        let api = api

        macs: for mac in route.macs {
            let attemptStartedAt = Date()
            guard !mac.token.isEmpty else {
                report.attempts.append(YapComputeAttempt(macID: mac.id, failure: .unauthorized))
                continue
            }
            if knownEndpoints[mac.id] == nil, unreachable.contains(mac.id) {
                report.attempts.append(YapComputeAttempt(macID: mac.id, failure: .unreachable))
                continue
            }
            guard maySend(mac) else {
                report.attempts.append(YapComputeAttempt(macID: mac.id, failure: .privacyLocked))
                continue
            }
            // Too little of the deadline is left for this Mac, or for any after it.
            guard remaining() >= minimumAttempt else {
                report.deadlineReached = true
                break
            }

            // Where is it? The answer from a moment ago if there is one; otherwise every
            // address is asked at once.
            let endpoint: YapSyncEndpoint
            if let known = knownEndpoints[mac.id] {
                endpoint = known
            } else {
                let candidates = mac.endpointCandidates()
                // This iPhone can do the work, so a Mac that is not there is not waited for
                // long; the check made while the user talked had time for one nearby without
                // a network. With nothing to fall back on it is given that time here.
                let patience = route.fallsBackToDevice
                    ? reachTimeout : YapProximity.budget(reachTimeout, reaching: candidates)
                let reach = min(patience, remaining())
                let found = await Self.within(reach) {
                    await api.firstReachable(candidates, timeout: reach)
                }
                guard let reached = found ?? nil else {
                    report.attempts.append(YapComputeAttempt(macID: mac.id, failure: .unreachable, ms: elapsed(since: attemptStartedAt)))
                    continue
                }
                endpoint = reached.endpoint
            }
            let transport = YapComputeTransport.classify(endpoint, mac: mac)

            // The audio, in a format this Mac reads. Packed once and kept for the next Mac.
            var format = route.audioFormat.wireFormat(audioSeconds: audioSeconds, capabilities: mac.capabilities)
            let encodeStartedAt = Date()
            let isPacked = encoded[format] != nil
            if encoded[format] == nil {
                let wanted = format
                encoded[format] = await Self.within(remaining()) { await encode(wanted) } ?? nil
            }
            if encoded[format] == nil, format != .pcm16k {
                format = .pcm16k
                if encoded[format] == nil {
                    encoded[format] = await Self.within(remaining()) { await encode(.pcm16k) } ?? nil
                }
            }
            if !isPacked { report.encodeMs = (report.encodeMs ?? 0) + elapsed(since: encodeStartedAt) }
            guard let audio = encoded[format], !audio.isEmpty else {
                report.attempts.append(YapComputeAttempt(macID: mac.id, failure: .badResponse, transport: transport))
                continue
            }

            // What this Mac may take: its own budget, or what is left for all of them.
            guard let time = YapComputeTiming.attemptBudget(
                remaining: remaining(),
                budget: computeBudget,
                minimum: minimumAttempt
            ) else {
                // It was found, and there is no time left to wait for its answer.
                report.reachedEndpoints[mac.id] = endpoint
                report.attempts.append(YapComputeAttempt(
                    macID: mac.id,
                    failure: .timeout,
                    transport: transport,
                    ms: elapsed(since: attemptStartedAt)
                ))
                report.deadlineReached = true
                break
            }

            let request = YapComputeTranscribeRequest(
                requestId: requestID,
                format: format,
                audio: audio,
                settings: settings,
                style: style,
                budgetMs: Int((max(0, time - YapComputeTiming.uploadAllowance) * 1000).rounded())
            )
            let token = mac.token
            let timer = YapExchangeTimer()
            // Finding it and packing the audio took a moment, in which the lock may have come on.
            guard maySend(mac) else {
                report.attempts.append(YapComputeAttempt(macID: mac.id, failure: .privacyLocked, transport: transport))
                continue
            }
            // One that answered just now is there. One from when the user began to talk, found by
            // its Bonjour name, may have peer-to-peer Wi-Fi to bring up again. It comes out of
            // this Mac's own time.
            let connect = knownEndpoints[mac.id] == nil
                ? min(connectTimeout, time) : YapProximity.connectTimeout(connectTimeout, to: endpoint, timeout: time)
            // The transport is told how long it has, and is cancelled when that has passed
            // whether or not it kept to it: the connection is closed, and nothing waits on
            // a Mac that has gone quiet.
            let answered = await Self.within(time) {
                await YapExchangeTimer.$current.withValue(timer) {
                    await api.transcribe(
                        endpoint,
                        token: token,
                        request: request,
                        timeout: time,
                        connectTimeout: connect
                    )
                }
            }
            report.connectMs = timer.connectMs
            report.uploadMs = timer.uploadMs
            let answer = maySend(mac) ? answered ?? .failure(.timeout) : .failure(.privacyLocked)
            switch answer {
            case .success(let response):
                report.reachedEndpoints[mac.id] = endpoint
                let name = response.macName.flatMap { $0.isEmpty ? nil : $0 } ?? mac.macName
                // A Mac with its polish switched off did not polish, whatever model it has.
                let polishModel = response.llmModel ?? mac.capabilities?.polishModel
                var result = YapRemoteComputeResult(
                    rawText: response.rawText,
                    formattedText: response.formattedText,
                    macID: mac.id,
                    macName: name,
                    asrModel: response.asrModel ?? mac.capabilities?.asrModel,
                    llmModel: polishModel,
                    polishApplied: response.polishApplied,
                    audioSeconds: response.audioSeconds ?? audioSeconds,
                    timings: response.timingsMs,
                    transport: transport,
                    roundTripMs: elapsed(since: attemptStartedAt),
                    processedBy: YapProcessedBy.mac(
                        name: name,
                        asrModel: response.asrModel ?? mac.capabilities?.asrModel,
                        llmModel: polishModel,
                        polishApplied: response.polishApplied
                    )
                )
                result.needsLocalFormatting = mac.kind == .linuxServer
                report.outcome = .processed(result)
                report.ms = elapsed()
                return report
            case .failure(let failure):
                if failure == .unauthorized {
                    report.unauthorizedMacIDs.append(mac.id)
                }
                if failure != .unreachable {
                    // It answered, even if only to say no: the address is good.
                    report.reachedEndpoints[mac.id] = endpoint
                }
                report.attempts.append(YapComputeAttempt(
                    macID: mac.id,
                    failure: failure,
                    transport: transport,
                    ms: elapsed(since: attemptStartedAt)
                ))
                if failure == .timeout, remaining() < minimumAttempt {
                    // Not only this Mac's own time: the deadline all of them share.
                    report.deadlineReached = true
                    break macs
                }
            }
        }

        report.ms = elapsed()
        // The lock is no fault of the Mac's: where nothing but the lock was in the way, this iPhone does
        // the work whatever was chosen. Otherwise the first one that failed by itself is named.
        let isOnlyLocked = !report.attempts.isEmpty && report.attempts.allSatisfy { $0.failure == .privacyLocked }
        if !route.fallsBackToDevice, !isOnlyLocked {
            let failed = report.attempts.first { $0.failure != .privacyLocked }
            if let named = route.macs.first(where: { $0.id == failed?.macID }) ?? route.macs.first {
                report.outcome = .unavailable(macName: named.macName)
            }
        }
        return report
    }

    // MARK: The Deadline

    /// Runs `work` and returns what it made, or `nil` once `seconds` have passed. `work` is
    /// then cancelled, which closes the connection it is waiting on, and this returns at
    /// once without waiting for it to wind down. Cancelling the caller cancels `work` too.
    static func within<Value: Sendable>(
        _ seconds: TimeInterval,
        _ work: @escaping @Sendable () async -> Value
    ) async -> Value? {
        guard seconds > 0 else { return nil }
        let race = Race<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                guard race.begin(continuation) else { return }
                let job = Task {
                    let value = await work()
                    race.finish(value)
                }
                let timer = Task {
                    try? await Task.sleep(nanoseconds: UInt64((seconds * 1_000_000_000).rounded()))
                    guard !Task.isCancelled else { return }
                    race.finish(nil)
                }
                race.attach(job: job, timer: timer)
            }
        } onCancel: {
            race.finish(nil)
        }
    }

    /// Whichever of the work and the timer finishes first resumes the caller, once; the
    /// other is cancelled.
    private final class Race<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value?, Never>?
        private var job: Task<Void, Never>?
        private var timer: Task<Void, Never>?
        private var isOver = false

        /// `false` when the caller was cancelled before the race began.
        func begin(_ continuation: CheckedContinuation<Value?, Never>) -> Bool {
            lock.lock()
            if isOver {
                lock.unlock()
                continuation.resume(returning: nil)
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func attach(job: Task<Void, Never>, timer: Task<Void, Never>) {
            lock.lock()
            let over = isOver
            if !over {
                self.job = job
                self.timer = timer
            }
            lock.unlock()
            if over {
                job.cancel()
                timer.cancel()
            }
        }

        func finish(_ value: Value?) {
            lock.lock()
            guard !isOver else {
                lock.unlock()
                return
            }
            isOver = true
            let pending = continuation
            let job = job
            let timer = timer
            continuation = nil
            self.job = nil
            self.timer = nil
            lock.unlock()
            job?.cancel()
            timer?.cancel()
            pending?.resume(returning: value)
        }
    }
}
