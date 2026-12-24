import Foundation

/// Remembers which pairings have been encrypted, so that they are never anything else again.
/// Not being able to tell is an error of its own here, never a "no".
public protocol YapE2EEPinStoring: Sendable {
    func hasPin(_ id: UUID) throws -> Bool
    /// Returns once the pin is kept for good. One that is there already is not touched.
    func savePin(_ id: UUID) throws
}

/// Seals what a paired iPhone sends its Mac, once the Mac can open it. Every client keeps making
/// the requests it always made, with `Authorization: Bearer <token>`: here the token becomes a
/// key instead of being sent.
///
/// A Mac that has never said it can do this (Build 12) gets exactly the bytes it always got. One
/// that says so is asked with a sealed hello, and the first answer sealed with the pairing's own
/// key pins the pairing: from then on nothing is sent to that Mac in the clear and nothing it
/// says in the clear is believed, whatever anyone on the network claims it can do. Pairing again
/// is a new token, and starts over.
///
/// All of that is for a Mac at an address. One that is found nearby (`YapSyncEndpoint.isNearby`)
/// can be anybody, so it gets nothing in the clear, whatever is known about the pairing. Nor
/// does one whose pairing was made over v2: that is pinned before it is first used.
public final class YapPhoneSyncE2EETransport: YapSealingTransport, @unchecked Sendable {
    #if canImport(Network) && canImport(Security)
    /// The one the app uses, so that every client shares what is known about each Mac.
    public static let standard = YapPhoneSyncE2EETransport(
        base: YapNetworkTransport(), pins: YapKeychainPinStore(), identity: .thisIPhone)
    #endif

    /// What is known about one pairing while the app runs.
    private struct Session {
        /// The run of Yap on the Mac, and how far its clock is ahead of this one.
        var instance: Data
        var offset: Int64
    }

    private enum Pin {
        /// The pin store was asked, and has none.
        case absent
        /// The Mac has proved it holds the key, and that could not be written down yet.
        case unsaved
        case saved
    }

    private struct State {
        /// Only what is known: a pairing whose pin could not be read is not in here.
        var pins: [Data: Pin] = [:]
        var sessions: [Data: Session] = [:]
        var sequence: UInt64 = 0
        /// Addresses whose last answer said the Mac there can do this.
        var advertised: Set<YapSyncEndpoint> = []
    }

    private static let maxAdvertised = 64
    /// What a Mac may say without the key: that the server turned the request away before it was
    /// opened. Only the status is passed on, never a word of what came with it. 401 is one of
    /// these only until the pairing is pinned.
    private static let plainRefusals: Set<Int> = [401, 408, 413, 429, 503]

    /// A Mac that could do this, or something pretending to be it, now says it cannot.
    static let noLongerSealed = YapPeerSyncError.server(
        status: 426, message: "Your Mac stopped encrypting sync. Update Yap on your Mac.")

    /// Whether the pairing has to be sealed cannot be read, or cannot be written down. Nothing is
    /// sent until it can: to carry on would be to forget it, now or at the next launch.
    static let pinUnavailable = YapPeerSyncError.server(
        status: 0, message: "Yap couldn't check this pairing in the Keychain. Unlock your iPhone and try again.")

    private let base: YapSyncTransport
    /// Where a pin outlives the app, under the key's id.
    private let pins: YapE2EEPinStoring
    private let requireEncryption: Bool
    /// Which Yap this is, said with every request to a paired Mac and inside the seal, so that the
    /// Mac knows whom it can sync with. `nil` says nothing, as a Yap from before this does.
    private let identity: YapSyncPeerInfo?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var state = State()

    /// `requireEncryption` never sends a paired request in the clear, even to a Mac that cannot
    /// do anything else.
    public init(
        base: YapSyncTransport, pins: YapE2EEPinStoring, requireEncryption: Bool = false,
        identity: YapSyncPeerInfo? = nil, now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.base = base
        self.pins = pins
        self.requireEncryption = requireEncryption
        self.identity = identity
        self.now = now
    }

    public func send(
        _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        try await send(request, to: endpoint, timeout: timeout, connectTimeout: timeout)
    }

    public func send(
        _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval, connectTimeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        try await send(
            request, Exchange(
                endpoint: endpoint, timeout: timeout, connectTimeout: connectTimeout, requireEncryption: requireEncryption))
    }

    /// This transport for what may never be sent in the clear, whoever the Mac is and wherever it
    /// was found. What is known about each pairing is shared with everything else that is sent.
    public var requiringEncryption: YapSyncTransport { Strict(transport: self) }

