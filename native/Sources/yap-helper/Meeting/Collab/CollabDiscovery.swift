import CryptoKit
import Foundation
import Network

/// What a nearby Yap advertises about itself. Deliberately coarse: no names, no device ids.
enum NearbyStatus: String, Codable, Sendable {
    case idle
    case room
    case sync
    /// Recording a meeting on its own (a Smart Merge candidate; others may ask to join).
    case solo
}

/// One nearby Yap Mac as seen over Bonjour. `id` is the peer's opaque rotating token; `displayName`
/// comes from the Bonjour TXT record (when advertised) or from a recognized Trusted Mac record.
struct NearbyPeer: Identifiable, Equatable, Sendable {
    var id: String
    var status: NearbyStatus
    var protocolVersion: Int
    /// `H(staticPublicKey ‖ token)`, recognizable only by Macs that already know this Mac's key
    /// (Trusted Macs and earlier room-mates). Rotates with the token, so it is unlinkable to others.
    var tag: String? = nil
    /// User-facing display name (from TXT record or matched Trusted Mac).
    var displayName: String? = nil
    /// True when `tag` matched one of this Mac's Trusted Macs.
    var isTrusted: Bool = false
    /// True when this peer is advertising active Always-On Ambient listening (`amb=1`).
    var isAmbientListening: Bool = false
    /// Short ephemeral token identifying the peer's current Ambient listening stretch (`ambSession`).
    var ambientSessionToken: String? = nil
    /// Peer's Yap app version advertised via TXT `app` (nil for older builds).
    var appVersion: String? = nil
    /// Capabilities advertised via comma-separated TXT `cap` (empty for older builds).
    var capabilities: Set<String> = []
    var isCompatible: Bool { protocolVersion == CollabProtocolConstants.version }
    var supportsAmbientPrivacy: Bool { capabilities.contains("amb") }
}

/// Value-type snapshot handed to the main thread at most ~4 times a second.
struct NearbySnapshot: Equatable, Sendable {
    var peers: [NearbyPeer] = []
    /// macOS Local Network access is off for Yap (System Settings ▸ Privacy & Security).
    var permissionDenied = false
    var isBrowsing = false
    var isAdvertising = false
    var peerToPeer = false

    static let empty = NearbySnapshot()
}

/// Bonjour discovery for `_yap-meeting._tcp`: an `NWListener` that advertises (when visible) and an
/// `NWBrowser` that finds other Macs. Everything runs on one private utility queue and nothing is
/// started until `start(_:)` is called, so dictation never pays for it and Macs with Nearby off
/// never see a Local Network prompt.
final class CollabDiscovery: @unchecked Sendable {
    struct Settings: Equatable, Sendable {
        /// Advertise this Mac so others can find it (browsing works either way).
        var visible = true
        /// Include AWDL (peer-to-peer Wi-Fi) when browsing. Only while Home, Ambient, a sync sheet,
        /// or room is open, so an idle Mac never hops Wi-Fi channels in the background during calls.
        var peerToPeer = false
        /// Include AWDL (peer-to-peer Wi-Fi) on the inbound listener when `visible` is true so
        /// nearby Macs on different Wi-Fi networks (or guest Wi-Fi with client isolation) can still
        /// discover this Mac without opening the Meetings window on both sides.
        var peerToPeerAdvertise = true
        var status = NearbyStatus.idle
        /// This Mac's Noise static key, for the recognizable-only-by-friends `hk` tag.
        var staticPublicKey: Data? = nil
        /// Display name advertised to nearby Yappers so they know whose Mac they're connecting to.
        var displayName: String? = nil
        /// Keep the advertised name stable while in a room (members dial the standby by it).
        var freezeToken = false
        /// Advertise active Always-On Ambient listening (`amb=1` + `ambSession`) in the TXT record.
        var ambientListening = false
        /// Short ephemeral session token for the active Ambient listening stretch.
        var ambientSessionToken: String? = nil
        /// App version advertised in TXT `app` (sanitized `CFBundleShortVersionString`).
        var appVersion: String? = nil
        /// Capabilities advertised in TXT `cap` (comma-separated).
        var capabilities: [String] = CollabDiscovery.supportedCapabilities

        /// Demand-gated AWDL flag for the `NWBrowser` (prevents background Wi-Fi channel-hopping).
        var browserIncludesPeerToPeer: Bool { peerToPeer }
        /// Listener AWDL flag: stays active whenever this Mac is visible and `peerToPeerAdvertise` is on.
        var listenerIncludesPeerToPeer: Bool { visible && peerToPeerAdvertise }
    }

