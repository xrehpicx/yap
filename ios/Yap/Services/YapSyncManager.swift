import Foundation
import Network
import UIKit
import YapCore
import YapTelemetry

/// A Mac running Yap Sync, found over Bonjour.
struct YapDiscoveredMac: Identifiable, Hashable {
    let name: String
    let endpoint: YapSyncEndpoint
    /// Which Yap it says it runs. Anyone close by can say anything: it is a hint to show.
    var peer: YapSyncPeerInfo?

    var id: String { name }
}

/// Automatic Mac ↔ iPhone sync: Bonjour discovery, PIN pairing, and merging dictations,
/// vocabulary, snippets and learned corrections with the paired Mac. A sync also brings over the
/// Mac's recent ambient turns, and after it the Mac's Vibes and the cover art that goes with them.
///
/// More than one Mac can be paired. One is the Primary Sync Mac, which is the Mac all of
/// the above goes to, Auto-Paste included; `state`'s own fields describe it. Any paired Mac
/// can also process dictations (Paired Mac Compute): see the last section of this file.
@MainActor
final class YapSyncManager: ObservableObject {
    enum Activity: Equatable {
        case idle
        case syncing
        case failed(String)
        /// Nothing is synced until the Mac or this iPhone is updated.
        case updateRequired(YapPeerUpdateRequirement)
    }

    /// Sync History: what each sync changed here.
    var journal: YapSyncJournal?
    @Published private(set) var state: YapSyncState
    @Published private(set) var activity: Activity = .idle
    @Published private(set) var discovered: [YapDiscoveredMac] = []
    @Published private(set) var isBrowsing = false
    @Published private(set) var browseError: String?
    /// The four digits to compare with the ones on the Mac that is being paired with. Set until
    /// `answerPairingMatch` is called or the pairing ends.
    @Published private(set) var pairingMatchCode: String?
    private var pairingMatchAnswer: YapOneAnswer<Bool>?
    /// The Vibes the paired Mac last sent. `nil` without a Mac, or before a first sync.
    @Published private(set) var macVibes: YapVibesSnapshot?
    @Published private(set) var isRefreshingVibes = false
    /// Where Yap processes voice: a paired Mac, this iPhone, or whichever answers.
    @Published private(set) var computePreference: YapComputePreference
    /// What the last check of each paired Mac found. Empty until one has been made.
    @Published private(set) var computeProbes: [UUID: YapMacComputeProbeResult] = [:]
    @Published private(set) var isCheckingCompute = false
    /// A finished dictation is with a paired Mac right now.
    @Published private(set) var isOffloadingDictation = false
    /// How sending the Primary Sync Mac this iPhone's resource samples stands.
    @Published private(set) var telemetrySync = YapResourceTelemetrySyncStatus()

    /// Set while the Primary Sync Mac and this iPhone cannot sync: which of them is too old. Nothing
    /// of either is sent or taken in until the Mac says that it has changed.
    @Published private(set) var peerUpdateRequirement: YapPeerUpdateRequirement?
    /// An update of the Primary Sync Mac that was started here.
    @Published private(set) var remoteMacUpdateState: YapRemoteMacUpdateState = .idle
    /// How long between two looks at how that is doing.
    var macUpdatePollDelay: TimeInterval = 2
    private var macUpdate: Task<Void, Never>?
    /// Who is too old. The app is strict: a Mac that says nothing about its version is.
    /// Photos and what else goes to a Mac by itself ask the same one.
    private let versions: YapMacVersionCheck
    /// When the Mac was last asked, while the two cannot sync.
    private var versionCheckedAt: Date?
    /// Goes up with every hold, so that a sync can tell one that came while it was under way.
    private var holdCount = 0
    /// How long automatic syncs leave it alone after that. "Sync Now" asks at once.
    private static let heldCheckInterval: TimeInterval = 60

    /// Called after a sync changed local data, so the app can reload it.
    var onDataMerged: (() -> Void)?
    /// The way to the Primary Sync Mac that a sync has just gone.
    struct SyncedRoute {
        var macID: UUID
        var endpoint: YapSyncEndpoint
        var token: String
    }

    /// Called after each sync that worked, for what goes to the Mac in a request of its own.
    var onSynced: ((SyncedRoute) async -> Void)?
    /// People & Voices, which has the voices and takes them in: called with the Primary Sync Mac and
    /// the way to it, and with whether it still is that Mac.
    var onVoicesDue: ((YapPairedMac, YapMacParityClient, @escaping @MainActor () -> Bool) async -> Void)?
    /// My Yapper ID: called after each sync with the Primary Sync Mac that worked, and the moment any Mac is
    /// paired, or paired again. That does not wait for the sync, which may be a long one.
    var onYapperIDDue: (() -> Void)?
    /// Called with the Macs that are no longer paired.
    var onUnpaired: ((Set<UUID>) -> Void)?
    /// The same, for My Yapper ID.
    var onYapperMacsUnpaired: ((Set<UUID>) -> Void)?
    /// Whether automatic sync is switched on in Settings.
    var isAutoSyncEnabled: () -> Bool = { true }
    /// An extra host for reaching the Mac away from its Wi-Fi, usually its Tailscale name.
    var extraHost: () -> String = { "" }
    /// Privacy Lock and what it lets out, as the app has them in memory. For drawing alone.
    var computeGateInMemory: (() -> YapComputeLockGate)?

    private let store: YapSharedStore
    private let client: YapPeerSyncClient
    private let tokens: YapSyncTokenStoring
    private var browser: NWBrowser?
    /// Browsing stopped only because Yap went to the background.
    private var resumesBrowsing = false
    private var pendingAutoSync: Task<Void, Never>?
    private(set) var leftOverSync: Task<Void, Never>?
    /// How old a turn has to be before it is sent: zero unless somebody in Ghost Mode can take it
    /// back until then (`YapGhostQuarantine.settleTime`).
    var settleTime: TimeInterval = 0
    /// Settings the primary's away host could not be saved to: see `retryAwayHost`.
    private var awayHostRetry: Task<Void, Never>?
    private var isSyncing = false
    private var syncAgainWhenDone = false
    private let parity: YapMacParityClient
    /// The Mac's meetings, listened to here: asked for over nothing but a sealed connection.
    private let meetingAPI: YapMacMeetingAPI
    private let meetingCache: YapMacMeetingCache
    private var isSyncingVoices = false
    private var syncsVoicesAgain = false
    /// How far each paired Mac's clock is from this iPhone's, from the syncs since launch.
    private var clockSkew: [UUID: YapPeerClockSkewEstimator] = [:]
    private let diagnosticLog: YapDiagnosticLog
    /// This iPhone's resource samples, and how far each Mac has been sent them.
    let telemetryStore: YapResourceTelemetryStore
    private let telemetryClient: YapResourceTelemetryClient
    /// The upload under way and the Mac it is going to. `nil` when none is.
    private var telemetryUpload: (macID: UUID, token: String, task: Task<YapResourceTelemetryFlushResult, Never>)?
    /// The last committed primary Mac and token, so re-pairing the same Mac with a new token
    /// resets version holds and telemetry state just like switching primaries.
    private var lastCommittedPrimary = PrimaryPairing()
    /// Goes up each time an upload under way is called off. One that started before then
    /// has nothing to report when it comes back.
    private var telemetryUploadEpoch = 0
    /// A Mac that answered that it has no `/v1/telemetry` is not asked again before this.
    private var telemetryUnsupportedUntil: Date?
    let artwork: YapArtworkCache
    let compute: YapMacComputeClient
    /// A paired Mac's remote session and streaming compute: `/v1/remote/…` and
    /// `/v1/compute/stream/…`. One instance, so where a Mac answered is remembered once.
    let remoteAPI: YapRemoteMacAPI
    /// Macs that just let go of a stream, and until when they are left alone.
    private var thinClientBackoff = YapThinClientBackoff()
    /// Each Mac's bearer token as last read from the Keychain, so drawing a list of Macs
    /// does not go back there for every row.
    private var tokenCache: [UUID: String] = [:]
    private var lastComputeCheckAt: Date?
    private var lastVibesFetchAt: Date?
    private var isFetchingVibes = false
    private var partialVibesFollowUp: Task<Void, Never>?
    /// Set when a cover could not be fetched because the Mac is out of reach, so a page of
    /// covers does not wait for the same timeout a dozen times over.
    private var artworkUnreachableUntil: Date?
    /// Privacy Lock, once the app has said (`setPrivacyLocked`).
    private var isPrivacyLocked: Bool? { gateReader.toldLocked }
    /// What Privacy Lock lets out, for what is under way as well: it asks off the main actor.
    private let gateReader: YapComputeGateReader
    /// Goes up when Privacy Lock comes on: what a Mac was asked before that is not kept after it.
    private var lockCount = 0
    /// Goes up with every question for the text selected on a Mac: only the last one is kept.
    private var selectionRequests = 0

    /// A backlog of log lines is sent in at most this many extra requests after a sync.
    private static let maxLogBacklogUploads = 4
    /// How long a Mac from before `/v1/telemetry` is left alone once it has said so.
    private static let telemetryUnsupportedPause: TimeInterval = 60 * 60
    /// What one telemetry request may take when Yap has just gone to the background.
    private static let telemetryBackgroundTimeout: TimeInterval = 4
    /// Syncs in quick succession share one Vibes request.
    private static let vibesCooldown: TimeInterval = 20
    /// How long after a partial answer the Mac is asked once more.
    private static let partialVibesDelay: TimeInterval = 2
    /// What the last warm-up probe found (`nil` endpoint: no address answered), and when.
    private var warmEndpoint: (endpoint: YapSyncEndpoint?, at: Date)?
    private var warmUp: Task<YapSyncEndpoint?, Never>?
    /// The paste budget right after a probe that reached nothing: the Mac is very likely
    /// not there, so "Copied to Clipboard" should not be kept waiting for long.
    private static let pasteBudgetWhenUnreachable: TimeInterval = 1.2
    /// Covers fetched ahead for each of the newest days and meetings.
    private static let artworkPrefetchPerList = 12
    private static let artworkPrefetchConcurrency = 4
    private static let artworkUnreachablePause: TimeInterval = 30

