import Foundation
import Network
import SystemConfiguration

// MARK: - Addresses

enum PhoneSyncNetwork {
    struct Addresses: Equatable, Sendable {
        /// Private IPv4 addresses on Wi-Fi or Ethernet, the default route's first.
        var lan: [String] = []
        /// This Mac's Tailscale address (`100.64.0.0/10`), when Tailscale is up.
        var tailscale: String?

        /// The one worth writing down. An address this Mac gave itself for want of a network
        /// (`169.254.0.0/16`) is not: it lasts as long as the link it is on.
        var preferred: String? { lan.first { !$0.hasPrefix("169.254.") } ?? tailscale }
    }

    /// The name in System Settings ▸ General ▸ Sharing.
    static var macName: String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty { return name }
        let host = ProcessInfo.processInfo.hostName
        return host.hasSuffix(".local") ? String(host.dropLast(6)) : host
    }

    /// What tells this Mac from another with the same name: the same every time Yap runs here,
    /// and not the hardware's own identifier, which is only what it is worked out from.
    static let macID: String = macID(
        hostUUID: hostUUID(), seedURL: Paths.support.appendingPathComponent("phone-sync-mac-id-seed"))

    /// The hardware's own identifier, nil when the system will not say.
    static func hostUUID() -> String? {
        var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var wait = timespec(tv_sec: 2, tv_nsec: 0)
        return gethostuuid(&raw, &wait) == 0 ? UUID(uuid: raw).uuidString : nil
    }

    /// The identifier an iPhone hears, always a hash: of the hardware's identifier, or, for a
    /// Mac that cannot say which one it is (never seen in practice), of a random seed kept at
    /// `seedURL` so the Mac is still the same one the next time Yap runs.
    static func macID(hostUUID: String?, seedURL: URL) -> String {
        PhoneSyncText.stableID("yap.mac.v1", hostUUID ?? macIDSeed(at: seedURL))
    }

    /// One caller at a time reads the seed or makes it, so two that ask at once are told the
    /// same thing: without it each could find no seed, make its own, and name this Mac twice.
    private static let macIDSeedLock = NSLock()
    /// Seeds that could not be kept, by where they were to go. Guarded by `macIDSeedLock`.
    private static var unkeptMacIDSeeds: [String: String] = [:]

    /// The seed kept at `url`: 64 hex digits, made once, and this user's alone to read. One
    /// that cannot be kept still names this Mac for as long as Yap runs.
    static func macIDSeed(at url: URL) -> String {
        let manager = FileManager.default
        let path = url.standardizedFileURL.path
        /// Only this user reads the seed: one kept before, or by something else, with more
        /// allowed than that is put right.
        func keepPrivate() {
            let mode = (try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber
            guard mode?.intValue != 0o600 else { return }
            do {
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                Log.info("phone sync: could not make this Mac's identifier private (\(type(of: error)))")
            }
        }
        func kept() -> String? {
            guard let data = try? Data(contentsOf: url), data.count <= 256 else { return nil }
            let seed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let hex = seed.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
            return seed.utf8.count == 64 && hex ? seed : nil
        }

        macIDSeedLock.lock()
        defer { macIDSeedLock.unlock() }
        if let seed = kept() {
            keepPrivate()
            unkeptMacIDSeeds[path] = nil
            return seed
        }
        // One that could not be kept the last time is tried again, not made again.
        let remembered = unkeptMacIDSeeds[path]
        let seed = remembered ?? PhoneSyncCrypto.makeToken()
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try Data(seed.utf8).write(to: url, options: .atomic)
            keepPrivate()
            unkeptMacIDSeeds[path] = nil
        } catch {
            unkeptMacIDSeeds[path] = seed
            if remembered == nil {
                Log.info("phone sync: could not keep this Mac's identifier (\(type(of: error)))")
            }
        }
        return seed
    }

    /// One IPv4 address on one network interface, as `getifaddrs()` lists it.
    struct Interface: Equatable, Sendable {
        var name: String
        var octets: [UInt8]
        var flags: Int32

        /// Up, running and not loopback: an address something else can reach.
        var isActive: Bool {
            flags & IFF_UP != 0 && flags & IFF_RUNNING != 0 && flags & IFF_LOOPBACK == 0
        }

        var address: String { octets.map(String.init).joined(separator: ".") }
    }

    /// Every IPv4 address this Mac has right now, in the order the system lists them.
    static func interfaces() -> [Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [Interface] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let raw = entry.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let octets = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr.s_addr) { Array($0) }
            }
            guard octets.count == 4 else { continue }
            found.append(Interface(
                name: String(cString: entry.ifa_name), octets: octets, flags: Int32(bitPattern: entry.ifa_flags)))
        }
        return found
    }

    static func addresses() -> Addresses {
        addresses(from: interfaces())
    }

    static func addresses(from interfaces: [Interface]) -> Addresses {
        let lan = interfaces.filter {
            $0.isActive && isPrivateIPv4($0.octets)
                && ($0.name.hasPrefix("en") || $0.name.hasPrefix("bridge"))
        }
        // `en0` is the built-in Wi-Fi or Ethernet on every Mac.
        return Addresses(
            lan: lan.sorted { ($0.name == "en0" ? 0 : 1, $0.name) < ($1.name == "en0" ? 0 : 1, $1.name) }
                .map(\.address),
            tailscale: tailscaleIPv4(among: interfaces))
    }

    /// This Mac's Tailscale IPv4 address, or nil when Tailscale is not connected. Tailscale
    /// brings up a `utun` interface, so an address there wins over the same range on another.
    static func tailscaleIPv4(among interfaces: [Interface]) -> String? {
        let candidates = interfaces.filter { $0.isActive && isTailscaleIPv4($0.octets) }
        return (candidates.first { $0.name.hasPrefix("utun") } ?? candidates.first)?.address
    }

    /// The host to send an iPhone as `tailscaleHost`: the address alone, without a port.
    static func tailscaleHost() -> String? {
        tailscaleIPv4(among: interfaces())
    }

    static func isPrivateIPv4(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (192, 168), (169, 254), (127, _): return true
        case (172, 16...31): return true
        default: return false
        }
    }

    /// `100.64.0.0/10` (RFC 6598), the range Tailscale hands out.
    /// Two private IPv4 addresses with the first three numbers in common. Not over Tailscale, which
    /// reaches this Mac from anywhere.
    static func isSameNetwork(_ one: NWEndpoint.Host, _ other: NWEndpoint.Host) -> Bool {
        func octets(_ host: NWEndpoint.Host) -> [UInt8]? {
            switch host {
            case .ipv4(let address): return Array(address.rawValue)
            case .ipv6(let address): return address.asIPv4.map { Array($0.rawValue) }
            default: return nil
            }
        }
        guard let one = octets(one), let other = octets(other), isPrivateIPv4(one), !isTailscaleIPv4(one) else { return false }
        return one.prefix(3) == other.prefix(3)
    }

    static func isTailscaleIPv4(_ octets: [UInt8]) -> Bool {
        octets.count == 4 && octets[0] == 100 && (octets[1] & 0xC0) == 64
    }

    /// The same for an address written out, and nothing else: no port, no name.
    static func isTailscaleIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { part -> UInt8? in
            part.count <= 3 && part.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } ? UInt8(part) : nil
        }
        return isTailscaleIPv4(octets)
    }

    /// Whether a caller is on this Mac, the local network, or the tailnet, or beside it over
    /// peer-to-peer Wi-Fi, where both ends have link-local addresses. Anything routed in from
    /// the wider internet is not. It says who may ask; the pairing says who is answered.
    static func isLocalPeer(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address):
            let octets = Array(address.rawValue)
            return isPrivateIPv4(octets) || isTailscaleIPv4(octets)
        case .ipv6(let address):
            if let mapped = address.asIPv4 {
                let octets = Array(mapped.rawValue)
                return isPrivateIPv4(octets) || isTailscaleIPv4(octets)
            }
            let bytes = Array(address.rawValue)
            guard bytes.count == 16 else { return false }
            if address == .loopback { return true }
            if isLinkLocalIPv6(bytes) { return true }
            return (bytes[0] & 0xFE) == 0xFC  // fc00::/7 unique local (Tailscale's fd7a:…)
        case .name:
            return false
        @unknown default:
            return false
        }
    }

    /// `fe80::/10`: what Bonjour usually connects over, and peer-to-peer Wi-Fi always does.
    private static func isLinkLocalIPv6(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
    }

    /// Whether a caller is on a link and not on a network: anyone close enough can be.
    static func isLinkLocal(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address):
            return address.rawValue.starts(with: [169, 254])
        case .ipv6(let address):
            if let mapped = address.asIPv4 { return mapped.rawValue.starts(with: [169, 254]) }
            return isLinkLocalIPv6(Array(address.rawValue))
        default:
            return false
        }
    }

    /// Whether a link-local caller came in over peer-to-peer Wi-Fi, and not over the Wi-Fi or
    /// Ethernet this Mac is on, where Bonjour uses link-local addresses too. Not known counts as
    /// peer-to-peer, and so does an address both gave themselves for want of a network.
    static func isPeerToPeer(_ host: NWEndpoint.Host, interface: String?) -> Bool {
        guard isLinkLocal(host) else { return false }
        guard case .ipv6(let address) = host, address.asIPv4 == nil,
              let name = address.interface?.name ?? interface
        else { return true }
        return name.hasPrefix("awdl") || name.hasPrefix("llw")
    }

    /// Multi-interface fail-closed check: if the path reports an explicit peer-to-peer interface
    /// (`awdl*`/`llw*`) or more than one candidate interface (ambiguous), treat link-local IPv6
    /// conservatively as peer-to-peer so we never silently grant non-AWDL trust.
    static func isPeerToPeer(_ host: NWEndpoint.Host, interfaces: [String]) -> Bool {
        guard isLinkLocal(host) else { return false }
        guard case .ipv6(let address) = host, address.asIPv4 == nil else { return true }
        if let scoped = address.interface?.name {
            return scoped.hasPrefix("awdl") || scoped.hasPrefix("llw")
        }
        guard interfaces.count == 1, let only = interfaces.first else { return true }
        return only.hasPrefix("awdl") || only.hasPrefix("llw")
    }

    /// The address to hand a newly paired iPhone, given the one it dialed. An IPv4 address it
    /// reached is the best there is. A link-local one is no use once saved, so that becomes this
    /// Mac's Wi-Fi address (or Tailscale's, on the tailnet). With neither, this Mac is on no
    /// network and there is nothing to save: nil, and the iPhone goes by the Bonjour name.
    static func pairingHost(dialed: NWEndpoint.Host?, addresses: Addresses) -> String? {
        guard let dialed else { return addresses.preferred }
        switch dialed {
        case .ipv4(let address):
            let octets = Array(address.rawValue)
            if octets[0] == 169, octets[1] == 254 { return addresses.preferred }
            return address == .loopback ? addresses.preferred ?? text(for: dialed) : text(for: dialed)
        case .ipv6(let address):
            if let mapped = address.asIPv4 { return pairingHost(dialed: .ipv4(mapped), addresses: addresses) }
            let bytes = Array(address.rawValue)
            if isLinkLocalIPv6(bytes) { return addresses.preferred }
            let uniqueLocal = bytes.count == 16 && (bytes[0] & 0xFE) == 0xFC
            if uniqueLocal { return addresses.tailscale ?? addresses.preferred ?? text(for: dialed) }
            return addresses.preferred ?? text(for: dialed)
        default:
            return addresses.preferred ?? text(for: dialed)
        }
    }

    /// A printable address without the `%en0` scope suffix.
    static func text(for host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv4(let address):
            return Self.strippingScope("\(address)")
        case .ipv6(let address):
            if let mapped = address.asIPv4 { return Self.strippingScope("\(mapped)") }
            return Self.strippingScope("\(address)")
        case .name(let name, _):
            return name
        @unknown default:
            return nil
        }
    }

    private static func strippingScope(_ text: String) -> String {
        String(text.prefix { $0 != "%" })
    }
}

