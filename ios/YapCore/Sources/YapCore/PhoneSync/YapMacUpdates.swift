import Foundation

// Updating the paired Mac from here, and knowing when that is needed. What is compared is in
// `PureYap/YapSyncVersionGate.swift`, which the Mac has as well.

public extension YapSyncPeerInfo {
    /// This iPhone, as it describes itself to a Mac.
    static let thisIPhone: YapSyncPeerInfo = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return .current(role: .iPhone, appVersion: build.isEmpty ? version : "\(version) (\(build))")
    }()
}

// MARK: - Asking the Mac

public extension YapPeerSyncClient {
    static let updateTimeout: TimeInterval = 8

    /// `GET /v1/update/status`: which Yap the Mac runs, and how its update is doing. This is what is
    /// asked before a sync, with nothing in it but this iPhone's version. `nil` from a Mac from before
    /// there was such a thing.
    func macUpdateStatus(_ endpoint: YapSyncEndpoint, token: String) async throws -> YapMacUpdateReport? {
        try await macUpdate("GET", YapMacUpdateReport.statusPath, endpoint, token: token)
    }

    /// `POST /v1/update/trigger`: the Mac looks for an update and installs it, checking it the way it
    /// always does. `nil` from a Mac that cannot be asked.
    func triggerMacUpdate(_ endpoint: YapSyncEndpoint, token: String) async throws -> YapMacUpdateReport? {
        try await macUpdate("POST", YapMacUpdateReport.triggerPath, endpoint, token: token)
    }

    private func macUpdate(
        _ method: String, _ path: String, _ endpoint: YapSyncEndpoint, token: String
    ) async throws -> YapMacUpdateReport? {
        let response = try await transport.send(
            Self.macUpdateRequest(method, path, token: token), to: endpoint, timeout: min(timeout, Self.updateTimeout))
        return try Self.macUpdateReport(in: response)
    }

    internal static func macUpdateRequest(_ method: String, _ path: String, token: String) -> YapHTTPRequest {
        YapHTTPRequest(method: method, path: path, headers: ["Authorization": "Bearer \(token)"])
    }

    /// `nil` from a Mac that has no such thing.
    internal static func macUpdateReport(in response: YapHTTPResponse) throws -> YapMacUpdateReport? {
        if [404, 405, 501].contains(response.status) { return nil }
        try check(response)
        guard let report = try? JSONDecoder().decode(YapMacUpdateReport.self, from: response.body) else {
            throw YapPeerSyncError.badResponse
        }
        return report
    }
}

// MARK: - What Has to Be Updated

/// Why nothing is synced with the Primary Sync Mac, and what to do about it.
public struct YapPeerUpdateRequirement: Equatable, Sendable {
    public enum Side: Equatable, Sendable {
        case mac
        case iPhone
    }

    public var side: Side
    /// What that side runs now. `nil` when it did not say.
    public var currentVersion: String?
    public var requiredVersion: String?
    /// The Mac can be told to update itself from here.
    public var canTriggerRemoteUpdate: Bool

    public static let testFlight = URL(string: "https://testflight.apple.com/join/W7StHH3n")!

    public init(side: Side, currentVersion: String?, requiredVersion: String?, canTriggerRemoteUpdate: Bool = false) {
        self.side = side
        self.currentVersion = currentVersion
        self.requiredVersion = requiredVersion
        self.canTriggerRemoteUpdate = canTriggerRemoteUpdate
    }

    /// `nil` when the two can sync.
    public init?(_ result: YapSyncCompatibility) {
        switch result {
        case .compatible:
            return nil
        case .peerTooOld(_, let version, let required, let canTrigger):
            self.init(
                side: .mac, currentVersion: version, requiredVersion: required, canTriggerRemoteUpdate: canTrigger)
        case .selfTooOld(_, let version, let required):
            self.init(side: .iPhone, currentVersion: version, requiredVersion: required)
        }
    }

    public var title: String {
        side == .mac ? "Mac Needs Update" : "Update Yap on iPhone"
    }

    public func detail(macName: String) -> String {
        let required = requiredVersion.map { "Yap \($0) or later" } ?? "a newer Yap"
        switch side {
        case .mac:
            // A Mac that says nothing is from before the first release that does.
            let current = currentVersion.map { "Yap \($0)" } ?? "a version of Yap from before \(YapSyncVersionGate.requiredMacVersion)"
            return "\(macName) has \(current). Syncing needs \(required), so it is paused. Nothing is lost."
        case .iPhone:
            let current = currentVersion.map { "This iPhone has Yap \($0). " } ?? ""
            return "\(current)Syncing with \(macName) needs \(required), so it is paused. Nothing is lost."
        }
    }

