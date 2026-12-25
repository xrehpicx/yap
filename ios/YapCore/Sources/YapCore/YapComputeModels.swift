import Foundation

// Paired Mac Compute and multi-Mac pairing.
//
// An iPhone can pair with more than one Mac. One of them is the Primary Sync Mac: history,
// vocabulary, Vibes, learned corrections, diagnostic logs and Auto-Paste all go there. Any
// of them can also do the work of a dictation: the iPhone sends the captured audio, the Mac
// runs its own speech and formatting models and sends the text back.
//
//   GET  /v1/compute/capabilities  `Authorization: Bearer <token>` → YapMacComputeCapabilities
//   POST /v1/compute/transcribe    YapComputeTranscribeRequest → YapComputeTranscribeResponse
//   POST /v1/compute/polish        YapComputePolishRequest → YapComputePolishResponse
//   POST /v1/compute/meeting-title YapComputeMeetingTitleRequest → YapComputeMeetingTitleResponse
//
// `403` with `code: "disabled"`, and `503` with `code: "busy"` or `code: "unavailable"`, are
// not errors to show: the next Mac is asked, and after the last one this iPhone does the
// work itself.

// MARK: - What a Mac Can Do

/// Body of `GET /v1/compute/capabilities`, and the `compute` summary in a sync response.
public struct YapMacComputeCapabilities: Codable, Equatable, Sendable {
    /// "Let paired iPhones use this Mac" is switched on there.
    public var enabled: Bool
    public var macName: String
    public var macModel: String?
    public var asrModel: String?
    public var asrReady: Bool
    public var formatterReady: Bool
    public var repairReady: Bool
    public var llmModel: String?
    public var llmRunning: Bool
    public var llmInstalled: Bool
    /// "Local AI Polish" is on in that Mac's settings. `false`: it has a model and polishes
    /// for nobody. `nil` from a Mac that does not say, which is taken to polish.
    public var llmEnabled: Bool?
    /// `m4a`, `wav`, `pcm16k`. Empty from a Mac that does not say.
    public var supportsAudioFormats: [String]
    /// The Mac is dictating, or already working for an iPhone: a request sent now would be
    /// answered `503 busy`. `nil` from a Mac that does not say.
    public var busy: Bool?
    /// The Mac takes audio in pieces while the user talks (`/v1/compute/stream/…`). `nil`
    /// from a Mac from before streaming, which is taken not to.
    public var supportsStreaming: Bool?
    /// The most audio one dictation stream may hold there. `nil` from a Mac that does not say,
    /// which holds `YapComputeTiming.oldestStreamLimit`.
    public var maxStreamDictationSeconds: Int?
    /// The Mac says what session it is running and takes its controls (`/v1/remote/…`).
    /// `nil` from a Mac that does not say.
    public var supportsRemoteSession: Bool?
    /// It answers `/v1/compute/chat`. `nil` from one that does not say.
    public var supportsChat: Bool?
    /// What is answering. A Linux server says `linux-server`.
    public var kind: YapComputeNodeKind = .mac

    /// What stands in for the polish model when the Mac's polish is switched off.
    public static let polishOffLabel = "Mac AI Polish off"

    public init(
        enabled: Bool,
        macName: String,
        macModel: String? = nil,
        asrModel: String? = nil,
        asrReady: Bool = true,
        formatterReady: Bool = false,
        repairReady: Bool = false,
        llmModel: String? = nil,
        llmRunning: Bool = false,
        llmInstalled: Bool = false,
        llmEnabled: Bool? = nil,
        supportsAudioFormats: [String] = [],
        busy: Bool? = nil,
        supportsStreaming: Bool? = nil,
        maxStreamDictationSeconds: Int? = nil,
        supportsRemoteSession: Bool? = nil
    ) {
        self.enabled = enabled
        self.macName = macName
        self.macModel = macModel
        self.asrModel = asrModel
        self.asrReady = asrReady
        self.formatterReady = formatterReady
        self.repairReady = repairReady
        self.llmModel = llmModel
        self.llmRunning = llmRunning
        self.llmInstalled = llmInstalled
        self.llmEnabled = llmEnabled
        self.supportsAudioFormats = supportsAudioFormats
        self.busy = busy
        self.supportsStreaming = supportsStreaming
        self.maxStreamDictationSeconds = maxStreamDictationSeconds
        self.supportsRemoteSession = supportsRemoteSession
    }

    /// One missing or malformed field costs that field, never the answer.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        macName = (try? c.decodeIfPresent(String.self, forKey: .macName)) ?? "Mac"
        macModel = try? c.decodeIfPresent(String.self, forKey: .macModel)
        asrModel = try? c.decodeIfPresent(String.self, forKey: .asrModel)
        // A Mac that says it is on and nothing else is taken at its word.
        asrReady = (try? c.decodeIfPresent(Bool.self, forKey: .asrReady)) ?? enabled
        formatterReady = (try? c.decodeIfPresent(Bool.self, forKey: .formatterReady)) ?? false
        repairReady = (try? c.decodeIfPresent(Bool.self, forKey: .repairReady)) ?? false
        llmModel = try? c.decodeIfPresent(String.self, forKey: .llmModel)
        llmRunning = (try? c.decodeIfPresent(Bool.self, forKey: .llmRunning)) ?? false
        llmInstalled = (try? c.decodeIfPresent(Bool.self, forKey: .llmInstalled)) ?? false
        // Left out by a Mac from before it said so: nothing is assumed either way.
        llmEnabled = try? c.decodeIfPresent(Bool.self, forKey: .llmEnabled)
        supportsAudioFormats = (try? c.decodeIfPresent([String].self, forKey: .supportsAudioFormats)) ?? []
        busy = try? c.decodeIfPresent(Bool.self, forKey: .busy)
        supportsStreaming = try? c.decodeIfPresent(Bool.self, forKey: .supportsStreaming)
        supportsChat = try? c.decodeIfPresent(Bool.self, forKey: .supportsChat)
        maxStreamDictationSeconds = try? c.decodeIfPresent(Int.self, forKey: .maxStreamDictationSeconds)
        supportsRemoteSession = try? c.decodeIfPresent(Bool.self, forKey: .supportsRemoteSession)
        kind = try YapComputeNodeKind.said(in: c, forKey: .kind)
    }

    /// Switched on, and its speech model is loaded.
    public var isUsable: Bool {
        enabled && asrReady
    }

    /// Ready for a live stream: usable, and it said it takes one.
    public var canStream: Bool {
        isUsable && supportsStreaming == true
    }

    /// How long a dictation this Mac takes as a stream.
    public var streamDictationLimit: TimeInterval {
        guard let seconds = maxStreamDictationSeconds, seconds > 0 else { return YapComputeTiming.oldestStreamLimit }
        return TimeInterval(seconds)
    }

    /// The model this Mac polishes with. `nil` when it has none, and when its polish is
    /// switched off: a model that is installed and not used is not shown as doing the work.
    public var polishModel: String? {
        guard llmEnabled != false,
              let model = llmModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
            return nil
        }
        return model
    }

    /// "Parakeet TDT v3 · Gemma 4 E2B (MLX)", or "Parakeet TDT v3 · Mac AI Polish off" for
    /// a Mac that says its polish is switched off.
    public var modelSummary: String {
        let speech = asrModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let polish = llmEnabled == false ? Self.polishOffLabel : polishModel
        return [speech, polish]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// A Mac that lists no formats is sent raw PCM, which every build of it reads.
    public func supports(_ format: YapOffloadWireFormat) -> Bool {
        supportsAudioFormats.isEmpty
            ? format == .pcm16k
            : supportsAudioFormats.contains { $0.lowercased() == format.rawValue }
    }
}

// MARK: - A Paired Mac