// MARK: - Server

/// The iPhone Sync HTTP server: one `NWListener`, advertised over Bonjour as `_yap-sync._tcp`.
/// It listens on peer-to-peer Wi-Fi too, so an iPhone beside this Mac finds it with no network
/// between them. A caller from there is asked for all that any other is.
/// Entirely event driven, so with no iPhone talking to it, it does nothing at all.
final class YapPhoneSyncServer: @unchecked Sendable {
    struct Status: Equatable, Sendable {
        var isRunning = false
        var port: UInt16?
        /// Bonjour is announcing the service (false when Local Network access is off).
        var advertising = false
        var error: String?
        /// It can also be reached over peer-to-peer Wi-Fi, without a network.
        var peerToPeer = false
    }

    static let maxConnections = 8
    /// How long a caller has to send its whole request.
    static let requestTimeout: TimeInterval = 15
    /// How long answering and sending the reply may take.
    static let responseTimeout: TimeInterval = 30
    /// The same for a transcription, which decodes and recognizes up to ten minutes of audio,
    /// for a polish, which may take a long text a piece at a time, and for a catch-up asked for
    /// from an iPhone.
    static let computeResponseTimeout: TimeInterval = 120
    /// The same for a meeting's voices, which may be an hour of them. As long as the iPhone waits
    /// (`YapMacParityEndpoint.isolateVoice.timeout`).
    static let isolateVoiceResponseTimeout: TimeInterval = 600
    /// A paired iPhone sending more than `maxBodyBytes` of audio or of a photo gets this many
    /// times as long to send it, since a tailnet over a mobile network is slow uphill.
    static let largeBodyTimeoutFactor: Double = 4
    /// What a large upload hears while another one has the room: the same `busy` a compute
    /// endpoint gives, so the iPhone tries another Mac or works on the device.
    static let largeBodyBusy = PhoneSyncHTTPResponse.computeError(503, "Server busy", code: "busy")
    /// How long a paired iPhone that was refused before it finished sending is still read from,
    /// so the refusal reaches it instead of a reset. Nothing read in that time is kept. Nobody
    /// else is read from at all once refused: each of them would hold one of `maxConnections`
    /// places for as long, and eight of them all of iPhone Sync.
    static let lingerTimeout: TimeInterval = 1

