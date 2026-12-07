import AppKit
import Foundation
import Network
import SwiftUI

// MARK: - UI State

/// "Your Voice ID" recording state, shown on the Speaker Profiles card.
enum SelfVoiceEnrollmentState: Equatable {
    case idle
    case recording(startedAt: Date)
    case processing
    case succeeded(sampleCount: Int)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .recording, .processing: return true
        default: return false
        }
    }
}

/// A nearby Mac asking this Mac to connect, shown in the non-activating approval panel.
struct CollabPairingRequest: Identifiable, Equatable {
    enum Stage: Equatable {
        /// Show this code; the other Mac's user types it.
        case showCode(String)
        /// Code matched (or the Mac is trusted): Allow or Deny.
        case approve
    }

    var id: String
    var peerName: String
    var fingerprint: String
    var intent: CollabIntent
    var isTrusted: Bool
    var stage: Stage
}

struct VoiceprintSyncReview: Equatable {
    var peerName: String
    var peerTrusted: Bool
    /// The other Mac's profiles, classified against this Mac's.
    var incoming: [VoiceprintSyncDiffItem]
    /// This Mac's profiles that could be sent.
    var outgoing: [VoiceprintSyncCard]
    var selfProfileId: String?
}

/// The "Sync with Nearby Mac" sheet, from picking a Mac to the result.
enum VoiceprintSyncPhase: Equatable {
    case idle
    case connecting
    case enterCode(CollabCodePrompt)
    case waitingForApproval(peerName: String)
    case review(VoiceprintSyncReview)
    case applying
    case done(String)
    case failed(String)
}

// MARK: - Service

/// Owns everything "Nearby" for the app: identity, Trusted Macs, Bonjour discovery, the host-side
/// approval prompt, and the joiner-side Voice ID sync flow. Used from the main thread; network work
/// runs in tasks and on the discovery queue, so nothing here sits on the dictation path.
final class CollabService: @unchecked Sendable {
    static let maxConcurrentInbound = 4
    static let approvalTimeout: TimeInterval = 60

    private weak var store: AppStore?
    private let directory: URL
    private let discovery = CollabDiscovery()
    private let limiter = PinAttemptLimiter()
    private let approvalPanel = CollabApprovalPanel()
    private let stateLock = NSLock()
    private var identity: CollabIdentity?
    private var trustedPeers: TrustedPeerStore?
    private var loading = false

    private var config = Config()
    private var discoveryAllowed = false
    private var discoveryRunning = false
    private var peerToPeerDemands: Set<String> = []

    // Host side (main thread)
    private var inboundCount = 0
    private var hostChannels: [String: CollabSecureChannel] = [:]
    private var pendingApproval: (id: String, continuation: CheckedContinuation<CollabApproval, Never>)?

    // Joiner side (main thread)
    private var syncTask: Task<Void, Never>?
    private var syncChannel: CollabSecureChannel?
    private var codeContinuation: CheckedContinuation<String?, Never>?
    private var applyContinuation: CheckedContinuation<(pull: [VoiceprintSyncCard], push: [VoiceprintSyncCard])?, Never>?

    init(directory: URL = CollabStorage.defaultDirectory) {
        self.directory = directory
        discovery.onSnapshot = { [weak self] snapshot in
            guard let store = self?.store, store.nearbySnapshot != snapshot else { return }
            store.nearbySnapshot = snapshot
        }
        discovery.onIncomingConnection = { [weak self] connection in
            DispatchQueue.main.async { self?.acceptInbound(connection) }
        }
    }

