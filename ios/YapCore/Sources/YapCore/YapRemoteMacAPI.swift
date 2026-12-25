import Foundation

// The requests behind a paired Mac's session on this iPhone and behind streaming compute,
// the poller that finds which Mac has a session running, and the chunker that cuts a
// dictation into the pieces a stream sends.
//
// Every request goes to one paired Mac, under that Mac's own token, over the transport Yap
// Sync and Paired Mac Compute use. Its addresses are tried in the order `YapPairedMac`
// gives them: the one that worked last, its Bonjour service, the address it reported on the
// local network, then "Away From This Wi-Fi" (Tailscale). An address that accepts no
// connection hands on to the next. One that took the request is never followed by another,
// whatever became of the answer: a second "pause" would resume.
//
// What fails is a `YapComputeFailure`, as with `YapMacComputeAPI`, so a Mac that is busy,
// switched off for compute or out of reach reads the same everywhere.

// MARK: - Timing

public enum YapRemoteMacTiming {
    /// How long one address gets to accept a connection before the next is tried.
    public static let connectTimeout: TimeInterval = YapComputeTiming.connectTimeout
    /// What a Mac is doing: a small answer it has at hand.
    public static let statusTimeout: TimeInterval = 3.0
    /// The same with Quick Catch-Up in it, which the Mac may have to write first.
    public static let catchUpTimeout: TimeInterval = 30.0
    /// Start, stop, pause and mark.
    public static let actionTimeout: TimeInterval = 6.0
    /// What a Mac remembers, for an answer somebody waits for: what is here is enough to answer from.
    public static let makimaSearchTimeout: TimeInterval = 4.0
    /// One piece of audio. A Mac slower than this is not keeping up with speech.
    public static let chunkTimeout: TimeInterval = 4.0
    /// The same for a piece of `audioSeconds`: one that was put together after Stop is larger.
    public static func chunkTimeout(audioSeconds: Double) -> TimeInterval {
        chunkTimeout + max(0, audioSeconds - 2) * 0.2
    }
    /// Dropping a stream is a courtesy to the Mac; nothing waits on it for long.
    public static let cancelTimeout: TimeInterval = 2.0

    /// How often a Mac is asked what it is doing while Yap is in front.
    public static let pollInterval: TimeInterval = 5.0
    /// And while a session of its is being shown, when the clock and latest line matter.
    public static let activePollInterval: TimeInterval = 2.0
    /// A Mac that stops answering keeps its session on screen this long: one missed answer
    /// on a train is not the end of a meeting.
    public static let sessionGrace: TimeInterval = 20.0

    public static func pollInterval(hasActiveSession: Bool) -> TimeInterval {
        hasActiveSession ? activePollInterval : pollInterval
    }
}

// MARK: - Requests

/// The HTTP side of a paired Mac's remote session and of streaming compute.
public struct YapRemoteMacAPI: Sendable {
    private let transport: YapSyncTransport
    /// For what is never sent in the clear, whichever Mac it is: what is selected on it.
    private let sealed: YapSyncTransport
    private let connectTimeout: TimeInterval
    private let routes = RouteMemory()

    public init(transport: YapSyncTransport, connectTimeout: TimeInterval = YapRemoteMacTiming.connectTimeout) {
        self.transport = transport
        // Anything else is a test's, which stands in for the Mac itself.
        sealed = (transport as? YapPhoneSyncE2EETransport)?.requiringEncryption ?? transport
        self.connectTimeout = connectTimeout
    }

    // MARK: Building Requests

    public static let statusPath = "/v1/remote/status"
    public static let actionPath = "/v1/remote/action"
    public static let selectionPath = "/v1/remote/selection"
    public static let makimaSearchPath = "/v1/remote/lyla/search"
    public static let streamChunkPath = "/v1/compute/stream/chunk"
    public static let streamFinishPath = "/v1/compute/stream/finish"
    public static let streamCancelPath = "/v1/compute/stream/cancel"

    /// Catch-Up looks back between a minute and two hours.
    public static func clampedWindow(_ minutes: Int) -> Int {
        min(120, max(1, minutes))
    }

    public static func statusRequest(token: String, windowMinutes: Int = 5, includeCatchUp: Bool = false) -> YapHTTPRequest {
        let query = "windowMinutes=\(clampedWindow(windowMinutes))&includeCatchUp=\(includeCatchUp ? "true" : "false")"
        return YapHTTPRequest(method: "GET", path: "\(statusPath)?\(query)", headers: authorization(token))
    }

    public static func actionRequest(token: String, body: YapRemoteMacActionRequest) throws -> YapHTTPRequest {
        try post(actionPath, token: token, body: body)
    }

    public static func selectionRequest(token: String) -> YapHTTPRequest {
        YapHTTPRequest(method: "GET", path: selectionPath, headers: authorization(token))
    }

    public static func streamChunkRequest(token: String, body: YapComputeStreamChunkRequest) throws -> YapHTTPRequest {
        try post(streamChunkPath, token: token, body: body)
    }

    public static func streamFinishRequest(token: String, body: YapComputeStreamFinishRequest) throws -> YapHTTPRequest {
        try post(streamFinishPath, token: token, body: body)
    }

    public static func streamCancelRequest(token: String, sessionId: String) throws -> YapHTTPRequest {
        try post(streamCancelPath, token: token, body: YapComputeStreamCancelRequest(sessionId: sessionId))
    }

    private static func authorization(_ token: String) -> [String: String] {
        ["Authorization": "Bearer \(token)"]
    }

    private static func post<Body: Encodable>(_ path: String, token: String, body: Body) throws -> YapHTTPRequest {
        var headers = authorization(token)
        headers["Content-Type"] = "application/json"
        return YapHTTPRequest(method: "POST", path: path, headers: headers, body: try encodedBody(body))
    }

    /// A body exactly as it goes to a Mac. `YapAudioStreamChunker` weighs a piece with this
    /// same encoder, so what it counted is what is sent.
    static func encodedBody<Body: Encodable>(_ body: Body) throws -> Data {
        // Base64 is full of slashes. Left as they are, a piece of audio weighs what the
        // chunker counted on, and not a slash more.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(body)
    }

