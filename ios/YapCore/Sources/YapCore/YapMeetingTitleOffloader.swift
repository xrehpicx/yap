import Foundation

/// What came of asking the paired Macs to name a meeting.
public struct YapMeetingTitleReport: Equatable, Sendable {
    /// As the Mac sent it. `YapMeetingTitle.accepted` decides whether it is used.
    public var title: String?
    /// Macs that were asked and did not answer with one, in order.
    public var attempts: [YapComputeAttempt] = []
    /// The address each Mac that answered was reached at.
    public var reachedEndpoints: [UUID: YapSyncEndpoint] = [:]
    public var transport: YapComputeTransport?
    public var ms = 0

    public init() {}

    /// `ok`, `no_title` from a Mac that had none, `skipped` when none was asked, or why the
    /// last one did not answer.
    public var logResult: String {
        if title != nil { return "ok" }
        if transport != nil { return "no_title" }
        return attempts.last?.failure.logValue ?? "skipped"
    }
}

/// Offers a meeting's transcript to the Macs of a route, in order, inside one deadline, for the
/// first of them to name it.
public struct YapMeetingTitleOffloader: Sendable {
    private let api: YapMacComputeAPI
    private let reachTimeout: TimeInterval
    private let busyRetryDelay: TimeInterval

    /// - Parameter busyRetryDelay: a busy Mac is asked once more after this long. It is often
    ///   only finishing the last words of the very meeting that is to be named.
    public init(
        api: YapMacComputeAPI,
        reachTimeout: TimeInterval = YapComputeTiming.meetingTitleReachTimeout,
        busyRetryDelay: TimeInterval = 2
    ) {
        self.api = api
        self.reachTimeout = reachTimeout
        self.busyRetryDelay = busyRetryDelay
    }

    /// - Parameters:
    ///   - transcript: `YapMeetingTitle.excerpt` of the meeting.
    ///   - knownEndpoints: where a Mac answered a moment ago.
    ///   - unreachable: Macs that were out of reach a moment ago. They are not waited for.
    ///   - maySend: asked right before the transcript goes to each Mac, and once a Mac was
    ///     found: Privacy Lock may have been switched on since. `false` ends it. Asked once more
    ///     when a title came back, which is not used then either.
    public func run(
        route: YapComputeRoute,
        transcript: String,
        knownEndpoints: [UUID: YapSyncEndpoint] = [:],
        unreachable: Set<UUID> = [],
        deadline: TimeInterval = YapComputeTiming.meetingTitleDeadline,
        maySend: @Sendable () async -> Bool
    ) async -> YapMeetingTitleReport {
        let startedAt = Date()
        var report = YapMeetingTitleReport()
        let api = api
        let body = YapComputeMeetingTitleRequest(transcript: transcript)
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
            var answer: Result<YapComputeMeetingTitleResponse, YapComputeFailure> = .failure(.timeout)
            for isRetry in [false, true] {
                if isRetry {
                    guard case .failure(.busy) = answer, remaining() > busyRetryDelay else { break }
                    try? await Task.sleep(nanoseconds: UInt64(busyRetryDelay * 1_000_000_000))
                }
                guard await maySend(), !Task.isCancelled else { return report }
                guard let time = YapComputeTiming.attemptBudget(remaining: remaining(), budget: deadline) else { break }
                answer = await YapComputeOffloader.within(time) {
                    await api.meetingTitle(
                        endpoint, token: token, request: body, timeout: time,
                        connectTimeout: YapProximity.connectTimeout(
                            YapComputeTiming.connectTimeout, to: endpoint, timeout: time))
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
                report.title = response.title
                // One that had no title for it is not asked about by another Mac.
                return report
            case .failure(let failure):
                if failure != .unreachable { report.reachedEndpoints[mac.id] = endpoint }
                failed(failure, over: transport)
            }
        }
        return report
    }
}