    func attach(store: AppStore) {
        self.store = store
        // Reading the Trusted Macs list never creates files, so it is fine even with Nearby off.
        let directory = directory
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let trusted = TrustedPeerStore(directory: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.trustedPeers == nil { self.trustedPeers = trusted }
                self.publishTrustedPeers()
            }
        }
    }

    // MARK: Configuration

    /// `discoveryAllowed` is false until the walkthrough has explained Nearby, so the macOS Local
    /// Network prompt never appears out of context.
    func apply(config: Config, discoveryAllowed: Bool) {
        self.config = config
        self.discoveryAllowed = discoveryAllowed
        reconcileDiscovery()
    }

    /// AWDL hygiene: peer-to-peer Wi-Fi only while something that needs it is on screen.
    func setPeerToPeerDemand(_ reason: String, active: Bool) {
        let before = peerToPeerDemands
        if active { peerToPeerDemands.insert(reason) } else { peerToPeerDemands.remove(reason) }
        guard before != peerToPeerDemands, discoveryRunning else { return }
        discovery.update(discoverySettings)
    }

    private var discoverySettings: CollabDiscovery.Settings {
        CollabDiscovery.Settings(
            visible: config.collabVisible,
            peerToPeer: !peerToPeerDemands.isEmpty,
            status: syncTask != nil ? .sync : .idle)
    }

    private func reconcileDiscovery() {
        let wanted = config.collabEnabled && discoveryAllowed
        if wanted {
            ensureLoaded { [weak self] in
                guard let self, self.config.collabEnabled, self.discoveryAllowed else { return }
                if self.discoveryRunning {
                    self.discovery.update(self.discoverySettings)
                } else {
                    self.discoveryRunning = true
                    self.discovery.start(self.discoverySettings)
                    Log.info("collab: nearby discovery on")
                }
            }
        } else if discoveryRunning {
            discoveryRunning = false
            discovery.stop()
            cancelVoiceprintSync()
            for channel in hostChannels.values { Task { await channel.close() } }
            hostChannels.removeAll()
            resolveApproval(id: pendingApproval?.id, with: .deny)
            store?.nearbySnapshot = .empty
            Log.info("collab: nearby discovery off")
        }
    }

    /// Loads (or on first use creates) this Mac's identity off the main thread.
    private func ensureLoaded(_ then: @escaping () -> Void) {
        if identity != nil && trustedPeers != nil {
            then()
            return
        }
        guard !loading else { return }
        loading = true
        let directory = directory
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let identity: CollabIdentity?
            do {
                identity = try CollabIdentity.loadOrCreate(directory: directory)
            } catch {
                Log.info("collab: could not create identity (\(error.localizedDescription))")
                identity = nil
            }
            let trusted = TrustedPeerStore(directory: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                self.identity = identity
                if self.trustedPeers == nil { self.trustedPeers = trusted }
                self.publishTrustedPeers()
                if identity != nil { then() }
            }
        }
    }

    private func publishTrustedPeers() {
        let peers = trustedPeers?.all ?? []
        if store?.trustedPeers != peers { store?.trustedPeers = peers }
    }

    func removeTrustedPeer(deviceId: String) {
        trustedPeers?.remove(deviceId: deviceId)
        publishTrustedPeers()
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    // MARK: Host side

    private func acceptInbound(_ connection: NWConnection) {
        guard discoveryRunning, let identity, let trustedPeers, inboundCount < Self.maxConcurrentInbound else {
            connection.cancel()
            return
        }
        inboundCount += 1
        let requestId = UUID().uuidString
        let transport = NWCollabConnection(connection: connection)
        let displayName = config.resolvedCollabDisplayName
        let autoAccept = config.collabAutoAcceptTrusted
        let limiter = limiter
        let appVersion = appVersion
        Task { [self] in
            defer { DispatchQueue.main.async { self.inboundFinished(requestId) } }
            do {
                try await transport.start()
                let channel = try await CollabSecureChannel.establish(
                    role: .responder, transport: transport, staticKey: identity.staticKey)
                await MainActor.run { self.hostChannels[requestId] = channel }
                let peer = try await channel.exchangeHello(
                    identity: identity, displayName: displayName, intent: .voiceprintSync, appVersion: appVersion)
                guard peer.intent == .voiceprintSync else {
                    try? await channel.send(.bye(reason: "This Mac’s Yap can’t join rooms yet. Update both Macs."))
                    await channel.close()
                    return
                }
                let outcome = try await CollabPairing.host(
                    channel: channel, peer: peer, trustedPeers: trustedPeers, limiter: limiter,
                    autoAcceptTrusted: autoAccept,
                    showCode: { code in
                        await MainActor.run {
                            self.presentRequest(CollabPairingRequest(
                                id: requestId, peerName: peer.displayName, fingerprint: peer.fingerprint,
                                intent: peer.intent, isTrusted: false, stage: .showCode(code)))
                        }
                    },
                    approve: { isTrusted in
                        await self.requestApproval(id: requestId, peer: peer, isTrusted: isTrusted)
                    })
                await MainActor.run {
                    self.dismissRequest(id: requestId)
                    self.publishTrustedPeers()
                }
                Log.info("collab: \(outcome.trusted ? "trusted" : "approved") Mac connected for Voice ID sync")
                try await VoiceprintSyncEngine.serve(channel: channel, peerName: peer.displayName) { result in
                    await MainActor.run {
                        self.store?.reloadMeetings()
                        if !(result.added.isEmpty && result.samplesAdded.isEmpty) {
                            self.store?.voiceprintSyncNotice = "Received Voice IDs from \(peer.displayName): \(result.summary)"
                        }
                    }
                }
            } catch {
                if case CollabError.pinLockedOut = error {
                    Log.info("collab: pairing locked out after repeated wrong codes")
                } else {
                    Log.info("collab: inbound session ended (\(error.localizedDescription))")
                }
                transport.close()
            }
        }
    }

    private func inboundFinished(_ id: String) {
        inboundCount = max(0, inboundCount - 1)
        hostChannels[id] = nil
        dismissRequest(id: id)
        if pendingApproval?.id == id { resolveApproval(id: id, with: .deny) }
    }

    private func presentRequest(_ request: CollabPairingRequest) {
        guard let store else { return }
        // One prompt at a time; a second Mac waits its turn (and times out if the first lingers).
        if let current = store.pairingRequest, current.id != request.id { return }
        store.pairingRequest = request
        approvalPanel.show(store: store)
    }

    private func dismissRequest(id: String) {
        guard store?.pairingRequest?.id == id else { return }
        store?.pairingRequest = nil
        approvalPanel.hide()
    }

    private func requestApproval(id: String, peer: CollabPeerInfo, isTrusted: Bool) async -> CollabApproval {
        await withCheckedContinuation { (continuation: CheckedContinuation<CollabApproval, Never>) in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingApproval == nil else {
                    continuation.resume(returning: .deny)
                    return
                }
                if let current = self.store?.pairingRequest, current.id != id {
                    continuation.resume(returning: .deny)
                    return
                }
                self.pendingApproval = (id, continuation)
                self.presentRequest(CollabPairingRequest(
                    id: id, peerName: peer.displayName, fingerprint: peer.fingerprint,
                    intent: peer.intent, isTrusted: isTrusted, stage: .approve))
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.approvalTimeout) { [weak self] in
                    self?.resolveApproval(id: id, with: .deny)
                }
            }
        }
    }

    private func resolveApproval(id: String?, with approval: CollabApproval) {
        guard let id, let pending = pendingApproval, pending.id == id else { return }
        pendingApproval = nil
        dismissRequest(id: id)
        pending.continuation.resume(returning: approval)
    }

    /// From the approval panel: Allow / Deny (with the "Trust this Mac" checkbox), or Cancel while
    /// the code is still showing.
    func respondToPairingRequest(id: String, allow: Bool, trust: Bool) {
        if pendingApproval?.id == id {
            resolveApproval(id: id, with: allow ? .allow(trust: trust) : .deny)
        } else if !allow, let channel = hostChannels[id] {
            dismissRequest(id: id)
            Task { await channel.close() }
        }
    }

    // MARK: Joiner side

    func startVoiceprintSync(peerId: String) {
        cancelVoiceprintSync()
        guard let store else { return }
        guard discoveryRunning, let identity, let trustedPeers else {
            store.voiceprintSyncPhase = .failed("Turn on Nearby in Settings ▸ Meetings first.")
            return
        }
        guard let endpoint = discovery.endpoint(for: peerId) else {
            store.voiceprintSyncPhase = .failed("That Mac is no longer nearby.")
            return
        }
        store.voiceprintSyncPhase = .connecting
        let connection = NWConnection(to: endpoint, using: NWCollabConnection.parameters(peerToPeer: true))
        let transport = NWCollabConnection(connection: connection)
        let displayName = config.resolvedCollabDisplayName
        let appVersion = appVersion
        syncTask = Task { [self] in
            do {
                try await transport.start()
                let channel = try await CollabSecureChannel.establish(
                    role: .initiator, transport: transport, staticKey: identity.staticKey)
                await MainActor.run { self.syncChannel = channel }
                let peer = try await channel.exchangeHello(
                    identity: identity, displayName: displayName, intent: .voiceprintSync, appVersion: appVersion)
                let outcome = try await CollabPairing.join(
                    channel: channel, peer: peer, trustedPeers: trustedPeers,
                    enterCode: { prompt in await self.askForCode(prompt) },
                    awaitingApproval: {
                        await MainActor.run { self.setSyncPhase(.waitingForApproval(peerName: peer.displayName)) }
                    })
                await MainActor.run { self.publishTrustedPeers() }

                let remote = try await VoiceprintSyncEngine.fetchRemoteCards(channel: channel)
                let local = SpeakerVoiceprintStore.load()
                let review = VoiceprintSyncReview(
                    peerName: peer.displayName,
                    peerTrusted: outcome.trusted,
                    incoming: VoiceprintSyncEngine.diff(remote: remote, local: local),
                    outgoing: VoiceprintSyncEngine.cards(from: local),
                    selfProfileId: SpeakerVoiceprintStore.selfEntry(in: local)?.id)
                guard let selection = await self.awaitSelection(review) else {
                    await VoiceprintSyncEngine.finish(channel: channel)
                    return
                }
                await MainActor.run { self.setSyncPhase(.applying) }
                let received = VoiceprintSyncEngine.apply(selection.pull, from: peer.displayName)
                let sent = selection.push.isEmpty
                    ? VoiceprintSyncApplyResult()
                    : try await VoiceprintSyncEngine.push(selection.push, channel: channel)
                await VoiceprintSyncEngine.finish(channel: channel)
                let summary = "Received: \(received.summary.lowercasedFirst) · Sent: \(sent.summary.lowercasedFirst)"
                await MainActor.run {
                    self.store?.reloadMeetings()
                    self.setSyncPhase(.done(summary))
                }
            } catch {
                transport.close()
                let message: String?
                if case CollabError.cancelled = error {
                    message = nil
                } else {
                    message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                await MainActor.run {
                    if let message { self.setSyncPhase(.failed(message)) }
                }
            }
            await MainActor.run {
                self.syncChannel = nil
                self.syncTask = nil
                self.reconcileStatus()
            }
        }
        reconcileStatus()
    }

    private func reconcileStatus() {
        if discoveryRunning { discovery.update(discoverySettings) }
    }

    private func setSyncPhase(_ phase: VoiceprintSyncPhase) {
        guard syncTask != nil || phase == .idle else { return }
        if store?.voiceprintSyncPhase != phase { store?.voiceprintSyncPhase = phase }
    }

    private func askForCode(_ prompt: CollabCodePrompt) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.syncTask != nil else {
                    continuation.resume(returning: nil)
                    return
                }
                self.codeContinuation?.resume(returning: nil)
                self.codeContinuation = continuation
                self.setSyncPhase(.enterCode(prompt))
            }
        }
    }

    func submitCode(_ code: String) {
        guard let continuation = codeContinuation else { return }
        codeContinuation = nil
        setSyncPhase(.connecting)
        continuation.resume(returning: code)
    }

    private func awaitSelection(_ review: VoiceprintSyncReview) async -> (pull: [VoiceprintSyncCard], push: [VoiceprintSyncCard])? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.syncTask != nil else {
                    continuation.resume(returning: nil)
                    return
                }
                self.applyContinuation?.resume(returning: nil)
                self.applyContinuation = continuation
                self.setSyncPhase(.review(review))
            }
        }
    }

    /// From the review checklist: which incoming profiles to keep and which of ours to send.
    func applyVoiceprintSync(pullIds: Set<String>, pushIds: Set<String>) {
        guard let continuation = applyContinuation,
              case .review(let review) = store?.voiceprintSyncPhase
        else { return }
        applyContinuation = nil
        let pull = review.incoming.filter { $0.isSelectable && pullIds.contains($0.id) }.map(\.card)
        let push = review.outgoing.filter { pushIds.contains($0.id) }
        continuation.resume(returning: (pull, push))
    }

    func cancelVoiceprintSync() {
        codeContinuation?.resume(returning: nil)
        codeContinuation = nil
        applyContinuation?.resume(returning: nil)
        applyContinuation = nil
        if let channel = syncChannel {
            Task { await channel.close() }
        }
        syncTask?.cancel()
        syncTask = nil
        syncChannel = nil
        if store?.voiceprintSyncPhase != .idle { store?.voiceprintSyncPhase = .idle }
        reconcileStatus()
    }

    func shutdown() {
        cancelVoiceprintSync()
        discovery.stop()
        discoveryRunning = false
    }
}

private extension String {
    var lowercasedFirst: String {
        guard let first else { return self }
        return first.lowercased() + dropFirst()
    }
}

// MARK: - Approval Panel

/// A small floating, non-activating panel for "<Mac> wants to connect": it never steals focus from
/// whatever you are typing in, and it works while Yap's window is closed.
final class CollabApprovalPanel {
    private var panel: NSPanel?

    func show(store: AppStore) {
        let panel = panel ?? makePanel(store: store)
        self.panel = panel
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: visible.maxX - panel.frame.width - 14, y: visible.maxY - panel.frame.height - 10))
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel(store: AppStore) -> NSPanel {
        let panel = CollabPromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: 332, height: 176),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = CollabFirstClickHostingView(rootView: CollabPairingPromptView(store: store))
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }
}

private final class CollabPromptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class CollabFirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