    // MARK: A Mac's Session

    /// `GET /v1/remote/status`: what `mac` is doing right now.
    ///
    /// - Parameters:
    ///   - windowMinutes: how far back Quick Catch-Up looks, when it is asked for.
    ///   - includeCatchUp: have the Mac write Catch-Up into the answer. It can take the
    ///     Mac's language model a while, so the request is given longer.
    ///   - privacyLocked: this iPhone's Privacy Lock, as the store has it at the moment of
    ///     asking. With it on, Catch-Up is not asked for, nothing that was said is decoded
    ///     from the answer, and the status comes back `isPrivacyRedacted`.
    public func fetchRemoteStatus(
        from mac: YapPairedMac,
        windowMinutes: Int = 5,
        includeCatchUp: Bool = false,
        privacyLocked: Bool = false
    ) async throws -> YapRemoteMacStatus {
        // Catch-Up nobody may read is not worth the Mac's while, nor a place on the wire.
        let includeCatchUp = includeCatchUp && !privacyLocked
        let request = Self.statusRequest(token: mac.token, windowMinutes: windowMinutes, includeCatchUp: includeCatchUp)
        let timeout = includeCatchUp ? YapRemoteMacTiming.catchUpTimeout : YapRemoteMacTiming.statusTimeout
        let response = try await exchange(request, with: mac, timeout: timeout)
        let status = try Self.answer(YapRemoteMacStatus.self, in: response, privacyLocked: privacyLocked)
        return Self.filledIn(status, from: mac)
    }

    /// `POST /v1/remote/action`: start a meeting or Ambient Listening, stop, pause or resume, mark the moment, or
    /// ask for Quick Catch-Up of the last `windowMinutes`.
    ///
    /// An answer with `ok: false` is returned, not thrown: the Mac heard the request and
    /// says in `message` why it did not act on it.
    ///
    /// - Parameter privacyLocked: this iPhone's Privacy Lock, as the store has it at the
    ///   moment of asking. The action is sent all the same; with the lock on, nothing that
    ///   was said is decoded from the status in the answer, which comes back
    ///   `isPrivacyRedacted`.
    public func sendRemoteAction(
        _ action: YapRemoteMacActionKind,
        windowMinutes: Int? = nil,
        to mac: YapPairedMac,
        privacyLocked: Bool = false
    ) async throws -> YapRemoteMacActionResponse {
        let body = YapRemoteMacActionRequest(
            action: action,
            windowMinutes: action == .catchUp ? Self.clampedWindow(windowMinutes ?? 5) : nil
        )
        guard let request = try? Self.actionRequest(token: mac.token, body: body) else {
            throw YapComputeFailure.badResponse
        }
        let timeout = action == .catchUp ? YapRemoteMacTiming.catchUpTimeout : YapRemoteMacTiming.actionTimeout
        let response = try await exchange(request, with: mac, timeout: timeout)
        if let failure = YapMacComputeAPI.failure(for: response) {
            // A refusal with a reason in it ("No meeting is running") is still an answer.
            if case .server = failure,
               let refusal = try? YapRemoteMacActionResponse.decode(from: response.body, privacyLocked: privacyLocked),
               !refusal.ok {
                return Self.filledIn(refusal, from: mac)
            }
            throw failure
        }
        let answer = try Self.answer(YapRemoteMacActionResponse.self, in: response, privacyLocked: privacyLocked)
        return Self.filledIn(answer, from: mac)
    }

    // MARK: Reach

    /// `GET /v1/remote/selection`: the text selected on `mac` right now.
    ///
    /// A Mac that hands none over says why, and that is an answer (`.declined`). What is thrown is a
    /// `YapComputeFailure`: `.unsupported` is a Mac from before Reach. A Mac that cannot encrypt is
    /// not asked at all, also when everything else still goes to it in the clear.
    ///
    /// - Parameter isPrivacyLocked: this iPhone's Privacy Lock, read from the store each time. It is
    ///   asked before the Mac is, and again before anything in the answer is decoded.
    public func fetchSelection(
        on mac: YapPairedMac,
        now: @Sendable () -> Date = { Date() },
        isPrivacyLocked: @Sendable () -> Bool
    ) async throws -> YapReachSelectionOutcome {
        guard !isPrivacyLocked() else { return .privacyLocked }
        let askedAt = now()
        let request = Self.selectionRequest(token: mac.token)
        let response = try await exchange(request, with: mac, over: sealed, timeout: YapRemoteMacTiming.actionTimeout)
        guard !isPrivacyLocked() else { return .privacyLocked }
        return try Self.answer(YapReachSelectionResponse.self, in: response).outcome(from: mac, askedAt: askedAt)
    }

    // MARK: What a Mac Remembers

    /// `POST /v1/remote/makima/search`: the lines `mac` has for a question to Makima. Sealed, or not asked. The Mac says no
    /// while its screen, its vault or Privacy Mute is locked, or iPhones may not use it.
    ///
    /// - Parameters:
    ///   - body: what the app made of the question, and what comes back is for the app to read as well.
    ///   - isPrivacyLocked: this iPhone's Privacy Lock, read from the store each time: before the Mac is asked, and
    ///     again before its answer is handed over.
    public func searchForMakima(
        _ body: Data, on mac: YapPairedMac, timeout: TimeInterval = YapRemoteMacTiming.makimaSearchTimeout, isPrivacyLocked: @Sendable () -> Bool
    ) async throws -> Data {
        guard !isPrivacyLocked() else { throw YapComputeFailure.privacyLocked }
        var headers = Self.authorization(mac.token)
        headers["Content-Type"] = "application/json"
        let response = try await exchange(
            YapHTTPRequest(method: "POST", path: Self.makimaSearchPath, headers: headers, body: body), with: mac, over: sealed, timeout: timeout)
        guard !isPrivacyLocked() else { throw YapComputeFailure.privacyLocked }
        if let failure = YapMacComputeAPI.failure(for: response) { throw failure }
        return response.body
    }

    // MARK: Streaming Compute

