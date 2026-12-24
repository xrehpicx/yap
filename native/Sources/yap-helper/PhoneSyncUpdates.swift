import Foundation

// Which Yap is at the other end of iPhone Sync. With a paired iPhone that is too old for this Mac, or
// that this Mac is too old for, nothing is synced until one of them is updated. What is compared, and
// what goes over the network, is in `PureYap/YapSyncVersionGate.swift`, which the iPhone has as well.

/// Yap's updater as a paired iPhone may use it. It can start the same update the button in Settings
/// does, and has no say in what is installed or how that is checked.
struct PhoneSyncUpdateHost {
    static let maxBodyBytes = 4 * 1024
    /// A second request to update this soon after one is told how the first is doing.
    static let triggerInterval: TimeInterval = 15

    var report: @MainActor (YapSyncPeerInfo) -> YapMacUpdateReport
    var checkAndInstall: @MainActor () -> Void
}

/// What came of comparing versions with each paired iPhone since Yap was opened, and when one of
/// them last asked for an update. Any thread.
final class PhoneSyncVersionBook: @unchecked Sendable {
    private let lock = NSLock()
    /// By device identifier. Only the ones that cannot sync.
    private var refused: [String: YapSyncCompatibility] = [:]
    private var lastTrigger: Date?

    var problems: [String: YapSyncCompatibility] { lock.withLock { refused } }

    /// Whether that is news.
    func note(_ result: YapSyncCompatibility, for deviceId: String) -> Bool {
        let problem = result == .compatible ? nil : result
        return lock.withLock {
            guard refused[deviceId] != problem else { return false }
            refused[deviceId] = problem
            return true
        }
    }

    func forget(_ deviceId: String) {
        lock.withLock { _ = refused.removeValue(forKey: deviceId) }
    }

    /// Whether an update may be started now, and then the next one may not be for a while.
    func admitTrigger(now: Date) -> Bool {
        lock.withLock {
            // A clock that was set back does not lock this for longer.
            if let lastTrigger, (0..<PhoneSyncUpdateHost.triggerInterval).contains(now.timeIntervalSince(lastTrigger)) {
                return false
            }
            lastTrigger = now
            return true
        }
    }
}

extension PhoneSyncEngine {
    /// This Mac, as it describes itself to an iPhone.
    var peerInfo: YapSyncPeerInfo {
        .current(role: .mac, appVersion: host.appVersion, updateCapable: host.updates != nil)
    }

    /// The requests that bring the two ends in step. Pasting, computing, the remote and diagnostics are
    /// each about one thing and go on. So does taking a photo back, which is never refused.
    static func syncsData(_ request: PhoneSyncHTTPRequest) -> Bool {
        switch request.path {
        case "/v1/sync", "/v1/vibes", PhoneSyncMedia.path, PhoneSyncParityExtraRoute.voiceprints.rawValue, YapperHandoff.path,
             PhoneSyncMeetingAudio.playbackPath, PhoneSyncMeetingAudio.audioPath:
            return true
        default: return request.path.hasPrefix(PhoneSyncArtwork.pathPrefix)
        }
    }

    /// The same, in what is answered to a ping, a pairing and a sync.
    var reportedPeer: YapSyncPeerInfo? { host.versionGate.requiresReportedVersion ? peerInfo : nil }

    /// Nil for a request that may go on: one that needs no pairing, one whose caller is not paired
    /// (which the route itself answers), one from an iPhone this Mac can sync with, and one that
    /// syncs nothing.
    func versionRefusal(_ request: PhoneSyncHTTPRequest) -> PhoneSyncHTTPResponse? {
        guard Self.needsPairedDevice(request.path), let device = authenticate(request) else { return nil }
        let mac = peerInfo
        let result = host.versionGate.evaluate(
            local: mac, peer: YapSyncPeerInfo(headers: request.headers), peerRole: .iPhone)
        if versions.note(result, for: device.deviceId) {
            if result != .compatible { Log.info("phone sync: held back, as one end needs an update") }
            onChange?()
        }
        guard Self.syncsData(request) else { return nil }
        let message: String
        switch result {
        case .compatible: return nil
        // Not "iPhone": Android syncs here too, and an old one of either shows this as it is.
        case .peerTooOld: message = "Update Yap on this phone to sync with your Mac."
        case .selfTooOld: message = "Update Yap on your Mac to sync with this phone."
        }
        return .json(426, YapSyncUpdateRequired(error: message, peer: mac))
    }

    /// `GET /v1/update/status` and `POST /v1/update/trigger`, for a paired iPhone only.
    func respondToUpdate(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        let starts = request.path == YapMacUpdateReport.triggerPath
        let method = starts ? "POST" : "GET"
        guard request.method == method else { return .error(405, "Method not allowed", headers: ["Allow": method]) }
        guard authenticate(request) != nil else {
            return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
        }
        let mac = peerInfo
        guard let updates = host.updates else {
            let report = YapMacUpdateReport(
                status: .idle, currentVersion: host.appVersion, message: "Update Yap on your Mac itself.", peer: mac)
            return .json(starts ? 501 : 200, report)
        }
        if starts, versions.admitTrigger(now: host.now()) {
            Log.info("phone sync: a paired iPhone asked this Mac to update Yap")
            await MainActor.run { updates.checkAndInstall() }
        }
        return .json(200, await MainActor.run { updates.report(mac) })
    }
}