/// One Mac this iPhone has paired with.
public struct YapPairedMac: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var macName: String
    /// The Mac's bearer token. It lives in the Keychain and is filled in from there when a
    /// request is about to be made: it is never written with the rest of this record.
    public var token: String
    /// The Bonjour service this Mac answers as on the local network.
    public var bonjourServiceName: String?
    public var bonjourDomain: String?
    /// The address the Mac reported for itself on the local network.
    public var lastHost: String?
    public var port: Int
    /// "Away From This Wi-Fi": a Tailscale name or an address, typed in or filled in.
    public var manualHost: String?
    public var manualPort: Int?
    /// What Yap last filled `manualHost` in with. While the two still match, a newer report
    /// from the Mac may replace it; anything else was typed.
    public var autoFilledTailscaleHost: String?
    public var pairedAt: Date
    public var lastSyncedAt: Date?
    /// What the Mac last said it can do. Kept so its models show while it is out of reach.
    public var capabilities: YapMacComputeCapabilities?
    /// History, vocabulary, Vibes, logs and Auto-Paste go to this Mac. Exactly one has it.
    public var isPrimarySync: Bool
    /// "Use for Compute".
    public var computeEnabled: Bool
    /// The address the last successful request used; tried first next time.
    public var lastWorkingEndpoint: YapSyncEndpoint?
    /// This Mac's `serverTime` from its last sync; sent back as `since`.
    public var lastServerTime: Double
    /// Local clock when the last payload for this Mac was built.
    public var lastPushedAt: Double?
    /// The Mac's own id for itself: `macId` in `/v1/pair`, `/v1/sync` and
    /// `/v1/remote/status`. `nil` for a Mac that has not said. `id` above is this iPhone's
    /// id for the pairing and never leaves it.
    public var remoteMacId: String?
    /// The symbol the user chose for this Mac, one of `YapDeviceIconCatalog.all`. `nil`
    /// until they choose: its name decides then (`resolvedIconSymbolName`). It is this
    /// iPhone's own way of telling its Macs apart, and is never sent to the Mac.
    public var iconSymbolName: String?
    /// Paired over v2: nothing is ever sent to this Mac but encrypted, and it is never paired
    /// with again any other way.
    public private(set) var e2eeRequired = false
    /// The Mac's lasting key, as the pairing proved it.
    public private(set) var macE2EEPubKey: Data?
    /// What it is, as the pairing said. It never changes: not for anything it says later.
    public let kind: YapComputeNodeKind

    public init(
        id: UUID = UUID(),
        macName: String,
        token: String = "",
        bonjourServiceName: String? = nil,
        bonjourDomain: String? = nil,
        lastHost: String? = nil,
        port: Int = YapPeerSyncConstants.defaultPort,
        manualHost: String? = nil,
        manualPort: Int? = nil,
        autoFilledTailscaleHost: String? = nil,
        pairedAt: Date = Date(),
        lastSyncedAt: Date? = nil,
        capabilities: YapMacComputeCapabilities? = nil,
        isPrimarySync: Bool = false,
        computeEnabled: Bool = true,
        lastWorkingEndpoint: YapSyncEndpoint? = nil,
        lastServerTime: Double = 0,
        lastPushedAt: Double? = nil,
        remoteMacId: String? = nil,
        iconSymbolName: String? = nil,
        kind: YapComputeNodeKind = .mac
    ) {
        self.kind = kind
        self.id = id
        self.macName = macName
        self.token = token
        self.bonjourServiceName = bonjourServiceName
        self.bonjourDomain = bonjourDomain
        self.lastHost = lastHost
        self.port = port
        self.manualHost = manualHost
        self.manualPort = manualPort
        self.autoFilledTailscaleHost = autoFilledTailscaleHost
        self.pairedAt = pairedAt
        self.lastSyncedAt = lastSyncedAt
        self.capabilities = capabilities
        self.isPrimarySync = isPrimarySync
        self.computeEnabled = computeEnabled
        self.lastWorkingEndpoint = lastWorkingEndpoint
        self.lastServerTime = lastServerTime
        self.lastPushedAt = lastPushedAt
        self.remoteMacId = remoteMacId
        self.iconSymbolName = YapDeviceIconCatalog.validated(iconSymbolName)
    }

    // `token` is left out on purpose: see the property.
    private enum CodingKeys: String, CodingKey {
        case id, macName, bonjourServiceName, bonjourDomain, lastHost, port, manualHost, manualPort
        case autoFilledTailscaleHost, pairedAt, lastSyncedAt, capabilities, isPrimarySync, computeEnabled
        case lastWorkingEndpoint, lastServerTime, lastPushedAt, remoteMacId, iconSymbolName
        case e2eeRequired, macE2EEPubKey, kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        macName = (try? c.decodeIfPresent(String.self, forKey: .macName)) ?? "Mac"
        token = ""
        bonjourServiceName = try? c.decodeIfPresent(String.self, forKey: .bonjourServiceName)
        bonjourDomain = try? c.decodeIfPresent(String.self, forKey: .bonjourDomain)
        // One an earlier build kept is no use, and is waited for each time.
        lastHost = (try? c.decodeIfPresent(String.self, forKey: .lastHost)).flatMap(Self.lasting)
        port = (try? c.decodeIfPresent(Int.self, forKey: .port)) ?? YapPeerSyncConstants.defaultPort
        manualHost = try? c.decodeIfPresent(String.self, forKey: .manualHost)
        manualPort = try? c.decodeIfPresent(Int.self, forKey: .manualPort)
        autoFilledTailscaleHost = try? c.decodeIfPresent(String.self, forKey: .autoFilledTailscaleHost)
        // Seconds since 1970, like every other time Yap Sync stores, whatever the coder's
        // own date strategy is.
        pairedAt = Date(timeIntervalSince1970: (try? c.decodeIfPresent(Double.self, forKey: .pairedAt)) ?? 0)
        lastSyncedAt = (try? c.decodeIfPresent(Double.self, forKey: .lastSyncedAt)).map(Date.init(timeIntervalSince1970:))
        capabilities = try? c.decodeIfPresent(YapMacComputeCapabilities.self, forKey: .capabilities)
        isPrimarySync = (try? c.decodeIfPresent(Bool.self, forKey: .isPrimarySync)) ?? false
        computeEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .computeEnabled)) ?? true
        lastWorkingEndpoint = (try? c.decodeIfPresent(YapSyncEndpoint.self, forKey: .lastWorkingEndpoint))
            .flatMap(Self.lasting)
        lastServerTime = (try? c.decodeIfPresent(Double.self, forKey: .lastServerTime)) ?? 0
        lastPushedAt = try? c.decodeIfPresent(Double.self, forKey: .lastPushedAt)
        remoteMacId = try? c.decodeIfPresent(String.self, forKey: .remoteMacId)
        // A record from before the picker has none. One that names a symbol this build
        // does not offer reads as "not chosen" too, and the name decides.
        iconSymbolName = YapDeviceIconCatalog.validated(try? c.decodeIfPresent(String.self, forKey: .iconSymbolName))
        macE2EEPubKey = try? c.decodeIfPresent(Data.self, forKey: .macE2EEPubKey)
        e2eeRequired = (try? c.decodeIfPresent(Bool.self, forKey: .e2eeRequired)) ?? (macE2EEPubKey != nil)
        // One of a kind this build does not know is no Mac. Its record is not read at all.
        kind = try YapComputeNodeKind.said(in: c, forKey: .kind)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(macName, forKey: .macName)
        try c.encodeIfPresent(bonjourServiceName, forKey: .bonjourServiceName)
        try c.encodeIfPresent(bonjourDomain, forKey: .bonjourDomain)
        try c.encodeIfPresent(lastHost, forKey: .lastHost)
        try c.encode(port, forKey: .port)
        try c.encodeIfPresent(manualHost, forKey: .manualHost)
        try c.encodeIfPresent(manualPort, forKey: .manualPort)
        try c.encodeIfPresent(autoFilledTailscaleHost, forKey: .autoFilledTailscaleHost)
        try c.encode(pairedAt.timeIntervalSince1970, forKey: .pairedAt)
        try c.encodeIfPresent(lastSyncedAt?.timeIntervalSince1970, forKey: .lastSyncedAt)
        try c.encodeIfPresent(capabilities, forKey: .capabilities)
        try c.encode(isPrimarySync, forKey: .isPrimarySync)
        try c.encode(computeEnabled, forKey: .computeEnabled)
        try c.encodeIfPresent(lastWorkingEndpoint, forKey: .lastWorkingEndpoint)
        try c.encode(lastServerTime, forKey: .lastServerTime)
        try c.encodeIfPresent(lastPushedAt, forKey: .lastPushedAt)
        try c.encodeIfPresent(remoteMacId, forKey: .remoteMacId)
        try c.encodeIfPresent(iconSymbolName, forKey: .iconSymbolName)
        if e2eeRequired { try c.encode(true, forKey: .e2eeRequired) }
        try c.encodeIfPresent(macE2EEPubKey, forKey: .macE2EEPubKey)
        if kind != .mac { try c.encode(kind, forKey: .kind) }
    }

    /// This Mac was paired with over v2, and holds `key`. There is no way back from it.
    public mutating func noteSealedPairing(key: Data) {
        e2eeRequired = true
        macE2EEPubKey = key
    }

    /// Takes the id a Mac gave for itself. Blank is no id; returns whether it changed.
    @discardableResult
    public mutating func noteRemoteMacId(_ reported: String?) -> Bool {
        guard let cleaned = reported?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty,
              cleaned != remoteMacId else { return false }
        remoteMacId = cleaned
        return true
    }

    // MARK: Addresses

    public var bonjourEndpoint: YapSyncEndpoint? {
        guard let name = Self.clean(bonjourServiceName) else { return nil }
        return YapSyncEndpoint(bonjourName: name, domain: Self.clean(bonjourDomain) ?? "local.")
    }

    /// The Mac's own address on the local network.
    public var localEndpoint: YapSyncEndpoint? {
        guard let host = Self.clean(lastHost) else { return nil }
        return YapSyncEndpoint(host: host, port: port)
    }

    /// "Away From This Wi-Fi".
    public var awayEndpoint: YapSyncEndpoint? {
        guard let host = Self.clean(manualHost) else { return nil }
        return YapSyncEndpoint(host: host, port: manualPort ?? port)
    }

    /// Addresses to try, most promising first: the one that worked last time, the Bonjour
    /// service, the address the Mac reported, then the away host.
    public func endpointCandidates() -> [YapSyncEndpoint] {
        var seen = Set<YapSyncEndpoint>()
        return [lastWorkingEndpoint, bonjourEndpoint, localEndpoint, awayEndpoint]
            .compactMap { $0 }
            .filter { seen.insert($0).inserted }
    }

    /// Whether `endpoint` is one of this Mac's own addresses: its Bonjour service, or a
    /// host on the same port. Two Macs can share a host on different ports.
    public func isReached(at endpoint: YapSyncEndpoint) -> Bool {
        switch endpoint.kind {
        case .bonjour:
            guard let mine = Self.clean(bonjourServiceName) else { return false }
            return mine.caseInsensitiveCompare(endpoint.name) == .orderedSame
        case .host:
            return [localEndpoint, awayEndpoint].compactMap { $0 }.contains { known in
                known.port == endpoint.port
                    && known.name.caseInsensitiveCompare(endpoint.name) == .orderedSame
            }
        }
    }

    /// Whether a pairing that just succeeded was with this Mac again, not with a new one.
    /// An address of its own settles it. Failing that the name does, unless the Mac was
    /// found as a Bonjour service and this one is known as a different service.
    public func isSameMac(macName other: String, pairedVia endpoint: YapSyncEndpoint) -> Bool {
        if isReached(at: endpoint) { return true }
        if endpoint.kind == .bonjour, Self.clean(bonjourServiceName) != nil { return false }
        return macName.caseInsensitiveCompare(other) == .orderedSame
    }

    /// Records how this Mac was just paired: the address that was used, and the one the Mac
    /// reported for itself.
    public mutating func notePairing(
        via endpoint: YapSyncEndpoint,
        reportedHost: String?,
        reportedPort: Int?
    ) {
        if let reportedPort, (1...65535).contains(reportedPort) {
            port = reportedPort
        }
        switch endpoint.kind {
        case .bonjour:
            bonjourServiceName = endpoint.name
            bonjourDomain = endpoint.domain
        case .host:
            // A typed address is how this Mac is reached away from its Wi-Fi.
            manualHost = endpoint.name
            manualPort = endpoint.port
            if reportedPort == nil {
                port = endpoint.port
            }
        }
        // A Mac that is on no network reports no address: its Bonjour name is then the way to
        // it, and the address it had before is not. One that names the link it was reached over
        // has said nothing that lasts.
        lastHost = Self.lasting(Self.clean(reportedHost))
        lastWorkingEndpoint = Self.lasting(endpoint)
        lastServerTime = 0
        lastPushedAt = nil
        lastSyncedAt = nil
    }

    /// `host`, unless it is only good for as long as one link is up.
    static func lasting(_ host: String?) -> String? {
        host.flatMap { YapProximity.isLinkLocal($0) ? nil : $0 }
    }

    static func lasting(_ endpoint: YapSyncEndpoint?) -> YapSyncEndpoint? {
        endpoint.flatMap { $0.kind == .host && YapProximity.isLinkLocal($0.name) ? nil : $0 }
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Paired Macs in the Sync State

/// The Primary Sync Mac as something can be sent to it: see `YapSyncState.primaryMacAccess`.
public struct YapPrimaryMacAccess: Equatable, Sendable {
    public let macID: UUID
    public let token: String
    /// Addresses to try, most promising first.
    public let candidates: [YapSyncEndpoint]

    public init(macID: UUID, token: String, candidates: [YapSyncEndpoint]) {
        self.macID = macID
        self.token = token
        self.candidates = candidates
    }
}

// The fields `YapSyncState` has always had (`endpoint`, `macName`, `isPaired`, the sync
// cursors) describe the Primary Sync Mac and stay the live truth for it, so everything that
// syncs, pastes or fetches Vibes reads what it always read. `pairedMacs` lists every Mac,
// the primary included; its record of the primary is brought up to date on every save.
public extension YapSyncState {
    /// Every paired Mac. A state saved by a build that knew one Mac shows it here as the
    /// primary, before anything has been written back.
    var macs: [YapPairedMac] {
        if let pairedMacs, !pairedMacs.isEmpty { return pairedMacs }
        return isPaired ? [YapPairedMac(migrating: self)] : []
    }

    var primaryMac: YapPairedMac? {
        macs.first(where: \.isPrimarySync)
    }

    func pairedMac(id: UUID) -> YapPairedMac? {
        macs.first { $0.id == id }
    }

    /// The Mac a pairing that just succeeded was with, when it is one already paired: the
    /// one that owns the address, and only failing that one that goes by the same name.
    func pairedMac(named macName: String, pairedVia endpoint: YapSyncEndpoint) -> YapPairedMac? {
        macs.first { $0.isReached(at: endpoint) }
            ?? macs.first { $0.isSameMac(macName: macName, pairedVia: endpoint) }
    }

    /// The id the single Mac of an older build gets. It follows from this iPhone's id, so
    /// Yap and Yap Keyboard arrive at the same one.
    var migratedMacID: UUID {
        YapSyncID.uuid(from: "yap.primary-mac.\(deviceId)")
    }

    /// The bearer token `mac` takes: its own, or for the one Mac of an older build, the
    /// token that build kept under a single name. That older token is never handed to any
    /// other Mac: it is not theirs.
    func storedToken(for mac: YapPairedMac, in tokens: YapSyncTokenStoring) -> String? {
        if let token = tokens.loadToken(for: mac.id), !token.isEmpty { return token }
        guard mac.id == migratedMacID, let legacy = tokens.loadToken(), !legacy.isEmpty else { return nil }
        return legacy
    }

    /// What it takes to send something to the Primary Sync Mac: which Mac that is, its
    /// token and its addresses. `nil` when Yap is not paired, or the token is gone.
    ///
    /// For everything that talks to the Mac outside a sync (photos, `POST /v1/media`), so
    /// that it goes to the Mac a sync goes to, under that Mac's token.
    func primaryMacAccess(tokens: YapSyncTokenStoring, extra: YapSyncEndpoint? = nil) -> YapPrimaryMacAccess? {
        guard isPaired, let mac = primaryMac, let token = storedToken(for: mac, in: tokens) else { return nil }
        let candidates = endpointCandidates(extra: extra)
        guard !candidates.isEmpty else { return nil }
        return YapPrimaryMacAccess(macID: mac.id, token: token, candidates: candidates)
    }

    /// Brings `pairedMacs` in line with the primary fields: a pairing from an older build
    /// becomes the first record, and the primary's record takes over what a sync changed.
    /// Returns whether anything changed.
    @discardableResult
    mutating func reconcilePairedMacs(now: Date = Date()) -> Bool {
        let before = self
        var list = pairedMacs ?? []
        if isPaired {
            if let index = list.firstIndex(where: \.isPrimarySync) {
                list[index].takePrimaryFields(from: self)
            } else {
                var migrated = YapPairedMac(migrating: self)
                if migrated.pairedAt.timeIntervalSince1970 <= 0 {
                    migrated.pairedAt = now
                }
                list.insert(migrated, at: 0)
            }
            var hasPrimary = false
            for index in list.indices where list[index].isPrimarySync {
                if hasPrimary { list[index].isPrimarySync = false }
                hasPrimary = true
            }
        } else {
            // The primary is gone (unpaired, or its Mac no longer accepts this iPhone).
            list.removeAll(where: \.isPrimarySync)
            if !list.isEmpty {
                list[0].isPrimarySync = true
                loadPrimaryFields(from: list[0])
            }
        }
        pairedMacs = list.isEmpty ? nil : list
        if list.isEmpty { owesAwayHostToSettings = nil }
        return self != before
    }

    /// Adds a Mac, or replaces the record it already has.
    mutating func upsertPairedMac(_ mac: YapPairedMac, makePrimary: Bool, now: Date = Date()) {
        // A server has no place among what is synced with (`upsertComputeServer`).
        guard mac.kind == .mac else { return }
        reconcilePairedMacs(now: now)
        var list = pairedMacs ?? []
        var incoming = mac
        incoming.token = ""
        let becomesPrimary = makePrimary || list.isEmpty
        if becomesPrimary {
            for index in list.indices { list[index].isPrimarySync = false }
        }
        incoming.isPrimarySync = becomesPrimary
            || (list.first { $0.id == incoming.id }?.isPrimarySync ?? false)
        if let index = list.firstIndex(where: { $0.id == incoming.id }) {
            list[index] = incoming
        } else {
            list.append(incoming)
        }
        pairedMacs = list
        if incoming.isPrimarySync {
            loadPrimaryFields(from: incoming)
        }
    }

    /// Forgets one Mac. When it was the primary, the next one in the list takes over.
    /// Returns the Mac that was removed.
    @discardableResult
    mutating func removePairedMac(id: UUID, now: Date = Date()) -> YapPairedMac? {
        reconcilePairedMacs(now: now)
        var list = pairedMacs ?? []
        guard let index = list.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = list.remove(at: index)
        pairedMacs = list.isEmpty ? nil : list
        guard removed.isPrimarySync else { return removed }
        if list.isEmpty {
            clearPrimaryFields()
        } else {
            list[0].isPrimarySync = true
            pairedMacs = list
            loadPrimaryFields(from: list[0])
        }
        return removed
    }

    /// Makes `id` the Primary Sync Mac. Returns `false` when it already was, or is unknown.
    @discardableResult
    mutating func setPrimarySyncMac(id: UUID, now: Date = Date()) -> Bool {
        // The outgoing primary's record takes its cursors with it.
        reconcilePairedMacs(now: now)
        var list = pairedMacs ?? []
        guard let index = list.firstIndex(where: { $0.id == id }), !list[index].isPrimarySync else {
            return false
        }
        for other in list.indices { list[other].isPrimarySync = (other == index) }
        pairedMacs = list
        loadPrimaryFields(from: list[index])
        return true
    }

    /// Changes one Mac's record. For the primary, use the fields on the state itself for
    /// anything a sync also writes.
    mutating func updatePairedMac(id: UUID, now: Date = Date(), _ change: (inout YapPairedMac) -> Void) {
        reconcilePairedMacs(now: now)
        guard var list = pairedMacs, let index = list.firstIndex(where: { $0.id == id }) else { return }
        let wasPrimary = list[index].isPrimarySync
        change(&list[index])
        list[index].isPrimarySync = wasPrimary
        list[index].token = ""
        pairedMacs = list
    }

    /// Writes the primary's "Away From This Wi-Fi" host, which Settings holds, into its record.
    mutating func setPrimaryAwayHost(_ endpoint: YapSyncEndpoint?, now: Date = Date()) {
        guard let primary = primaryMac else { return }
        updatePairedMac(id: primary.id, now: now) { mac in
            mac.manualHost = endpoint?.name
            mac.manualPort = endpoint?.port
        }
    }

    private mutating func loadPrimaryFields(from mac: YapPairedMac) {
        let first = mac.bonjourEndpoint ?? mac.awayEndpoint ?? mac.localEndpoint
        endpoint = first
        fallbackEndpoint = (mac.localEndpoint == first) ? nil : mac.localEndpoint
        lastWorkingEndpoint = mac.lastWorkingEndpoint
        macName = mac.macName
        isPaired = true
        lastSyncedAt = mac.lastSyncedAt?.timeIntervalSince1970
        lastServerTime = mac.lastServerTime
        lastPushedAt = mac.lastPushedAt
        autoFilledTailscaleHost = mac.autoFilledTailscaleHost ?? autoFilledTailscaleHost
        lastErrorMessage = nil
    }

    private mutating func clearPrimaryFields() {
        owesAwayHostToSettings = nil
        endpoint = nil
        fallbackEndpoint = nil
        lastWorkingEndpoint = nil
        macName = nil
        isPaired = false
        lastSyncedAt = nil
        lastServerTime = 0
        lastPushedAt = nil
    }

    /// Settings with the "Away From This Wi-Fi" host they should have.
    func correctingAwayHost(in settings: YapSettings) -> YapSettings {
        guard owesAwayHostToSettings == true, let primaryMac else { return settings }
        var settings = settings
        settings.setAwayHost(primaryMac.awayEndpoint)
        return settings
    }
}

private extension YapSettings {
    mutating func setAwayHost(_ endpoint: YapSyncEndpoint?) {
        macCompanionHost = endpoint?.name ?? ""
        macCompanionPort = endpoint?.port ?? YapPeerSyncConstants.defaultPort
    }
}

public extension YapSharedStore {
    /// Makes `endpoint` the primary's "Away From This Wi-Fi" host, in Settings and in its
    /// record in `state`; `nil` clears it. Returns whether Settings changed, in which case the
    /// app has to reload them.
    ///
    /// When Settings cannot be saved, `state` says so (`owesAwayHostToSettings`), and is saved
    /// with it: `saveOwedAwayHost` tries again, after Yap was closed as well.
    @discardableResult
    func saveAwayHost(_ endpoint: YapSyncEndpoint?, in state: inout YapSyncState) -> Bool {
        let stored = loadSettingsWithSource()
        let saved = stored.settings
        var settings = saved
        settings.setAwayHost(endpoint)
        // Settings that cannot be read may have another host in them, whatever the copy says.
        let isSaved = (settings == saved && stored.source != .unreadable) || saveSettings(settings)
        state.setPrimaryAwayHost(endpoint)
        state.owesAwayHostToSettings = isSaved ? nil : true
        return isSaved && settings != saved
    }

    /// Saves the host Settings are owed, if they are owed one. Returns whether they changed.
    @discardableResult
    func saveOwedAwayHost(in state: inout YapSyncState) -> Bool {
        guard state.owesAwayHostToSettings == true else { return false }
        return saveAwayHost(state.primaryMac?.awayEndpoint, in: &state)
    }

    /// Fills in the primary's host from the Tailscale address it reported, unless the person
    /// typed their own (`YapTailscaleAutoFill`). Returns whether Settings changed.
    func autoFillAwayHost(from reported: String?, port: Int, in state: inout YapSyncState) -> Bool {
        var settings = state.correctingAwayHost(in: loadSettings())
        var filled = state
        if YapTailscaleAutoFill.apply(reported: reported, port: port, settings: &settings, state: &filled) {
            // Not noted as filled in when it could not be: the next sync does it then.
            guard saveSettings(settings) else { return false }
            filled.owesAwayHostToSettings = nil
            state = filled
            return true
        }
        state = filled
        return false
    }
}

extension YapPairedMac {
    /// The one Mac of a build that knew only one, as a record. Nothing it knew is dropped:
    /// its Bonjour service, the address it reported, the one that last worked and its sync
    /// cursors all carry over.
    init(migrating state: YapSyncState) {
        self.init(
            id: state.migratedMacID,
            macName: state.macName ?? "Mac",
            pairedAt: Date(timeIntervalSince1970: state.lastSyncedAt ?? 0),
            isPrimarySync: true
        )
        let known = [state.endpoint, state.lastWorkingEndpoint].compactMap { $0 }
        if let service = known.first(where: { $0.kind == .bonjour }) {
            bonjourServiceName = service.name
            bonjourDomain = service.domain
        }
        port = state.knownPort
        if let reported = state.fallbackEndpoint, reported.kind == .host {
            lastHost = reported.name
            port = reported.port
        } else if let host = known.first(where: { $0.kind == .host }) {
            lastHost = host.name
            port = host.port
        }
        takePrimaryFields(from: state)
    }

    /// What a sync changes about the primary, copied from the state into its record.
    mutating func takePrimaryFields(from state: YapSyncState) {
        if let name = state.macName, !name.isEmpty {
            macName = name
        }
        if bonjourServiceName == nil, let endpoint = state.endpoint, endpoint.kind == .bonjour {
            bonjourServiceName = endpoint.name
            bonjourDomain = endpoint.domain
        }
        lastWorkingEndpoint = state.lastWorkingEndpoint
        lastSyncedAt = state.lastSyncedAt.map(Date.init(timeIntervalSince1970:))
        lastServerTime = state.lastServerTime
        lastPushedAt = state.lastPushedAt
        autoFilledTailscaleHost = state.autoFilledTailscaleHost
    }
}

public extension YapTailscaleAutoFill {
    /// The same rule for a Mac that is not the primary: its own away host is filled in from
    /// the Tailscale address it reports, unless one was typed for it.
    @discardableResult
    static func apply(reported: String?, port: Int? = nil, mac: inout YapPairedMac) -> Bool {
        guard let reported,
              let endpoint = YapSyncEndpoint.parse(reported, defaultPort: port ?? mac.port) else {
            return false
        }
        let saved = mac.manualHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard saved.isEmpty || saved == mac.autoFilledTailscaleHost else { return false }
        mac.autoFilledTailscaleHost = endpoint.name
        guard mac.manualHost != endpoint.name || mac.manualPort != endpoint.port else { return false }
        mac.manualHost = endpoint.name
        mac.manualPort = endpoint.port
        return true
    }
}

// MARK: - Where Yap Processes Voice

public enum YapComputeMode: Codable, Equatable, Hashable, Sendable {
    /// The highest-priority paired Mac that answers, and this iPhone when none does.
    case automatic
    /// One chosen Mac.
    case specificMac(UUID)
    /// Always on this iPhone. Audio is never sent to a Mac.
    case thisDeviceOnly

    public enum Kind: String, Codable, CaseIterable, Sendable {
        case automatic
        case specificMac
        case thisDeviceOnly
    }

    public var kind: Kind {
        switch self {
        case .automatic: return .automatic
        case .specificMac: return .specificMac
        case .thisDeviceOnly: return .thisDeviceOnly
        }
    }

    public var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .specificMac: return "Specific Mac"
        case .thisDeviceOnly: return "This iPhone Only"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, macID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .automatic
        switch kind {
        case .automatic:
            self = .automatic
        case .thisDeviceOnly:
            self = .thisDeviceOnly
        case .specificMac:
            // Without its Mac, the choice cannot be honored: Automatic it is.
            if let id = try? c.decodeIfPresent(UUID.self, forKey: .macID) {
                self = .specificMac(id)
            } else {
                self = .automatic
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        if case .specificMac(let id) = self {
            try c.encode(id, forKey: .macID)
        }
    }
}

/// How the audio is packed for the trip to the Mac.
public enum YapOffloadWireFormat: String, Codable, CaseIterable, Sendable {
    /// 16 kHz mono 16-bit PCM, little-endian, no header. Nothing to encode.
    case pcm16k
    case wav
    /// AAC, about 4 KB a second.
    case m4a
}

public enum YapOffloadAudioFormat: String, Codable, CaseIterable, Sendable {
    /// Raw PCM for a short clip, AAC for a long one.
    case automatic
    case pcm16k
    case m4a

    /// Up to this long, raw PCM is small enough (under 400 KB) to send as it is.
    public static let shortClipSeconds: Double = 12

    /// The format to send `audioSeconds` of audio in, given what the Mac can read.
    public func wireFormat(audioSeconds: Double, capabilities: YapMacComputeCapabilities?) -> YapOffloadWireFormat {
        let preferred: [YapOffloadWireFormat]
        switch self {
        case .pcm16k:
            preferred = [.pcm16k, .wav, .m4a]
        case .m4a:
            preferred = [.m4a, .pcm16k, .wav]
        case .automatic:
            preferred = audioSeconds <= Self.shortClipSeconds ? [.pcm16k, .wav, .m4a] : [.m4a, .pcm16k, .wav]
        }
        guard let capabilities else { return preferred[0] }
        return preferred.first(where: capabilities.supports) ?? .pcm16k
    }
}

public struct YapComputePreference: Codable, Equatable, Sendable {
    public var mode: YapComputeMode
    /// "Fall back to this iPhone if offline", for a specific Mac.
    public var fallbackToDeviceIfUnavailable: Bool
    /// Paired Mac ids, the one to try first at the front.
    public var macPriorityOrder: [UUID]
    public var offloadAudioFormat: YapOffloadAudioFormat
    /// A Mac was paired while this was This iPhone Only. Nothing was switched on for it;
    /// Mac Sync says that Mac Compute is there to be turned on, until the user chooses a
    /// mode or sends the note away.
    public var macComputeOfferPending: Bool
    /// "Thin-Client Streaming": hand Ambient Listening and meetings to a reachable paired
    /// Mac as a live stream, so this iPhone does not run the speech models for them. Only
    /// ever where `mode` allows a Mac at all: on This iPhone Only it changes nothing.
    public var thinClientStreamingEnabled: Bool
    /// "Skip Eager iPhone Model Load": while a Mac is taking the stream, leave this iPhone's
    /// speech models unloaded until they are needed.
    public var skipEagerLocalModelLoad: Bool

    public init(
        mode: YapComputeMode = .automatic,
        fallbackToDeviceIfUnavailable: Bool = true,
        macPriorityOrder: [UUID] = [],
        offloadAudioFormat: YapOffloadAudioFormat = .automatic,
        macComputeOfferPending: Bool = false,
        thinClientStreamingEnabled: Bool = true,
        skipEagerLocalModelLoad: Bool = true
    ) {
        self.mode = mode
        self.fallbackToDeviceIfUnavailable = fallbackToDeviceIfUnavailable
        self.macPriorityOrder = macPriorityOrder
        self.offloadAudioFormat = offloadAudioFormat
        self.macComputeOfferPending = macComputeOfferPending
        self.thinClientStreamingEnabled = thinClientStreamingEnabled
        self.skipEagerLocalModelLoad = skipEagerLocalModelLoad
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(YapComputeMode.self, forKey: .mode)) ?? .automatic
        fallbackToDeviceIfUnavailable = (try? c.decodeIfPresent(Bool.self, forKey: .fallbackToDeviceIfUnavailable)) ?? true
        macPriorityOrder = (try? c.decodeIfPresent([UUID].self, forKey: .macPriorityOrder)) ?? []
        offloadAudioFormat = (try? c.decodeIfPresent(YapOffloadAudioFormat.self, forKey: .offloadAudioFormat)) ?? .automatic
        macComputeOfferPending = (try? c.decodeIfPresent(Bool.self, forKey: .macComputeOfferPending)) ?? false
        // Added in 0.1.87; a preference saved before then reads as the defaults.
        thinClientStreamingEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .thinClientStreamingEnabled)) ?? true
        skipEagerLocalModelLoad = (try? c.decodeIfPresent(Bool.self, forKey: .skipEagerLocalModelLoad)) ?? true
    }

    /// Whether a live stream may go to a Mac at all: the switch is on and the mode is not
    /// This iPhone Only. Which Mac, and whether it answers, is the router's business.
    public var allowsThinClientStreaming: Bool {
        thinClientStreamingEnabled && mode != .thisDeviceOnly
    }

    /// Whether this iPhone may leave its speech models unloaded: only while streaming is
    /// allowed, since otherwise it is the one doing the work.
    public var skipsEagerLocalModelLoad: Bool {
        allowsThinClientStreaming && skipEagerLocalModelLoad
    }

    /// Drops Macs that are no longer paired, and a choice of one that is gone.
    public mutating func prune(to macs: [YapPairedMac]) {
        let known = Set(macs.map(\.id))
        macPriorityOrder.removeAll { !known.contains($0) }
        for mac in macs where !macPriorityOrder.contains(mac.id) {
            macPriorityOrder.append(mac.id)
        }
        if case .specificMac(let id) = mode, !known.contains(id) {
            mode = .automatic
        }
        // The note is about a paired Mac that is not being used. Without either, it goes.
        if macs.isEmpty || mode != .thisDeviceOnly {
            macComputeOfferPending = false
        }
    }

    /// A Mac that was not paired before has just been paired, outside the setup guide.
    /// Pairing is never taken as consent to send audio: on This iPhone Only the mode stays
    /// exactly that, and the offer to turn Mac Compute on is raised instead.
    public mutating func noteNewlyPairedMac() {
        if mode == .thisDeviceOnly {
            macComputeOfferPending = true
        }
    }

    /// The user chose a mode, here or in the setup guide. That answers the offer.
    public mutating func choose(_ mode: YapComputeMode) {
        self.mode = mode
        macComputeOfferPending = false
    }

    /// Whether Mac Sync shows "Mac Compute available": a Mac is paired that could do the
    /// work, the mode is This iPhone Only, and the offer has not been answered.
    public func offersMacCompute(pairedMacs: [YapPairedMac]) -> Bool {
        macComputeOfferPending && mode == .thisDeviceOnly && !pairedMacs.isEmpty
    }
}