    /// `POST /v1/compute/stream/chunk`: the next piece of audio in, the words so far out.
    public func sendStreamChunk(
        _ request: YapComputeStreamChunkRequest,
        to mac: YapPairedMac
    ) async throws -> YapComputeStreamChunkResponse {
        guard let http = try? Self.streamChunkRequest(token: mac.token, body: request) else {
            throw YapComputeFailure.badResponse
        }
        // Three bytes of audio are four characters, and a sample is two bytes.
        let seconds = Double(request.audioBase64.utf8.count) * 3 / 8 / Double(max(1, request.sampleRate))
        let response = try await exchange(
            http, with: mac, timeout: YapRemoteMacTiming.chunkTimeout(audioSeconds: seconds))
        return try Self.answer(YapComputeStreamChunkResponse.self, in: response)
    }

    /// `POST /v1/compute/stream/finish`: no more audio is coming; the finished text out.
    ///
    /// - Parameter timeout: how long the Mac gets for its last pass and its polish.
    ///   `YapComputeTiming.budget(audioSeconds:)` is the measure for a long dictation.
    public func finishStream(
        _ request: YapComputeStreamFinishRequest,
        on mac: YapPairedMac,
        timeout: TimeInterval = YapComputeTiming.computeBudget
    ) async throws -> YapComputeStreamFinishResponse {
        guard let http = try? Self.streamFinishRequest(token: mac.token, body: request) else {
            throw YapComputeFailure.badResponse
        }
        let response = try await exchange(http, with: mac, timeout: timeout)
        var answer = try Self.answer(YapComputeStreamFinishResponse.self, in: response)
        if answer.sessionId.isEmpty {
            answer.sessionId = request.sessionId
        }
        return answer
    }

    /// `POST /v1/compute/stream/cancel`: the Mac drops what it holds of the stream. Nothing
    /// is reported back: a Mac that cannot be told forgets the stream by itself.
    public func cancelStream(sessionId: String, on mac: YapPairedMac) async {
        guard let http = try? Self.streamCancelRequest(token: mac.token, sessionId: sessionId) else { return }
        _ = try? await exchange(http, with: mac, timeout: YapRemoteMacTiming.cancelTimeout)
    }

    /// `GET /v1/compute/capabilities`, read for what `YapThinClientOffloadPolicy` asks:
    /// is `mac` in reach, is its compute ready, and does it take streams.
    public func fetchThinClientReadiness(
        of mac: YapPairedMac,
        timeout: TimeInterval = YapComputeTiming.probeTimeout,
        now: @Sendable () -> Date = { Date() }
    ) async -> YapThinClientMacReadiness {
        var readiness = YapThinClientMacReadiness(macID: mac.id, isReachable: false, checkedAt: now())
        let request = YapMacComputeAPI.capabilitiesRequest(token: mac.token)
        guard let response = try? await exchange(request, with: mac, timeout: timeout) else { return readiness }
        readiness.checkedAt = now()
        readiness.isReachable = true
        if let failure = YapMacComputeAPI.failure(for: response) {
            readiness.isBusy = failure == .busy
            return readiness
        }
        guard let capabilities = try? JSONDecoder().decode(YapMacComputeCapabilities.self, from: response.body) else {
            return readiness
        }
        let streams = try? JSONDecoder().decode(YapComputeStreamCapabilities.self, from: response.body)
        readiness.isComputeReady = capabilities.isUsable
        readiness.isBusy = capabilities.busy ?? false
        readiness.supportsStreaming = streams?.supportsStreaming ?? false
        return readiness
    }

    // MARK: Routing

    /// The address `macID` last answered at, to keep as its `lastWorkingEndpoint`.
    public func lastReachedEndpoint(for macID: UUID) -> YapSyncEndpoint? {
        routes.endpoint(for: macID)
    }

    /// How `macID` was last reached: over the local network, or over Tailscale.
    public func lastTransport(for mac: YapPairedMac) -> YapComputeTransport? {
        routes.endpoint(for: mac.id).map { YapComputeTransport.classify($0, mac: mac) }
    }

    /// The addresses of `mac`, the one that answered this API last in front.
    func candidates(for mac: YapPairedMac) -> [YapSyncEndpoint] {
        var seen = Set<YapSyncEndpoint>()
        return ([routes.endpoint(for: mac.id)].compactMap { $0 } + mac.endpointCandidates())
            .filter { seen.insert($0).inserted }
    }

    /// Sends `request` to the first address of `mac` that accepts a connection, and returns
    /// what came back, whatever its status.
    private func exchange(
        _ request: YapHTTPRequest,
        with mac: YapPairedMac,
        over other: YapSyncTransport? = nil,
        timeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        let transport = other ?? transport
        guard !mac.token.isEmpty else { throw YapComputeFailure.unauthorized }
        let candidates = candidates(for: mac)
        guard !candidates.isEmpty else { throw YapComputeFailure.unreachable }
        do {
            let reached = try await YapProximity.walk(
                candidates, timeout: timeout, connectTimeout: connectTimeout,
                isUnreachable: { !($0 is CancellationError) && YapMacComputeAPI.failure(for: $0) == .unreachable }
            ) { endpoint, left, connect in
                do {
                    return try await transport.send(request, to: endpoint, timeout: left, connectTimeout: connect)
                } catch {
                    if !(error is CancellationError), YapMacComputeAPI.failure(for: error) == .unreachable {
                        routes.forget(endpoint, for: mac.id)
                    }
                    throw error
                }
            }
            // It answered, even if only to say no: the address is good.
            routes.remember(reached.endpoint, for: mac.id)
            return reached.answer
        } catch YapProximity.WalkFailure.outOfTime {
            throw YapComputeFailure.timeout
        } catch YapProximity.WalkFailure.unreachable {
            throw YapComputeFailure.unreachable
        } catch {
            if error is CancellationError { throw error }
            throw YapMacComputeAPI.failure(for: error)
        }
    }

    /// What a Mac answered, or the failure its status stands for. With `privacyLocked` a
    /// status in the answer is read without its words.
    private static func answer<Answer: Decodable>(
        _ type: Answer.Type,
        in response: YapHTTPResponse,
        privacyLocked: Bool = false
    ) throws -> Answer {
        if let failure = YapMacComputeAPI.failure(for: response) { throw failure }
        let decoder = YapRemoteMacStatus.decoder(privacyLocked: privacyLocked)
        guard let answer = try? decoder.decode(type, from: response.body) else { throw YapComputeFailure.badResponse }
        return answer
    }