    init(
        store: YapSharedStore,
        client: YapPeerSyncClient = YapPeerSyncClient(),
        tokens: YapSyncTokenStoring = YapKeychainTokenStore(),
        diagnosticLog: YapDiagnosticLog = .shared,
        telemetryStore: YapResourceTelemetryStore = .shared,
        telemetryClient: YapResourceTelemetryClient = YapResourceTelemetryClient(),
        artwork: YapArtworkCache = .shared,
        compute: YapMacComputeClient = YapMacComputeClient(),
        remoteAPI: YapRemoteMacAPI = YapRemoteMacAPI(transport: YapPhoneSyncE2EETransport.standard),
        parityTransport: YapSyncTransport = YapPhoneSyncE2EETransport.standard,
        meetingTransport: YapSyncTransport = YapPhoneSyncE2EETransport.standard.requiringEncryption,
        meetingCache: YapMacMeetingCache? = nil,
        versions: YapMacVersionCheck = YapMacVersionCheck(gate: .lenient)
    ) {
        self.versions = versions
        self.store = store
        self.gateReader = YapComputeGateReader(store: store)
        self.client = client
        self.tokens = tokens
        self.diagnosticLog = diagnosticLog
        self.telemetryStore = telemetryStore
        self.telemetryClient = telemetryClient
        self.artwork = artwork
        self.compute = compute
        self.remoteAPI = remoteAPI
        // Read from the file each time: settings that cannot be read count as locked.
        self.parity = YapMacParityClient(
            transport: parityTransport, versions: versions, isPrivacyLocked: { store.loadPrivacyLockEnabled() })
        self.meetingAPI = YapMacMeetingAPI(
            transport: meetingTransport, versions: versions, isPrivacyLocked: { store.loadPrivacyLockEnabled() })
        self.meetingCache = meetingCache ?? .standard(isPrivacyLocked: { store.loadPrivacyLockEnabled() })
        // A pairing made by a build that knew one Mac becomes the first paired Mac here.
        var loaded = store.loadSyncStateMigratingPairedMacs()
        // That build kept its one token under one name. It is copied to the Mac's own slot
        // and left where it was, so an older build installed again still finds it.
        if let primary = loaded.primaryMac, primary.id == loaded.migratedMacID,
           tokens.loadToken(for: primary.id) == nil, let legacy = tokens.loadToken() {
            tokens.saveToken(legacy, for: primary.id)
        }
        // Pinned when it was made. Once more here, should the Keychain have lost only the pin: a
        // Mac paired over v2 is never spoken to in the clear.
        for mac in loaded.computeNodes where mac.e2eeRequired {
            if let token = tokens.loadToken(for: mac.id) { try? client.requireSealing(token: token) }
        }
        // A pairing without its Keychain token (restored backup, new phone) cannot sync.
        var cache: [UUID: String] = [:]
        var lostAny = false
        var lostPrimary = false
        for mac in loaded.macs {
            if let token = Self.storedToken(for: mac, in: loaded, tokens: tokens) {
                cache[mac.id] = token
            } else {
                lostAny = true
                lostPrimary = lostPrimary || mac.isPrimarySync
                loaded.removePairedMac(id: mac.id)
            }
        }
        for server in loaded.servers {
            if let token = tokens.loadToken(for: server.id), !token.isEmpty {
                cache[server.id] = token
            } else {
                lostAny = true
                loaded.removeComputeServer(id: server.id)
            }
        }
        if lostPrimary {
            loaded.lastErrorMessage = "Pair again to keep syncing."
            // The Vibes on file came from the Mac that is gone.
            store.clearVibesSnapshot()
        }
        if lostAny {
            store.saveSyncState(loaded)
        }
        self.tokenCache = cache
        self.state = loaded
        self.lastCommittedPrimary = PrimaryPairing(
            macID: loaded.primaryMac?.id,
            token: loaded.primaryMac.flatMap { cache[$0.id] }
        )
        var preference = store.loadComputePreference()
        preference.prune(to: loaded.computeNodes)
        self.computePreference = preference
        // What the Mac said last time, so Vibes has something on it before the first sync.
        self.macVibes = loaded.isPaired ? store.loadVibesSnapshot() : nil
        // A Mac that is no longer paired is owed nothing.
        telemetryStore.retainWatermarks(forMacIDs: Set(loaded.macs.map(\.id)))
        self.telemetrySync.lastSyncedAt = loaded.primaryMac.flatMap { telemetryStore.lastSyncedAt(forMacID: $0.id) }
        // Yap was closed before Settings could be saved.
        retryAwayHost()
        // A photo may get to the Mac before a sync does.
        versions.onMismatch { [weak self] token, requirement in
            Task { @MainActor in self?.noteMismatch(requirement, token: token) }
        }
    }

    var isPaired: Bool {
        state.isPaired
    }

    var deviceName: String {
        UIDevice.current.name
    }

    // MARK: - Discovery

    /// Looks for Macs on this network and, over peer-to-peer Wi-Fi, for ones nearby without
    /// it. That has the radio changing channels for as long as it goes on, so it runs only
    /// while a screen that shows what it finds is up. Nothing else needs it: a paired Mac is
    /// connected to by name.
    func startBrowsing() {
        resumesBrowsing = false
        guard browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: YapPeerSyncConstants.bonjourServiceType, domain: nil),
            using: parameters
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let macs = results.compactMap { result -> YapDiscoveredMac? in
                guard case let .service(name, _, domain, _) = result.endpoint else { return nil }
                var fields: [String: String]?
                if case .bonjour(let record) = result.metadata { fields = record.dictionary }
                return YapDiscoveredMac(
                    name: name,
                    endpoint: YapSyncEndpoint(bonjourName: name, domain: domain.isEmpty ? "local." : domain),
                    peer: fields.map(YapSyncPeerInfo.init(macBonjourFields:))
                )
            }
            Task { @MainActor [weak self] in
                self?.discovered = macs.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
        browser.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.isBrowsing = true
                    self.browseError = nil
                case .waiting(let error), .failed(let error):
                    self.isBrowsing = false
                    self.browseError = Self.describeBrowse(error)
                case .cancelled:
                    self.isBrowsing = false
                default:
                    break
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stopBrowsing() {
        resumesBrowsing = false
        browser?.cancel()
        browser = nil
        isBrowsing = false
        discovered = []
    }

    /// Yap went to the background with such a screen up. A recording can keep Yap running
    /// there for hours, and nobody is looking.
    func pauseBrowsing() {
        guard browser != nil else { return }
        stopBrowsing()
        resumesBrowsing = true
    }

    /// Yap is in front again, and the screen is still up.
    func resumeBrowsing() {
        guard resumesBrowsing else { return }
        startBrowsing()
    }

    private static func describeBrowse(_ error: NWError) -> String {
        // -65570 is kDNSServiceErr_PolicyDenied: Local Network access was refused.
        if case .dns(let code) = error, code == -65570 {
            return "Allow Local Network for Yap in Settings to find your Mac nearby."
        }
        return "Can't look for Macs right now. Check that Wi-Fi is on."
    }

    // MARK: - Pairing

    /// Checks that `endpoint` is a Mac running Yap Sync.
    func probe(_ endpoint: YapSyncEndpoint) async throws -> YapSyncPing {
        try await client.ping(endpoint)
    }

    /// Pairs with the Mac at `endpoint`. The first Mac becomes the Primary Sync Mac; one
    /// paired after it is an additional Mac, there for compute until it is made the primary.
    /// Pairing again with a Mac that is already paired replaces its token and addresses.
    /// Returns the Mac's id.
    ///
    /// A Linux server that answers there becomes a compute server, and never the primary, whatever
    /// it was taken for. `serverOnly` is for somebody who is adding one: a Mac there is not paired.
    ///
    /// Midway `pairingMatchCode` is set, and nothing is kept or sent before
    /// `answerPairingMatch(true)`.
    @discardableResult
    func pair(
        with endpoint: YapSyncEndpoint, pin: String, serverOnly: Bool = false, serverKey: Data? = nil
    ) async throws -> UUID {
        let response = try await client.pair(
            endpoint,
            pin: pin,
            deviceName: deviceName,
            deviceId: state.deviceId,
            tokens: tokens,
            // One that was paired with over v2 knows it, whatever answers there now.
            // Every Linux server does.
            allowsLegacy: !serverOnly && !state.macs.contains { $0.e2eeRequired && $0.isReached(at: endpoint) },
            serverKey: serverKey,
            confirm: { [weak self] code in await self?.confirmPairingMatch(code) ?? false }
        )
        // Said inside the seal, by whoever knew the code.
        if response.kind == .linuxServer { return try keepComputeServer(response, pairedVia: endpoint) }
        guard !serverOnly else { throw Self.notAServer }
        var next = store.loadSyncState()
        next.reconcilePairedMacs()
        let existing = next.pairedMac(named: response.macName, pairedVia: endpoint)
        guard response.macE2EEPubKey != nil || existing?.e2eeRequired != true else {
            yapLog(.sync, "pair.downgrade_refused")
            throw YapPeerSyncError.unauthenticatedRefusal
        }
        var mac = existing ?? YapPairedMac(macName: response.macName)
        if telemetryUpload?.macID == mac.id {
            cancelTelemetryUpload()
        }
        guard tokens.saveToken(response.token, for: mac.id) else {
            yapLog(.sync, "pair.keychain_failed")
            throw YapPeerSyncError.server(status: 0, message: "Couldn't save the pairing in the Keychain.")
        }
        tokenCache[mac.id] = response.token
        compute.forget(mac.id)
        let becomesPrimary = existing?.isPrimarySync ?? !next.isPaired
        yapLog(.sync, "pair.ok", [
            "via": endpoint.kind.rawValue,
            "tailscale": response.tailscaleHost != nil,
            "primary": becomesPrimary,
            "again": existing != nil,
            "sealed": response.macE2EEPubKey != nil,
            "macs": next.macs.count + (existing == nil ? 1 : 0)
        ])

        // Keep the address that was actually used to pair: a Bonjour name survives the Mac
        // changing IP, and a typed Tailscale name works away from home. The address the Mac
        // reports for itself is kept as a second route.
        mac.macName = response.macName
        // The Mac's own id for itself, as `/v1/remote/status` reports it too.
        mac.noteRemoteMacId(response.macId)
        if let key = response.macE2EEPubKey { mac.noteSealedPairing(key: key) }
        mac.notePairing(via: endpoint, reportedHost: response.host, reportedPort: response.port)
        if !becomesPrimary {
            YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: response.port, mac: &mac)
        }
        next.upsertPairedMac(mac, makePrimary: becomesPrimary)

        var settingsChanged = false
        if becomesPrimary {
            // A typed address is the primary's "Away From This Wi-Fi" host, which Settings holds.
            if endpoint.kind == .host {
                settingsChanged = store.saveAwayHost(endpoint, in: &next)
            }
            if store.autoFillAwayHost(
                from: response.tailscaleHost,
                port: response.port ?? next.knownPort,
                in: &next
            ) {
                settingsChanged = true
            }
        }
        commit(next)
        // Pairing is not consent to send audio. On This iPhone Only nothing is switched on
        // for the new Mac: Mac Sync says that Mac Compute is there to be turned on.
        let isNewMac = existing == nil
        updateComputePreference { preference in
            if isNewMac {
                preference.noteNewlyPairedMac()
            }
        }
        activity = .idle
        if settingsChanged {
            onDataMerged?()
        }

        lastComputeCheckAt = Date()
        onYapperIDDue?()
        if becomesPrimary {
            await syncNow(full: true)
        }
        // What it can do for compute, without keeping the pairing sheet waiting. This is
        // the check; the one a sync would start a moment later is not needed as well.
        let macID = mac.id
        Task { @MainActor [weak self] in
            await self?.checkCompute(macID: macID)
        }
        return macID
    }

    static let notAServer = YapPeerSyncError.server(
        status: 0, message: "That address is a Mac. Pair it under Paired Computers & Sync.")