/// Which Macs a dictation is offered to, and what happens when none takes it.
public struct YapComputeRoute: Equatable, Sendable {
    /// In the order they are asked. Empty: this iPhone does the work.
    public var macs: [YapPairedMac]
    /// When no Mac answers, this iPhone does the work. `false` only for a specific Mac
    /// chosen without "Fall back to this iPhone".
    public var fallsBackToDevice: Bool
    public var audioFormat: YapOffloadAudioFormat

    public init(macs: [YapPairedMac], fallsBackToDevice: Bool = true, audioFormat: YapOffloadAudioFormat = .automatic) {
        self.macs = macs
        self.fallsBackToDevice = fallsBackToDevice
        self.audioFormat = audioFormat
    }

    public var usesMac: Bool {
        !macs.isEmpty
    }
}

public enum YapComputeRouter {
    /// `macs` in compute priority: the ones named in `priority` first, in that order, then
    /// the rest by when they were paired. Every Mac comes before every Linux server: a Mac formats
    /// with the user's vocabulary, and a server's words are still to be formatted here.
    public static func ordered(_ macs: [YapPairedMac], priority: [UUID]) -> [YapPairedMac] {
        var rank: [UUID: Int] = [:]
        for (index, id) in priority.enumerated() where rank[id] == nil {
            rank[id] = index
        }
        return macs.enumerated().sorted { a, b in
            if a.element.kind != b.element.kind { return a.element.kind == .mac }
            switch (rank[a.element.id], rank[b.element.id]) {
            case let (x?, y?): return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil):
                if a.element.pairedAt != b.element.pairedAt { return a.element.pairedAt < b.element.pairedAt }
                return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// Whether `mac` can be asked at all: it is switched on for compute and has a token.
    public static func canCompute(_ mac: YapPairedMac) -> Bool {
        mac.computeEnabled && !mac.token.isEmpty
    }

    public static func route(preference: YapComputePreference, pairedMacs: [YapPairedMac]) -> YapComputeRoute {
        let format = preference.offloadAudioFormat
        switch preference.mode {
        case .thisDeviceOnly:
            return YapComputeRoute(macs: [], audioFormat: format)
        case .automatic:
            let macs = ordered(pairedMacs, priority: preference.macPriorityOrder).filter(canCompute)
            return YapComputeRoute(macs: macs, audioFormat: format)
        case .specificMac(let id):
            guard let mac = pairedMacs.first(where: { $0.id == id }), canCompute(mac) else {
                // The chosen Mac is gone or switched off: nothing is left waiting on it.
                return YapComputeRoute(macs: [], audioFormat: format)
            }
            return YapComputeRoute(
                macs: [mac],
                fallsBackToDevice: preference.fallbackToDeviceIfUnavailable,
                audioFormat: format
            )
        }
    }

    /// "Auto · Mac Studio", "Mac Studio", "This iPhone": what Settings and the Dictate tab
    /// show for where the next dictation goes. `reachable` is what the last check found;
    /// `nil` when nothing has been checked yet.
    public static func badge(
        preference: YapComputePreference,
        pairedMacs: [YapPairedMac],
        reachable: Set<UUID>? = nil
    ) -> String {
        let route = route(preference: preference, pairedMacs: pairedMacs)
        let target: YapPairedMac?
        if let reachable {
            target = route.macs.first { reachable.contains($0.id) }
        } else {
            target = route.macs.first
        }
        guard let mac = target else { return YapProcessedBy.thisDevice }
        return preference.mode == .automatic ? "Auto · \(mac.macName)" : mac.macName
    }
}

// MARK: - Where a Dictation Was Processed

/// The `processedBy` label kept with each dictation.
public enum YapProcessedBy {
    public static let thisDevice = "This iPhone"

    /// "This iPhone · Parakeet".
    public static func onDevice(engine: YapSpeechEngine) -> String {
        switch engine {
        case .parakeetLocal: return "\(thisDevice) · Parakeet"
        case .appleOnDevice: return "\(thisDevice) · Apple Speech"
        }
    }

    /// "Mac Studio · Gemma 4 E2B": the Mac, and the model that had the last word.
    public static func mac(name: String, asrModel: String?, llmModel: String?, polishApplied: Bool) -> String {
        let model = polishApplied ? (shortModel(llmModel) ?? shortModel(asrModel)) : (shortModel(asrModel) ?? shortModel(llmModel))
        let mac = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let macName = mac.isEmpty ? "Mac" : mac
        guard let model else { return macName }
        return "\(macName) · \(model)"
    }

    /// "Gemma 4 E2B (MLX)" → "Gemma 4 E2B".
    public static func shortModel(_ model: String?) -> String? {
        guard var text = model?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if let open = text.firstIndex(of: "("), text.hasSuffix(")") {
            text = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        }
        return text.isEmpty ? nil : text
    }

    public static func wasOnDevice(_ processedBy: String?) -> Bool {
        processedBy?.hasPrefix(thisDevice) ?? true
    }

    /// "Processed on Mac Studio · Gemma 4 E2B", "On this iPhone · Parakeet". `nil` for a
    /// dictation from before this was kept, or one that came from the Mac.
    public static func detail(_ processedBy: String?) -> String? {
        guard let label = processedBy?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else {
            return nil
        }
        if label.hasPrefix(thisDevice) {
            return "On this iPhone" + label.dropFirst(thisDevice.count)
        }
        return "Processed on \(label)"
    }

    /// The Mac's name, for a dictation a Mac processed; `nil` for one done on this iPhone.
    public static func macName(_ processedBy: String?) -> String? {
        guard let label = processedBy, !label.isEmpty, !wasOnDevice(label) else { return nil }
        return label.components(separatedBy: " · ").first
    }
}

// MARK: - Wire Models

/// Body of `POST /v1/compute/transcribe`.
public struct YapComputeTranscribeRequest: Codable, Equatable, Sendable {
    public var requestId: String?
    /// `m4a`, `wav` or `pcm16k`.
    public var format: String
    public var sampleRate: Int
    public var audioBase64: String
    /// `standard`, `chat`, `email` or `technical`.
    public var style: String
    public var removeFillers: Bool
    public var cleanRestarts: Bool
    public var smartPunctuation: Bool
    public var autoCapitalization: Bool
    public var enablePolish: Bool
    /// How long this iPhone still waits once the Mac has all of this. A Mac that knows it leaves
    /// out a polish that would come too late.
    public var budgetMs: Int?

    public init(
        requestId: String? = nil,
        format: String,
        sampleRate: Int = 16_000,
        audioBase64: String,
        style: String = YapDictationStyle.standard.rawValue,
        removeFillers: Bool = true,
        cleanRestarts: Bool = true,
        smartPunctuation: Bool = true,
        autoCapitalization: Bool = true,
        enablePolish: Bool = true,
        budgetMs: Int? = nil
    ) {
        self.requestId = requestId
        self.format = format
        self.sampleRate = sampleRate
        self.audioBase64 = audioBase64
        self.style = style
        self.removeFillers = removeFillers
        self.cleanRestarts = cleanRestarts
        self.smartPunctuation = smartPunctuation
        self.autoCapitalization = autoCapitalization
        self.enablePolish = enablePolish
        self.budgetMs = budgetMs
    }

    /// The request for one dictation, with the switches the user has set in Settings.
    public init(
        requestId: UUID,
        format: YapOffloadWireFormat,
        audio: Data,
        settings: YapSettings,
        style: YapDictationStyle = .standard,
        budgetMs: Int? = nil
    ) {
        self.init(
            requestId: requestId.uuidString,
            format: format.rawValue,
            audioBase64: audio.base64EncodedString(),
            style: style.rawValue,
            removeFillers: settings.formatting.removeFillerWords,
            cleanRestarts: settings.formatting.cleanSelfRepairs,
            smartPunctuation: settings.formatting.smartPunctuation,
            autoCapitalization: settings.formatting.autoCapitalize,
            enablePolish: YapDictationOptions(settings: settings).runsRewrite,
            budgetMs: budgetMs
        )
    }
}

/// `timingsMs` in a transcribe response. Whole milliseconds; a Mac that sends fractions is
/// rounded.
public struct YapComputeTimings: Codable, Equatable, Sendable {
    public var decode: Int?
    public var asr: Int?
    public var neural: Int?
    public var polish: Int?
    public var total: Int?
    /// Waiting for the recognizer to be free. Only a finished stream says so.
    public var wait: Int?

    public init(
        decode: Int? = nil, asr: Int? = nil, neural: Int? = nil, polish: Int? = nil, total: Int? = nil,
        wait: Int? = nil
    ) {
        self.wait = wait
        self.decode = decode
        self.asr = asr
        self.neural = neural
        self.polish = polish
        self.total = total
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func whole(_ key: CodingKeys) -> Int? {
            if let value = try? c.decodeIfPresent(Int.self, forKey: key) { return value }
            if let value = try? c.decodeIfPresent(Double.self, forKey: key), value.isFinite {
                return Int(value.rounded())
            }
            return nil
        }
        decode = whole(.decode)
        asr = whole(.asr)
        neural = whole(.neural)
        polish = whole(.polish)
        total = whole(.total)
        wait = whole(.wait)
    }
}

/// `200 OK` body of `POST /v1/compute/transcribe`.
public struct YapComputeTranscribeResponse: Codable, Equatable, Sendable {
    public var rawText: String
    public var formattedText: String
    public var macName: String?
    public var asrModel: String?
    public var llmModel: String?
    public var polishApplied: Bool
    public var audioSeconds: Double?
    public var timingsMs: YapComputeTimings?

    public init(
        rawText: String,
        formattedText: String,
        macName: String? = nil,
        asrModel: String? = nil,
        llmModel: String? = nil,
        polishApplied: Bool = false,
        audioSeconds: Double? = nil,
        timingsMs: YapComputeTimings? = nil
    ) {
        self.rawText = rawText
        self.formattedText = formattedText
        self.macName = macName
        self.asrModel = asrModel
        self.llmModel = llmModel
        self.polishApplied = polishApplied
        self.audioSeconds = audioSeconds
        self.timingsMs = timingsMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decodeIfPresent(String.self, forKey: .rawText)
        let formatted = try c.decodeIfPresent(String.self, forKey: .formattedText)
        // One of the two has to be there: an answer with no text at all is not an answer.
        guard raw != nil || formatted != nil else {
            throw DecodingError.keyNotFound(
                CodingKeys.formattedText,
                DecodingError.Context(codingPath: c.codingPath, debugDescription: "no text in the answer")
            )
        }
        rawText = raw ?? formatted ?? ""
        formattedText = formatted ?? raw ?? ""
        macName = try? c.decodeIfPresent(String.self, forKey: .macName)
        asrModel = try? c.decodeIfPresent(String.self, forKey: .asrModel)
        llmModel = try? c.decodeIfPresent(String.self, forKey: .llmModel)
        polishApplied = (try? c.decodeIfPresent(Bool.self, forKey: .polishApplied)) ?? false
        audioSeconds = try? c.decodeIfPresent(Double.self, forKey: .audioSeconds)
        timingsMs = try? c.decodeIfPresent(YapComputeTimings.self, forKey: .timingsMs)
    }
}

/// Body of `POST /v1/compute/polish`.
public struct YapComputePolishRequest: Codable, Equatable, Sendable {
    public var text: String
    public var style: String

    public init(text: String, style: String = YapDictationStyle.standard.rawValue) {
        self.text = text
        self.style = style
    }
}

/// `200 OK` body of `POST /v1/compute/polish`.
public struct YapComputePolishResponse: Codable, Equatable, Sendable {
    public var formattedText: String
    public var polished: Bool
    public var macName: String?
    public var llmModel: String?
    public var ms: Int?

    public init(formattedText: String, polished: Bool, macName: String? = nil, llmModel: String? = nil, ms: Int? = nil) {
        self.formattedText = formattedText
        self.polished = polished
        self.macName = macName
        self.llmModel = llmModel
        self.ms = ms
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formattedText = try c.decode(String.self, forKey: .formattedText)
        polished = (try? c.decodeIfPresent(Bool.self, forKey: .polished)) ?? false
        macName = try? c.decodeIfPresent(String.self, forKey: .macName)
        llmModel = try? c.decodeIfPresent(String.self, forKey: .llmModel)
        if let whole = try? c.decodeIfPresent(Int.self, forKey: .ms) {
            ms = whole
        } else if let fraction = try? c.decodeIfPresent(Double.self, forKey: .ms), fraction.isFinite {
            ms = Int(fraction.rounded())
        } else {
            ms = nil
        }
    }
}

/// Body of `POST /v1/compute/meeting-title`.
public struct YapComputeMeetingTitleRequest: Codable, Equatable, Sendable {
    /// `Speaker: text` lines (`YapMeetingTitle.excerpt`).
    public var transcript: String

    public init(transcript: String) {
        self.transcript = transcript
    }
}

/// Body of `POST /v1/compute/chat`, the same for a Mac and a server.
public struct YapComputeChatRequest: Codable, Equatable, Sendable {
    /// `role` and `content` each.
    public var messages: [[String: String]]
    public var maxTokens: Int
    public var temperature: Double
    /// What `POST /v1/compute/chat/progress` asks after while this is being answered. Left out when nobody watches.
    public var streamId: String?

    public init(messages: [[String: String]], maxTokens: Int, temperature: Double = 0, streamId: String? = nil) {
        self.messages = messages
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.streamId = streamId
    }
}

/// Body of `POST /v1/compute/chat/progress`: how much of an answer that is being written is here already.
public struct YapComputeChatProgressRequest: Codable, Equatable, Sendable {
    public var streamId: String
    /// The bytes of it that are here.
    public var have: Int
}

/// `200 OK` body of it: all that is written so far. It comes when there is more, or after a second without any.
public struct YapComputeChatProgress: Codable, Equatable, Sendable {
    public var content: String
    public var isDone: Bool
}

/// `200 OK` body of `POST /v1/compute/chat`.
public struct YapComputeChatResponse: Decodable, Equatable, Sendable {
    public var content: String
}

/// `200 OK` body of `POST /v1/compute/meeting-title`.
public struct YapComputeMeetingTitleResponse: Codable, Equatable, Sendable {
    /// `nil` when the Mac's language model had no title worth using.
    public var title: String?
    public var macName: String?
    public var llmModel: String?
    public var ms: Int?

    public init(title: String?, macName: String? = nil, llmModel: String? = nil, ms: Int? = nil) {
        self.title = title
        self.macName = macName
        self.llmModel = llmModel
        self.ms = ms
    }
}

// MARK: - Audio

public enum YapComputeAudio {
    public static let sampleRate = 16_000

    public static func seconds(sampleCount: Int) -> Double {
        Double(sampleCount) / Double(sampleRate)
    }

    /// Runs `work` in a task of its own, off the caller's actor, and cancels that task
    /// when the caller is cancelled.
    ///
    /// This is how a dictation's audio is packed for a Mac. A detached task is nobody's
    /// child: left alone it would go on encoding, and writing its temporary file, after
    /// `YapComputeOffloader`'s deadline had cancelled the task that asked for it and this
    /// iPhone had moved on to its own recognizer. The handler passes the cancellation on,
    /// and `work` gives up at its next `Task.isCancelled`. What it returns after that is
    /// dropped: `nil` comes back.
    public static func detached<Value: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ work: @escaping @Sendable () -> Value?
    ) async -> Value? {
        let job = Task.detached(priority: priority) { () -> Value? in
            guard !Task.isCancelled else { return nil }
            let value = work()
            // Finished after the deadline: nobody is waiting for it.
            return Task.isCancelled ? nil : value
        }
        return await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            job.cancel()
        }
    }