    /// Called on the server's queue whenever `status` changes.
    var onStatus: ((Status) -> Void)?

    private let engine: PhoneSyncEngine
    private let preferredPort: UInt16
    private let advertise: Bool
    private let peerToPeer: Bool
    private let serviceName: String?
    private let requestTimeout: TimeInterval
    private let addresses: () -> PhoneSyncNetwork.Addresses
    private let queue = DispatchQueue(label: "yap.phone-sync.server", qos: .utility)
    private let statusLock = NSLock()
    private var currentStatus = Status()

    // Queue-confined.
    private var wanted = false
    private var listener: NWListener?
    /// What `listener` was asked for, and when it came up. Nil until it has.
    private var mode: Mode?
    private var readySince: ContinuousClock.Instant?
    private var bonjourFailures = 0
    /// A listener that was told to stop and has not let go of its port yet.
    private var closing: NWListener?
    private var sessions: [ObjectIdentifier: Session] = [:]
    /// Sessions that hold a body over `maxBodyBytes`, audio or a photo, being sent or being
    /// worked on. Each of `maxConnections` callers could otherwise have this Mac hold 16 MB at
    /// the same time.
    private var largeBodies = 0

    /// Touched only on `queue`.
    private final class Session: @unchecked Sendable {
        let connection: NWConnection
        var accumulator: PhoneSyncHTTPAccumulator
        var deadline: DispatchWorkItem?
        var answering = false
        var closed = false
        /// The request announced a large body: it was given room and longer to send it, or
        /// was turned away because another one had the room.
        var extended = false
        /// This session holds one of the `maxLargeBodies` places, until it closes.
        var holdsLargeBody = false
        /// A transcription, polish or catch-up being worked on for this caller, stopped if the
        /// session ends first: the speech model is not kept busy for an answer nobody will get.
        var work: Task<Void, Never>?

