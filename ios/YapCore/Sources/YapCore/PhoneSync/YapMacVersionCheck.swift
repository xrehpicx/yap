import Foundation

/// Whether a paired Mac runs a Yap that may be sent something of the user's.
///
/// Photos and what a Mac does for a meeting go by themselves, not with a sync, and one of them may be
/// the first thing a Mac is sent after Yap starts. So whoever sends them asks here first. A Mac that
/// is not known is asked which Yap it runs, with nothing in the question but this iPhone's version,
/// and only one that can sync with this iPhone is sent the rest.
///
/// What a Mac said counts for the address and the pairing it was asked under. It is forgotten when a
/// request to that Mac fails, since it may have been restarted as another Yap, when it says that the
/// two do not go together, when the Primary Sync Mac changes, and after a while.
public final class YapMacVersionCheck: @unchecked Sendable {
    /// One of the two has to be updated first. Whatever was to be sent was not, or was refused.
    public struct Mismatch: Error, Equatable, Sendable {
        public var requirement: YapPeerUpdateRequirement
    }

    /// The one the app uses, so that what a sync finds out holds for the photos after it.
    public static let standard = YapMacVersionCheck(gate: .strict)
    /// How long an answer counts.
    static let trust: TimeInterval = 10 * 60

    public let gate: YapSyncVersionGate
    public let localPeer: YapSyncPeerInfo

    private struct Key: Hashable {
        var token: String
        var endpoint: YapSyncEndpoint
    }

    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// The ones that may be sent things, and since when that is known.
    private var verified: [Key: Date] = [:]
    /// How often each Mac was forgotten, and how often all of them were. An answer to a question from
    /// before that is about a Mac that may be gone.
    private var forgotten: [String: UInt64] = [:]
    private var resets: UInt64 = 0
    private var listener: (@Sendable (_ token: String, _ requirement: YapPeerUpdateRequirement) -> Void)?

    /// A lenient `gate` asks nothing and lets everything go. A Mac's own refusal counts all the same.
    public init(
        gate: YapSyncVersionGate, localPeer: YapSyncPeerInfo = .thisIPhone,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.gate = gate
        self.localPeer = localPeer
        self.now = now
    }

    /// Told when something that was to be sent finds that the Mac of `token` and this iPhone do not go
    /// together. On any thread.
    public func onMismatch(_ body: @escaping @Sendable (_ token: String, _ requirement: YapPeerUpdateRequirement) -> Void) {
        lock.withLock { listener = body }
    }

    // MARK: What is known

    public func isVerified(_ endpoint: YapSyncEndpoint, token: String) -> Bool {
        guard gate.requiresReportedVersion else { return true }
        let at = lock.withLock { verified[Key(token: token, endpoint: endpoint)] }
        // A clock that was set back does not make it count for longer.
        return at.map { (0..<Self.trust).contains(now().timeIntervalSince($0)) } ?? false
    }

    /// Goes up whenever the Mac of `token` is forgotten. Taken before it is asked something, and
    /// handed to `note` with the answer.
    public func generation(for token: String) -> UInt64 {
        lock.withLock { currentGeneration(for: token) }
    }

    /// With the lock held. Both only go up, so the sum does.
    private func currentGeneration(for token: String) -> UInt64 {
        resets + forgotten[token, default: 0]
    }

    /// Takes in what a Mac says it runs, `nil` for one that says nothing. Returns what has to be
    /// updated, or `nil` when the two go together.
    ///
    /// - Parameter generation: from before the Mac was asked. When it was forgotten since, that the two
    ///   go together is not taken in: `isVerified` says whether it was.
    public func note(
        _ peer: YapSyncPeerInfo?, from endpoint: YapSyncEndpoint, token: String, askedIn generation: UInt64? = nil
    ) -> YapPeerUpdateRequirement? {
        let requirement = YapPeerUpdateRequirement(gate.evaluate(local: localPeer, peer: peer, peerRole: .mac))
        return lock.withLock {
            if let generation, generation != currentGeneration(for: token) { return nil }
            if let requirement {
                forgotten[token, default: 0] += 1
                verified = verified.filter { $0.key.token != token }
                return requirement
            }
            verified[Key(token: token, endpoint: endpoint)] = now()
            return nil
        }
    }

    /// The same for a Mac that refused something because of its version. One of the two is too old
    /// then, whatever this iPhone makes of it.
    public func noteRefusal(by mac: YapSyncPeerInfo, token: String) -> YapPeerUpdateRequirement {
        forget(token: token)
        return YapPeerUpdateRequirement(gate.evaluate(local: localPeer, peer: mac, peerRole: .mac))
            ?? YapPeerUpdateRequirement(
                side: .iPhone, currentVersion: localPeer.appVersion, requiredVersion: mac.minPeerAppVersion)
    }

