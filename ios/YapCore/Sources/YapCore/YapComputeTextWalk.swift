import Foundation

/// What came of asking the Macs and servers of a route for something their language model writes.
public struct YapComputeTextReport<Answer: Sendable>: Sendable {
    public var answer: Answer?
    /// The one that answered.
    public var node: YapPairedMac?
    /// Those that were asked and did not answer, in order.
    public var attempts: [YapComputeAttempt] = []
    /// The address each that answered was reached at.
    public var reachedEndpoints: [UUID: YapSyncEndpoint] = [:]
    public var transport: YapComputeTransport?
    public var ms = 0
}

/// Offers one request to the Macs and servers of a route, in order, inside one deadline, until one answers.
public struct YapComputeTextWalk: Sendable {
    /// Asks one at an address: its token, how long it has, and how long a connection may take.
    public typealias Ask<Answer> = @Sendable (YapSyncEndpoint, String, TimeInterval, TimeInterval) async -> Result<Answer, YapComputeFailure>

    private let api: YapMacComputeAPI
    private let reachTimeout: TimeInterval
    private let busyRetryDelay: TimeInterval

    public init(
        api: YapMacComputeAPI, reachTimeout: TimeInterval = YapComputeTiming.meetingTitleReachTimeout, busyRetryDelay: TimeInterval = 2
    ) {
        self.api = api
        self.reachTimeout = reachTimeout
        self.busyRetryDelay = busyRetryDelay
    }

    /// - Parameter maySend: asked right before something goes to each of them, and once one was found: Privacy
    ///   Lock may have been switched on since. `false` ends it. Asked once more when an answer came back, which
    ///   is not used then either.
    public func run<Answer: Sendable>(
        route: YapComputeRoute, knownEndpoints: [UUID: YapSyncEndpoint] = [:], unreachable: Set<UUID> = [], deadline: TimeInterval,
        maySend: @Sendable () async -> Bool, ask: @escaping Ask<Answer>
    ) async -> YapComputeTextReport<Answer> {
        let startedAt = Date()
        var report = YapComputeTextReport<Answer>()
        let api = api
        func remaining() -> TimeInterval { deadline - Date().timeIntervalSince(startedAt) }
        defer { report.ms = Int((Date().timeIntervalSince(startedAt) * 1000).rounded()) }

        for mac in route.macs {
            func failed(_ failure: YapComputeFailure, over transport: YapComputeTransport? = nil) {
                report.attempts.append(YapComputeAttempt(macID: mac.id, failure: failure, transport: transport))
            }
            guard await maySend(), remaining() >= YapComputeTiming.minimumAttempt else { break }

            var endpoint = knownEndpoints[mac.id]
            if endpoint == nil, !unreachable.contains(mac.id) {
                let candidates = mac.endpointCandidates()
                let reach = min(YapProximity.budget(reachTimeout, reaching: candidates), remaining())
                let found = await YapComputeOffloader.within(reach) {
                    await api.firstReachable(candidates, timeout: reach)?.endpoint
                }
                endpoint = found ?? nil
            }
            guard let endpoint else {
                failed(.unreachable)
                continue
            }
            let transport = YapComputeTransport.classify(endpoint, mac: mac)
            let token = mac.token
            var answer: Result<Answer, YapComputeFailure> = .failure(.timeout)
            for isRetry in [false, true] {
                if isRetry {
                    guard case .failure(.busy) = answer, remaining() > busyRetryDelay else { break }
                    try? await Task.sleep(nanoseconds: UInt64(busyRetryDelay * 1_000_000_000))
                }
                guard await maySend(), !Task.isCancelled else { return report }
                guard let time = YapComputeTiming.attemptBudget(remaining: remaining(), budget: deadline) else { break }
                answer = await YapComputeOffloader.within(time) {
                    await ask(endpoint, token, time, YapProximity.connectTimeout(YapComputeTiming.connectTimeout, to: endpoint, timeout: time))
                } ?? .failure(.timeout)
            }
            switch answer {
            case .success(let response):
                report.reachedEndpoints[mac.id] = endpoint
                guard await maySend() else {
                    failed(.privacyLocked, over: transport)
                    return report
                }
                report.transport = transport
                report.node = mac
                report.answer = response
                return report
            case .failure(let failure):
                if failure != .unreachable { report.reachedEndpoints[mac.id] = endpoint }
                failed(failure, over: transport)
                // It was given up here, also when the lock is off again by now. The next one is not asked for it.
                if failure == .privacyLocked { return report }
            }
        }
        return report
    }
}