    /// 16 kHz mono floats as 16-bit little-endian PCM: two bytes a sample, no header.
    public static func pcm16(_ samples: [Float]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let out = base.assumingMemoryBound(to: UInt8.self)
            for (index, sample) in samples.enumerated() {
                let clamped = sample.isFinite ? max(-1, min(1, sample)) : 0
                let value = UInt16(bitPattern: Int16((clamped * 32_767).rounded()))
                out[index * 2] = UInt8(value & 0xff)
                out[index * 2 + 1] = UInt8(value >> 8)
            }
        }
        return data
    }

    /// The same PCM behind a 44-byte WAV header.
    public static func wav(_ samples: [Float]) -> Data {
        let pcm = pcm16(samples)
        var data = Data()
        func append(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func append32(_ value: UInt32) {
            data.append(contentsOf: [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8(value >> 24)])
        }
        func append16(_ value: UInt16) {
            data.append(contentsOf: [UInt8(value & 0xff), UInt8(value >> 8)])
        }
        append("RIFF")
        append32(UInt32(36 + pcm.count))
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1)
        append16(1)
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2)
        append16(16)
        append("data")
        append32(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}

// MARK: - Pairing PIN

/// The 6-digit PIN a Mac shows to pair an iPhone, as the field on the iPhone treats it.
public enum YapPairingPIN {
    public static let length = 6