        init(
            _ connection: NWConnection, bodyLimit: @escaping PhoneSyncHTTPAccumulator.BodyLimit,
            refusal: @escaping PhoneSyncHTTPAccumulator.SenderRefusal,
            admission: @escaping PhoneSyncHTTPAccumulator.Admission
        ) {
            self.connection = connection
            accumulator = PhoneSyncHTTPAccumulator(bodyLimit: bodyLimit, refusal: refusal, admission: admission)
        }
    }

    init(
        engine: PhoneSyncEngine,
        preferredPort: UInt16 = PhoneSyncProtocol.defaultPort,
        advertise: Bool = true,
        peerToPeer: Bool = true,
        serviceName: String? = nil,
        requestTimeout: TimeInterval = YapPhoneSyncServer.requestTimeout,
        addresses: @escaping () -> PhoneSyncNetwork.Addresses = PhoneSyncNetwork.addresses
    ) {
        self.engine = engine
        self.preferredPort = preferredPort
        self.advertise = advertise
        self.peerToPeer = peerToPeer
        self.serviceName = serviceName
        self.requestTimeout = requestTimeout
        self.addresses = addresses
    }

    var status: Status {
        statusLock.lock()
        defer { statusLock.unlock() }
        return currentStatus
    }

    /// How many large bodies the server holds right now. Tests only.
    var heldLargeBodies: Int {
        queue.sync { largeBodies }
    }

    /// How many of `maxConnections` places are taken right now. Tests only.
    var openConnections: Int {
        queue.sync { sessions.count }
    }

    func start() {
        queue.async { [self] in
            guard !wanted else { return }
            wanted = true
            // Turned off and straight back on: wait for the old listener to free the port, so
            // iPhone Sync comes back on the port it had.
            if closing == nil { openAsConfigured() }
        }
    }

    func stop() {
        queue.async { [self] in
            guard wanted else { return }
            wanted = false
            if let old = listener {
                listener = nil
                closing = old
                old.stateUpdateHandler = { [weak self, weak old] state in
                    guard case .cancelled = state, let self, let old, self.closing === old else { return }
                    self.closing = nil
                    if self.wanted, self.listener == nil { self.openAsConfigured() }
                }
                old.cancel()
            }
            for session in Array(sessions.values) { close(session) }
            publish(Status())
        }
    }

    // MARK: Listener