    /// Keeps a Linux server that was just paired with: where it is, and that it may be asked. It is
    /// not synced with, now or later.
    private func keepComputeServer(_ response: YapSyncPairResponse, pairedVia endpoint: YapSyncEndpoint) throws -> UUID {
        guard let key = response.macE2EEPubKey else { throw YapPeerSyncError.unauthenticatedRefusal }
        var next = store.loadSyncState()
        let existing = next.computeServer(remoteID: response.macId, pairedVia: endpoint)
        var server = existing ?? YapPairedMac(macName: response.macName, iconSymbolName: "server.rack", kind: .linuxServer)
        guard tokens.saveToken(response.token, for: server.id) else {
            yapLog(.sync, "pair.keychain_failed")
            throw YapPeerSyncError.server(status: 0, message: "Couldn't save the pairing in the Keychain.")
        }
        tokenCache[server.id] = response.token
        compute.forget(server.id)
        server.macName = response.macName
        server.noteRemoteMacId(response.macId)
        server.noteSealedPairing(key: key)
        server.notePairing(via: endpoint, reportedHost: response.host, reportedPort: response.port)
        // Typed at home, it is the address at home. The one away from it is the server's to say.
        if server.lastHost == nil || server.lastHost == endpoint.name { server.manualHost = nil }
        YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: response.port, mac: &server)
        if server.lastHost == nil, server.manualHost != endpoint.name { server.lastHost = endpoint.name }
        next.upsertComputeServer(server)
        commit(next)
        yapLog(.sync, "pair.server", ["again": existing != nil, "tailscale": response.tailscaleHost != nil, "servers": next.servers.count])
        updateComputePreference { preference in
            if existing == nil { preference.noteNewlyPairedMac() }
        }
        let id = server.id
        Task { @MainActor [weak self] in await self?.checkCompute(macID: id) }
        return id
    }

    /// Forgets a Linux server, here and, if it can be reached, there.
    func removeComputeServer(_ id: UUID) {
        var next = store.loadSyncState()
        guard var server = next.removeComputeServer(id: id) else { return }
        server.token = tokenCache[id] ?? tokens.loadToken(for: id) ?? ""
        tokens.deleteToken(for: id)
        tokenCache[id] = nil
        computeProbes[id] = nil
        compute.forget(id)
        commit(next)
        updateComputePreference { _ in }
        yapLog(.sync, "unpair.server", ["servers_left": next.servers.count])
        let client = client, gone = server
        Task { await client.unpairServer(gone) }
    }

    /// Whether the Mac shows the same number as `pairingMatchCode`.
    func answerPairingMatch(_ same: Bool) {
        pairingMatchAnswer?.give(same)
    }

    /// Asks, and waits. No answer is a no, when the pairing ends first.
    private func confirmPairingMatch(_ code: String) async -> Bool {
        let answer = YapOneAnswer<Bool>()
        pairingMatchAnswer?.give(false)
        pairingMatchAnswer = answer
        pairingMatchCode = code
        defer {
            if pairingMatchAnswer === answer {
                pairingMatchAnswer = nil
                pairingMatchCode = nil
            }
        }
        return await withTaskCancellationHandler {
            await answer.wait()
        } onCancel: {
            answer.give(false)
        }
    }

    /// Forgets one paired Mac. When it was the Primary Sync Mac the next one takes over,
    /// and syncs in full; with none left, Yap is unpaired.
    func unpair(macID: UUID) {
        var next = store.loadSyncState()
        next.reconcilePairedMacs()
        guard let mac = next.pairedMac(id: macID) else { return }
        yapLog(.sync, "unpair", ["primary": mac.isPrimarySync, "macs_left": next.macs.count - 1])
        deleteToken(for: mac, in: next)
        next.removePairedMac(id: macID)
        computeProbes[macID] = nil
        compute.forget(macID)

        var settingsChanged = false
        if mac.isPrimarySync {
            pendingAutoSync?.cancel()
            leftOverSync?.cancel()
            partialVibesFollowUp?.cancel()
            warmUp?.cancel()
            warmEndpoint = nil
            // The Vibes and their covers came from that Mac, and the user is done with it.
            forgetMacVibes(keepingPrivateCovers: false)
            if let successor = next.primaryMac {
                settingsChanged = store.saveAwayHost(successor.awayEndpoint, in: &next)
            }
        }
        commit(next)
        updateComputePreference { _ in }
        activity = .idle
        if settingsChanged {
            onDataMerged?()
        }
        if mac.isPrimarySync, next.isPaired {
            Task { @MainActor [weak self] in
                await self?.syncNow(full: true)
            }
        }
    }

    /// Makes `macID` the Primary Sync & Auto-Paste Mac. Its history, vocabulary and Vibes
    /// are synced in full straight away.
    func setPrimarySyncMac(_ macID: UUID) {
        var next = store.loadSyncState()
        // The outgoing primary keeps the away host Settings holds for it.
        noteSavedAwayHost(in: &next)
        guard next.setPrimarySyncMac(id: macID) else { return }
        yapLog(.sync, "primary.changed", ["macs": next.macs.count])
        pendingAutoSync?.cancel()
        leftOverSync?.cancel()
        partialVibesFollowUp?.cancel()
        warmUp?.cancel()
        warmEndpoint = nil
        // The outgoing primary stays paired and can be made the primary again.
        forgetMacVibes(keepingPrivateCovers: true)
        store.saveAwayHost(next.primaryMac?.awayEndpoint, in: &next)
        commit(next)
        activity = .idle
        onDataMerged?()
        Task { @MainActor [weak self] in
            await self?.syncNow(full: true)
        }
    }

    /// Throws away the Vibes and covers the Primary Sync Mac sent: it is the primary no
    /// longer.
    ///
    /// - Parameter keepingPrivateCovers: keep what is known about the covers that Mac made
    ///   from private photos. Only the user unpairing it forgets that. A Mac whose token
    ///   was refused, or that stopped being the primary, may well be the primary again, and
    ///   its Vibes then come back with those covers in them for Privacy Lock to hide.
    private func forgetMacVibes(keepingPrivateCovers: Bool) {
        if keepingPrivateCovers {
            store.clearVibesSnapshot()
        } else {
            // This is the only place that knowledge goes.
            store.forgetMacVibes()
        }
        macVibes = nil
        lastVibesFetchAt = nil
        artworkUnreachableUntil = nil
        let artwork = artwork
        Task { await artwork.removeAll() }
        // So did the meetings that were listened to.
        meetingCache.wipe()
    }

    /// Listens to one of the Primary Sync Mac's meetings.
    func makeMeetingStream() -> YapMacMeetingStream {
        let store = store
        return YapMacMeetingStream(
            api: meetingAPI, cache: meetingCache, isPrivacyLocked: { store.loadPrivacyLockEnabled() },
            mac: { [weak self] in
                self?.pairedMacs.first { $0.isPrimarySync && $0.kind == .mac && !$0.token.isEmpty }
            })
    }

    // MARK: - Paste Into the Mac

    /// Finds the fastest way to the paired Mac ahead of time. Called when an Action Button
    /// dictation starts: every known address (the one that last worked, the Bonjour
    /// service, the address the Mac reported, the Tailscale host) is asked at once, and
    /// the first to answer is where the paste goes when the user stops talking. Over
    /// cellular this also brings the Tailscale connection up while there is time to.
    ///
    /// Returns at once. Does nothing without a paired Mac.
    func warmMacEndpoints() {
        guard state.isPaired, primaryToken != nil else { return }
        let candidates = state.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost()))
        guard !candidates.isEmpty else { return }
        warmUp?.cancel()
        warmEndpoint = nil
        let client = client
        let startedAt = Date()
        let task = Task { @MainActor [weak self] () -> YapSyncEndpoint? in
            let reached = await client.fastestReachable(
                candidates: candidates,
                budget: YapProximity.budget(YapPeerSyncClient.probeBudget, reaching: candidates)
            )
            guard !Task.isCancelled, let self else { return reached }
            self.warmEndpoint = (reached, Date())
            // Which kind of address won and how fast. Never the address itself.
            yapLog(.sync, "paste.warm", [
                "via": reached?.kind.rawValue,
                "reached": reached != nil,
                "candidates": candidates.count,
                "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
            ])
            return reached
        }
        warmUp = task
    }

    /// What the warm-up found, if it is recent enough to still be trusted: the address to
    /// try first, and how long to give the paste.
    private func pastePlan() -> (preferred: YapSyncEndpoint?, budget: TimeInterval) {
        guard let warmEndpoint,
              Date().timeIntervalSince(warmEndpoint.at) < YapPeerSyncClient.warmEndpointLifetime else {
            // No probe, or it is still running: the full budget, every address at once.
            return (nil, YapPeerSyncClient.pasteBudget)
        }
        guard let endpoint = warmEndpoint.endpoint else {
            return (nil, Self.pasteBudgetWhenUnreachable)
        }
        return (endpoint, YapPeerSyncClient.pasteBudget(preferring: endpoint))
    }

    /// Sends one finished dictation to the paired Mac to be pasted into whatever field has
    /// focus there (`POST /v1/paste`). Takes at most 2.2 seconds, or 5 when the warm-up
    /// found the Mac at its Bonjour name (`YapProximity`). The address it found goes first,
    /// and every other known address is tried alongside it if it is slow. The Mac pastes a given `id` once, however many addresses it arrives over.
    ///
    /// Never throws and never records a sync error: away from the Mac this simply returns
    /// `.unreachable` and the text stays on the clipboard.
    func pasteToMac(
        id: UUID,
        text: String,
        rawText: String,
        source: YapDictationSource = .actionButton
    ) async -> YapMacPasteOutcome {
        guard state.isPaired, let token = primaryToken else { return .unreachable }
        let candidates = state.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost()))
        guard !candidates.isEmpty else { return .unreachable }

        let startedAt = Date()
        let plan = pastePlan()
        let preferred = plan.preferred
        let outcome = await client.pasteToMac(
            candidates: candidates,
            preferred: preferred,
            token: token,
            request: YapMacPasteRequest(
                id: id,
                text: text,
                rawText: rawText,
                source: source,
                deviceName: deviceName
            ),
            budget: plan.budget
        )
        if outcome.didPaste {
            // It is there after all: the next dictation gets the full budget again.
            warmEndpoint = nil
        }
        // The outcome and how long it took, never what was pasted or into which app.
        yapLog(.sync, "paste", [
            "outcome": Self.diagnosticName(outcome),
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000),
            "candidates": candidates.count,
            "warm": preferred != nil
        ])
        if case .pasted(_, let macName) = outcome, let macName, !macName.isEmpty, macName != state.macName {
            var next = store.loadSyncState()
            next.macName = macName
            commit(next)
        }
        return outcome
    }

    // MARK: - Sync

    /// Coalesces bursts of changes into one sync a moment later.
    func requestAutoSync(after delay: TimeInterval = 1.5) {
        guard state.isPaired, isAutoSyncEnabled() else { return }
        pendingAutoSync?.cancel()
        pendingAutoSync = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled else { return }
            await self?.syncNow(full: false)
        }
    }

    /// Sends what was too recent for the sync that has just ended, as soon as the first of it is old
    /// enough. Apart from `requestAutoSync`, so that a dictation made meanwhile is not kept waiting
    /// for it. With Auto Sync off that is what there was when the user asked for a sync, and no more.
    private func syncLeftOver(_ turns: [YapTranscriptTurn], askedAt: Date) {
        leftOverSync?.cancel()
        leftOverSync = nil
        // Held while the sync that has just ended was under way.
        guard peerUpdateRequirement == nil else { return }
        let isAutomatic = isAutoSyncEnabled()
        let owed = isAutomatic ? turns : turns.filter { $0.timestamp <= askedAt }
        guard let wait = YapGhostQuarantine.wait(for: owed, settleTime: settleTime, at: Date()) else { return }
        // Yap may be sent to the background meanwhile, and is given a little time there. When that
        // is not enough, it goes once Yap is running again.
        let background = YapBackgroundHold(name: "YapSyncLeftOver")
        leftOverSync = Task { @MainActor [weak self] in
            defer { background.end() }
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            // No longer waiting: the sync it begins looks for what is left over once more, and does
            // not call itself off.
            self.leftOverSync = nil
            // Auto Sync was turned off meanwhile.
            guard !isAutomatic || self.isAutoSyncEnabled() else { return }
            await self.syncNow(full: false, askedAt: askedAt)
        }
    }

    /// The user's own devices, as Ghost Mode tells them from everybody else's.
    func ghostKeyring() -> YapGhostKeyring {
        YapGhostKeyring(tokens: state.macs.compactMap { token(for: $0) })
    }

    /// - Parameters:
    ///   - full: send every local record and ask the Mac for everything ("Sync Now").
    ///   - askedAt: when the sync that this one finishes was asked for (`syncLeftOver`).
    func syncNow(full: Bool, askedAt: Date? = nil) async {
        guard state.isPaired, state.endpoint != nil else { return }
        guard let token = primaryToken else {
            markNeedsPairing("Pair again to keep syncing.")
            return
        }
        if isSyncing {
            syncAgainWhenDone = true
            return
        }
        // Every change here asks for a sync. A Mac that cannot take one is not asked each time.
        if peerUpdateRequirement != nil, !full, let last = versionCheckedAt,
           Date().timeIntervalSince(last) < Self.heldCheckInterval {
            return
        }
        isSyncing = true
        activity = .syncing
        // The pairing this sync is with. Whatever comes back once there is another is not about it.
        let pairing = PrimaryPairing(macID: state.primaryMac?.id, token: token)
        let holdsBefore = holdCount
        defer {
            isSyncing = false
            // However this sync ended, a hold that came during it and still stands is what is shown.
            if holdCount != holdsBefore, let requirement = peerUpdateRequirement {
                activity = .updateRequired(requirement)
            }
            if syncAgainWhenDone {
                syncAgainWhenDone = false
                requestAutoSync(after: 0.5)
            }
        }

        // Keep running if Yap is sent to the background mid-request. Handed back when
        // iOS says the time is up, too: a Mac that is out of reach is tried at every
        // address it has, eight seconds each, which can be longer than Yap is given.
        let background = YapBackgroundHold(name: "YapSync")
        defer { background.end() }

        let builtAt = Date()
        finishInterruptedRevert()
        let cursor = store.loadSyncState()
        let changedAfter: Date? = full
            ? nil
            : cursor.lastPushedAt.map { Date(timeIntervalSince1970: $0 - 60) }
        // New diagnostic lines ride along. They are only marked as sent once the Mac has
        // answered 200; until then the same lines go out again with the next sync.
        let logs = sendsDiagnosticLogs ? await pendingLogs() : .empty
        let snapshot = localSnapshot()
        // Somebody in Ghost Mode may turn up and take the last moments with them. What a Mac has
        // been sent cannot be taken back, so those go with the sync after this one.
        let settledBefore = settleTime > 0 ? builtAt.addingTimeInterval(-settleTime) : .distantFuture
        let leftOver = YapSyncMerger.unsettled(snapshot.turns, settledBefore: settledBefore)
        let payload = YapSyncMerger.makePayload(
            deviceId: cursor.deviceId,
            deviceName: deviceName,
            since: full ? 0 : cursor.lastServerTime,
            snapshot: snapshot,
            changedAfter: changedAfter,
            settledBefore: settledBefore,
            diagnosticLogs: logs.lines
        )

        do {
            // Try each known address in turn; only a connection failure moves on to the next.
            let candidates = cursor.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost()))
            var response: YapSyncResponse?
            var reached: YapSyncEndpoint?
            var lastError: YapPeerSyncError = .unreachable("")
            var latency = 0
            var status = 0
            var holdsWhenAsked = holdCount
            for candidate in candidates {
                guard isStillPrimary(pairing) else { return }
                var attemptedAt = Date()
                holdsWhenAsked = holdCount
                do {
                    // Asked first, with nothing of the user's in it: an older Mac would take in what
                    // it is sent, and nobody would know what it made of it.
                    if versions.gate.requiresReportedVersion {
                        // Once more when something else that went to the Mac failed meanwhile: it may
                        // have answered before it was restarted as another Yap.
                        var isKnown = false
                        for _ in 0..<2 where !isKnown {
                            let generation = versions.generation(for: token)
                            let report = try await client.macUpdateStatus(candidate, token: token)
                            guard isStillPrimary(pairing) else { return }
                            if let requirement = versions.note(
                                report?.peer, from: candidate, token: token, askedIn: generation
                            ) {
                                hold(for: requirement)
                                return
                            }
                            // Something else was turned away while this was asked: nothing goes either.
                            guard holdCount == holdsWhenAsked else {
                                versions.forget(token: token)
                                return
                            }
                            isKnown = versions.isVerified(candidate, token: token)
                        }
                        guard isKnown else { throw YapPeerSyncError.unreachable("Your Mac may have restarted.") }
                        attemptedAt = Date()
                    }
                    let answer = try await client.syncReturningStatus(candidate, token: token, payload: payload)
                    guard isStillPrimary(pairing) else { return }
                    let answeredAt = Date()
                    response = answer.response
                    status = answer.status
                    reached = candidate
                    latency = Int(answeredAt.timeIntervalSince(attemptedAt) * 1000)
                    if let mac = cursor.primaryMac {
                        clockSkew[mac.id, default: YapPeerClockSkewEstimator()].record(
                            t0: attemptedAt.timeIntervalSince1970,
                            tServer: answer.response.serverTime,
                            t1: answeredAt.timeIntervalSince1970
                        )
                    }
                    break
                } catch let error as YapPeerSyncError where Self.isConnectivity(error) {
                    yapLog(.sync, "sync.attempt_failed", [
                        "via": candidate.kind.rawValue,
                        "code": error.diagnosticCode,
                        "ms": Int(Date().timeIntervalSince(attemptedAt) * 1000)
                    ])
                    versions.forget(token: token)
                    lastError = error
                }
            }
            guard let response, let reached else { throw lastError }
            // A hold from after the Mac was asked is newer than what it said.
            if holdCount == holdsWhenAsked {
                peerUpdateRequirement = nil
            } else {
                versions.forget(token: token)
            }
            // The lines count as delivered on a 200 and nothing else.
            if status == 200 {
                diagnosticLog.markSynced(logs)
            }
            yapLog(.sync, "sync.ok", [
                "status": status,
                "ms": latency,
                "full": full,
                "via": reached.kind.rawValue,
                "sent_dictations": payload.dictations.count,
                "sent_logs": logs.lines.count,
                "sent_learned": payload.learnedCorrections?.count ?? 0,
                "sent_forgotten": payload.learnedCorrections?.filter(\.deleted).count ?? 0,
                "got_dictations": response.dictations.count,
                "got_turns": response.ambientTurns.count,
                "got_learned": response.learnedCorrections?.count
            ])
            apply(response, builtAt: builtAt, reached: reached)
            syncLeftOver(leftOver, askedAt: askedAt ?? builtAt)
            // Held meanwhile: nothing more goes there.
            guard peerUpdateRequirement == nil else { return }
            if logs.hasMore, status == 200 {
                await uploadLogBacklog(to: reached, pairing: pairing, deviceId: cursor.deviceId)
                // That took a while, and may itself have been turned away.
                guard isStillPrimary(pairing), peerUpdateRequirement == nil else { return }
            }
            // The Mac's Vibes follow a sync, without holding it up.
            Task { @MainActor [weak self] in
                await self?.fetchVibes(reason: .afterSync)
            }
            // And the voices of People & Voices.
            Task { @MainActor [weak self] in
                guard let self, self.isPrimary(pairing) else { return }
                await self.syncVoices()
            }
            onYapperIDDue?()
            // So do this iPhone's resource samples, to the address that just answered.
            Task { @MainActor [weak self] in
                // Another Mac's address by now, if there is another Mac.
                guard let self, self.isPrimary(pairing) else { return }
                await self.flushResourceTelemetry(reason: .afterSync, preferred: reached)
            }
            if let mac = cursor.primaryMac {
                Task { @MainActor [weak self] in
                    // Unpaired since: it is told nothing more.
                    guard let self, self.state.primaryMac?.id == mac.id else { return }
                    await self.onSynced?(SyncedRoute(macID: mac.id, endpoint: reached, token: token))
                }
            }
        } catch let error as YapPeerSyncError {
            // It may be restarting as another Yap: photos and the rest ask it again first.
            versions.forget(token: token)
            yapLog(.sync, "sync.failed", ["code": error.diagnosticCode, "full": full])
            guard isStillPrimary(pairing) else { return }
            if error == .unauthorized {
                markNeedsPairing("Your Mac no longer recognises this iPhone. Pair again.")
            } else if case .updateRequired(let mac) = error {
                hold(for: versions.noteRefusal(by: mac, token: token))
            } else {
                record(failure: error.errorDescription ?? "Sync failed.")
            }
        } catch {
            versions.forget(token: token)
            yapLog(.sync, "sync.failed", ["code": YapDiagnosticLog.code(for: error), "full": full])
            guard isStillPrimary(pairing) else { return }
            record(failure: "Sync failed.")
        }
    }

    // MARK: - Voices

    /// Voices changed here, were asked for, or are being looked at.
    ///
    /// - Parameter always: also with automatic sync off, when the user has just asked for it.
    func requestVoiceSync(always: Bool = false) {
        guard always || isAutoSyncEnabled() else { return }
        Task { @MainActor [weak self] in await self?.syncVoices() }
    }

    /// Brings People & Voices in step with the Primary Sync Mac. It is a request of its own, and says
    /// nothing when it fails: a Mac from before it could do this syncs everything else.
    func syncVoices() async {
        guard let onVoicesDue, state.isPaired, peerUpdateRequirement == nil, let token = primaryToken,
              !parity.privacyLocked, let mac = pairedMacs.first(where: \.isPrimarySync) else { return }
        guard !isSyncingVoices else {
            syncsVoicesAgain = true
            return
        }
        isSyncingVoices = true
        let background = YapBackgroundHold(name: "YapVoiceSync")
        let pairing = PrimaryPairing(macID: mac.id, token: token)
        await onVoicesDue(mac, parity) { [weak self] in
            guard let self else { return false }
            return self.isPrimary(pairing) && self.peerUpdateRequirement == nil
        }
        background.end()
        isSyncingVoices = false
        if syncsVoicesAgain {
            syncsVoicesAgain = false
            await syncVoices()
        }
    }

    // MARK: - Versions

    private func hold(for requirement: YapPeerUpdateRequirement) {
        yapLog(.sync, "sync.held", [
            "side": requirement.side == .mac ? "mac" : "iphone", "remote_update": requirement.canTriggerRemoteUpdate
        ])
        versionCheckedAt = Date()
        holdCount += 1
        peerUpdateRequirement = requirement
        // Nor does what was left over for later. The first sync that goes through again finds what is
        // owed by itself.
        leftOverSync?.cancel()
        leftOverSync = nil
        // What is still to go of the samples does not.
        cancelTelemetryUpload()
        // A sync under way shows it when it ends.
        if !isSyncing { activity = .updateRequired(requirement) }
    }

    /// Something else that was to go to a Mac found that it cannot. About another Mac than the primary
    /// that is for whoever asked it to tell. A sync under way may have asked the Mac before it changed,
    /// so it does not get to undo this.
    private func noteMismatch(_ requirement: YapPeerUpdateRequirement, token: String) {
        guard state.isPaired, token == primaryToken else { return }
        hold(for: requirement)
    }

    /// The same for something that went to the Mac of `pairing` without a sync, when `error` is the Mac
    /// turning it away for its version.
    private func noteRefusal(_ error: Error, of pairing: PrimaryPairing) {
        guard case .updateRequired(let mac)? = error as? YapPeerSyncError, let token = pairing.token else { return }
        let requirement = versions.noteRefusal(by: mac, token: token)
        if isPrimary(pairing) { hold(for: requirement) }
    }

    /// A Mac as the primary, under one token: pairing with it again makes another one.
    private struct PrimaryPairing: Equatable {
        var macID: UUID?
        var token: String?
    }

    private func isPrimary(_ pairing: PrimaryPairing) -> Bool {
        pairing == PrimaryPairing(macID: state.primaryMac?.id, token: primaryToken)
    }

    /// For the sync under way, which ends when this says no.
    private func isStillPrimary(_ pairing: PrimaryPairing) -> Bool {
        guard !isPrimary(pairing) else { return true }
        activity = .idle
        return false
    }

    /// Another Mac is the primary now, or none is: what was known is about one that is not.
    private func forgetMacVersion() {
        macUpdate?.cancel()
        macUpdate = nil
        remoteMacUpdateState = .idle
        versionCheckedAt = nil
        peerUpdateRequirement = nil
        versions.forgetAll()
        if case .updateRequired = activity { activity = .idle }
    }

    /// Whether a Mac that was found, and is not paired yet, is too old to sync with.
    func isTooOld(_ mac: YapDiscoveredMac) -> Bool {
        guard let peer = mac.peer,
              case .peerTooOld = versions.gate.evaluate(local: versions.localPeer, peer: peer, peerRole: .mac)
        else { return false }
        return true
    }

    /// Has the Primary Sync Mac look for an update and install it, and follows it through the restart.
    /// The Mac checks what it installs the way it always does, and finishes a dictation or a meeting
    /// first. Syncing goes on by itself afterwards.
    func updateMac() {
        guard let mac = state.primaryMac, let token = primaryToken, !remoteMacUpdateState.isWorking else { return }
        yapLog(.sync, "mac_update.start")
        remoteMacUpdateState = .checking
        let candidates = state.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost()))
        macUpdate?.cancel()
        macUpdate = Task { @MainActor [weak self] in
            await self?.followMacUpdate(macID: mac.id, token: token, candidates: candidates)
        }
    }

    private enum MacUpdateAnswer {
        case report(YapMacUpdateReport, YapSyncEndpoint)
        case unsupported
        case refused(String)
        case silence
    }

    private func followMacUpdate(macID: UUID, token: String, candidates: [YapSyncEndpoint]) async {
        var tracker = YapRemoteMacUpdateTracker()
        var candidates = candidates
        var isStarted = false
        while !tracker.isFinished {
            let answer = await askMacAboutUpdate(starting: !isStarted, token: token, candidates: candidates)
            guard !Task.isCancelled, state.primaryMac?.id == macID else { return }
            switch answer {
            case .report(let report, let reached):
                isStarted = true
                candidates.removeAll { $0 == reached }
                candidates.insert(reached, at: 0)
                tracker.note(report)
            case .unsupported: tracker.noteUnsupported()
            case .refused(let message): tracker.noteRefusal(message)
            case .silence: tracker.noteSilence()
            }
            if remoteMacUpdateState != tracker.state { remoteMacUpdateState = tracker.state }
            guard !tracker.isFinished else { break }
            guard await YapPolling.pause(macUpdatePollDelay), state.primaryMac?.id == macID else { return }
        }
        yapLog(.sync, "mac_update.end", ["ok": { if case .failed = tracker.state { false } else { true } }()])
        guard case .updated = tracker.state else { return }
        versionCheckedAt = nil
        await syncNow(full: false)
    }

    private func askMacAboutUpdate(
        starting: Bool, token: String, candidates: [YapSyncEndpoint]
    ) async -> MacUpdateAnswer {
        for candidate in candidates {
            do {
                let report = starting
                    ? try await client.triggerMacUpdate(candidate, token: token)
                    : try await client.macUpdateStatus(candidate, token: token)
                return report.map { .report($0, candidate) } ?? .unsupported
            } catch let error as YapPeerSyncError where Self.isConnectivity(error) {
                continue
            } catch {
                // On its way down or up, it may answer with anything.
                return starting ? .refused((error as? YapPeerSyncError)?.errorDescription ?? "Your Mac didn’t answer.") : .silence
            }
        }
        return .silence
    }

    // MARK: - Diagnostic Logs

    /// "Sync Diagnostic Logs" in Mac Sync.
    private var sendsDiagnosticLogs: Bool {
        store.loadSettings().syncDiagnosticLogsToMac
    }

    /// Off the main thread: each line is looked through for secrets before it leaves.
    private func pendingLogs() async -> YapDiagnosticLogBatch {
        let log = diagnosticLog
        return await Task.detached(priority: .utility) { log.pendingBatch() }.value
    }

    /// More lines were waiting than fit into the sync: a first sync after a long time away
    /// from the Mac. They go to `POST /v1/logs`, a batch at a time. Anything but a `200`
    /// (a Mac that does not have the endpoint yet, the network going away) just ends this;
    /// what is left rides along with later syncs. A Mac that refuses it for its version holds the sync,
    /// and nothing goes once there is a hold or another Mac.
    private func uploadLogBacklog(to endpoint: YapSyncEndpoint, pairing: PrimaryPairing, deviceId: String) async {
        guard let token = pairing.token else { return }
        for _ in 0..<Self.maxLogBacklogUploads {
            let batch = await pendingLogs()
            guard !batch.isEmpty, peerUpdateRequirement == nil, isPrimary(pairing) else { return }
            do {
                try await client.uploadLogs(
                    endpoint,
                    token: token,
                    upload: YapDiagnosticLogUpload(deviceId: deviceId, deviceName: deviceName, lines: batch.lines)
                )
                guard isPrimary(pairing) else { return }
                diagnosticLog.markSynced(batch)
            } catch {
                let code = (error as? YapPeerSyncError)?.diagnosticCode ?? YapDiagnosticLog.code(for: error)
                yapLog(.sync, "logs.upload_failed", ["code": code, "lines": batch.lines.count])
                noteRefusal(error, of: pairing)
                return
            }
            guard batch.hasMore else { return }
        }
    }

    // MARK: - Resource Telemetry

    /// Sends the Primary Sync Mac the resource samples it has not had (`POST /v1/telemetry`).
    ///
    /// It goes where the diagnostic log goes and under the same switch, "Sync Diagnostic
    /// Logs": the Primary Sync Mac only, with that Mac's own token from the Keychain, over
    /// the same addresses in the same order. With the switch off nothing leaves this
    /// iPhone; the samples are still kept here for a week. What is sent is numbers and the
    /// name of an activity. Nothing said, no transcript and no file name is in a sample to
    /// begin with, and what is logged about an upload is a count and an error code.
    ///
    /// - Parameter preferred: the address a sync just reached, tried first.
    /// - Returns: whether the Mac has everything that was waiting.
    @discardableResult
    func flushResourceTelemetry(reason: YapResourceFlushReason, preferred: YapSyncEndpoint? = nil) async -> Bool {
        // Not while the two cannot sync, whoever asks. A hold that comes later calls it off.
        guard state.isPaired, peerUpdateRequirement == nil, let mac = state.primaryMac, let token = primaryToken else { return false }
        guard sendsDiagnosticLogs else { return false }
        if reason != .manual {
            // "Sync Automatically" off: only a sync the user asked for carries them.
            if reason != .afterSync, !isAutoSyncEnabled() { return false }
            if let until = telemetryUnsupportedUntil, Date() < until { return false }
        }
        guard telemetryUpload == nil else { return false }

        var candidates = state.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost()))
        if let preferred {
            candidates.removeAll { $0 == preferred }
            candidates.insert(preferred, at: 0)
        }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        // Which iPhone and which Yap. What the iPhone is called is not sent: the Mac names
        // it from its own list of paired iPhones.
        let identity = YapResourceTelemetryIdentity(
            deviceId: state.deviceId,
            appVersion: build.isEmpty ? version : "\(version) (\(build))",
            osVersion: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        )
        // In the background there are a few seconds: one batch, and no long wait for it.
        let isBackground = reason == .background
        let uploader = YapResourceTelemetryUploader(store: telemetryStore, client: telemetryClient)
        let maxBatches = isBackground ? 1 : YapResourceTelemetryUploader.defaultMaxBatches
        let timeout = isBackground ? Self.telemetryBackgroundTimeout : nil
        // The ticket is taken here, while this Mac is known to be paired. If it is unpaired
        // before the Mac answers, `commit` voids the ticket and calls the upload off: the
        // answer moves no watermark, no further request goes, and nothing below runs.
        let pairing = PrimaryPairing(macID: mac.id, token: token)
        let ticket = telemetryStore.beginSync(forMacID: mac.id)
        let epoch = telemetryUploadEpoch
        let upload = Task {
            await uploader.flush(
                ticket: ticket,
                token: token,
                candidates: candidates,
                identity: identity,
                maxBatches: maxBatches,
                timeout: timeout
            )
        }
        telemetryUpload = (mac.id, token, upload)
        telemetrySync.isSyncing = true
        let result = await upload.value
        // Called off while it was out: that Mac is unpaired, re-paired with a new token, or no
        // longer the primary, and what the card says is already about the Mac there is now.
        guard epoch == telemetryUploadEpoch else { return false }
        telemetryUpload = nil
        telemetrySync.isSyncing = false
        guard !result.wasCancelled, isPrimary(pairing) else { return false }

        if let failure = result.failure {
            // A Mac running a Yap from before this: it will not have it in a minute either.
            if case .server(let status, _) = failure, status == 404 || status == 405 {
                telemetryUnsupportedUntil = Date().addingTimeInterval(Self.telemetryUnsupportedPause)
            }
            yapLog(.sync, "telemetry.upload_failed", [
                "code": failure.diagnosticCode,
                "reason": reason.rawValue,
                "sent": result.sentSamples
            ])
            telemetrySync.lastFailure = Self.telemetryFailureText(failure)
            noteRefusal(failure, of: PrimaryPairing(macID: mac.id, token: token))
        } else {
            telemetryUnsupportedUntil = nil
            telemetrySync.lastFailure = nil
            if result.sentSamples > 0 {
                yapLog(.sync, "telemetry.sent", [
                    "samples": result.sentSamples,
                    "batches": result.batches,
                    "reason": reason.rawValue,
                    "via": result.reached?.kind.rawValue
                ])
            }
        }
        telemetrySync.lastSyncedAt = telemetryStore.lastSyncedAt(forMacID: mac.id)
        return result.succeeded && !result.hasMore
    }

    /// The Primary Sync Mac changed, or there is none any more: what the card says about
    /// when the samples last went is about the Mac there is now.
    private func refreshTelemetrySyncStatus() {
        telemetryUnsupportedUntil = nil
        telemetrySync.lastFailure = nil
        telemetrySync.lastSyncedAt = state.primaryMac.flatMap { telemetryStore.lastSyncedAt(forMacID: $0.id) }
    }

    /// Calls off the upload under way, if there is one. Its request may still be answered,
    /// but nothing more is asked of that Mac and nothing it says is reported.
    private func cancelTelemetryUpload() {
        guard let upload = telemetryUpload else { return }
        telemetryUploadEpoch += 1
        telemetryStore.invalidateTickets(forMacID: upload.macID)
        upload.task.cancel()
        telemetryUpload = nil
        telemetrySync.isSyncing = false
    }

    private static func telemetryFailureText(_ failure: YapPeerSyncError) -> String {
        switch failure {
        case .server(let status, _) where status == 404 || status == 405:
            return "Update Yap on your Mac to receive resource usage."
        case .unreachable, .timedOut, .invalidEndpoint:
            return "Couldn’t reach your Mac."
        case .unauthorized:
            return "Your Mac no longer recognises this iPhone."
        default:
            return "Your Mac didn’t take the samples."
        }
    }

    private static func diagnosticName(_ outcome: YapMacPasteOutcome) -> String {
        switch outcome {
        case .pasted: return "pasted"
        case .notPasted: return "not_pasted"
        case .unreachable: return "unreachable"
        }
    }

    private static func isConnectivity(_ error: YapPeerSyncError) -> Bool {
        switch error {
        case .unreachable, .timedOut, .invalidEndpoint: return true
        default: return false
        }
    }

    private func localSnapshot() -> YapSyncSnapshot {
        let settings = store.loadSettings()
        return YapSyncSnapshot(
            history: store.loadHistory(),
            vocabulary: settings.vocabulary,
            snippets: settings.snippets,
            turns: store.loadTurns(),
            learned: store.loadLearnedCorrections()
        )
    }

    /// A revert in Sync History that was cut short is carried out before anything here is read for a
    /// sync, or the sync would save what it takes back over it.
    @discardableResult
    private func finishInterruptedRevert() -> Bool {
        guard let journal, (try? journal.finishInterrupted()) == true else { return false }
        yapLog(.sync, "journal.finished")
        onDataMerged?()
        return true
    }

    private func apply(_ response: YapSyncResponse, builtAt: Date, reached: YapSyncEndpoint) {
        let hasFinishedRevert = finishInterruptedRevert()
        // What it put back was not in what the Mac has just been sent.
        if hasFinishedRevert { syncAgainWhenDone = true }
        // Read local data again: a dictation may have landed while the request was in flight.
        let local = localSnapshot()
        var next = store.loadSyncState()
        let merged = YapSyncMerger.merge(
            local: local,
            remote: response,
            deletedDictationIds: Set(next.deletedDictationIds),
            deletedTurnIds: Set(next.deletedTurnIds ?? []),
            macClockOffset: next.primaryMac.flatMap { clockSkew[$0.id]?.offset } ?? 0
        )

        // What this changes is written down first, with what was here before, so that it can be
        // taken back. Without that nothing is changed, and the next sync offers it again.
        if let journal {
            do {
                let mac = next.primaryMac
                try journal.record(
                    YapSyncJournal.changes(from: local, to: merged), deviceID: mac?.id.uuidString ?? "",
                    deviceName: mac?.macName ?? response.macName, deviceSymbol: mac?.resolvedIconSymbolName ?? "laptopcomputer",
                    // Only a Mac the user has paired gets here.
                    trust: .ownDevice
                )
            } catch {
                yapLog(.sync, "journal.failed", ["code": YapDiagnosticLog.code(for: error)])
                // The journal cannot be opened while the iPhone is locked. That is no failure: what
                // the Mac sent is offered again by the sync that runs when Yap is opened.
                guard UIApplication.shared.isProtectedDataAvailable else {
                    activity = .idle
                    return
                }
                activity = .failed("Yap couldn’t write down what this sync would change, so nothing was changed. Try again.")
                return
            }
        }

        var changed = false
        var isAllSaved = true
        if merged.history != local.history {
            store.saveHistory(merged.history)
            changed = true
        }
        if merged.turns != local.turns {
            store.saveTurns(merged.turns)
            changed = true
        }
        if merged.vocabulary != local.vocabulary || merged.snippets != local.snippets {
            var settings = store.loadSettings()
            settings.vocabulary = merged.vocabulary
            settings.snippets = merged.snippets
            isAllSaved = store.saveSettings(settings)
            changed = true
        }
        if merged.learned != local.learned {
            store.saveLearnedCorrections(merged.learned)
            changed = true
        }
        if store.autoFillAwayHost(from: response.tailscaleHost, port: next.knownPort, in: &next) {
            changed = true
        }

        // Otherwise the next sync asks for the same again.
        if response.serverTime > 0, isAllSaved {
            next.lastServerTime = response.serverTime
        }
        if !hasFinishedRevert { next.lastPushedAt = builtAt.timeIntervalSince1970 }
        next.lastSyncedAt = Date().timeIntervalSince1970
        next.lastErrorMessage = nil
        next.lastWorkingEndpoint = reached
        if !response.macName.isEmpty {
            next.macName = response.macName
        }
        // What the Mac can do for compute rides along with a sync.
        if let primary = next.primaryMac, response.macId != nil {
            next.updatePairedMac(id: primary.id) { $0.noteRemoteMacId(response.macId) }
        }
        if let capabilities = response.compute, let primary = next.primaryMac {
            // The summary a sync carries may be from a Mac that says nothing there about
            // streams or remote sessions. What `/v1/compute/capabilities` said about those
            // stands until that Mac says otherwise.
            next.updatePairedMac(id: primary.id) { mac in
                var merged = capabilities
                merged.supportsStreaming = capabilities.supportsStreaming ?? mac.capabilities?.supportsStreaming
                merged.maxStreamDictationSeconds = capabilities.maxStreamDictationSeconds
                    ?? mac.capabilities?.maxStreamDictationSeconds
                merged.supportsRemoteSession = capabilities.supportsRemoteSession ?? mac.capabilities?.supportsRemoteSession
                mac.capabilities = merged
            }
        }
        commit(next)
        activity = .idle
        checkComputeIfStale()

        if changed {
            onDataMerged?()
        }
    }

    // MARK: - Vibes

    private enum VibesReason: String {
        /// A sync just finished. Skipped when the Mac was asked a moment ago.
        case afterSync = "sync"
        /// Pull-to-refresh on the Vibes tab: always asks, and checks every cover again.
        case userRefresh = "refresh"
        /// The Mac had not read every transcript yet and was asked once more.
        case partialFollowUp = "partial"
    }

    /// Pull-to-refresh on the Vibes tab: a sync, then the Mac's Vibes and covers. Without a
    /// Mac there is nothing to fetch, and the tab shows what this iPhone has.
    func refreshVibes() async {
        guard state.isPaired else { return }
        await syncNow(full: false)
        await fetchVibes(reason: .userRefresh)
    }

    /// `GET /v1/vibes`, then the covers for what is on the first screen.
    private func fetchVibes(reason: VibesReason) async {
        guard state.isPaired, peerUpdateRequirement == nil, let token = primaryToken else { return }
        if reason == .afterSync, let last = lastVibesFetchAt,
           Date().timeIntervalSince(last) < Self.vibesCooldown {
            return
        }
        // One request at a time. A pull-to-refresh during one waits for it and asks again,
        // so it never ends before there is something new to show.
        if isFetchingVibes {
            guard reason == .userRefresh else { return }
            while isFetchingVibes {
                // The refresh that asked was cancelled: nobody waits for it any more,
                // and the request that is under way finishes without it.
                guard await YapPolling.pause(0.12) else { return }
            }
        }
        isFetchingVibes = true
        isRefreshingVibes = true
        lastVibesFetchAt = Date()
        defer {
            isFetchingVibes = false
            isRefreshingVibes = false
        }

        let startedAt = Date()
        let candidates = state.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost()))
        var fetched: YapVibesSnapshot?
        var failure = "unreachable"
        for candidate in candidates {
            do {
                fetched = try await client.vibes(candidate, token: token)
                break
            } catch let error as YapPeerSyncError where Self.isConnectivity(error) {
                failure = error.diagnosticCode
            } catch let error as YapPeerSyncError {
                // The Mac answered. A 404 is a Mac from before Vibes were synced; a 401 is for
                // the next sync to deal with. Neither is worth another address.
                failure = error.diagnosticCode
                break
            } catch {
                failure = YapDiagnosticLog.code(for: error)
                break
            }
        }
        // Unpaired while the request was under way: these Vibes are no longer wanted.
        guard state.isPaired else { return }
        guard let snapshot = fetched else {
            yapLog(.sync, "vibes.failed", ["code": failure, "reason": reason.rawValue])
            return
        }

        artworkUnreachableUntil = nil
        store.saveVibesSnapshot(snapshot)
        // A meeting that was deleted on the Mac, or that it keeps to itself now, goes from here too.
        if snapshot.ambientLocked {
            meetingCache.wipe()
        } else {
            meetingCache.retain(Set(snapshot.meetings.filter { !$0.isLocked && !$0.isAmbient }.map(\.id)))
        }
        // Under Privacy Lock nothing made from Ambient Listening is kept or fetched ahead. The
        // cache knows which covers those are before anything shows these Vibes.
        let sealing = sealArtwork(of: snapshot)
        if snapshot != macVibes {
            macVibes = snapshot
        }
        await sealing.value
        await artwork.purge(keeping: snapshot.referencedArtworkIDs())
        let shown = hidesPrivateArtwork ? YapLocalVibesBuilder.redacted(snapshot) : snapshot
        let covers = await prefetchArtwork(for: shown, policy: reason == .userRefresh ? .revalidate : .ifStale)
        // Counts only: never a title, a caption or a summary.
        yapLog(.sync, "vibes.sync", [
            "days": snapshot.days.count,
            "meetings": snapshot.meetings.count,
            "locked": snapshot.meetings.filter(\.isLocked).count,
            "persona": snapshot.persona != nil,
            "partial": snapshot.isPartial,
            "reason": reason.rawValue,
            "artworkCached": covers.cached,
            "artworkDownloaded": covers.downloaded,
            "artworkNotModified": covers.notModified,
            "artworkGone": covers.gone,
            "artworkFailed": covers.failed,
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])

        // A partial answer is asked for again once, a moment later. The follow-up never
        // schedules another, so a Mac that stays partial is not asked in a loop.
        partialVibesFollowUp?.cancel()
        if snapshot.isPartial, reason != .partialFollowUp {
            partialVibesFollowUp = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(Self.partialVibesDelay * 1000)))
                guard !Task.isCancelled else { return }
                await self?.fetchVibes(reason: .partialFollowUp)
            }
        }
    }

    // MARK: - Cover Art

    /// Privacy Lock was switched, or was on when Yap was opened. The covers it hides leave
    /// this iPhone at once, the widgets' copies with them. Switched off, the ones for the
    /// first screen are fetched again; the others are when they are looked at.
    func setPrivacyLocked(_ isLocked: Bool) {
        let wasLocked = isPrivacyLocked == true
        gateReader.tell(isLocked)
        if isLocked {
            lockCount += 1
            // What was listened to of the Mac's meetings, and whatever of them is on its way.
            meetingCache.wipe()
        }
        // What was said and selected goes with the lock. Once more as it goes off, should the
        // first time not have worked.
        if isLocked || wasLocked { _ = YapVoiceMagicStorage.clearAll(in: store) }
        sealArtwork(of: macVibes)
        guard wasLocked, !isLocked, let macVibes, state.isPaired else { return }
        Task { _ = await prefetchArtwork(for: macVibes, policy: .ifStale) }
    }

    /// What the app was told, or what is saved: a lock that could not be saved yet counts.
    private var hidesPrivateArtwork: Bool {
        isPrivacyLocked ?? store.loadPrivacyLockEnabled()
    }

    /// With Privacy Lock on, has the cache keep nothing but the covers these Vibes say are not
    /// made from Ambient moments, nor from the photos the lock keeps off a day. With no Vibes on
    /// file nothing says what a cover that is still here was made from, and all of them go.
    @discardableResult
    private func sealArtwork(of snapshot: YapVibesSnapshot?) -> Task<Void, Never> {
        guard hidesPrivateArtwork else { return artwork.seal(allowing: nil) }
        return artwork.seal(allowing: snapshot?.artworkAllowedUnderPrivacyLock(
            privateCoverArtworkIDs: store.privateCoverArtworkIDs(), privateCoverDays: store.privateCoverDays()
        ) ?? [])
    }

    /// Fetches one cover from the paired Mac, conditionally when `cachedEtag` is given.
    /// `.gone` when the Mac has no such cover any more, and `nil` when no address answered.
    /// Handed to `YapArtworkCache`, which decides when to ask.
    var artworkFetcher: YapArtworkCache.Fetcher {
        { [weak self] id, cachedEtag in
            await self?.fetchArtwork(id: id, cachedEtag: cachedEtag)
        }
    }

    private func fetchArtwork(id: String, cachedEtag: String?) async -> YapArtworkResponse? {
        guard state.isPaired, peerUpdateRequirement == nil, let token = primaryToken else { return nil }
        if let until = artworkUnreachableUntil, Date() < until { return nil }
        for candidate in state.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost())) {
            do {
                return try await client.artwork(candidate, token: token, id: id, cachedEtag: cachedEtag)
            } catch let error as YapPeerSyncError where Self.isConnectivity(error) {
                continue
            } catch {
                // The Mac answered, and not about the cover (`.gone` is what says that it has
                // none): what is cached stays.
                return nil
            }
        }
        artworkUnreachableUntil = Date().addingTimeInterval(Self.artworkUnreachablePause)
        return nil
    }

    /// The persona's cover and those of the newest days and meetings, a few at a time, so
    /// they are there when the Vibes tab opens and stay there away from the Mac.
    private func prefetchArtwork(
        for snapshot: YapVibesSnapshot,
        policy: YapArtworkCache.Policy
    ) async -> (cached: Int, downloaded: Int, notModified: Int, gone: Int, failed: Int) {
        let references = snapshot.artworkToPrefetch(perList: Self.artworkPrefetchPerList)
        guard !references.isEmpty else { return (0, 0, 0, 0, 0) }
        let cache = artwork
        let fetch = artworkFetcher
        let outcomes = await withTaskGroup(of: YapArtworkCache.Outcome.self) { group -> [YapArtworkCache.Outcome] in
            var results: [YapArtworkCache.Outcome] = []
            var waiting = references.makeIterator()
            for _ in 0..<Self.artworkPrefetchConcurrency {
                guard let reference = waiting.next() else { break }
                group.addTask { await cache.prefetch(reference, policy: policy, fetch: fetch) }
            }
            for await outcome in group {
                results.append(outcome)
                if let reference = waiting.next() {
                    group.addTask { await cache.prefetch(reference, policy: policy, fetch: fetch) }
                }
            }
            return results
        }
        func count(_ outcome: YapArtworkCache.Outcome) -> Int {
            outcomes.filter { $0 == outcome }.count
        }
        return (count(.cached), count(.downloaded), count(.notModified), count(.gone), count(.failed))
    }

    private func record(failure message: String) {
        var next = store.loadSyncState()
        next.lastErrorMessage = message
        commit(next)
        activity = .failed(message)
    }

    /// The Primary Sync Mac no longer accepts this iPhone, or its token is gone. It is
    /// forgotten; another paired Mac, if there is one, takes over as the primary.
    ///
    /// Its Vibes go with it. What Privacy Lock hides among the covers it made from private
    /// photos is kept: pairing with that Mac again brings the same covers back.
    private func markNeedsPairing(_ message: String) {
        leftOverSync?.cancel()
        var next = store.loadSyncState()
        next.reconcilePairedMacs()
        var settingsChanged = false
        if let primary = next.primaryMac {
            deleteToken(for: primary, in: next)
            computeProbes[primary.id] = nil
            compute.forget(primary.id)
            next.removePairedMac(id: primary.id)
            forgetMacVibes(keepingPrivateCovers: true)
            if let successor = next.primaryMac {
                settingsChanged = store.saveAwayHost(successor.awayEndpoint, in: &next)
            }
        } else {
            next.isPaired = false
        }
        next.lastErrorMessage = message
        commit(next)
        updateComputePreference { _ in }
        activity = .failed(message)
        if settingsChanged {
            onDataMerged?()
        }
    }

    // MARK: - Saving the Sync State

    /// Saves `next` with the record of every paired Mac brought up to date, the primary's
    /// "Away From This Wi-Fi" host included, and publishes it.
    private func commit(_ next: YapSyncState) {
        var next = next
        noteSavedAwayHost(in: &next)
        next.reconcilePairedMacs()
        store.saveSyncState(next)
        let previousMacs = Set(state.macs.map(\.id))
        state = next
        // Every way a Mac stops being paired or stops being the primary comes through
        // here: Unpair, the last Mac going, a Mac that no longer takes this iPhone's token,
        // another Mac made the primary.
        let pairedMacs = Set(next.macs.map(\.id))
        if !previousMacs.isSubset(of: pairedMacs) {
            // A Mac that is gone is owed nothing: its watermark goes, and so does the leave
            // an upload already on its way to it had to write one.
            telemetryStore.retainWatermarks(forMacIDs: pairedMacs)
            onUnpaired?(previousMacs.subtracting(pairedMacs))
            onYapperMacsUnpaired?(previousMacs.subtracting(pairedMacs))
        }
        if let upload = telemetryUpload,
           !pairedMacs.contains(upload.macID) || next.primaryMac?.id != upload.macID || primaryToken != upload.token {
            cancelTelemetryUpload()
        }
        let currentPrimary = PrimaryPairing(macID: next.primaryMac?.id, token: primaryToken)
        if currentPrimary != lastCommittedPrimary {
            lastCommittedPrimary = currentPrimary
            refreshTelemetrySyncStatus()
            forgetMacVersion()
        }
        retryAwayHost()
    }

    /// Writes the primary's "Away From This Wi-Fi" host, as Settings holds it, into its record.
    /// Settings that could not be saved hold an older one, or another Mac's: not that then.
    private func noteSavedAwayHost(in next: inout YapSyncState) {
        guard next.owesAwayHostToSettings != true else { return }
        let settings = store.loadSettings()
        let host = settings.macCompanionHost.trimmingCharacters(in: .whitespacesAndNewlines)
        next.setPrimaryAwayHost(host.isEmpty ? nil : YapSyncEndpoint(host: host, port: settings.macCompanionPort))
    }

    /// Settings could not be saved with the primary's "Away From This Wi-Fi" host. Tries again
    /// until they are; the host is in the sync state meanwhile.
    private func retryAwayHost() {
        guard awayHostRetry == nil, state.owesAwayHostToSettings == true else { return }
        yapLog(.sync, "away_host.save_retry")
        awayHostRetry = Task { @MainActor [weak self] in
            await YapSaveRetry.run { self?.saveOwedAwayHost() ?? true }
        }
    }

    /// Returns whether Settings are owed nothing any more.
    private func saveOwedAwayHost() -> Bool {
        var next = store.loadSyncState()
        let isOwed = next.owesAwayHostToSettings == true
        let settingsChanged = store.saveOwedAwayHost(in: &next)
        guard next.owesAwayHostToSettings != true else { return false }
        awayHostRetry = nil
        if isOwed { commit(next) }
        if settingsChanged {
            onDataMerged?()
        }
        return true
    }

    // MARK: - Tokens

    /// The Primary Sync Mac's bearer token.
    private var primaryToken: String? {
        state.primaryMac.flatMap { token(for: $0) }
    }

    private func token(for mac: YapPairedMac) -> String? {
        if let cached = tokenCache[mac.id] { return cached }
        let stored = Self.storedToken(for: mac, in: state, tokens: tokens)
        tokenCache[mac.id] = stored
        return stored
    }

    /// A Mac's own token, or for the one Mac of an older build, the token that build kept.
    private static func storedToken(
        for mac: YapPairedMac,
        in state: YapSyncState,
        tokens: YapSyncTokenStoring
    ) -> String? {
        state.storedToken(for: mac, in: tokens)
    }

    private func deleteToken(for mac: YapPairedMac, in state: YapSyncState) {
        tokens.deleteToken(for: mac.id)
        if mac.id == state.migratedMacID {
            tokens.deleteToken()
        }
        tokenCache[mac.id] = nil
    }
}

