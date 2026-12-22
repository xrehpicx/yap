import Foundation

/// Seals what a paired iPhone sends its Mac, once the Mac can open it. Every client keeps making
/// the requests it always made, with `Authorization: Bearer <token>`: here the token becomes a
/// key instead of being sent.
///
/// A Mac that has never said it can do this (Build 12) gets exactly the bytes it always got. One
/// that says so is asked with a sealed hello, and the first answer sealed with the pairing's own
/// key pins the pairing: from then on nothing is sent to that Mac in the clear and nothing it
/// says in the clear is believed, whatever anyone on the network claims it can do. Pairing again
/// is a new token, and starts over.
public final class YapPhoneSyncE2EETransport: YapSyncTransport, @unchecked Sendable {
    #if canImport(Network) && canImport(Security)
    /// The one the app uses, so that every client shares what is known about each Mac.
    public static let standard = YapPhoneSyncE2EETransport(
        base: YapNetworkTransport(), pins: YapKeychainTokenStore(account: "e2ee-pin"))
    #endif

    /// What is known about one pairing while the app runs.
    private struct Session {
        /// The run of Yap on the Mac, and how far its clock is ahead of this one.
        var instance: Data
        var offset: Int64
    }

    private struct State {
        var pinned: [Data: Bool] = [:]
        var sessions: [Data: Session] = [:]
        var sequence: UInt64 = 0
        /// Addresses whose last answer said the Mac there can do this.
        var advertised: Set<YapSyncEndpoint> = []
    }

    private static let maxAdvertised = 64
    /// What a Mac may say without the key: that it does not know this iPhone (it cannot prove
    /// that, having forgotten the key), or that the server turned the request away before it was
    /// opened. Only the status is passed on, never a word of what came with it.
    private static let plainRefusals: Set<Int> = [401, 408, 413, 429, 503]

    /// A Mac that could do this, or something pretending to be it, now says it cannot.
    static let noLongerSealed = YapPeerSyncError.server(
        status: 426, message: "Your Mac stopped encrypting sync. Update Yap on your Mac.")

    private let base: YapSyncTransport
    /// Where a pin outlives the app, beside the tokens. Holds the version, under the key's id.
    private let pins: YapSyncTokenStoring
    private let requireEncryption: Bool
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var state = State()

    /// `requireEncryption` never sends a paired request in the clear, even to a Mac that cannot
    /// do anything else.
    public init(
        base: YapSyncTransport, pins: YapSyncTokenStoring, requireEncryption: Bool = false,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.base = base
        self.pins = pins
        self.requireEncryption = requireEncryption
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
        let exchange = Exchange(endpoint: endpoint, timeout: timeout, connectTimeout: connectTimeout)
        // Finding a Mac and pairing with it have no key to be sealed with.
        guard let token = Self.bearerToken(of: request) else { return try await sendPlain(request, exchange) }
        let keys = YapPhoneSyncE2EE.Keys(token: token)

        switch YapPhoneSyncE2EE.route(
            pinned: isPinned(keys), advertised: isAdvertised(endpoint), requireEncryption: requireEncryption)
        {
        case .sealed:
            return try await sendSealed(request, keys, exchange)
        case .offer:
            switch try await hello(keys, exchange) {
            case .ready: return try await sendSealed(request, keys, exchange)
            case .unsupported: return try await sendPlain(request, exchange)
            case .refused(let answer): return answer
            }
        case .plaintext:
            let answer = try await sendPlain(request, exchange)
            // Refused in the clear by a Mac that can do this: it may be that this pairing is
            // sealed already, by another request while this one was on its way, or before the
            // pin was lost. The Mac did nothing with it, so it can be sent again.
            guard answer.status == 401, isPinned(keys) || isAdvertised(endpoint),
                  case .ready = try await hello(keys, exchange) else { return answer }
            return try await sendSealed(request, keys, exchange)
        }
    }

    // MARK: Sending

    /// Where a request goes, and what is left of its time: a hello comes out of the same.
    private struct Exchange {
        let endpoint: YapSyncEndpoint
        let connectTimeout: TimeInterval
        private let timeout: TimeInterval
        private let startedAt = ContinuousClock.now

        init(endpoint: YapSyncEndpoint, timeout: TimeInterval, connectTimeout: TimeInterval) {
            self.endpoint = endpoint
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

    private func sendPlain(_ request: YapHTTPRequest, _ exchange: Exchange) async throws -> YapHTTPResponse {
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
                return try Self.refusal(answer)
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
            pin(keys)
            adopt(header, keys)
            return .ready
        case .plain(let response) where response.status == 404 || response.status == 405:
            noteAdvertisement(false, at: exchange.endpoint)
            return .unsupported
        case .plain(let response):
            return .refused(try Self.refusal(response))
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

    /// What a pinned Mac said in the clear, cut down to what may be passed on.
    private static func refusal(_ answer: YapHTTPResponse) throws -> YapHTTPResponse {
        guard plainRefusals.contains(answer.status) else { throw YapPeerSyncError.badResponse }
        // A Mac from before this says 401 to a header it cannot read. One that can read it says
        // so, and means that it no longer knows this iPhone.
        guard answer.status != 401 || YapPhoneSyncE2EE.isAdvertised(in: answer.headers) else { throw noLongerSealed }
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

    /// The key's id is as long as a UUID, which is what the token store files things under.
    private static func pinID(_ keys: YapPhoneSyncE2EE.Keys) -> UUID {
        keys.id.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    private func isPinned(_ keys: YapPhoneSyncE2EE.Keys) -> Bool {
        if let known = withState({ $0.pinned[keys.id] }) { return known }
        let kept = pins.loadToken(for: Self.pinID(keys)) != nil
        // Another request may have pinned it while this one looked: a pin is never taken back.
        return withState { state in
            let pinned = kept || state.pinned[keys.id] == true
            state.pinned[keys.id] = pinned
            return pinned
        }
    }

    private func pin(_ keys: YapPhoneSyncE2EE.Keys) {
        guard withState({ $0.pinned.updateValue(true, forKey: keys.id) }) != true else { return }
        pins.saveToken(String(YapPhoneSyncE2EE.version), for: Self.pinID(keys))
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