    /// For a Mac that cannot be told from here.
    public static let macInstruction = "Open Yap on your Mac and choose Check for Updates."
}

// MARK: - Following the Update

/// How an update of the Mac that was started here is doing.
public enum YapRemoteMacUpdateState: Equatable, Sendable {
    case idle
    case checking
    case downloading(version: String?, progress: Double?)
    /// Installing: the Mac restarts Yap, or is about to.
    case restarting(String)
    case upToDate(version: String)
    case updated(version: String)
    case failed(String)
    /// This Mac has to be updated on the Mac.
    case unsupported

    public var isWorking: Bool {
        switch self {
        case .checking, .downloading, .restarting: return true
        case .idle, .upToDate, .updated, .failed, .unsupported: return false
        }
    }

    /// `nil` when there is nothing to say.
    public var label: String? {
        switch self {
        case .idle: return nil
        case .checking: return "Checking…"
        case .downloading(let version, let progress):
            let name = version.map { "Downloading \($0)…" } ?? "Downloading…"
            guard let progress, progress > 0 else { return name }
            return "\(name) \(Int((progress * 100).rounded()))%"
        case .restarting(let message): return message
        case .upToDate(let version): return "Up to date · Yap \(version)"
        case .updated(let version): return "Updated to Yap \(version)"
        case .failed(let message): return message
        case .unsupported: return YapPeerUpdateRequirement.macInstruction
        }
    }
}

/// Turns what the Mac answers, one time after another, into what is shown. The Mac goes away in the
/// middle of this: it restarts. Counts answers and not time, since iOS may suspend Yap in between.
public struct YapRemoteMacUpdateTracker: Sendable {
    public static let restarting = "Restarting Mac to finish update…"
    static let unreachable = "Couldn’t reach your Mac."
    static let didNotReturn = "Your Mac hasn’t come back yet. Open Yap on it to see how the update went."
    static let didNotTake = "Your Mac restarted without the update. Open Yap on it to see why."
    static let maxSilent = 90
    static let maxIdle = 15
    static let maxAnswers = 900

    public private(set) var state: YapRemoteMacUpdateState = .checking
    public private(set) var isFinished = false
    private var startedOn: String?
    private var isInstalling = false
    private var silent = 0
    private var idle = 0
    private var answers = 0

    public init() {}

    public mutating func note(_ report: YapMacUpdateReport) {
        guard !isFinished else { return }
        let wasAway = silent > 0
        silent = 0
        answers += 1
        if let startedOn, report.currentVersion != startedOn {
            return finish(.updated(version: report.currentVersion))
        }
        startedOn = report.currentVersion
        switch report.status {
        case .checking:
            state = .checking
        case .downloading:
            isInstalling = true
            state = .downloading(version: report.availableVersion, progress: report.progress)
        case .readyToInstall:
            isInstalling = true
            state = .restarting(report.message)
        case .upToDate:
            finish(.upToDate(version: report.currentVersion))
        case .failed:
            finish(.failed(report.message))
        case .idle:
            idle += 1
            // Back, and still what it was.
            if isInstalling, wasAway || idle > Self.maxIdle { return finish(.failed(Self.didNotTake)) }
            if idle > Self.maxIdle { return finish(.failed(report.message)) }
        }
        // Still busy with something else: it goes on by itself, and is no longer followed.
        if answers >= Self.maxAnswers { finish(.failed(report.message)) }
    }

    /// No address answered.
    public mutating func noteSilence() {
        guard !isFinished else { return }
        guard startedOn != nil else { return finish(.failed(Self.unreachable)) }
        silent += 1
        if isInstalling { state = .restarting(Self.restarting) }
        if silent >= Self.maxSilent { finish(.failed(isInstalling ? Self.didNotReturn : Self.unreachable)) }
    }

    public mutating func noteUnsupported() {
        finish(.unsupported)
    }

    public mutating func noteRefusal(_ message: String) {
        finish(.failed(message))
    }

    private mutating func finish(_ last: YapRemoteMacUpdateState) {
        state = last
        isFinished = true
    }
}
