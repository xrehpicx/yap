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
        let api = api, body = YapComputeMeetingTitleRequest(transcript: transcript)
        let walk = YapComputeTextWalk(api: api, reachTimeout: reachTimeout, busyRetryDelay: busyRetryDelay)
        let found = await walk.run(
            route: route, knownEndpoints: knownEndpoints, unreachable: unreachable, deadline: deadline, maySend: maySend
        ) { await api.meetingTitle($0, token: $1, request: body, timeout: $2, connectTimeout: $3) }
        var report = YapMeetingTitleReport()
        report.title = found.answer?.title
        report.attempts = found.attempts
        report.reachedEndpoints = found.reachedEndpoints
        report.transport = found.transport
        report.ms = found.ms
        return report
    }
}