    /// A Mac that leaves out its name or id is the Mac that was asked.
    private static func filledIn(_ status: YapRemoteMacStatus, from mac: YapPairedMac) -> YapRemoteMacStatus {
        var status = status
        if status.macId.isEmpty { status.macId = mac.id.uuidString }
        if status.macName.isEmpty { status.macName = mac.macName }
        return status
    }

    private static func filledIn(_ response: YapRemoteMacActionResponse, from mac: YapPairedMac) -> YapRemoteMacActionResponse {
        var response = response
        response.status = response.status.map { filledIn($0, from: mac) }
        return response
    }

    /// Where each Mac answered last. Shared by every copy of the API it was made for.
    private final class RouteMemory: @unchecked Sendable {
        private let lock = NSLock()
        private var endpoints: [UUID: YapSyncEndpoint] = [:]

        func endpoint(for macID: UUID) -> YapSyncEndpoint? {
            lock.lock()
            defer { lock.unlock() }
            return endpoints[macID]
        }

        func remember(_ endpoint: YapSyncEndpoint, for macID: UUID) {
            lock.lock()
            endpoints[macID] = endpoint
            lock.unlock()
        }

        func forget(_ endpoint: YapSyncEndpoint, for macID: UUID) {
            lock.lock()
            if endpoints[macID] == endpoint {
                endpoints[macID] = nil
            }
            lock.unlock()
        }
    }
}

// MARK: - Finding the Mac With a Session

/// A session running on one paired Mac.
public struct YapRemoteMacSession: Equatable, Identifiable, Sendable {
    /// `YapPairedMac.id`: this iPhone's own id for the Mac.
    public var macID: UUID
    public var macName: String
    public var status: YapRemoteMacStatus
    /// The Mac did not answer just now, and this is what it said a moment ago.
    public var isStale: Bool
    /// The symbol that Mac goes by on this iPhone (`YapPairedMac.resolvedIconSymbolName`),
    /// filled in by whoever knows the paired Macs (`withIcons(of:)`). The Mac itself never
    /// says: `nil` as the poller hands a session over, and its name decides then.
    public var macIconSymbolName: String?

    public init(
        macID: UUID,
        macName: String,
        status: YapRemoteMacStatus,
        isStale: Bool = false,
        macIconSymbolName: String? = nil
    ) {
        self.macID = macID
        self.macName = macName
        self.status = status
        self.isStale = isStale
        self.macIconSymbolName = YapDeviceIconCatalog.validated(macIconSymbolName)
    }

    /// The symbol to draw for the Mac this session is on.
    public var resolvedIconSymbolName: String {
        YapDeviceIconCatalog.resolvedSymbolName(chosen: macIconSymbolName, name: macName)
    }

    /// One id per session: the Mac and when the session began.
    public var id: String {
        "\(macID.uuidString)#\(Int((status.startedAt ?? 0).rounded()))"
    }
}

/// What one round of asking every paired Mac found.
public struct YapRemoteMacPollResult: Equatable, Sendable {
    /// Every Mac with a session running, in the order the Macs are asked.
    public var sessions: [YapRemoteMacSession]
    /// The sessions a Live Activity may show: the switch is on and the session was not
    /// sent away. Meetings first, then Ambient, each in the order of `sessions`.
    public var mirrorCandidates: [YapRemoteMacSession]
    /// Macs that answered with nothing running.
    public var idleMacIDs: [UUID]
    /// Macs that did not give an answer, and why.
    public var failures: [UUID: YapComputeFailure]
    /// `YapRemoteMacStatus.yapperStamp` of the Macs that just answered with one.
    public var yapperStamps: [UUID: Int] = [:]
    /// The preference as it stands after this round: a dismissal is dropped once its
    /// session is over. Save it when `preferenceChanged`.
    public var preference: YapRemoteLiveMirrorPreference
    public var preferenceChanged: Bool

    public init(
        sessions: [YapRemoteMacSession] = [],
        mirrorCandidates: [YapRemoteMacSession] = [],
        idleMacIDs: [UUID] = [],
        failures: [UUID: YapComputeFailure] = [:],
        preference: YapRemoteLiveMirrorPreference = YapRemoteLiveMirrorPreference(),
        preferenceChanged: Bool = false
    ) {
        self.sessions = sessions
        self.mirrorCandidates = mirrorCandidates
        self.idleMacIDs = idleMacIDs
        self.failures = failures
        self.preference = preference
        self.preferenceChanged = preferenceChanged
    }

    /// The one session to show when there is room for one.
    public var mirrored: YapRemoteMacSession? {
        mirrorCandidates.first
    }

    public var hasActiveSession: Bool {
        !sessions.isEmpty
    }
}

