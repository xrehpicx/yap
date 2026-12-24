import Foundation

// Linux compute servers (`yap server`).
//
// One transcribes and polishes, and that is all it does: it has no history, no vocabulary, no
// Vibes and no photos, and no route to send them to. So it is never in `YapSyncState.macs`, where
// everything that syncs looks for a Mac. It is in `computeServers`, which only what follows reads.

/// What is at the other end of a pairing.
public enum YapComputeNodeKind: String, Codable, Equatable, Sendable {
    case mac
    case linuxServer = "linux-server"

    /// Nothing said is a Mac: no Mac says it. Something this build does not know is an error, never a
    /// Mac: it would be sent everything a Mac is.
    static func said<Key: CodingKey>(in container: KeyedDecodingContainer<Key>, forKey key: Key) throws -> YapComputeNodeKind {
        try container.decodeIfPresent(YapComputeNodeKind.self, forKey: key) ?? .mac
    }
}

public extension YapSyncState {
    var servers: [YapPairedMac] { computeServers ?? [] }

    /// Everything a dictation can be offered to.
    var computeNodes: [YapPairedMac] { macs + servers }

    func computeServer(id: UUID) -> YapPairedMac? { servers.first { $0.id == id } }

    /// The server a pairing that just succeeded was with, when it is one already paired. Its own id
    /// for itself settles it.
    func computeServer(remoteID: String?, pairedVia endpoint: YapSyncEndpoint) -> YapPairedMac? {
        servers.first { remoteID != nil && $0.remoteMacId == remoteID } ?? servers.first { $0.remoteMacId == nil && $0.isReached(at: endpoint) }
    }

    mutating func upsertComputeServer(_ server: YapPairedMac) {
        guard server.kind == .linuxServer else { return }
        var incoming = server
        incoming.token = ""
        incoming.isPrimarySync = false
        var list = servers
        if let index = list.firstIndex(where: { $0.id == incoming.id }) { list[index] = incoming } else { list.append(incoming) }
        computeServers = list
    }

    @discardableResult
    mutating func removeComputeServer(id: UUID) -> YapPairedMac? {
        guard let removed = computeServer(id: id) else { return nil }
        let rest = servers.filter { $0.id != id }
        computeServers = rest.isEmpty ? nil : rest
        return removed
    }

    mutating func updateComputeServer(id: UUID, _ change: (inout YapPairedMac) -> Void) {
        guard var server = computeServer(id: id) else { return }
        change(&server)
        upsertComputeServer(server)
    }
}

// MARK: - Privacy Lock

/// What Privacy Lock lets out of this iPhone to be transcribed, as things are at this moment.
///
/// Off, everything the user paired and switched on. On, nothing, but for what they allowed. It is
/// only ever about what is being said now: what was saved is never sent anywhere while it is on.
public struct YapComputeLockGate: Equatable, Sendable {
    public var isLocked: Bool
    public var allowsPairedMacs: Bool
    public var allowsComputeServers: Bool

    /// Before anything could be read, and when it cannot be.
    public static let closed = YapComputeLockGate(isLocked: true, allowsPairedMacs: false, allowsComputeServers: false)

    public init(isLocked: Bool, allowsPairedMacs: Bool, allowsComputeServers: Bool) {
        self.isLocked = isLocked
        self.allowsPairedMacs = allowsPairedMacs
        self.allowsComputeServers = allowsComputeServers
    }

    public func allows(_ kind: YapComputeNodeKind) -> Bool {
        guard isLocked else { return true }
        switch kind {
        case .mac: return allowsPairedMacs
        case .linuxServer: return allowsComputeServers
        }
    }

    public func allows(_ node: YapPairedMac) -> Bool { allows(node.kind) }
}