// MARK: - Paired Macs & Compute

extension YapSyncManager {
    /// Every paired Mac in compute priority, with its token, ready to be asked.
    var pairedMacs: [YapPairedMac] {
        YapComputeRouter.ordered(state.macs, priority: computePreference.macPriorityOrder).map { mac in
            var mac = mac
            mac.token = token(for: mac) ?? ""
            // The primary's away host is the one in Settings, whatever was last written down.
            if mac.isPrimarySync, let away = YapSyncEndpoint.parse(extraHost()) {
                mac.manualHost = away.name
                mac.manualPort = away.port
            }
            return mac
        }
    }

    /// Every paired Linux server, the same way. They are not among `pairedMacs`, which is what is
    /// synced with, pasted into and sent photos.
    var computeServers: [YapPairedMac] {
        YapComputeRouter.ordered(state.servers, priority: computePreference.macPriorityOrder).map { server in
            var server = server
            server.token = tokenCache[server.id] ?? tokens.loadToken(for: server.id) ?? ""
            return server
        }
    }

    var primaryMac: YapPairedMac? {
        state.primaryMac
    }

    /// The "Away From This Wi-Fi" host of one Mac as its field shows it.
    func awayHostText(for mac: YapPairedMac) -> String {
        YapExtraHostDraft.display(host: mac.manualHost ?? "", port: mac.manualPort ?? mac.port)
    }

