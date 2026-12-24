import Foundation

// The iPhone and the Mac have to agree on who is too old, so this file exists twice, byte for byte:
//   ios/YapCore/Sources/YapCore/PureYap/YapSyncVersionGate.swift
//   native/Sources/yap-helper/PureYap/YapSyncVersionGate.swift
// The two packages do not depend on each other. A test in native/ compares the copies:
// change one, copy it over the other.

/// Which end of a pairing.
public enum YapSyncPeerRole: String, Codable, Equatable, Sendable {
    case mac
    case iPhone
    case android
}

/// What one end says about the Yap it runs. Versions and nothing else: anyone on the network can
/// read the one in a ping or a Bonjour record.
public struct YapSyncPeerInfo: Codable, Hashable, Sendable {
    public var role: YapSyncPeerRole
    /// As people read it: `0.1.90` on a Mac, `0.1.87 (20)` on an iPhone. Only ever shown.
    public var appVersion: String?
    /// What is compared. Nil from a Yap from before it was said, which counts as 1.
    public var syncCompatibilityVersion: Int?
    /// The oldest one the other end may have.
    public var minPeerSyncVersion: Int?
    /// The release that has it, for showing: `0.1.90`, `Build 20`.
    public var minPeerAppVersion: String?
    /// A Mac that a paired iPhone may ask to update itself.
    public var updateCapable: Bool

    public init(
        role: YapSyncPeerRole, appVersion: String? = nil, syncCompatibilityVersion: Int? = nil,
        minPeerSyncVersion: Int? = nil, minPeerAppVersion: String? = nil, updateCapable: Bool = false
    ) {
        self.role = role
        self.appVersion = Self.cleanVersion(appVersion)
        self.syncCompatibilityVersion = Self.cleanNumber(syncCompatibilityVersion)
        self.minPeerSyncVersion = Self.cleanNumber(minPeerSyncVersion)
        self.minPeerAppVersion = Self.cleanVersion(minPeerAppVersion)
        self.updateCapable = updateCapable
    }

    private enum CodingKeys: String, CodingKey {
        case role, appVersion, syncCompatibilityVersion, minPeerSyncVersion, minPeerAppVersion, updateCapable
    }

    /// Something in it that cannot be read is left out, never an error.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            role: try c.decode(YapSyncPeerRole.self, forKey: .role),
            appVersion: try? c.decodeIfPresent(String.self, forKey: .appVersion),
            syncCompatibilityVersion: try? c.decodeIfPresent(Int.self, forKey: .syncCompatibilityVersion),
            minPeerSyncVersion: try? c.decodeIfPresent(Int.self, forKey: .minPeerSyncVersion),
            minPeerAppVersion: try? c.decodeIfPresent(String.self, forKey: .minPeerAppVersion),
            updateCapable: (try? c.decodeIfPresent(Bool.self, forKey: .updateCapable)) ?? false)
    }

    /// The Yap that is running, as it describes itself.
    public static func current(
        role: YapSyncPeerRole, appVersion: String, updateCapable: Bool = false
    ) -> YapSyncPeerInfo {
        YapSyncPeerInfo(
            role: role, appVersion: appVersion, syncCompatibilityVersion: YapSyncVersionGate.currentSyncVersion,
            minPeerSyncVersion: YapSyncVersionGate.minPeerSyncVersion,
            minPeerAppVersion: role == .mac ? YapSyncVersionGate.requiredPhoneVersion : YapSyncVersionGate.requiredMacVersion,
            updateCapable: updateCapable)
    }

    // MARK: What came over the network

    static let maxVersionLength = 32

    /// Shown on screen, so it is kept to what a version is written with.
    static func cleanVersion(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let kept = raw.unicodeScalars.prefix(256).filter { scalar in
            switch scalar {
            case "0"..."9", "a"..."z", "A"..."Z", ".", "-", "+", "(", ")", " ": return true
            default: return false
            }
        }
        var text = ""
        text.unicodeScalars.append(contentsOf: kept.prefix(maxVersionLength))
        text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    static func cleanNumber(_ raw: Int?) -> Int? {
        raw.flatMap { (1...9_999).contains($0) ? $0 : nil }
    }

    // MARK: Request headers

    static let roleHeader = "X-Yap-Peer"
    static let appVersionHeader = "X-Yap-App-Version"
    static let syncVersionHeader = "X-Yap-Sync-Version"
    static let minPeerHeader = "X-Yap-Min-Peer-Sync"

    /// What goes with every request to a paired Mac, inside the seal when it is sealed.
    public var headers: [String: String] {
        var all = [Self.roleHeader: role.rawValue]
        all[Self.appVersionHeader] = appVersion
        all[Self.syncVersionHeader] = syncCompatibilityVersion.map(String.init)
        all[Self.minPeerHeader] = minPeerSyncVersion.map(String.init)
        return all
    }

    /// Nil when the caller says nothing about itself: a Yap from before this. Names are lowercase.
    public init?(headers: [String: String]) {
        func value(_ name: String) -> String? { headers[name.lowercased()] }
        guard let version = value(Self.syncVersionHeader).flatMap({ Int($0) }) else { return nil }
        self.init(
            role: value(Self.roleHeader).flatMap(YapSyncPeerRole.init(rawValue:)) ?? .iPhone,
            appVersion: value(Self.appVersionHeader), syncCompatibilityVersion: version,
            minPeerSyncVersion: value(Self.minPeerHeader).flatMap { Int($0) })
    }

    // MARK: Bonjour

    /// Beside `v`, which stays what it was: an older iPhone looks at nothing else.
    public var bonjourFields: [String: String] {
        var all = ["upd": updateCapable ? "1" : "0"]
        all["app"] = appVersion
        all["sync"] = syncCompatibilityVersion.map(String.init)
        all["min"] = minPeerSyncVersion.map(String.init)
        all["minapp"] = minPeerAppVersion
        return all
    }

    /// A Mac that was found. One that says nothing about itself is from before this.
    public init(macBonjourFields fields: [String: String]) {
        self.init(
            role: .mac, appVersion: fields["app"], syncCompatibilityVersion: fields["sync"].flatMap { Int($0) },
            minPeerSyncVersion: fields["min"].flatMap { Int($0) }, minPeerAppVersion: fields["minapp"],
            updateCapable: fields["upd"] == "1")
    }
}