/// Asks every paired Mac what it is doing and works out which session, if any, this iPhone
/// shows. It keeps what each Mac said last, so that one answer lost on the way does not
/// take a meeting off the screen. It stores nothing and starts no timer: whoever owns it
/// calls `poll` as often as `YapRemoteMacTiming.pollInterval(hasActiveSession:)` says.
///
/// With this iPhone's Privacy Lock on, nothing a Mac heard is in what `poll` returns or in
/// what the poller keeps, a session it remembers from before the lock came on included.
public actor YapRemoteMacSessionPoller {
    public typealias Fetch = @Sendable (YapPairedMac) async throws -> YapRemoteMacStatus
    /// Whether Privacy Lock is on right now: what the store says, read each time it is asked.
    public typealias PrivacyLock = @Sendable () -> Bool

    private let fetch: Fetch
    private let privacyLocked: PrivacyLock
    private let grace: TimeInterval
    private var lastSeen: [UUID: (session: YapRemoteMacSession, at: Date)] = [:]
    /// Counts the answers taken in between rounds (`note`), and which of them was each Mac's
    /// last. A count and not a time: the iPhone's clock can be set back.
    private var notes = 0
    private var lastNote: [UUID: Int] = [:]
    /// Numbers the controls as they are sent (`beginControl`), and the newest one of which
    /// each Mac's answer was taken in.
    private let controls = ControlCounter()
    private var lastControl: [UUID: Int] = [:]

    private final class ControlCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var last = 0
        func next() -> Int {
            lock.withLock {
                last += 1
                return last
            }
        }
    }

    public init(
        grace: TimeInterval = YapRemoteMacTiming.sessionGrace,
        privacyLocked: @escaping PrivacyLock = { false },
        fetch: @escaping Fetch
    ) {
        self.fetch = fetch
        self.privacyLocked = privacyLocked
        self.grace = grace
    }

    public init(
        api: YapRemoteMacAPI,
        windowMinutes: Int = 5,
        includeCatchUp: Bool = false,
        grace: TimeInterval = YapRemoteMacTiming.sessionGrace,
        privacyLocked: @escaping PrivacyLock = { false }
    ) {
        self.init(grace: grace, privacyLocked: privacyLocked) { mac in
            // Asked as each request is made, so the words are never read under the lock.
            try await api.fetchRemoteStatus(
                from: mac,
                windowMinutes: windowMinutes,
                includeCatchUp: includeCatchUp,
                privacyLocked: privacyLocked()
            )
        }
    }

    /// The Macs that are asked, in order: the ones named in `priority` first, then the rest
    /// by when they were paired. Whether a Mac is used for compute plays no part, only
    /// whether this iPhone still has its token.
    public static func targets(_ macs: [YapPairedMac], priority: [UUID]) -> [YapPairedMac] {
        YapComputeRouter.ordered(macs, priority: priority).filter { !$0.token.isEmpty }
    }

    /// Asks every Mac at once.
    ///
    /// - Parameters:
    ///   - macs: every paired Mac, with its token filled in.
    ///   - priority: `YapComputePreference.macPriorityOrder`.
    public func poll(
        macs: [YapPairedMac],
        priority: [UUID] = [],
        preference: YapRemoteLiveMirrorPreference,
        now: Date = Date()
    ) async -> YapRemoteMacPollResult {
        let targets = Self.targets(macs, priority: priority)
        let notesBefore = notes
        let fetch = fetch
        let privacyLocked = privacyLocked
        var answers: [UUID: Result<YapRemoteMacStatus, YapComputeFailure>] = [:]
        var sawLock = false
        await withTaskGroup(of: (UUID, Result<YapRemoteMacStatus, YapComputeFailure>, Bool).self) { group in
            for mac in targets {
                group.addTask {
                    // Read for each Mac as it is asked and again the moment it answers, not
                    // once for the round: another Mac can keep the round open until the
                    // lock is off again.
                    let lockedWhenAsked = privacyLocked()
                    do {
                        let status = try await fetch(mac)
                        let locked = privacyLocked() || lockedWhenAsked
                        return (mac.id, .success(status.presented(privacyLocked: locked)), locked)
                    } catch {
                        let locked = privacyLocked() || lockedWhenAsked
                        return (mac.id, .failure(YapMacComputeAPI.failure(for: error)), locked)
                    }
                }
            }
            for await (id, answer, locked) in group {
                answers[id] = answer
                sawLock = sawLock || locked
            }
        }

        // A Mac that is no longer paired has nothing to keep.
        let paired = Set(macs.map(\.id))
        lastSeen = lastSeen.filter { paired.contains($0.key) }
        lastNote = lastNote.filter { paired.contains($0.key) }

        // Read once more now that all have answered: a lock that is on counts for what every
        // Mac just said. One that was on at any time in the round counts for what was kept
        // from before it, also when it is off again by now.
        let locked = privacyLocked()
        if locked || sawLock {
            forgetWords()
        }

        var observations: [YapRemoteMacSessionSelector.Observation] = []
        for mac in targets {
            // It answered a control while this round was under way. What the round heard, or
            // did not hear, may be from before that: the control's answer stands, and the
            // next round asks again.
            if let note = lastNote[mac.id], note > notesBefore, let last = lastSeen[mac.id] {
                observations.append(.answered(last.session))
                continue
            }
            switch answers[mac.id] {
            case .success(let answered):
                let status = answered.presented(privacyLocked: locked)
                let session = YapRemoteMacSession(
                    macID: mac.id,
                    macName: status.macName.isEmpty ? mac.macName : status.macName,
                    status: status
                )
                lastSeen[mac.id] = status.hasActiveSession ? (session, now) : nil
                observations.append(.answered(session))
            case .failure(let failure):
                if YapRemoteMacSessionSelector.isPassing(failure),
                   let last = lastSeen[mac.id], now.timeIntervalSince(last.at) <= grace {
                    var session = last.session
                    session.isStale = true
                    observations.append(.remembered(session, failure))
                } else {
                    lastSeen[mac.id] = nil
                    observations.append(.failed(mac.id, failure))
                }
            case nil:
                observations.append(.failed(mac.id, .unreachable))
            }
        }

        var preference = preference
        let pruned = preference.prune(to: macs)
        var result = YapRemoteMacSessionSelector.select(observations, preference: preference)
        result.preferenceChanged = result.preferenceChanged || pruned
        result.yapperStamps = answers.compactMapValues { try? $0.get().yapperStamp }
        return result
    }

    /// The number of a control that is about to be sent, for `note` once it is answered.
    /// Taken before the request is made, and without waiting: two controls are numbered in
    /// the order they were pressed, whichever is answered first.
    public nonisolated func beginControl() -> Int {
        controls.next()
    }

    /// Takes in what a Mac said between two rounds, in its answer to a control. If the next
    /// round gets no answer, this is what is remembered: the session that was just started,
    /// or that there is none any more after a stop.
    ///
    /// Privacy Lock is read here, whatever it was when the control was sent.
    ///
    /// - Parameter generation: the control's number, from `beginControl`.
    /// - Returns: the session as it was kept. `nil` when that Mac has already answered a
    ///   control sent after this one: this answer is from before that, and changes nothing.
    @discardableResult
    public func note(
        _ session: YapRemoteMacSession, generation: Int, at now: Date = Date()
    ) -> YapRemoteMacSession? {
        // Per Mac: an answer from one says nothing about what another was told.
        guard generation >= lastControl[session.macID] ?? 0 else { return nil }
        lastControl[session.macID] = generation
        var session = session
        session.status = session.status.presented(privacyLocked: privacyLocked())
        lastSeen[session.macID] = (session, now)
        notes += 1
        lastNote[session.macID] = notes
        return session
    }

    /// Privacy Lock came on: what is remembered of each session stays, without its words.
    /// Not left to the next round, by which time the lock may be off again.
    public func forgetWords() {
        lastSeen = lastSeen.mapValues { seen in
            var session = seen.session
            session.status = session.status.redacted()
            return (session, seen.at)
        }
    }

    /// Forgets what the Macs said: after unpairing, or when the user signs the feature off.
    /// Not which controls were answered: one still on its way is as old as it was.
    public func reset() {
        lastSeen.removeAll()
        lastNote.removeAll()
    }
}