    /// Saves one Mac's "Away From This Wi-Fi" host; `nil` clears it.
    func setAwayHost(_ endpoint: YapSyncEndpoint?, for macID: UUID) {
        var next = store.loadSyncState()
        next.reconcilePairedMacs()
        guard let mac = next.pairedMac(id: macID) else { return }
        var settingsChanged = false
        if mac.isPrimarySync {
            settingsChanged = store.saveAwayHost(endpoint, in: &next)
        } else {
            next.updatePairedMac(id: macID) { mac in
                mac.manualHost = endpoint?.name
                mac.manualPort = endpoint?.port
            }
        }
        commit(next)
        compute.forget(macID)
        if settingsChanged {
            onDataMerged?()
        }
    }

    // MARK: Where Yap Processes Voice

    /// Changes the compute preference and saves it. Macs that are no longer paired drop
    /// out of it on the way.
    func updateComputePreference(_ change: (inout YapComputePreference) -> Void) {
        var next = computePreference
        change(&next)
        next.prune(to: state.computeNodes)
        guard next != computePreference else { return }
        computePreference = next
        store.saveComputePreference(next)
        yapLog(.sync, "compute.preference", [
            "mode": next.mode.kind.rawValue,
            "macs": state.macs.count,
            "fallback": next.fallbackToDeviceIfUnavailable
        ])
    }