    /// What is kept of what was typed or pasted: its digits, up to six, as the Mac writes
    /// them. "123 456" and "123-456" are both 123456, and so is the same PIN typed on a
    /// number pad that writes its digits another way (١٢٣٤٥٦).
    public static func digits(in text: String) -> String {
        let digits = text.compactMap { character -> Character? in
            guard let value = character.wholeNumberValue, (0...9).contains(value) else { return nil }
            return Character(String(value))
        }
        return String(digits.prefix(length))
    }

    public static func isComplete(_ pin: String) -> Bool {
        pin.count == length && pin.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// The sixth digit starts the pairing by itself, unless one is already under way.
    public static func submitsAutomatically(_ pin: String, isPairing: Bool) -> Bool {
        isComplete(pin) && !isPairing
    }
}

// MARK: - Onboarding

/// Whether the setup guide has been through, kept in the shared store.
public struct YapOnboardingState: Codable, Equatable, Sendable {
    public var hasCompletedOnboarding: Bool
    /// Seconds since 1970.
    public var completedAt: Double?
    /// Marked done without being shown: Yap was already in use when the guide arrived.
    /// Only 0.1.84 and earlier wrote `true` here. It never counts as having seen the guide.
    public var skippedForExistingUser: Bool
    /// The guide was on screen and Skip was tapped. They chose not to go through it, so it
    /// is not put in front of them again.
    public var skippedByUser: Bool
    /// The version of the guide (`YapOnboardingPolicy.currentVersion`) that was finished or
    /// skipped on screen. `0`: none has been.
    public var acknowledgedVersion: Int