    private struct Strict: YapSyncTransport {
        let transport: YapPhoneSyncE2EETransport

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try await send(request, to: endpoint, timeout: timeout, connectTimeout: timeout)
        }

        func send(
            _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval, connectTimeout: TimeInterval
        ) async throws -> YapHTTPResponse {
            // Without a token there is no key, and such a request goes out as it is.
            guard bearerToken(of: request) != nil else { throw noLongerSealed }
            return try await transport.send(
                request, Exchange(endpoint: endpoint, timeout: timeout, connectTimeout: connectTimeout, requireEncryption: true))
        }
    }

    private func send(_ request: YapHTTPRequest, _ exchange: Exchange) async throws -> YapHTTPResponse {
        // Finding a Mac and pairing with it have no key to be sealed with.
        guard let token = Self.bearerToken(of: request) else { return try await deliver(request, exchange) }
        var request = request
        if let identity { request.headers.merge(identity.headers) { own, _ in own } }
        let keys = YapPhoneSyncE2EE.Keys(token: token)
        let pinned = try isPinned(keys)

        switch YapPhoneSyncE2EE.route(
            pinned: pinned, advertised: isAdvertised(exchange.endpoint),
            requireEncryption: exchange.requireEncryption || exchange.endpoint.isNearby)
        {
        case .sealed:
            do {
                return try await sendSealed(request, keys, exchange)
            } catch let error as YapPeerSyncError where error == Self.noLongerSealed && !pinned && !exchange.requireEncryption {
                // A Mac from before this, or not the Mac. Nothing was asked of it but that, so
                // the next address, where it may be spoken to as before, can be tried.
                throw YapPeerSyncError.unreachable("This Mac can't encrypt sync nearby.")
            }
        case .offer:
            switch try await hello(keys, exchange) {
            case .ready: return try await sendSealed(request, keys, exchange)
            case .unsupported:
                guard let answer = try await sendPlain(request, keys, exchange) else { throw Self.noLongerSealed }
                return answer
            case .refused(let answer): return answer
            }
        case .plaintext:
            guard let answer = try await sendPlain(request, keys, exchange) else {
                return try await sendSealed(request, keys, exchange)
            }
            guard answer.status == 401 || answer.status == 403 else { return answer }
            // Refused in the clear by a Mac that can do this: it may be that this pairing is
            // sealed already, by another request while this one was on its way, or before the
            // pin was lost. The Mac did nothing with it, so it can be sent again.
            if answer.status == 401, try isPinned(keys) || isAdvertised(exchange.endpoint),
               case .ready = try await hello(keys, exchange) {
                return try await sendSealed(request, keys, exchange)
            }
            guard try !mustSeal(keys, exchange) else { throw YapPeerSyncError.unauthenticatedRefusal }
            return answer
        }
    }

    public func requireSealing(token: String) throws {
        try pin(YapPhoneSyncE2EE.Keys(token: token))
    }

    // MARK: Sending

    /// Where a request goes, and what is left of its time: a hello comes out of the same.
    private struct Exchange {
        let endpoint: YapSyncEndpoint
        let connectTimeout: TimeInterval
        let requireEncryption: Bool
        private let timeout: TimeInterval
        private let startedAt = ContinuousClock.now

        init(endpoint: YapSyncEndpoint, timeout: TimeInterval, connectTimeout: TimeInterval, requireEncryption: Bool) {
            self.endpoint = endpoint
            self.requireEncryption = requireEncryption
            self.timeout = timeout
            self.connectTimeout = connectTimeout
        }

        /// Throws `.unreachable` when there is none, since nothing has been asked of the Mac.
        func remaining() throws -> TimeInterval {
            let elapsed = (ContinuousClock.now - startedAt).components
            let left = timeout - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18
            guard left > 0 else { throw YapPeerSyncError.unreachable("No answer in time.") }
            return left
        }
    }

    private enum Answer {
        case sealed(YapPhoneSyncE2EE.Header, YapPhoneSyncE2EE.Frame)
        /// Anything this pairing's key does not open. Not to be believed.
        case plain(YapHTTPResponse)
    }

    private enum Hello {
        case ready
        /// No such thing here: a Mac from before this.
        case unsupported
        case refused(YapHTTPResponse)
    }

    /// Sends the token and all that comes with it in the clear: the only place that does. What
    /// is known about the pairing is looked at again here, since another request may have pinned
    /// it after this was decided on. Then nothing is sent, and it returns `nil`.
    private func sendPlain(
        _ request: YapHTTPRequest, _ keys: YapPhoneSyncE2EE.Keys, _ exchange: Exchange
    ) async throws -> YapHTTPResponse? {
        guard try !mustSeal(keys, exchange) else { return nil }
        return try await deliver(request, exchange)
    }

    private func deliver(_ request: YapHTTPRequest, _ exchange: Exchange) async throws -> YapHTTPResponse {
        let left = try exchange.remaining()
        let answer = try await base.send(
            request, to: exchange.endpoint, timeout: left, connectTimeout: min(left, exchange.connectTimeout))
        noteAdvertisement(YapPhoneSyncE2EE.isAdvertised(in: answer.headers), at: exchange.endpoint)
        return answer
    }

    private func sendSealed(
        _ request: YapHTTPRequest, _ keys: YapPhoneSyncE2EE.Keys, _ exchange: Exchange
    ) async throws -> YapHTTPResponse {
        // Twice, since a Mac that was started again, or whose clock is far from this one, says
        // so instead of doing what was asked.
        for _ in 0..<2 {
            // A pin that could not be written down before has to be now.
            if withState({ $0.pins[keys.id] == .unsaved }) { try pin(keys) }
            if session(keys) == nil {
                switch try await hello(keys, exchange) {
                case .ready: break
                case .unsupported: throw Self.noLongerSealed
                case .refused(let answer): return answer
                }
            }
            switch try await seal(request, keys, exchange) {
            case .sealed(let header, _) where header.kind == .resync:
                adopt(header, keys)
            case .sealed(_, let frame):
                return YapHTTPResponse(status: frame.status, headers: frame.headers, body: frame.body)
            case .plain(let answer):
                return try refusal(answer, keys, exchange)
            }
        }
        throw YapPeerSyncError.badResponse
    }

    private func hello(_ keys: YapPhoneSyncE2EE.Keys, _ exchange: Exchange) async throws -> Hello {
        let answer: Answer
        do {
            answer = try await seal(
                YapHTTPRequest(method: "POST", path: YapPhoneSyncE2EE.helloPath), keys, exchange)
        } catch YapPeerSyncError.timedOut {
            // `.timedOut` means that what was asked may have been done. It was never sent.
            throw YapPeerSyncError.unreachable("No answer in time.")
        }
        switch answer {
        case .sealed(let header, _):
            try pin(keys)
            adopt(header, keys)
            return .ready
        case .plain(let response) where response.status == 404 || response.status == 405:
            noteAdvertisement(false, at: exchange.endpoint)
            return .unsupported
        case .plain(let response):
            return .refused(try refusal(response, keys, exchange))
        }
    }

    private func seal(
        _ request: YapHTTPRequest, _ keys: YapPhoneSyncE2EE.Keys, _ exchange: Exchange
    ) async throws -> Answer {
        let left = try exchange.remaining()
        var context = YapPhoneSyncE2EE.Context(method: request.method, target: request.path)
        let header = nextHeader(keys)
        guard let sealed = try? YapPhoneSyncE2EE.seal(
            YapPhoneSyncE2EE.Frame(headers: Self.sealedHeaders(of: request), body: request.body),
            header: header, context: context, keys: keys)
        else { throw YapPeerSyncError.badResponse }

        let answer = try await base.send(
            YapHTTPRequest(
                method: request.method, path: request.path,
                headers: ["Authorization": YapPhoneSyncE2EE.Header.authorization(sealed.header)], body: sealed.body),
            to: exchange.endpoint, timeout: left, connectTimeout: min(left, exchange.connectTimeout))

        context.requestSalt = header.salt
        guard answer.status == 200, let envelope = try? YapPhoneSyncE2EE.envelope(inAnswer: answer.body),
              let opened = try? YapPhoneSyncE2EE.open(envelope, direction: .toPhone, context: context, keys: keys)
        else { return .plain(answer) }
        return .sealed(opened.header, opened.frame)
    }

    /// What a Mac said in the clear to a sealed request, cut down to what may be passed on.
    private func refusal(
        _ answer: YapHTTPResponse, _ keys: YapPhoneSyncE2EE.Keys, _ exchange: Exchange
    ) throws -> YapHTTPResponse {
        guard Self.plainRefusals.contains(answer.status) else { throw YapPeerSyncError.badResponse }
        if answer.status == 401 {
            // A Mac from before this says 401 to a header it cannot read. One that can read it
            // says so, and means that it does not know this iPhone.
            guard YapPhoneSyncE2EE.isAdvertised(in: answer.headers) else { throw Self.noLongerSealed }
            // A Mac that has forgotten the key cannot prove that it has, and neither can anyone
            // pretending. An app told 401 forgets the pairing, so it is not told that.
            guard try !mustSeal(keys, exchange) else { throw YapPeerSyncError.unauthenticatedRefusal }
        }
        return YapHTTPResponse(status: answer.status)
    }

    private static func bearerToken(of request: YapHTTPRequest) -> String? {
        guard let value = request.headers.first(where: { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame })?.value
        else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else { return nil }
        return String(parts[1])
    }

    /// The headers the Mac would have read in the clear, but for the token.
    private static func sealedHeaders(of request: YapHTTPRequest) -> [String: String] {
        var headers: [String: String] = [:]
        for (name, value) in request.headers { headers[name.lowercased()] = value }
        headers["authorization"] = nil
        // As `YapHTTPRequest.serialized` writes it.
        if request.method != "GET" || !request.body.isEmpty { headers["content-type"] = "application/json" }
        return headers
    }

    // MARK: What is known

    private func withState<Value>(_ body: (inout State) -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    /// The key's id is as long as a UUID, which is what the pin store files things under.
    private static func pinID(_ keys: YapPhoneSyncE2EE.Keys) -> UUID {
        keys.id.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// Throws when the pin cannot be read, and remembers nothing then: the next request asks
    /// again.
    private func isPinned(_ keys: YapPhoneSyncE2EE.Keys) throws -> Bool {
        if let known = withState({ $0.pins[keys.id] }) { return known != .absent }
        let kept: Bool
        do { kept = try pins.hasPin(Self.pinID(keys)) } catch { throw Self.pinUnavailable }
        // Another request may have pinned it while this one looked: a pin is never taken back.
        return withState { state in
            if state.pins[keys.id] == nil { state.pins[keys.id] = kept ? .saved : .absent }
            return state.pins[keys.id] != .absent
        }
    }

    private func mustSeal(_ keys: YapPhoneSyncE2EE.Keys, _ exchange: Exchange) throws -> Bool {
        try exchange.requireEncryption || exchange.endpoint.isNearby || isPinned(keys)
    }

    /// From here on the pairing is sealed, whether or not that can be written down. Throws when
    /// it cannot, before anything is sealed: the Mac then holds the iPhone to nothing that the
    /// iPhone would have forgotten at its next launch.
    private func pin(_ keys: YapPhoneSyncE2EE.Keys) throws {
        let isSaved = withState { state in
            if state.pins[keys.id] != .saved { state.pins[keys.id] = .unsaved }
            return state.pins[keys.id] == .saved
        }
        guard !isSaved else { return }
        do { try pins.savePin(Self.pinID(keys)) } catch { throw Self.pinUnavailable }
        withState { $0.pins[keys.id] = .saved }
    }

    private func isAdvertised(_ endpoint: YapSyncEndpoint) -> Bool {
        withState { $0.advertised.contains(endpoint) }
    }

    private func noteAdvertisement(_ advertised: Bool, at endpoint: YapSyncEndpoint) {
        withState { state in
            if !advertised {
                state.advertised.remove(endpoint)
            } else if state.advertised.contains(endpoint) || state.advertised.count < Self.maxAdvertised {
                state.advertised.insert(endpoint)
            }
        }
    }

    private func session(_ keys: YapPhoneSyncE2EE.Keys) -> Session? {
        withState { $0.sessions[keys.id] }
    }

    /// Takes the Mac's own word, sealed, for which run of Yap it is and what time it has.
    private func adopt(_ header: YapPhoneSyncE2EE.Header, _ keys: YapPhoneSyncE2EE.Keys) {
        let here = Int64(YapPhoneSyncE2EE.milliseconds(now()))
        let there = Int64(clamping: header.timestamp)
        withState { $0.sessions[keys.id] = Session(instance: header.instance, offset: there - here) }
    }

    private func nextHeader(_ keys: YapPhoneSyncE2EE.Keys) -> YapPhoneSyncE2EE.Header {
        let here = Int64(YapPhoneSyncE2EE.milliseconds(now()))
        return withState { state in
            state.sequence += 1
            let session = state.sessions[keys.id]
            return YapPhoneSyncE2EE.Header(
                direction: .toMac, keys: keys,
                instance: session?.instance ?? YapPhoneSyncE2EE.Header.unknownInstance,
                sequence: state.sequence, timestamp: UInt64(max(0, here.addingReportingOverflow(session?.offset ?? 0).partialValue)))
        }
    }
}