    /// Takes over a compute preference another process saved: the route button on the
    /// Compute & Sync widget switches between Automatic and This iPhone Only without
    /// opening Yap. Without this the next dictation would still go where the copy in
    /// memory said, and the next change made in Yap would write the widget's choice away.
    func adoptStoredComputePreference() {
        var stored = store.loadComputePreference()
        stored.prune(to: state.computeNodes)
        guard stored != computePreference else { return }
        computePreference = stored
        yapLog(.sync, "compute.preference", [
            "mode": stored.mode.kind.rawValue,
            "macs": state.macs.count,
            "fallback": stored.fallbackToDeviceIfUnavailable,
            "via": "store"
        ])
    }

    func setComputeMode(_ mode: YapComputeMode) {
        // Choosing a Mac by name is also saying it may be used.
        if case .specificMac(let id) = mode {
            setComputeEnabled(true, for: id)
        }
        updateComputePreference { $0.choose(mode) }
    }

    /// "Continue" or "Skip for Now" on the setup guide's "Pair your Mac" step: what its
    /// picker showed is saved as the user's choice. With no Mac paired that is This iPhone
    /// Only, so a Mac paired later is not used until they say so.
    func settleOnboardingCompute(selection: YapComputeMode.Kind) {
        var next = computePreference
        next.settleOnboarding(selection: selection, pairedMacs: state.computeNodes)
        if next != computePreference {
            computePreference = next
        }
        // Written even when it is what the default would have been: from here on the mode
        // is one the user was shown and left, not one nobody chose.
        store.saveComputePreference(next)
        yapLog(.sync, "compute.preference", [
            "mode": next.mode.kind.rawValue,
            "macs": state.macs.count,
            "fallback": next.fallbackToDeviceIfUnavailable,
            "via": "onboarding"
        ])
    }