    public init(
        hasCompletedOnboarding: Bool = false,
        completedAt: Double? = nil,
        skippedForExistingUser: Bool = false,
        skippedByUser: Bool = false,
        acknowledgedVersion: Int = 0
    ) {
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.completedAt = completedAt
        self.skippedForExistingUser = skippedForExistingUser
        self.skippedByUser = skippedByUser
        self.acknowledgedVersion = acknowledgedVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hasCompletedOnboarding = (try? c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding)) ?? false
        completedAt = try? c.decodeIfPresent(Double.self, forKey: .completedAt)
        skippedForExistingUser = (try? c.decodeIfPresent(Bool.self, forKey: .skippedForExistingUser)) ?? false
        skippedByUser = (try? c.decodeIfPresent(Bool.self, forKey: .skippedByUser)) ?? false
        acknowledgedVersion = (try? c.decodeIfPresent(Int.self, forKey: .acknowledgedVersion)) ?? 0
    }

    /// The state after the guide was finished (`skipped: false`) or Skip was tapped in it.
    /// Either way it was on screen and answered, which is what `acknowledgedVersion` records.
    public func acknowledged(skipped: Bool, now: Date = Date()) -> YapOnboardingState {
        YapOnboardingState(
            hasCompletedOnboarding: true,
            completedAt: now.timeIntervalSince1970,
            skippedForExistingUser: false,
            skippedByUser: skipped,
            acknowledgedVersion: max(acknowledgedVersion, YapOnboardingPolicy.currentVersion)
        )
    }
}