    static func listenerParameters(peerToPeer: Bool) -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = peerToPeer
        return parameters
    }

    /// How a listener was asked for.
    struct Mode: Equatable, Sendable {
        var port: UInt16
        var advertise: Bool
        var peerToPeer: Bool
    }

    /// What to do about a listener that failed, or is waiting.
    enum Recovery: Equatable, Sendable {
        case reopen(Mode, after: TimeInterval)
        /// It comes up by itself when it can.
        case wait
        case giveUp
    }

    /// How long to wait before each try at being announced again. Bonjour can go away for a
    /// moment (its daemon restarts, the network changes) and is there again on the next one.
    static let bonjourRetryDelays: [TimeInterval] = [0, 1, 5]
    /// Announced for this long, a listener has all of its tries again.
    static let bonjourSettled: TimeInterval = 60

    /// - Parameters:
    ///   - cameUp: this listener was listening before.
    ///   - bonjourFailures: how often Bonjour has failed since it last settled, before this.
    static func recovery(
        from error: NWError, failed: Bool, mode: Mode, cameUp: Bool, bonjourFailures: Int
    ) -> Recovery {
        var next = mode
        next.peerToPeer = false
        switch error {
        case .dns where !mode.advertise:
            break
        case .dns:
            // Local Network access is off, or Bonjour stays away: still serve by address.
            // Peer-to-peer has no use without a name to be found by.
            guard !CollabDiscovery.isPolicyDenied(error), bonjourFailures < bonjourRetryDelays.count else {
                next.advertise = false
                return .reopen(next, after: 0)
            }
            // Announced on the network alone: peer-to-peer may be what Bonjour choked on.
            return .reopen(next, after: bonjourRetryDelays[bonjourFailures])
        case .posix(.EADDRINUSE):
            next.peerToPeer = mode.peerToPeer
        default:
            // With no network around, peer-to-peer is what is needed: not given up for that.
            guard failed else { return .wait }
            // It may be that this Mac does not allow it. One that came up before was allowed it.
            if mode.peerToPeer, !cameUp { return .reopen(next, after: 0) }
            next.peerToPeer = mode.peerToPeer
        }
        guard failed || error == .posix(.EADDRINUSE) else { return .wait }
        // The preferred port is taken: whichever the system hands out.
        guard mode.port != 0 else { return .giveUp }
        next.port = 0
        return .reopen(next, after: 0)
    }

    private func openAsConfigured() {
        bonjourFailures = 0
        open(Mode(port: preferredPort, advertise: advertise, peerToPeer: peerToPeer))
    }

    private func open(_ mode: Mode) {
        guard wanted, listener == nil, closing == nil else { return }
        let parameters = Self.listenerParameters(peerToPeer: mode.peerToPeer)
        let listener: NWListener
        do {
            if let fixed = NWEndpoint.Port(rawValue: mode.port), mode.port != 0 {
                listener = try NWListener(using: parameters, on: fixed)
            } else {
                listener = try NWListener(using: parameters)
            }
        } catch {
            recover(
                from: error as? NWError ?? .posix(.EINVAL), failed: true, mode: mode, cameUp: false, replacing: nil)
            return
        }
        if mode.advertise {
            var record = NWTXTRecord()
            record["v"] = PhoneSyncProtocol.version
            for (key, value) in engine.reportedPeer?.bonjourFields ?? [:] { record[key] = value }
            listener.service = NWListener.Service(
                name: PhoneSyncText.truncated(serviceName ?? engine.macName, utf8Bytes: 63),
                type: PhoneSyncProtocol.serviceType, domain: nil,
                txtRecord: record)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.listener(listener, changedTo: state)
        }
        self.listener = listener
        self.mode = mode
        readySince = nil
        listener.start(queue: queue)
    }

    private func listener(_ listener: NWListener, changedTo state: NWListener.State) {
        guard self.listener === listener, let mode else { return }
        switch state {
        case .ready:
            readySince = ContinuousClock.now
            let bound = listener.port?.rawValue
            Log.info("phone sync: listening on port \(bound.map(String.init) ?? "?")\(mode.advertise ? "" : " (not advertised)")")
            publish(Status(
                isRunning: true, port: bound, advertising: mode.advertise, error: nil, peerToPeer: mode.peerToPeer))
        case .waiting(let error):
            recover(from: error, failed: false, mode: mode, cameUp: readySince != nil, replacing: listener)
        case .failed(let error):
            recover(from: error, failed: true, mode: mode, cameUp: readySince != nil, replacing: listener)
        default:
            break
        }
    }

    private func recover(from error: NWError, failed: Bool, mode: Mode, cameUp: Bool, replacing old: NWListener?) {
        if let readySince, ContinuousClock.now - readySince > .seconds(Self.bonjourSettled) { bonjourFailures = 0 }
        let recovery = Self.recovery(
            from: error, failed: failed, mode: mode, cameUp: cameUp, bonjourFailures: bonjourFailures)
        if mode.advertise, case .dns = error { bonjourFailures += 1 }
        switch recovery {
        case .wait:
            publish(Status(isRunning: false, port: nil, advertising: false, error: error.localizedDescription))
        case .giveUp:
            Log.info("phone sync: could not start (\(error.localizedDescription))")
            if let old { replace(old) {} }
            publish(Status(isRunning: false, port: nil, advertising: false, error: error.localizedDescription))
        case .reopen(let next, let delay):
            Log.info("""
                phone sync: listener stopped (\(error.localizedDescription)); trying again with \
                bonjour \(next.advertise ? "on" : "off"), peer-to-peer \(next.peerToPeer ? "on" : "off")
                """)
            let reopen = { [weak self] in
                guard let self else { return }
                guard delay > 0 else { return self.open(next) }
                self.publish(Status(isRunning: false, port: nil, advertising: false, error: error.localizedDescription))
                // Started over in the meantime, `open` finds a listener and does nothing.
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.open(next) }
            }
            if let old { replace(old, then: reopen) } else { reopen() }
        }
    }

    /// What Bonjour or the network would report of the listener that is up. Tests only.
    func simulateListenerFailure(_ error: NWError) {
        queue.async { [self] in
            guard let listener else { return }
            self.listener(listener, changedTo: .failed(error))
        }
    }

    /// Cancels `old` and runs `next` once its port is free again.
    private func replace(_ old: NWListener, then next: @escaping () -> Void) {
        listener = nil
        old.stateUpdateHandler = { state in
            if case .cancelled = state { next() }
        }
        old.cancel()
    }

    private func publish(_ status: Status) {
        statusLock.lock()
        let changed = currentStatus != status
        currentStatus = status
        statusLock.unlock()
        if changed { onStatus?(status) }
    }

    // MARK: Connections

    /// How long answering a request for `path` and sending the reply may take. A sealed request
    /// names its path in the clear, so it is given as long as any other.
    static func responseTimeout(for path: String) -> TimeInterval {
        if path == PhoneSyncParityExtraRoute.isolateVoice.rawValue { return isolateVoiceResponseTimeout }
        // A catch-up recognizes what Ambient has not transcribed yet and then asks the LLM, so
        // it is given as long as a transcription is.
        // So is the end of a pairing: someone has to say yes at this Mac.
        let isLong = PhoneSyncComputeRoute.isWork(path) || PhoneSyncParityExtraRoute.isServed(path)
            || PhoneSyncRemoteRoute.isRemote(path) || path == PhoneSyncPairV2.finishPath
            || path == YapperHandoff.path
            || path == PhoneSyncParityRoute.makima
            // An older recording may have to be put together before it can be listened to.
            || PhoneSyncMeetingAudio.handles(path)
        return isLong ? computeResponseTimeout : responseTimeout
    }

    private func accept(_ connection: NWConnection) {
        guard wanted, sessions.count < Self.maxConnections,
              case .hostPort(let remote, _) = connection.endpoint, PhoneSyncNetwork.isLocalPeer(remote)
        else {
            connection.cancel()
            return
        }
        // A larger body, audio or a photo, is taken only from a paired iPhone: asked once the
        // headers are in, and before 413 says anything about how much this Mac takes.
        let engine = engine
        let session = Session(
            connection, bodyLimit: { engine.bodyLimit(for: $0) }, refusal: { engine.refusalBeforeBody(for: $0) },
            admission: { engine.mediaAdmission(of: $0) })
        sessions[ObjectIdentifier(session)] = session
        connection.stateUpdateHandler = { [weak self, weak session] state in
            guard let self, let session else { return }
            switch state {
            case .ready:
                self.receive(session)
            case .failed, .cancelled:
                self.close(session)
            default:
                break
            }
        }
        setRequestDeadline(session, after: requestTimeout)
        connection.start(queue: queue)
    }

    /// How long the caller has left to finish sending its request.
    private func setRequestDeadline(_ session: Session, after seconds: TimeInterval) {
        setDeadline(session, after: seconds) { [weak self, weak session] in
            guard let self, let session, !session.answering else { return }
            self.send(.error(408, "Request timed out"), on: session)
        }
    }

    private func setDeadline(_ session: Session, after seconds: TimeInterval, _ action: @escaping () -> Void) {
        session.deadline?.cancel()
        let item = DispatchWorkItem(block: action)
        session.deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func receive(_ session: Session) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self, weak session] data, _, isComplete, error in
            guard let self, let session, !session.closed, !session.answering else { return }
            var result = PhoneSyncHTTPAccumulator.Result.incomplete
            if let data, !data.isEmpty { result = session.accumulator.append(data) }
            // The headers are read and announce a large body (only a paired iPhone is let past
            // `maxBodyBytes`). It is given room before any more of it is read, or told at once
            // that there is none, so two of them are never held together.
            if !session.extended, (session.accumulator.announcedBodyBytes ?? 0) > PhoneSyncProtocol.maxBodyBytes {
                session.extended = true
                guard self.largeBodies < PhoneSyncProtocol.maxLargeBodies else {
                    Log.info("phone sync: large upload declined (busy)")
                    // Told from its headers alone: the body it is sending is dropped, not kept.
                    // Only a paired iPhone's headers get a request this far, so it is read from
                    // a moment longer and hears `busy` rather than a reset.
                    self.send(Self.largeBodyBusy, on: session, refused: .drain)
                    return
                }
                self.largeBodies += 1
                session.holdsLargeBody = true
                // A tailnet over a mobile network is slow uphill: longer to send all of it.
                self.setRequestDeadline(session, after: self.requestTimeout * Self.largeBodyTimeoutFactor)
            }
            switch result {
            case .request(let request):
                self.answer(request, on: session)
            case .failure(let status, let message):
                let headers = status == 401 ? ["WWW-Authenticate": "Bearer"] : [:]
                // Refused, perhaps with a body still on its way: answer now and keep none of it.
                // A paired iPhone told its body is too large is read from a moment longer, so
                // the 413 reaches it. Anyone else is hung up on as soon as the reply is sent.
                let paired = session.accumulator.oversized.map { self.engine.isPairedCaller($0) } ?? false
                self.send(.error(status, message, headers: headers), on: session, refused: paired ? .drain : .hangUp)
            case .refusal(let response):
                // 401 or 403 for who is asking: nobody this Mac knows, so nothing more is read.
                self.send(response, on: session, refused: .hangUp)
            case .incomplete:
                if isComplete || error != nil {
                    self.close(session)
                } else {
                    self.receive(session)
                }
            }
        }
    }

    private func answer(_ request: PhoneSyncHTTPRequest, on session: Session) {
        session.answering = true
        var dialed: NWEndpoint.Host?
        var port = status.port ?? preferredPort
        if case .hostPort(let host, let bound)? = session.connection.currentPath?.localEndpoint {
            dialed = host
            port = bound.rawValue
        }
        // Only pairing and syncing hand an address back, so only they look the interfaces up.
        let finishesPairing = request.path == PhoneSyncPairV2.finishPath
        let isPairing = request.path == "/v1/pair" || finishesPairing
        // Both wait for somebody at this Mac to say yes.
        let asksSomebody = finishesPairing || request.path == YapperHandoff.path
        let known = isPairing || request.path == "/v1/sync" ? addresses() : nil
        let local = isPairing ? known.flatMap { PhoneSyncNetwork.pairingHost(dialed: dialed, addresses: $0) } : nil
        var info = PhoneSyncConnectionInfo(localHost: local, port: port, tailscaleHost: known?.tailscale)
        if case .hostPort(let remote, _) = session.connection.endpoint {
            info.isLinkLocal = PhoneSyncNetwork.isLinkLocal(remote) || (dialed.map(PhoneSyncNetwork.isLinkLocal) ?? false)
            info.isPeerToPeer = PhoneSyncNetwork.isPeerToPeer(
                remote, interfaces: session.connection.currentPath?.availableInterfaces.map(\.name) ?? [])
            info.isSameNetwork = dialed.map { PhoneSyncNetwork.isSameNetwork($0, remote) } ?? false
        }
        // A whole take, a piece of a stream or the end of one: the recognizer or the LLM is asked.
        let isCompute = PhoneSyncComputeRoute.isWork(request.path)
            || PhoneSyncParityExtraRoute(rawValue: request.path).map {
                PhoneSyncParityExtraRoute.served.contains($0) && $0.needsCompute
            } == true
        // Watching or steering this Mac's session: someone is looking at an iPhone, waiting.
        let isRemote = PhoneSyncRemoteRoute.isRemote(request.path) || request.path == PhoneSyncParityRoute.makima
        setDeadline(session, after: Self.responseTimeout(for: request.path)) { [weak self, weak session] in
            guard let self, let session else { return }
            self.close(session)
        }
        let engine = engine
        // Syncing is background work. A transcription, a polish or a tap on a remote has someone
        // waiting for it.
        let work = Task.detached(priority: isCompute || isRemote ? .userInitiated : .utility) { [weak self, weak session] in
            let response = await engine.respond(to: request, connection: info)
            self?.queue.async {
                guard let self, let session, !session.closed else { return }
                self.send(response, on: session, keepDeadline: true)
            }
        }
        // Stopped when the caller goes away first, so a catch-up nobody will read lets go of
        // the recognizer and the LLM too.
        if isCompute || isRemote || asksSomebody {
            session.work = work
            // A clean-up nobody waits for any more would keep the compute slot, and the only place
            // for a large body, for as long as ten minutes.
            // So would an answer of Makima's that was stopped on the iPhone.
            if asksSomebody || request.path == PhoneSyncParityExtraRoute.isolateVoice.rawValue || request.path == PhoneSyncComputeRoute.chat {
                watchForHangUp(session)
            }
        }
    }

    /// An iPhone that hangs up while someone at this Mac is being asked about it, perhaps because
    /// the codes differed there, is not paired: the question goes away with it. So does the work on
    /// a meeting's voices when its iPhone stops waiting. It has sent its whole request, so all
    /// there is left to read is the end.
    private func watchForHangUp(_ session: Session) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) {
            [weak self, weak session] _, _, isComplete, error in
            guard let self, let session, !session.closed, isComplete || error != nil else { return }
            self.close(session)
        }
    }

    /// What becomes of a caller that is refused before it has finished sending.
    private enum Refused {
        /// Closed the moment the reply is sent. For anyone who is not a paired iPhone.
        case hangUp
        /// Read from and ignored for up to `lingerTimeout`. For a paired iPhone alone.
        case drain
    }

    private func send(
        _ response: PhoneSyncHTTPResponse, on session: Session, keepDeadline: Bool = false, refused: Refused? = nil
    ) {
        guard !session.closed else { return }
        session.answering = true
        let lingering = refused == .drain
        // Said with every answer, a refusal included. Build 12 does not look at it.
        var response = response
        response.headers[PhoneSyncE2EE.advertisementHeader] = String(PhoneSyncE2EE.version)
        if refused != nil {
            // Drained or not, a refused caller has its place no longer than this.
            setDeadline(session, after: Self.lingerTimeout) { [weak self, weak session] in
                guard let self, let session else { return }
                self.close(session)
            }
        } else if !keepDeadline {
            setDeadline(session, after: Self.responseTimeout) { [weak self, weak session] in
                guard let self, let session else { return }
                self.close(session)
            }
        }
        session.connection.send(
            content: response.serialized(), contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [weak self, weak session] error in
                guard let self, let session else { return }
                // Closing with unread bytes waiting resets the connection, and the caller may
                // never see the reply. So what it is still sending is read and dropped.
                if !lingering || error != nil { self.close(session) }
            })
        if lingering { discard(session) }
    }

    /// Reads and throws away what a refused paired iPhone is still sending, until it stops or
    /// the linger deadline closes the connection. Not one byte of it is kept.
    private func discard(_ session: Session) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self, weak session] _, _, isComplete, error in
            guard let self, let session, !session.closed else { return }
            if isComplete || error != nil {
                self.close(session)
            } else {
                self.discard(session)
            }
        }
    }

    private func close(_ session: Session) {
        guard !session.closed else { return }
        session.closed = true
        session.deadline?.cancel()
        session.deadline = nil
        session.work?.cancel()
        session.work = nil
        if session.holdsLargeBody {
            session.holdsLargeBody = false
            largeBodies -= 1
        }
        session.connection.stateUpdateHandler = nil
        session.connection.cancel()
        sessions.removeValue(forKey: ObjectIdentifier(session))
    }
}