    /// A Mac was paired while on This iPhone Only, and nothing has been decided about it.
    var offersMacCompute: Bool {
        computePreference.offersMacCompute(pairedMacs: state.computeNodes)
    }

    /// The note in Mac Sync was sent away: This iPhone Only it stays.
    func dismissMacComputeOffer() {
        updateComputePreference { $0.macComputeOfferPending = false }
    }

    /// "Use for Compute" for one Mac.
    func setComputeEnabled(_ enabled: Bool, for macID: UUID) {
        var next = store.loadSyncState()
        next.reconcilePairedMacs()
        if let server = next.computeServer(id: macID), server.computeEnabled != enabled {
            next.updateComputeServer(id: macID) { $0.computeEnabled = enabled }
            commit(next)
            return
        }
        guard let mac = next.pairedMac(id: macID), mac.computeEnabled != enabled else { return }
        next.updatePairedMac(id: macID) { $0.computeEnabled = enabled }
        commit(next)
    }

    /// The symbol a paired Mac goes by: in Mac Sync and Compute, on its card, on its Live
    /// Activity and in the Dynamic Island. Only one of `YapDeviceIconCatalog.all` is kept;
    /// `nil` hands the choice back to the Mac's name.
    ///
    /// Saved at once, to the shared container the widgets read. What follows from the
    /// change is the app's to do, which watches `state`: the widgets are drawn again and
    /// a Live Activity that is up for this Mac is updated in place.
    func setIcon(_ symbolName: String?, for macID: UUID) {
        var next = store.loadSyncState()
        next.reconcilePairedMacs()
        guard var mac = next.pairedMac(id: macID), mac.chooseIcon(symbolName) else { return }
        next.updatePairedMac(id: macID) { $0.chooseIcon(symbolName) }
        commit(next)
        yapLog(.sync, "mac.icon", ["chosen": mac.iconSymbolName != nil])
    }

    /// The order paired Macs are asked in, first to last.
    func setComputePriority(_ order: [UUID]) {
        updateComputePreference { $0.macPriorityOrder = order }
    }

    /// What Privacy Lock lets out right now, as it is saved and as this app was told.
    var computeGate: YapComputeLockGate { gateReader.gate }

    /// Everything that `gate` lets a piece of work go to.
    private func nodes(for work: YapComputeWork, _ gate: YapComputeLockGate) -> [YapPairedMac] {
        (pairedMacs + computeServers).filter { gate.allows($0, for: work) && $0.does(work) }
    }

    /// What the next dictation is offered to. Reads what is saved: see `shownComputeRoute`.
    var computeRoute: YapComputeRoute { route(for: .dictation) }

    /// The same for a screen, which is drawn many times a second while the user talks and so goes by
    /// the settings in memory. Nothing is ever sent by it.
    var shownComputeRoute: YapComputeRoute {
        YapComputeRouter.route(preference: computePreference, pairedMacs: nodes(for: .dictation, shownComputeGate))
    }

    var shownComputeGate: YapComputeLockGate { computeGateInMemory?() ?? computeGate }

    /// Where a piece of work goes. Under Privacy Lock only where the user allowed it, and a chosen
    /// Mac that is not allowed is no reason to refuse: this iPhone does it then. Nothing is ever named
    /// elsewhere under it.
    func route(for work: YapComputeWork) -> YapComputeRoute {
        YapComputeRouter.route(preference: computePreference, pairedMacs: nodes(for: work, computeGate))
    }

    /// "Auto · Mac Studio", "Mac Studio" or "This iPhone": where the next dictation is
    /// expected to be processed, going by the last check of each Mac.
    var computeBadge: String {
        // A Mac that was busy when it was last asked is still where the next dictation is
        // expected to go.
        let ready: Set<UUID>? = computeProbes.isEmpty
            ? nil
            : Set(computeProbes.values.filter(\.isUsable).map(\.macID))
        return YapComputeRouter.badge(preference: computePreference, pairedMacs: nodes(for: .dictation, shownComputeGate), reachable: ready)
    }

    // MARK: Checking the Macs

    /// Asks every paired Mac what it can do and how fast it answers, all at once.
    func checkCompute() async {
        let macs = pairedMacs + computeServers
        guard !macs.isEmpty else {
            computeProbes = [:]
            return
        }
        isCheckingCompute = true
        lastComputeCheckAt = Date()
        defer { isCheckingCompute = false }
        let compute = compute
        let results = await withTaskGroup(of: YapMacComputeProbeResult.self) { group -> [YapMacComputeProbeResult] in
            for mac in macs {
                group.addTask { await compute.probeCapabilities(for: mac) }
            }
            var all: [YapMacComputeProbeResult] = []
            for await result in group {
                all.append(result)
            }
            return all
        }
        note(results)
    }

    /// The same for one Mac: after pairing it, or editing its address.
    func checkCompute(macID: UUID) async {
        guard let mac = (pairedMacs + computeServers).first(where: { $0.id == macID }) else { return }
        note([await compute.probeCapabilities(for: mac)])
    }