    static let supportedCapabilities: [String] = ["amb"]
    static let tokenRotationInterval: TimeInterval = 15 * 60
    static let snapshotInterval: TimeInterval = 0.25
    /// `kDNSServiceErr_PolicyDenied`: Local Network permission is off.
    static let policyDeniedCode: Int32 = -65570

    /// Main-thread callbacks.
    var onSnapshot: ((NearbySnapshot) -> Void)?
    /// Called on the discovery queue with a not-yet-started inbound connection.
    var onIncomingConnection: ((NWConnection) -> Void)?

    private let queue = DispatchQueue(label: "yap.collab.discovery", qos: .utility)
    private var settings = Settings()
    private var running = false
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var token = CollabDiscovery.makeToken()
    /// This Mac's current and previous tokens, for filtering itself out of browse results.
    private var ownTokens: [String] = []
    /// The exposure changed in a live room, whose members dial this Mac by its token.
    private var owesNewToken = false
    private var rotationTimer: DispatchSourceTimer?
    private var peers: [String: NearbyPeer] = [:]
    private var endpoints: [String: NWEndpoint] = [:]
    private var permissionDenied = false
    private var lastEmit = DispatchTime(uptimeNanoseconds: 0)
    private var emitScheduled = false
    private var lastSnapshot = NearbySnapshot.empty

    init() {
        ownTokens = [token]
    }

    // MARK: Lifecycle

    func start(_ settings: Settings) {
        queue.async { [self] in
            applyLocked(settings)
            guard !running else {
                restartLocked()
                return
            }
            running = true
            restartLocked()
            scheduleRotationLocked()
        }
    }

    func update(_ settings: Settings) {
        queue.async { [self] in
            guard self.settings != settings else { return }
            let previous = self.settings
            let previousToken = self.token
            applyLocked(settings)
            guard running else { return }
            let browserChanged = previous.browserIncludesPeerToPeer != settings.browserIncludesPeerToPeer
            let listenerChanged = previous.visible != settings.visible
                || previous.listenerIncludesPeerToPeer != settings.listenerIncludesPeerToPeer
                || previous.status != settings.status
                || previous.staticPublicKey != settings.staticPublicKey
                || previous.displayName != settings.displayName
                || previous.ambientListening != settings.ambientListening
                || previous.ambientSessionToken != settings.ambientSessionToken
                || previous.appVersion != settings.appVersion
                || previous.capabilities != settings.capabilities
                || self.token != previousToken
            if browserChanged {
                restartBrowserLocked()
            }
            if listenerChanged {
                restartListenerLocked()
            }
        }
    }

    func stop() {
        queue.async { [self] in
            running = false
            rotationTimer?.cancel()
            rotationTimer = nil
            listener?.cancel()
            listener = nil
            browser?.cancel()
            browser = nil
            peers.removeAll()
            endpoints.removeAll()
            permissionDenied = false
            emitLocked(force: true)
        }
    }

    /// The endpoint to dial for a peer from the latest snapshot.
    func endpoint(for peerId: String) -> NWEndpoint? {
        queue.sync { endpoints[peerId] }
    }

    var currentToken: String {
        queue.sync { token }
    }

    /// Another token for a room that is about to be joined, which its members are given. It is heard for
    /// the first time together with this Mac's tag, and never as that of a ghost.
    func renewTokenForRoom() {
        queue.async { [self] in rotateTokenLocked() }
    }

    // MARK: Helpers (pure, tested)