/// Runs one round of asking after another, for as long as anyone could see what comes of it.
///
/// With Yap on screen that is always. In the background, where a recording can keep Yap running
/// for hours, it is only while a Mac's session is shown: each round may bring peer-to-peer Wi-Fi
/// up to look for a Mac by name, on this iPhone and on every Mac around. With nothing shown the
/// loop ends there, and `start` when Yap comes forward begins it again.
@MainActor
public final class YapRemoteMacPollLoop {
    /// In the background the Macs are asked less often than while Yap is on screen.
    public static let backgroundInterval: TimeInterval = 15
    /// The longest wait between two rounds while nobody answers.
    public static let unansweredInterval: TimeInterval = 60

    private let isInBackground: () -> Bool
    private let showsSession: () -> Bool
    private let unansweredRounds: () -> Int
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let round: () async -> Void
    private var task: Task<Void, Never>?

    /// - Parameters:
    ///   - showsSession: a Mac's session is running, as far as is known, or is on the Lock Screen.
    ///   - unansweredRounds: how many rounds in a row no Mac answered.
    ///   - round: asks every Mac once.
    public init(
        isInBackground: @escaping () -> Bool,
        showsSession: @escaping () -> Bool,
        unansweredRounds: @escaping () -> Int,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        round: @escaping () async -> Void
    ) {
        self.isInBackground = isInBackground
        self.showsSession = showsSession
        self.unansweredRounds = unansweredRounds
        self.sleep = sleep
        self.round = round
    }

    public var isRunning: Bool { task != nil }

    /// Begins with a round, now. Does nothing while it is running.
    public func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard let interval = await self.next() else { break }
                try? await self.sleep(interval)
            }
            // Not when it was stopped: another may have been started since.
            if !Task.isCancelled { self?.task = nil }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    /// One round, and how long to wait after it. `nil`: there is no point in asking.
    private func next() async -> TimeInterval? {
        guard Self.asks(isInBackground: isInBackground(), showsSession: showsSession()) else { return nil }
        await round()
        return Self.interval(
            isInBackground: isInBackground(), showsSession: showsSession(), unansweredRounds: unansweredRounds())
    }

    public nonisolated static func asks(isInBackground: Bool, showsSession: Bool) -> Bool {
        !isInBackground || showsSession
    }

    nonisolated static func interval(isInBackground: Bool, showsSession: Bool, unansweredRounds: Int) -> TimeInterval {
        var interval = YapRemoteMacTiming.pollInterval(hasActiveSession: showsSession)
        if isInBackground { interval = max(interval, backgroundInterval) }
        // Twice as long for each round that went unanswered, up to a minute.
        guard unansweredRounds > 0 else { return interval }
        return min(unansweredInterval, interval * pow(2, Double(min(unansweredRounds, 6))))
    }
}

/// The part of the poller with nothing to wait for: from what each Mac said to what is shown.
public enum YapRemoteMacSessionSelector {
    public enum Observation: Equatable, Sendable {
        /// The Mac answered just now.
        case answered(YapRemoteMacSession)
        /// It did not, and what it said a moment ago still stands.
        case remembered(YapRemoteMacSession, YapComputeFailure)
        case failed(UUID, YapComputeFailure)
    }

    /// A failure that says nothing about the session: the Mac may be recording all the
    /// same. A token it refuses, or a Mac from before all this, is a different matter.
    public static func isPassing(_ failure: YapComputeFailure) -> Bool {
        switch failure {
        case .unreachable, .timeout, .busy: return true
        case .disabled, .unavailable, .unauthorized, .unsupported, .badResponse, .server, .tooLong, .privacyLocked: return false
        }
    }

    /// - Parameter observations: one per Mac, in the order the Macs are asked.
    public static func select(
        _ observations: [Observation],
        preference: YapRemoteLiveMirrorPreference
    ) -> YapRemoteMacPollResult {
        var preference = preference
        var result = YapRemoteMacPollResult()
        for observation in observations {
            switch observation {
            case .answered(let session):
                // Only an answer ends a dismissal: silence is not the end of a session.
                if preference.note(session.status, macID: session.macID.uuidString) {
                    result.preferenceChanged = true
                }
                if session.status.hasActiveSession {
                    result.sessions.append(session)
                } else {
                    result.idleMacIDs.append(session.macID)
                }
            case .remembered(let session, let failure):
                result.failures[session.macID] = failure
                if session.status.hasActiveSession {
                    result.sessions.append(session)
                }
            case .failed(let macID, let failure):
                result.failures[macID] = failure
            }
        }
        let shown = result.sessions.filter { preference.shouldMirror(macID: $0.macID, status: $0.status) }
        // A meeting was started on purpose and Ambient runs all day: the meeting is the one
        // to show when both are going on different Macs.
        result.mirrorCandidates = shown.filter { $0.status.mode == .meeting }
            + shown.filter { $0.status.mode != .meeting }
        result.preference = preference
        return result
    }
}

// MARK: - Cutting Audio Into a Stream