// MARK: - App glue

/// What Settings shows.
struct PhoneSyncSnapshot: Equatable, Sendable {
    var isRunning = false
    var port: UInt16?
    var advertising = false
    var error: String?
    var macName = ""
    var addresses = PhoneSyncNetwork.Addresses()
    var pairing: PhoneSyncPairingCode?
    /// An iPhone that knows the code, waiting for a yes.
    var approval: PhoneSyncPairingRequest?
    var devices: [PhoneSyncDevice] = []
    /// By device identifier: why that iPhone does not sync, and which end has to be updated.
    var versionProblems: [String: YapSyncCompatibility] = [:]
}

/// Observed only by the iPhone Sync section, so a sync never redraws the rest of Settings.
final class PhoneSyncModel: ObservableObject {
    @Published var snapshot = PhoneSyncSnapshot()
    var onStartPairing: (() -> Void)?
    var onCancelPairing: (() -> Void)?
    var onAnswerPairing: ((UUID, Bool) -> Void)?
    var onUnpair: ((String) -> Void)?
    var onRefresh: (() -> Void)?
    /// Keeps a photo that came in a chat, as one from a paired iPhone is kept. Whether it was.
    var onKeepPhoto: ((Data) async -> Bool)?
}

/// Owns the engine and the server for the app. Main thread, except where noted.
final class PhoneSyncService {
    let engine: PhoneSyncEngine
    private let server: YapPhoneSyncServer
    private weak var model: PhoneSyncModel?
    private var enabled = false
    private var expiry: DispatchWorkItem?
    private let work = DispatchQueue(label: "yap.phone-sync.service", qos: .utility)