    static func makeToken() -> String {
        let bytes = (0..<5).map { _ in UInt8.random(in: .min ... .max) }
        return "yap-" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Whether this Mac says more or less of who it is than before. Whoever keeps what they hear would
    /// know a ghost by the name or the tag that came with the same token a moment ago, and the other way
    /// round, so then it has to be another token.
    static func isExposureChanged(from previous: Settings, to next: Settings) -> Bool {
        previous.staticPublicKey != next.staticPublicKey || (previous.displayName == nil) != (next.displayName == nil)
    }

    static func makeAmbientSessionToken() -> String {
        let bytes = (0..<6).map { _ in UInt8.random(in: .min ... .max) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sanitizeAmbientSessionToken(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = String(raw.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }.prefix(24))
        return clean.isEmpty ? nil : clean
    }

    static func sanitizeAppVersion(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = String(trimmed.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }.prefix(16))
        return clean.isEmpty ? nil : clean
    }

    static func sanitizeCapabilities(_ raw: [String]) -> String? {
        var seen = Set<String>()
        var out: [String] = []
        for token in raw {
            let clean = String(token.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(16))
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            out.append(clean)
        }
        guard !out.isEmpty else { return nil }
        return String(out.joined(separator: ",").prefix(64))
    }

    static func parseCapabilities(_ raw: String?) -> Set<String> {
        guard let raw, !raw.isEmpty else { return [] }
        var out = Set<String>()
        for piece in raw.split(separator: ",") {
            let clean = String(piece.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(16))
            if !clean.isEmpty { out.insert(clean) }
        }
        return out
    }

    static func txtRecord(
        token: String,
        status: NearbyStatus,
        staticPublicKey: Data? = nil,
        displayName: String? = nil,
        ambientListening: Bool = false,
        ambientSessionToken: String? = nil,
        appVersion: String? = nil,
        capabilities: [String] = CollabDiscovery.supportedCapabilities
    ) -> NWTXTRecord {
        var txt = ["v": String(CollabProtocolConstants.version), "id": token, "st": status.rawValue]
        if let staticPublicKey { txt["hk"] = tag(staticPublicKey: staticPublicKey, token: token) }
        if let displayName {
            let clean = String(CollabNames.sanitize(displayName).prefix(48))
            if !clean.isEmpty { txt["n"] = clean }
        }
        if let cleanApp = sanitizeAppVersion(appVersion) {
            txt["app"] = cleanApp
        }
        if let cleanCap = sanitizeCapabilities(capabilities) {
            txt["cap"] = cleanCap
        }
        if ambientListening {
            txt["amb"] = "1"
            if let cleanSession = sanitizeAmbientSessionToken(ambientSessionToken) {
                txt["ambSession"] = cleanSession
            }
        }
        return NWTXTRecord(txt)
    }

    /// 12 hex chars of `SHA-256("yap-host-tag-v1" ‖ staticKey ‖ token)`.
    static func tag(staticPublicKey: Data, token: String) -> String {
        let digest = SHA256.hash(data: Data("yap-host-tag-v1".utf8) + staticPublicKey + Data(token.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Which known Mac (by device id) advertises `peer`, if any.
    static func recognize(_ peer: NearbyPeer, among keys: [String: Data]) -> String? {
        guard let tag = peer.tag else { return nil }
        return keys.first { tag == Self.tag(staticPublicKey: $0.value, token: peer.id) }?.key
    }

    /// Parses one browse result's TXT record; nil for anything that is not a usable Yap peer.
    static func peer(serviceName: String, txt: [String: String], ownTokens: [String]) -> NearbyPeer? {
        let id = txt["id"] ?? serviceName
        guard !id.isEmpty, id.count <= 64 else { return nil }
        guard !ownTokens.contains(id), !ownTokens.contains(serviceName) else { return nil }
        let version = Int(txt["v"] ?? "") ?? 0
        let status = NearbyStatus(rawValue: txt["st"] ?? "") ?? .idle
        let tag = txt["hk"].flatMap { $0.count == 12 && $0.allSatisfy(\.isHexDigit) ? $0.lowercased() : nil }
        let name = txt["n"].flatMap { raw -> String? in
            let clean = String(CollabNames.sanitize(raw).prefix(48))
            return clean.isEmpty ? nil : clean
        }
        let isAmbient = txt["amb"] == "1"
        let ambSession = isAmbient ? sanitizeAmbientSessionToken(txt["ambSession"]) : nil
        let appVersion = sanitizeAppVersion(txt["app"])
        let capabilities = parseCapabilities(txt["cap"])
        return NearbyPeer(
            id: id,
            status: status,
            protocolVersion: version,
            tag: tag,
            displayName: name,
            isAmbientListening: isAmbient,
            ambientSessionToken: ambSession,
            appVersion: appVersion,
            capabilities: capabilities
        )
    }

    /// When two Macs dial each other at once, the connection opened by the lower device id wins.
    static func shouldKeepOutbound(localDeviceId: String, remoteDeviceId: String) -> Bool {
        localDeviceId.lowercased() < remoteDeviceId.lowercased()
    }

    static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == policyDeniedCode }
        return false
    }

    static func browserParameters(for settings: Settings) -> NWParameters {
        NWCollabConnection.parameters(peerToPeer: settings.browserIncludesPeerToPeer)
    }

    static func listenerParameters(for settings: Settings) -> NWParameters {
        NWCollabConnection.parameters(peerToPeer: settings.listenerIncludesPeerToPeer)
    }

    // MARK: Internals (queue-confined)

    /// The listener has to be started again after this when it is running.
    private func applyLocked(_ next: Settings) {
        if Self.isExposureChanged(from: settings, to: next) { owesNewToken = true }
        settings = next
        if owesNewToken, !next.freezeToken { rotateTokenLocked() }
    }

    private func restartLocked() {
        restartBrowserLocked()
        restartListenerLocked()
    }

    private func restartBrowserLocked() {
        browser?.cancel()
        browser = nil
        peers.removeAll()
        endpoints.removeAll()
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: CollabProtocolConstants.serviceType, domain: nil)
        let browser = NWBrowser(for: descriptor, using: Self.browserParameters(for: settings))
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            switch state {
            case .waiting(let error), .failed(let error):
                if Self.isPolicyDenied(error) {
                    self.permissionDenied = true
                } else if case .failed = state {
                    Log.info("collab: browser failed (\(error.localizedDescription)); retrying")
                    self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, self.running, self.browser === browser else { return }
                        self.restartBrowserLocked()
                    }
                }
            case .ready:
                self.permissionDenied = false
            default:
                break
            }
            self.emitLocked()
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser else { return }
            self.applyResultsLocked(results)
        }
        self.browser = browser
        browser.start(queue: queue)
        emitLocked()
    }

    static func quality(_ peer: NearbyPeer) -> Int {
        guard peer.isCompatible else { return 0 }
        guard peer.isAmbientListening else { return 1 }
        return peer.ambientSessionToken == nil ? 2 : 3
    }

    private func applyResultsLocked(_ results: Set<NWBrowser.Result>) {
        var nextPeers: [String: NearbyPeer] = [:]
        var nextEndpoints: [String: NWEndpoint] = [:]
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            var txt: [String: String] = [:]
            if case .bonjour(let record) = result.metadata { txt = record.dictionary }
            guard let peer = Self.peer(serviceName: name, txt: txt, ownTokens: ownTokens) else { continue }
            // The same service may arrive over LAN and AWDL. An incomplete result
            // must not overwrite a live TXT record just because Set order changed.
            if let prior = nextPeers[peer.id], Self.quality(prior) >= Self.quality(peer) { continue }
            nextPeers[peer.id] = peer
            nextEndpoints[peer.id] = result.endpoint
        }
        peers = nextPeers
        endpoints = nextEndpoints
        emitLocked()
    }

    private func restartListenerLocked() {
        listener?.cancel()
        listener = nil
        guard running, settings.visible else {
            emitLocked()
            return
        }
        do {
            let listener = try NWListener(using: Self.listenerParameters(for: settings))
            listener.service = NWListener.Service(
                name: token, type: CollabProtocolConstants.serviceType, domain: nil,
                txtRecord: Self.txtRecord(
                    token: token, status: settings.status,
                    staticPublicKey: settings.staticPublicKey, displayName: settings.displayName,
                    ambientListening: settings.ambientListening, ambientSessionToken: settings.ambientSessionToken,
                    appVersion: settings.appVersion, capabilities: settings.capabilities))
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .waiting(let error), .failed(let error):
                    if Self.isPolicyDenied(error) {
                        self.permissionDenied = true
                    } else if case .failed = state {
                        Log.info("collab: listener failed (\(error.localizedDescription))")
                    }
                default:
                    break
                }
                self.emitLocked()
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, let handler = self.onIncomingConnection else {
                    connection.cancel()
                    return
                }
                handler(connection)
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            Log.info("collab: could not start listener (\(error.localizedDescription))")
        }
        emitLocked()
    }

    private func scheduleRotationLocked() {
        rotationTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.tokenRotationInterval, repeating: Self.tokenRotationInterval, leeway: .seconds(30))
        timer.setEventHandler { [weak self] in
            guard let self, self.running, !self.settings.freezeToken else { return }
            self.rotateTokenLocked()
            self.restartListenerLocked()
        }
        rotationTimer = timer
        timer.resume()
    }

    /// The listener has to be started again after this.
    private func rotateTokenLocked() {
        owesNewToken = false
        token = Self.makeToken()
        // More than the timer needs: somebody may go back and forth between Ghost and not.
        ownTokens = Array(([token] + ownTokens).prefix(12))
    }

    private func emitLocked(force: Bool = false) {
        let snapshot = NearbySnapshot(
            peers: peers.values.sorted { $0.id < $1.id },
            permissionDenied: permissionDenied,
            isBrowsing: running && browser != nil,
            isAdvertising: running && listener != nil,
            peerToPeer: settings.peerToPeer)
        guard force || snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        guard !emitScheduled else { return }
        let now = DispatchTime.now()
        let minGap = UInt64(Self.snapshotInterval * 1_000_000_000)
        let elapsed = now.uptimeNanoseconds &- lastEmit.uptimeNanoseconds
        let delay = force || elapsed >= minGap ? 0 : minGap - elapsed
        emitScheduled = true
        queue.asyncAfter(deadline: now + .nanoseconds(Int(delay))) { [weak self] in
            guard let self else { return }
            self.emitScheduled = false
            self.lastEmit = DispatchTime.now()
            let latest = self.lastSnapshot
            DispatchQueue.main.async { [weak self] in
                self?.onSnapshot?(latest)
            }
        }
    }
}