/// Cuts captured audio into the pieces `POST /v1/compute/stream/chunk` takes, and keeps all
/// of it meanwhile.
///
/// The audio goes in as it comes off the microphone: 16 kHz mono floats, any number at a
/// time. What comes out is numbered, 16-bit PCM in Base64, about a second each for a
/// dictation and never more than `Configuration.maxChunkBytes` (128 KB) as a request: the
/// whole JSON body, session id and all, as `YapRemoteMacAPI.streamChunkRequest` writes it.
/// Whatever is fed in also stays in `fallbackSamples`,
/// so if the Mac lets go in the middle of a sentence, this iPhone's own recognizer reads
/// the whole dictation from its first word and nothing has to be said again.
public struct YapAudioStreamChunker: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var sampleRate: Int
        /// How much audio one piece holds.
        public var chunkSeconds: Double
        /// The most one piece may weigh on the wire, in bytes: the whole body of its
        /// request, the Base64 audio and every field around it. Never less than
        /// `minimumMaxChunkBytes`: a smaller limit is raised to that.
        public var maxChunkBytes: Int {
            didSet { maxChunkBytes = max(Self.minimumMaxChunkBytes, maxChunkBytes) }
        }
        /// How much audio is kept for this iPhone to fall back on. Past it the oldest goes.
        public var maxFallbackSeconds: Double

        public static let defaultMaxChunkBytes = 128 * 1024
        /// The least room set aside in a piece for everything that is not audio: the
        /// session id, the sequence number and the JSON that holds them. A stream whose
        /// fields weigh more than this sets aside what they weigh:
        /// `YapAudioStreamChunker.requestEnvelopeBytes`.
        public static let envelopeBytes = 512
        /// The smallest `maxChunkBytes` there is: `envelopeBytes` for the fields and as
        /// much again for sound. Under a kilobyte a piece would be nearly all envelope.
        public static let minimumMaxChunkBytes = 2 * envelopeBytes
        /// One sample is two bytes, and two bytes are four characters of Base64.
        static let base64BytesPerSample = 4

        public init(
            sampleRate: Int = YapComputeAudio.sampleRate,
            chunkSeconds: Double = 1.0,
            maxChunkBytes: Int = Configuration.defaultMaxChunkBytes,
            maxFallbackSeconds: Double = 600
        ) {
            self.sampleRate = max(1, sampleRate)
            self.chunkSeconds = chunkSeconds
            self.maxChunkBytes = max(Self.minimumMaxChunkBytes, maxChunkBytes)
            self.maxFallbackSeconds = maxFallbackSeconds
        }

        /// A dictation is sent a second at a time, so its words show as they are said, and
        /// ten minutes of it are kept. Ambient and a meeting are in no such hurry and run
        /// for hours: two seconds a piece, and the last two minutes kept, which is more
        /// than a Mac ever has still to answer for.
        public static func standard(for mode: YapComputeStreamMode) -> Configuration {
            switch mode {
            case .dictation: return Configuration(chunkSeconds: 1.0, maxFallbackSeconds: 600)
            case .ambient, .meeting: return Configuration(chunkSeconds: 2.0, maxFallbackSeconds: 120)
            }
        }

        /// The most samples a piece can hold inside `maxChunkBytes` when everything in its
        /// request that is not audio weighs `envelopeBytes`: three bytes of audio become
        /// four of Base64, and a sample is two bytes. At least `Configuration.envelopeBytes`
        /// is set aside whatever is passed, and at least one sample is let through, so that
        /// a stream whose fields alone are over the limit still moves (`fits` says so).
        public func maxSamplesPerChunk(envelopeBytes: Int) -> Int {
            let audioBytes = max(0, maxChunkBytes - max(Self.envelopeBytes, envelopeBytes))
            return max(1, (audioBytes / 4) * 3 / 2)
        }

        /// The same for a stream whose fields weigh no more than `Configuration.envelopeBytes`,
        /// as they do under any id Yap makes. No stream holds more in a piece than this.
        public var maxSamplesPerChunk: Int {
            maxSamplesPerChunk(envelopeBytes: Self.envelopeBytes)
        }

        public func samplesPerChunk(envelopeBytes: Int) -> Int {
            let wanted = Int((chunkSeconds * Double(sampleRate)).rounded())
            return max(1, min(wanted, maxSamplesPerChunk(envelopeBytes: envelopeBytes)))
        }

        public var samplesPerChunk: Int {
            samplesPerChunk(envelopeBytes: Self.envelopeBytes)
        }

        /// A request whose fields weigh `envelopeBytes` has room for a sample of audio
        /// inside `maxChunkBytes`. `false` only for a session id about as long as the
        /// limit itself; then no piece can be made small enough.
        public func fits(envelopeBytes: Int) -> Bool {
            maxChunkBytes - max(Self.envelopeBytes, envelopeBytes) >= Self.base64BytesPerSample
        }

        public var maxFallbackSamples: Int {
            max(0, Int((maxFallbackSeconds * Double(sampleRate)).rounded()))
        }
    }

    public let sessionId: String
    public let mode: YapComputeStreamMode
    public let configuration: Configuration
    /// What a piece's request weighs before any audio is in it, in bytes: the JSON of this
    /// stream's own session id, mode and sample rate, measured with the encoder that sends
    /// it, with the longest sequence number there is. No piece's fields weigh more.
    public let requestEnvelopeBytes: Int
    /// How many samples a full piece of this stream holds: `chunkSeconds` of them, or as
    /// many as leave the whole request inside `maxChunkBytes`.
    public let samplesPerChunk: Int

    /// The number the next piece gets. Also how many pieces have been cut.
    public private(set) var nextSeq = 0
    /// Every sample ever fed in.
    public private(set) var totalSampleCount = 0

    /// Audio waiting for enough company to make a piece.
    private var pending: [Float] = []
    private var pendingHasSpeech = false
    /// The audio kept for this iPhone. Allowed to run a little over its limit between
    /// trims, so that a long session is not shifted down on every buffer.
    private var kept: [Float] = []

    public init(
        sessionId: String = UUID().uuidString,
        mode: YapComputeStreamMode = .dictation,
        configuration: Configuration? = nil
    ) {
        let configuration = configuration ?? .standard(for: mode)
        let envelope = Self.requestEnvelopeBytes(sessionId: sessionId, mode: mode, sampleRate: configuration.sampleRate)
        self.sessionId = sessionId
        self.mode = mode
        self.configuration = configuration
        self.requestEnvelopeBytes = envelope
        self.samplesPerChunk = configuration.samplesPerChunk(envelopeBytes: envelope)
    }

    // MARK: What a Piece Weighs

    /// The bytes of `POST /v1/compute/stream/chunk` that are not audio, for a stream with
    /// this id: the request is encoded as it will be sent, with no audio in it. It is
    /// measured at its heaviest, with the longest sequence number and `isSpeech: false`,
    /// so a piece's real request is this and its Base64, or a few bytes under.
    public static func requestEnvelopeBytes(sessionId: String, mode: YapComputeStreamMode, sampleRate: Int) -> Int {
        let empty = YapComputeStreamChunkRequest(
            sessionId: sessionId,
            seq: .max,
            mode: mode,
            format: YapOffloadWireFormat.pcm16k.rawValue,
            sampleRate: sampleRate,
            audioBase64: "",
            isSpeech: false
        )
        if let body = try? YapRemoteMacAPI.encodedBody(empty) {
            return body.count
        }
        // Not reached: a request of strings and numbers always encodes. Were it to be, every
        // byte of the id is counted as the six of a `\u` escape, the most JSON makes of one.
        return Configuration.envelopeBytes + sessionId.utf8.count * 6
    }

    /// Every piece of this stream stays inside `maxChunkBytes` as a request. `false` when
    /// the session id alone leaves no room for a sample; the pieces are then a sample
    /// each, and over the limit by as much as the id is.
    public var fitsMaxChunkBytes: Bool {
        configuration.fits(envelopeBytes: requestEnvelopeBytes)
    }

    // MARK: Feeding Audio In

    /// Takes the next buffer off the microphone and returns the pieces it completed, in
    /// order: none while a piece is still filling, several for a long buffer.
    ///
    /// - Parameter isSpeech: voice was heard in `samples`. A piece is marked as speech when
    ///   any of the audio in it was.
    public mutating func append(_ samples: [Float], isSpeech: Bool = true) -> [YapComputeStreamChunkRequest] {
        guard !samples.isEmpty else { return [] }
        totalSampleCount += samples.count
        keep(samples)

        let size = samplesPerChunk
        var chunks: [YapComputeStreamChunkRequest] = []
        var offset = 0
        while offset < samples.count {
            let take = min(size - pending.count, samples.count - offset)
            pending.append(contentsOf: samples[offset..<(offset + take)])
            pendingHasSpeech = pendingHasSpeech || isSpeech
            offset += take
            if pending.count >= size {
                chunks.append(cut())
            }
        }
        return chunks
    }

    /// The audio left over when the user stops: shorter than a piece, and the last one.
    /// `nil` when the audio ended exactly on a piece.
    public mutating func finish() -> YapComputeStreamChunkRequest? {
        pending.isEmpty ? nil : cut()
    }

    /// The most audio one piece holds once pieces are put together. A Mac takes 30 seconds and
    /// 2 MB in one; this is 1.1 MB.
    public static let mergedChunkSeconds: Double = 25

    /// `pieces`, in as few requests as they fit in. For a dictation that has been stopped:
    /// nobody is watching its words any more, so they say that nothing was spoken in them, and
    /// a Mac adds them without looking at the take so far. `finish` has it read all of it.
    ///
    /// Each goes by the first number that is in it. A Mac takes a gap, and nothing twice.
    public static func merged(
        _ pieces: [YapComputeStreamChunkRequest], maxSeconds: Double = mergedChunkSeconds
    ) -> [YapComputeStreamChunkRequest] {
        var merged: [YapComputeStreamChunkRequest] = []
        var audio = Data()
        var first: YapComputeStreamChunkRequest?
        func close() {
            guard var piece = first else { return }
            piece.audioBase64 = audio.base64EncodedString()
            piece.isSpeech = false
            merged.append(piece)
            audio = Data()
            first = nil
        }
        for piece in pieces {
            // Yap packed it a moment ago, so it is always there.
            let more = piece.audio ?? Data()
            if Double(audio.count + more.count) > maxSeconds * Double(piece.sampleRate) * 2 { close() }
            if first == nil { first = piece }
            audio.append(more)
        }
        close()
        return merged
    }

    private mutating func cut() -> YapComputeStreamChunkRequest {
        let chunk = YapComputeStreamChunkRequest(
            sessionId: sessionId,
            seq: nextSeq,
            mode: mode,
            format: YapOffloadWireFormat.pcm16k.rawValue,
            sampleRate: configuration.sampleRate,
            audioBase64: YapComputeAudio.pcm16(pending).base64EncodedString(),
            isSpeech: pendingHasSpeech
        )
        nextSeq += 1
        pending.removeAll(keepingCapacity: true)
        pendingHasSpeech = false
        return chunk
    }

    // MARK: What This iPhone Keeps

    private mutating func keep(_ samples: [Float]) {
        let limit = configuration.maxFallbackSamples
        guard limit > 0 else { return }
        kept.append(contentsOf: samples)
        // Trimmed back to the limit only once it is an eighth over.
        if kept.count > limit + max(configuration.sampleRate, limit / 8) {
            kept.removeFirst(kept.count - limit)
        }
    }

    /// The audio for this iPhone's own recognizer: all of it, or the latest
    /// `maxFallbackSeconds` of something longer.
    public var fallbackSamples: [Float] {
        let limit = configuration.maxFallbackSamples
        return kept.count > limit ? Array(kept.suffix(limit)) : kept
    }

    /// Samples that are no longer kept: the start of something longer than the limit.
    public var droppedFallbackSampleCount: Int {
        totalSampleCount - min(totalSampleCount, min(kept.count, configuration.maxFallbackSamples))
    }

    /// `fallbackSamples` is everything that was said, from the first sample.
    public var isFallbackComplete: Bool {
        droppedFallbackSampleCount == 0
    }

    /// Samples fed in and not yet in a piece.
    public var pendingSampleCount: Int {
        pending.count
    }

    public var capturedSeconds: Double {
        Double(totalSampleCount) / Double(configuration.sampleRate)
    }

    public var fallbackSeconds: Double {
        Double(min(kept.count, configuration.maxFallbackSamples)) / Double(configuration.sampleRate)
    }
}