    /// About every Mac.
    public func forgetAll() {
        lock.withLock {
            resets += 1
            verified = [:]
        }
    }

    /// About the Mac of `token`, at every address. For whoever sent it something without `send`, and
    /// had that fail: it may be back as another Yap.
    public func forget(token: String) {
        lock.withLock {
            forgotten[token, default: 0] += 1
            verified = verified.filter { $0.key.token != token }
        }
    }

    private func mismatch(_ requirement: YapPeerUpdateRequirement, token: String) -> Mismatch {
        lock.withLock { listener }?(token, requirement)
        return Mismatch(requirement: requirement)
    }

    // MARK: Sending

    /// `request` with what this iPhone runs in its headers.
    func identified(_ request: YapHTTPRequest) -> YapHTTPRequest {
        var request = request
        request.headers.merge(localPeer.headers) { own, _ in own }
        return request
    }

    /// Asks the Mac at `endpoint` which Yap it runs, unless that is known. Throws a `Mismatch` when it
    /// may not be sent anything, and what went wrong when that could not be found out.
    ///
    /// A Mac that is forgotten while it is asked is asked once more, and no more than that.
    func verify(
        _ endpoint: YapSyncEndpoint, token: String, over transport: YapSyncTransport,
        timeout: TimeInterval, connectTimeout: TimeInterval
    ) async throws {
        let startedAt = ContinuousClock.now
        for _ in 0..<2 {
            guard !isVerified(endpoint, token: token) else { return }
            let left = timeout - (ContinuousClock.now - startedAt) / .seconds(1)
            guard left > 0 else { throw YapPeerSyncError.unreachable("No answer in time.") }
            let limit = min(left, YapPeerSyncClient.updateTimeout)
            let generation = generation(for: token)
            let report: YapMacUpdateReport?
            do {
                let response = try await transport.send(
                    identified(YapPeerSyncClient.macUpdateRequest("GET", YapMacUpdateReport.statusPath, token: token)),
                    to: endpoint, timeout: limit, connectTimeout: min(limit, connectTimeout))
                report = try YapPeerSyncClient.macUpdateReport(in: response)
            } catch YapPeerSyncError.timedOut {
                // `.timedOut` means that what was asked may have been done. It was never sent.
                throw YapPeerSyncError.unreachable("No answer in time.")
            }
            if let requirement = note(report?.peer, from: endpoint, token: token, askedIn: generation) {
                throw mismatch(requirement, token: token)
            }
        }
        try requireVerified(endpoint, token: token)
    }

    /// Throws for a Mac that was forgotten since it was asked. Nothing was sent to it.
    private func requireVerified(_ endpoint: YapSyncEndpoint, token: String) throws {
        guard isVerified(endpoint, token: token) else {
            throw YapPeerSyncError.unreachable("Your Mac may have restarted.")
        }
    }

    /// Sends `request` to a Mac that has been verified.
    func deliver(
        _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, token: String, over transport: YapSyncTransport,
        timeout: TimeInterval, connectTimeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        let response: YapHTTPResponse
        do {
            response = try await transport.send(
                identified(request), to: endpoint, timeout: timeout, connectTimeout: connectTimeout)
        } catch {
            forget(token: token)
            throw error
        }
        if response.status == 426, let refusal = YapSyncUpdateRequired(body: response.body) {
            throw mismatch(noteRefusal(by: refusal.peer, token: token), token: token)
        }
        return response
    }

    /// Sends `request`, which has something of the user's in it, once the Mac is verified. Both come
    /// out of `timeout`.
    ///
    /// - Parameter mayGo: asked once more right before it goes, since asking the Mac takes a moment
    ///   and Privacy Lock may have come on in it. Throws when it is not to go.
    func send(
        _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, token: String, over transport: YapSyncTransport,
        timeout: TimeInterval, connectTimeout: TimeInterval, mayGo: () throws -> Void
    ) async throws -> YapHTTPResponse {
        var left = timeout
        if !isVerified(endpoint, token: token) {
            let startedAt = ContinuousClock.now
            try await verify(
                endpoint, token: token, over: transport, timeout: timeout, connectTimeout: connectTimeout)
            left -= (ContinuousClock.now - startedAt) / .seconds(1)
            guard left > 0 else { throw YapPeerSyncError.unreachable("No answer in time.") }
        }
        try Task.checkCancellation()
        try mayGo()
        try requireVerified(endpoint, token: token)
        return try await deliver(
            request, to: endpoint, token: token, over: transport, timeout: left,
            connectTimeout: min(left, connectTimeout))
    }
}