/// Whether two ends may sync, and if not, which one has to be updated.
public enum YapSyncCompatibility: Equatable, Sendable {
    case compatible
    case peerTooOld(
        peerRole: YapSyncPeerRole, peerVersion: String?, requiredVersion: String, canTriggerRemoteUpdate: Bool)
    case selfTooOld(localRole: YapSyncPeerRole, localVersion: String?, requiredVersion: String?)
}

/// Compares numbers that only change when an older Yap can no longer sync with a newer one. App
/// versions are shown and never compared: the Mac's and the iPhone's do not count alike.
public struct YapSyncVersionGate: Equatable, Sendable {
    /// What this Yap speaks. A Yap that says nothing speaks 1.
    public static let currentSyncVersion = 2
    /// The oldest this Yap syncs with.
    public static let minPeerSyncVersion = 2
    public static let legacySyncVersion = 1
    /// The first releases that speak `minPeerSyncVersion`. Change them together.
    public static let requiredMacVersion = "0.1.90"
    public static let requiredPhoneVersion = "Build 20"

    /// Whether an end that says nothing about itself is taken for an old one. The app always does.
    public var requiresReportedVersion: Bool

    public static let strict = YapSyncVersionGate(requiresReportedVersion: true)
    public static let lenient = YapSyncVersionGate(requiresReportedVersion: false)

    public init(requiresReportedVersion: Bool) {
        self.requiresReportedVersion = requiresReportedVersion
    }

    /// `peerRole` is who it is when `peer` is nil. When each finds the other too old, it is this
    /// end that has to be updated first: that can be done right here.
    public func evaluate(
        local: YapSyncPeerInfo, peer: YapSyncPeerInfo?, peerRole: YapSyncPeerRole
    ) -> YapSyncCompatibility {
        let localVersion = local.syncCompatibilityVersion ?? Self.legacySyncVersion
        if let needed = peer?.minPeerSyncVersion, localVersion < needed {
            return .selfTooOld(
                localRole: local.role, localVersion: local.appVersion, requiredVersion: peer?.minPeerAppVersion)
        }
        let reported = peer?.syncCompatibilityVersion
        guard reported != nil || requiresReportedVersion else { return .compatible }
        let role = peer?.role ?? peerRole
        guard (reported ?? Self.legacySyncVersion) < (local.minPeerSyncVersion ?? Self.legacySyncVersion) else {
            return .compatible
        }
        return .peerTooOld(
            peerRole: role, peerVersion: peer?.appVersion,
            requiredVersion: local.minPeerAppVersion
                ?? (role == .mac ? Self.requiredMacVersion : Self.requiredPhoneVersion),
            canTriggerRemoteUpdate: role == .mac && peer?.updateCapable == true)
    }
}

/// How far a Mac's own update is. The words a Mac and an iPhone both know.
public enum YapMacUpdatePhase: String, Codable, Equatable, Sendable {
    case idle
    case checking
    case downloading
    case readyToInstall
    case upToDate
    case failed
}

/// The answer of `GET /v1/update/status` and `POST /v1/update/trigger`: versions and a phase. A
/// path, an error's own text or what the Mac is being used for is never in it.
public struct YapMacUpdateReport: Codable, Equatable, Sendable {
    public static let statusPath = "/v1/update/status"
    public static let triggerPath = "/v1/update/trigger"

    public var status: YapMacUpdatePhase
    public var currentVersion: String
    public var availableVersion: String?
    /// Of the download, 0 to 1.
    public var progress: Double?
    public var message: String
    /// The Mac's word for which Yap it runs. This is what an iPhone asks before it syncs.
    public var peer: YapSyncPeerInfo

    public init(
        status: YapMacUpdatePhase, currentVersion: String, availableVersion: String? = nil,
        progress: Double? = nil, message: String, peer: YapSyncPeerInfo
    ) {
        self.status = status
        self.currentVersion = currentVersion
        self.availableVersion = availableVersion
        self.progress = progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        self.message = message
        self.peer = peer
    }
}

/// The body of a `426` that is about versions. Other refusals have the same status and no `code`.
public struct YapSyncUpdateRequired: Codable, Equatable, Sendable {
    public static let code = "update_required"

    /// What an iPhone from before this shows, word for word.
    public var error: String
    public var code: String
    /// The Mac that refused.
    public var peer: YapSyncPeerInfo

    public init(error: String, peer: YapSyncPeerInfo) {
        self.error = error
        self.code = Self.code
        self.peer = peer
    }

    public init?(body: Data) {
        guard let decoded = try? JSONDecoder().decode(Self.self, from: body), decoded.code == Self.code else { return nil }
        self = decoded
    }
}