public enum YapOnboardingPolicy {
    /// The version of the setup guide this build shows. Raise it to put a changed guide in
    /// front of everyone once more.
    public static let currentVersion = 1

    /// Someone who has already dictated, captured a conversation, paired a Mac or set up
    /// the keyboard. It no longer decides whether the guide is shown: they see it once too,
    /// and can skip it. It is what tells an upgrade from a fresh install.
    public static func isExistingUser(
        hasHistory: Bool,
        hasTurns: Bool,
        hasPairedMac: Bool,
        hasUsedKeyboard: Bool
    ) -> Bool {
        hasHistory || hasTurns || hasPairedMac || hasUsedKeyboard
    }

    /// The guide is shown at launch until this version of it has been finished or skipped
    /// on screen. That takes in a fresh install, someone who updated from a build with no
    /// guide, and someone an earlier build marked as done without ever showing it
    /// (`skippedForExistingUser`, or `hasCompletedOnboarding` with nothing acknowledged).
    public static func shouldPresentAtLaunch(state: YapOnboardingState) -> Bool {
        state.acknowledgedVersion < currentVersion
    }

    /// Kept for callers written before the guide was shown to existing users: who is asking
    /// no longer matters.
    public static func shouldPresentAtLaunch(state: YapOnboardingState, isExistingUser: Bool) -> Bool {
        shouldPresentAtLaunch(state: state)
    }