public extension YapSharedStore {
    /// Read from what is saved, every time: right before audio goes out, and before what comes back is
    /// used. Settings that are missing a part, damaged, or do not agree with each other are locked, and
    /// allow nothing.
    func loadComputeLockGate() -> YapComputeLockGate {
        let stored = loadSettingsWithSource()
        let isKnown = stored.source != .unreadable && (stored.settings.privacyLockEnabled || !isPrivacyLockOnOrUnknown)
        guard isKnown else { return .closed }
        return YapComputeLockGate(
            isLocked: stored.settings.privacyLockEnabled, allowsPairedMacs: stored.settings.lockAllowsPairedMacs,
            allowsComputeServers: stored.settings.lockAllowsComputeServers)
    }
}

// MARK: - The QR Code

/// `yap://pair-server?…`, as `yap server pair` draws it. It fills in the form and nothing else: the
/// user still says that both ends show the same number.
public struct YapServerPairingLink: Equatable, Sendable, Identifiable {
    public static let host = "pair-server"

    public var name: String
    /// The address at home, and the one away from it. At least one is there.
    public var endpoints: [YapSyncEndpoint]
    public var code: String
    /// The server's lasting key. Whoever answers has to hold it.
    public var key: Data

    public var id: Data { key }

    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == "yap", url.host?.lowercased() == Self.host,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let port = value("p").flatMap(Int.init), (1...65535).contains(port),
              let code = value("c"), YapPairingPIN.isComplete(code),
              let key = value("k").flatMap(Self.base64URL), key.count == YapPhoneSyncPairV2.keyBytes else { return nil }
        endpoints = [value("h"), value("ts")].compactMap { host in
            guard let host, !host.isEmpty, host.utf8.count <= 253,
                  host.utf8.allSatisfy({ byte in
                      (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                          || [0x2D, 0x2E, 0x3A, 0x5F].contains(byte)
                  }) else { return nil }
            return YapSyncEndpoint(host: host, port: port)
        }
        guard !endpoints.isEmpty else { return nil }
        // Anybody can make such a link: its name is shown as one short line.
        let said = (value("n") ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !$0.properties.isBidiControl }
        let shown = String(String.UnicodeScalarView(said)).trimmingCharacters(in: .whitespacesAndNewlines)
        name = shown.isEmpty ? "Linux server" : String(shown.prefix(64))
        self.code = code
        self.key = key
    }

    private static func base64URL(_ text: String) -> Data? {
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}

// MARK: - Unpairing

public extension YapPeerSyncClient {
    /// Tells a Linux server to forget this iPhone. Sealed or not at all, and nobody waits for it: one
    /// that is off is told nothing, and `yap server revoke` does the same there.
    func unpairServer(_ server: YapPairedMac) async {
        guard server.kind == .linuxServer, !server.token.isEmpty else { return }
        for endpoint in server.endpointCandidates() {
            let request = YapHTTPRequest(
                method: "POST", path: "/v1/unpair", headers: ["Authorization": "Bearer \(server.token)"], body: Data("{}".utf8))
            if (try? await transport.send(request, to: endpoint, timeout: 4)) != nil { return }
        }
    }
}

// MARK: - What Each Can Be Asked

/// The two things that are sent out to be done.
public enum YapComputeWork: Sendable {
    case dictation
    case meetingTitle
}

public extension YapPairedMac {
    /// Whether it is worth asking. A server that was set up without a speech model, or without a
    /// language model, says so; one that has not said yet is asked.
    func does(_ work: YapComputeWork) -> Bool {
        guard kind == .linuxServer, let capabilities else { return true }
        switch work {
        case .dictation: return capabilities.asrModel?.isEmpty == false
        case .meetingTitle: return capabilities.polishModel != nil
        }
    }
}

public extension YapComputeFailure {
    /// `summary`, for what is not a Mac.
    func summary(for kind: YapComputeNodeKind) -> String {
        guard kind == .linuxServer else { return summary }
        switch self {
        case .unsupported: return "Update Yap Server"
        case .unavailable: return "Speech model not answering"
        case .badResponse, .unauthorized: return "Not available. If it was unpaired there, pair it again."
        default: return summary
        }
    }
}