    init(host: PhoneSyncEngine.Host, model: PhoneSyncModel, devices: PhoneSyncDeviceStore = PhoneSyncDeviceStore()) {
        engine = PhoneSyncEngine(host: host, devices: devices)
        server = YapPhoneSyncServer(engine: engine)
        self.model = model
        engine.onChange = { [weak self] in self?.refresh() }
        server.onStatus = { [weak self] _ in self?.refresh() }
        model.onStartPairing = { [weak self] in self?.startPairing() }
        model.onKeepPhoto = { [engine] body in
            let chats = PhoneSyncDevice(deviceId: "chats", deviceName: "Chats", tokenHash: "", pairedAt: 0)
            let answer = await engine.media.respond(to: PhoneSyncHTTPRequest(method: "POST", path: "/v1/media", body: body), device: chats, now: Date())
            return (try? JSONDecoder().decode(PhoneSyncMediaResponse.self, from: answer.body))?.saved == true
        }
        model.onCancelPairing = { [weak self] in self?.cancelPairing() }
        model.onAnswerPairing = { [weak self] id, approved in self?.engine.approvals.answer(approved, to: id) }
        model.onUnpair = { [weak self] deviceId in self?.unpair(deviceId) }
        model.onRefresh = { [weak self] in self?.refresh() }
        refresh()
    }