    // MARK: Compute Mode in the Guide

    /// What the Compute Mode picker of the "Pair your Mac" step shows.
    ///
    /// With no Mac paired it is This iPhone Only, whatever is saved: nothing else can
    /// happen. A choice made on the step stands. Failing that, a first Mac paired on the
    /// step moves it to Automatic, in plain sight, where it can be moved straight back.
    /// Otherwise it is the saved mode.
    public static func computeSelection(
        saved: YapComputeMode,
        hasPairedMac: Bool,
        choice: YapComputeMode.Kind?,
        pairedFirstMacInGuide: Bool
    ) -> YapComputeMode.Kind {
        guard hasPairedMac else { return .thisDeviceOnly }
        if let choice { return choice }
        return pairedFirstMacInGuide ? .automatic : saved.kind
    }

    /// The mode that leaving the step saves, given what its picker showed. Skipping with
    /// no Mac paired saves This iPhone Only: a Mac paired later is then not used until the
    /// user says so.
    public static func computeMode(
        leavingWith selection: YapComputeMode.Kind,
        saved: YapComputeMode,
        hasPairedMac: Bool
    ) -> YapComputeMode {
        guard hasPairedMac else { return .thisDeviceOnly }
        switch selection {
        case .thisDeviceOnly:
            return .thisDeviceOnly
        case .automatic:
            return .automatic
        case .specificMac:
            // The guide does not pick a Mac; it only keeps one that was already chosen.
            if case .specificMac = saved { return saved }
            return .automatic
        }
    }
}

public extension YapComputePreference {
    /// "Continue" or "Skip for Now" on the "Pair your Mac" step: what its picker showed
    /// becomes the saved mode, as a choice the user made.
    mutating func settleOnboarding(selection: YapComputeMode.Kind, pairedMacs: [YapPairedMac]) {
        choose(YapOnboardingPolicy.computeMode(
            leavingWith: selection,
            saved: mode,
            hasPairedMac: !pairedMacs.isEmpty
        ))
        prune(to: pairedMacs)
    }
}