    /// A check when the last one is more than a minute old. Called after a sync and when
    /// the Dictate tab comes up, so the badge there is about now.
    ///
    /// - Parameter maxAge: how old the last check may be. Thin-client streaming asks with
    ///   less than `YapComputeTiming.knownRouteLifetime`, so what it decides on is never
    ///   older than the policy trusts.
    func checkComputeIfStale(maxAge: TimeInterval = 60) {
        guard !state.computeNodes.isEmpty, computePreference.mode != .thisDeviceOnly, !isCheckingCompute else { return }
        if let last = lastComputeCheckAt, Date().timeIntervalSince(last) < maxAge { return }
        lastComputeCheckAt = Date()
        Task { @MainActor [weak self] in
            await self?.checkCompute()
        }
    }

    /// Keeps what the checks found: the result itself for the screen, and each Mac's
    /// models and the address that answered in its record, for when it is out of reach.
    private func note(_ results: [YapMacComputeProbeResult]) {
        guard !results.isEmpty else { return }
        var probes = computeProbes
        var next = store.loadSyncState()
        next.reconcilePairedMacs()
        let before = next
        for result in results where next.pairedMac(id: result.macID) != nil {
            probes[result.macID] = result
            next.updatePairedMac(id: result.macID) { mac in
                if let capabilities = result.capabilities {
                    mac.capabilities = capabilities
                }
                // The primary's own address is the sync's to keep.
                if !mac.isPrimarySync, let endpoint = result.endpoint {
                    mac.lastWorkingEndpoint = endpoint
                }
            }
        }
        for result in results where next.computeServer(id: result.macID) != nil {
            probes[result.macID] = result
            next.updateComputeServer(id: result.macID) { server in
                if let capabilities = result.capabilities {
                    server.capabilities = capabilities
                    if !capabilities.macName.isEmpty { server.macName = capabilities.macName }
                }
                if let endpoint = result.endpoint { server.lastWorkingEndpoint = endpoint }
            }
        }
        computeProbes = probes.filter { probe in next.computeNodes.contains { $0.id == probe.key } }
        if next != before {
            commit(next)
        }
    }

    // MARK: Thin-Client Streaming

    /// How long the last check of the Macs may be old before a stream is planned on it.
    /// Half of what the policy trusts, so a plan made now is still good when it is used.
    private static let thinClientCheckAge: TimeInterval = YapComputeTiming.knownRouteLifetime / 2

    /// What a dictation, Ambient Listening or a meeting does about a paired Mac right now: whether its
    /// audio is streamed there, and whether this iPhone's speech model may stay unloaded.
    /// From the two switches in Settings → Compute & Streaming and the last check of each
    /// Mac (`supportsStreaming` from `GET /v1/compute/capabilities`).
    ///
    /// Only ever a Mac: Ambient Listening and meetings are streamed by it too, and none of that
    /// goes to a server. Under Privacy Lock only a dictation is, and only where that is allowed.
    func thinClientPlan(for mode: YapComputeStreamMode) -> YapThinClientPlan {
        let gate = computeGate
        let macs = pairedMacs.filter { gate.allows($0, streaming: mode) }
        return YapThinClientPlan.make(
            preference: computePreference,
            pairedMacs: macs,
            readiness: YapThinClientPlan.readiness(probes: computeProbes, macs: macs)
        )
    }

    /// Whether the eager load of this iPhone's Core ML speech model is skipped: a paired
    /// Mac is in reach, ready and takes streams, and both switches are on. `false` is the
    /// behaviour from before all this.
    var skipsEagerLocalModelLoad: Bool {
        let plan = thinClientPlan(for: .dictation)
        guard let macID = plan.streamingMacID else { return false }
        return plan.skipsEagerLocalModelLoad && thinClientBackoff.allows(macID: macID)
    }

    /// Checks the Macs again when streaming is on and the last check is getting old.
    func refreshThinClientReadiness() {
        guard computePreference.allowsThinClientStreaming else { return }
        checkComputeIfStale(maxAge: Self.thinClientCheckAge)
    }

    /// The Mac Ambient Listening would be streamed to right now, by name; `nil` when none would be opened.
    var thinClientStreamTargetName: String? {
        guard let macID = thinClientPlan(for: .ambient).streamingMacID, thinClientBackoff.allows(macID: macID),
              let mac = pairedMacs.first(where: { $0.id == macID }), !mac.token.isEmpty else {
            return nil
        }
        return mac.macName
    }

    /// Opens a live stream to the Mac the plan names. `nil` leaves everything as it was
    /// before streaming existed: the finished recording is offered to a Mac, or read here.
    func openThinClientStream(mode: YapComputeStreamMode) -> YapThinClientStreamHandle? {
        let plan = thinClientPlan(for: mode)
        guard let macID = plan.streamingMacID, thinClientBackoff.allows(macID: macID),
              let mac = pairedMacs.first(where: { $0.id == macID }), !mac.token.isEmpty else {
            return nil
        }
        let api = remoteAPI, reader = gateReader
        let stream = YapThinClientStream(
            macID: macID,
            mode: mode,
            // What that Mac said it holds, when it was last asked. A minute from an older one.
            maxDictationSeconds: (computeProbes[macID]?.capabilities ?? mac.capabilities)?.streamDictationLimit
                ?? YapComputeTiming.oldestStreamLimit,
            transport: .remoteMac(mac, api: api, maySend: { reader.gate.allows(mac, streaming: mode) })
        )
        yapLog(.sync, "stream.open", ["mode": mode.rawValue, "skips_load": plan.skipsEagerLocalModelLoad])
        return YapThinClientStreamHandle(
            stream: stream,
            macID: macID,
            macName: mac.macName,
            skipsEagerLocalModelLoad: plan.skipsEagerLocalModelLoad,
            fallsBackToDevice: plan.decision.fallsBackToDevice,
            transport: { api.lastTransport(for: mac) }
        )
    }

    /// A stream to `macID` is over. A Mac that let go of it (busy with its owner's own
    /// dictation, out of reach, too slow) is not offered the next one straight away, and
    /// the Compute screen says what it said.
    func thinClientStreamEnded(macID: UUID, failure: YapComputeFailure?) {
        guard let failure else {
            thinClientBackoff.noteSuccess(macID: macID)
            return
        }
        // Not the Mac's doing: it is there for the next one, once it may be asked again.
        guard failure != .privacyLocked else { return }
        thinClientBackoff.noteFailure(failure, macID: macID)
        // Why, and never where or what was said.
        yapLog(.sync, "stream.fallback", ["why": failure.logValue])
        guard var probe = computeProbes[macID] else { return }
        probe.failure = failure
        probe.checkedAt = Date()
        if failure == .unreachable {
            probe.endpoint = nil
            probe.transport = nil
            probe.latencyMs = nil
        }
        computeProbes[macID] = probe
    }

    // MARK: Reach

    /// Asks a paired Mac for the text selected on it, and leaves it where Yap Keyboard can read it,
    /// for two minutes. Only for somebody who has just asked for it: nothing calls this by itself.
    ///
    /// Whatever comes of it, what an earlier one left is gone. Under Privacy Lock no Mac is asked,
    /// and an answer that arrives after the lock came on is not kept, also when it is off again.
    ///
    /// - Parameter macID: the Primary Sync Mac when it is not given.
    func fetchSelection(from macID: UUID? = nil) async throws -> YapReachSelectionOutcome {
        selectionRequests += 1
        let asked = selectionRequests, locks = lockCount, store = store
        let kept = YapVoiceMagicStore<YapReachSelectionPayload>(store: store)
        // One that cannot be cleared is not to pass for the new one either.
        guard kept.clear() else { throw YapComputeFailure.unavailable }
        let isLocked: @Sendable () -> Bool = { store.loadPrivacyLockEnabled() || store.isPrivacyLockOnOrUnknown }
        guard isPrivacyLocked != true, !isLocked() else { return .privacyLocked }
        guard let mac = pairedMacs.first(where: { macID == nil ? $0.isPrimarySync : $0.id == macID }) else {
            throw YapComputeFailure.unreachable
        }
        // One of the two is too old to talk to the other.
        guard !mac.isPrimarySync || peerUpdateRequirement == nil else { throw YapComputeFailure.unsupported }
        let outcome = try await remoteAPI.fetchSelection(on: mac, isPrivacyLocked: isLocked)
        guard lockCount == locks, isPrivacyLocked != true, !isLocked() else {
            yapLog(.sync, "reach", ["answer": YapReachSelectionOutcome.privacyLocked.logValue])
            return .privacyLocked
        }
        yapLog(.sync, "reach", ["answer": outcome.logValue])
        guard case .selection(let payload) = outcome else { return outcome }
        // Another question was asked meanwhile, or that Mac is no longer paired.
        guard asked == selectionRequests, state.pairedMac(id: mac.id) != nil else { throw CancellationError() }
        guard kept.save(payload, isPrivacyLocked: isLocked()) else { throw YapComputeFailure.badResponse }
        return outcome
    }

    // MARK: Offloading a Dictation

    /// What `YapSpeechService` is given: whether a Mac may take the next dictation, a
    /// head start on finding it, the offload itself, and the live stream.
    var computeHook: YapPairedMacComputeHook {
        YapPairedMacComputeHook(
            isWanted: { [weak self] in self?.computeRoute.usesMac ?? false },
            prewarm: { [weak self] in
                self?.prewarmCompute()
                self?.refreshThinClientReadiness()
            },
            refreshRoutes: { [weak self] in self?.prewarmCompute(isRefresh: true) },
            run: { [weak self] samples, deadline in
                await self?.offloadDictation(samples16k: samples, deadline: deadline) ?? .runOnDevice
            },
            fallsBackToDevice: { [weak self] in self?.computeRoute.fallsBackToDevice ?? true },
            openStream: { [weak self] mode in self?.openThinClientStream(mode: mode) },
            streamTargetName: { [weak self] in self?.thinClientStreamTargetName },
            streamEnded: { [weak self] macID, failure in
                self?.thinClientStreamEnded(macID: macID, failure: failure)
            },
            refreshReadiness: { [weak self] in self?.refreshThinClientReadiness() }
        )
    }

    /// Finds the Macs a dictation would go to while the user is still talking.
    func prewarmCompute(isRefresh: Bool = false) {
        let route = computeRoute
        guard route.usesMac else { return }
        compute.prewarm(route.macs, isRefresh: isRefresh)
    }

    /// Offers a finished dictation's audio to the paired Macs, in priority order.
    /// `.runOnDevice` means this iPhone does the work, which is never an error.
    ///
    /// - Parameter deadline: how long all of the Macs get between them. This returns by
    ///   then whatever they are doing, so there is always time left to do it here.
    func offloadDictation(
        samples16k: [Float],
        deadline: TimeInterval = YapComputeTiming.foregroundDeadline
    ) async -> YapComputeOffloadOutcome {
        let macs = nodes(for: .dictation, computeGate), reader = gateReader
        isOffloadingDictation = true
        let report = await compute.offload(
            samples16k: samples16k,
            settings: store.loadSettings(),
            preference: computePreference,
            pairedMacs: macs,
            deadline: deadline,
            gate: { reader.gate }
        )
        isOffloadingDictation = false
        // Called off from this side: nothing was learned about any Mac.
        guard !Task.isCancelled else { return report.outcome }
        // The screen's idea of each Mac follows what just happened.
        var probes = computeProbes
        let now = Date()
        if case .processed(let result) = report.outcome {
            var probe = probes[result.macID] ?? YapMacComputeProbeResult(macID: result.macID, macName: result.macName)
            probe.endpoint = report.reachedEndpoints[result.macID] ?? probe.endpoint
            probe.transport = result.transport
            probe.failure = nil
            probe.checkedAt = now
            if probe.capabilities == nil {
                probe.capabilities = macs.first { $0.id == result.macID }?.capabilities
            }
            // It has just finished this dictation: whatever it was busy with is over.
            probe.capabilities?.busy = false
            probes[result.macID] = probe
        }
        for attempt in report.attempts where attempt.failure != .privacyLocked {
            let name = macs.first { $0.id == attempt.macID }?.macName ?? "Mac"
            var probe = probes[attempt.macID] ?? YapMacComputeProbeResult(macID: attempt.macID, macName: name)
            probe.failure = attempt.failure
            probe.checkedAt = now
            if attempt.failure == .unreachable {
                probe.endpoint = nil
                probe.transport = nil
                probe.latencyMs = nil
            }
            probes[attempt.macID] = probe
        }
        if probes != computeProbes {
            computeProbes = probes
        }
        return report.outcome
    }
}