    func apply(enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if enabled {
            server.start()
        } else {
            engine.pairing.cancel()
            engine.approvals.answer(false)
            expiry?.cancel()
            server.stop()
        }
        refresh()
    }

    func shutdown() {
        server.stop()
    }

    /// Shows a new code. The caller turns iPhone Sync on first.
    func startPairing() {
        engine.approvals.answer(false)
        let code = engine.pairing.begin()
        expiry?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.refresh() }
        expiry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, code.expiresAt.timeIntervalSinceNow) + 0.2, execute: item)
        refresh()
    }

    func cancelPairing() {
        engine.pairing.cancel()
        engine.approvals.answer(false)
        expiry?.cancel()
        refresh()
    }

    func unpair(_ deviceId: String) {
        engine.devices.unpair(deviceId: deviceId)
        engine.versions.forget(deviceId)
        refresh()
    }

    /// Any thread. Gathers the snapshot off the main thread, then publishes it.
    func refresh() {
        work.async { [weak self] in
            guard let self else { return }
            let status = self.server.status
            let snapshot = PhoneSyncSnapshot(
                isRunning: status.isRunning, port: status.port, advertising: status.advertising,
                error: status.error, macName: self.engine.macName, addresses: PhoneSyncNetwork.addresses(),
                pairing: self.engine.pairing.current, approval: self.engine.approvals.current,
                devices: self.engine.devices.devices, versionProblems: self.engine.versions.problems)
            DispatchQueue.main.async { [weak self] in
                guard let model = self?.model, model.snapshot != snapshot else { return }
                model.snapshot = snapshot
            }
        }
    }
}
