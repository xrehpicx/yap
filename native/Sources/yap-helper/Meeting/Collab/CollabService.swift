import AppKit
import AVFoundation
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

/// A nearby Mac asking this Mac to connect, shown in the non-activating approval panel. Several
/// can wait at once; each carries its own room-check state.
struct CollabPairingRequest: Identifiable, Equatable {
    var id: String
    var peerName: String
    var fingerprint: String
    var intent: CollabIntent
    var isTrusted: Bool
    var verification: CollabRoomVerification
    /// This Mac's mic is live, so it can hear the joining Mac's chime or words.
    var hostListening: Bool
    /// "Sounds like Mayank" (informational only).
    var voiceHint: String?
    var pinAttemptsRemaining: Int
    var lastPinWrong: Bool
    var lockedOut: Bool
    var pinNotice: String?

    init(_ pending: CollabPendingPairing, pinNotice: String? = nil) {
        id = pending.id
        peerName = pending.peerName
        fingerprint = pending.fingerprint
        intent = pending.intent
        isTrusted = pending.isTrusted
        verification = pending.verification
        hostListening = pending.hostListening
        voiceHint = pending.voiceHint
        pinAttemptsRemaining = pending.pinAttemptsRemaining
        lastPinWrong = pending.lastPinWrong
        lockedOut = pending.lockedOut
        self.pinNotice = pinNotice
    }

    /// True when the host may click Allow under the "Require same room to join" setting.
    func canAllow(requireSameRoom: Bool) -> Bool {
        !lockedOut && (isTrusted || verification.isVerified || !requireSameRoom)
    }
}

/// What the joining Mac shows while the host checks it is in the same room.
struct CollabGuestRoomCheck: Equatable {
    enum Stage: Equatable {
        /// Playing the Yap Chime.
        case chiming
        /// The chime wasn't heard: say the two words out loud.
        case sayWords
        /// The host's mic is off: read the code to them.
        case readCode
    }

    var peerName: String
    var evenWord: String
    var oddWord: String
    var pin: String
    var stage: Stage
    var verification: CollabRoomVerification

    var words: String { "\(evenWord) · \(oddWord)" }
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

/// Joining a nearby Yapper's room from the Meetings banner (the room check happens inline).
enum RoomJoinPhase: Equatable {
    case idle
    case connecting(peerId: String)
    case roomCheck(peerId: String, CollabGuestRoomCheck)
    case waitingForApproval(peerId: String, peerName: String)
    case failed(String)

    var peerId: String? {
        switch self {
        case .connecting(let p), .roomCheck(let p, _), .waitingForApproval(let p, _): return p
        default: return nil
        }
    }
}

/// A nearby Yapper that is recording (solo) or hosting a room, for the Meetings banner.
struct NearbyRoomAnnouncement: Identifiable, Equatable, Sendable {
    /// The peer's rotating Bonjour token.
    var id: String
    /// Known only for Trusted Macs and earlier room-mates (recognized by their tag).
    var hostName: String?
    var isTrusted: Bool
    var isHostingRoom: Bool
}

/// The "Sync with Nearby Mac" sheet, from picking a Mac to the result.
enum VoiceprintSyncPhase: Equatable {
    case idle
    case connecting
    case roomCheck(CollabGuestRoomCheck)
    case waitingForApproval(peerName: String)
    case review(VoiceprintSyncReview)
    case applying
    case done(String)
    case failed(String)
}

/// What other Macs may learn of this one, and ask of it, over a connection. It goes by what the user
/// chose for their Yapper ID, as the beacon does (`CollabDiscovery.Settings.limited`).
struct CollabExposure: Equatable, Sendable {
    /// Nil without a Yapper ID: nothing was chosen, and everything is as it was before there was one.
    var allowed: YapperBroadcast?
    /// Joined on purpose. Its members dial this Mac, and know who it is.
    var isInLiveRoom = false

    /// A ghost, or locked.
    private var hides: Bool { allowed == .listeningOnly || allowed == .nothing }
    /// Whoever connects meets passing keys (`CollabService.passingIdentity`). Those of this Mac would say
    /// who it is before the other side has said what it wants.
    var isAnonymous: Bool { hides && !isInLiveRoom }
    /// Whether this Mac connects to others without having been told to.
    var dialsInBackground: Bool { !isAnonymous }

    func serves(_ intent: CollabIntent) -> Bool {
        switch intent {
        // Whoever is listened to can always say that they do not want to be.
        case .ambientPrivacy: return true
        case .joinRoom, .catchUp: return !isAnonymous
        case .voiceprintSync: return !hides
        }
    }

    /// The name for a hello. Empty, which is shown as "Nearby Mac", for whoever may not have it.
    func name(_ name: String, toKnown isKnown: Bool) -> String {
        switch allowed {
        case nil, .everyone?: return name
        default: return isKnown && !isAnonymous ? name : ""
        }
    }
}

// MARK: - Service

/// Owns everything "Nearby" for the app: identity, Trusted Macs, Bonjour discovery, the host-side
/// approval prompt, and the joiner-side Voice ID sync flow. Used from the main thread; network work
/// runs in tasks and on the discovery queue, so nothing here sits on the dictation path.
final class CollabService: @unchecked Sendable {
    static let maxConcurrentInbound = 4
    static let approvalTimeout: TimeInterval = 120
    /// The joining Mac falls back to spoken words when the chime wasn't heard by then.
    static let chimeFallbackDelay: TimeInterval = 2.2
    static let chimeScanInterval: TimeInterval = 0.45

    private weak var store: AppStore?
    private let directory: URL
    private let discovery = CollabDiscovery()
    private let limiter = PinAttemptLimiter()
    private lazy var pairings = CollabPendingPairings(limiter: limiter) { [weak self] _ in
        // Changes arrive from any thread; the main thread always republishes the latest list.
        DispatchQueue.main.async { self?.pairingsChanged() }
    }
    private let listener = CollabRoomAudioListener()
    private let scanQueue = DispatchQueue(label: "yap.collab.room-check", qos: .utility)
    private var scanTimer: DispatchSourceTimer?
    private var pinNotices: [String: String] = [:]
    private let chimePlayer = CollabChimePlayer()
    private let voiceHintEmbedder = MeetingWeSpeakerEmbeddingProvider()
    private let approvalPanel = CollabApprovalPanel()
    private let stateLock = NSLock()
    var identity: CollabIdentity?
    private(set) var trustedPeers: TrustedPeerStore?
    private var alwaysMuteStore: AmbientAlwaysMuteStore?
    private var loading = false

    private var config = Config()
    private var discoveryAllowed = false
    private var discoveryRunning = false
    private var peerToPeerDemands: Set<String> = []
    private var rawNearbySnapshot = NearbySnapshot.empty

    // Nearby Ambient presence & self-mute state
    private let ambientPrivacyRateLimiter = AmbientPrivacyRateLimiter()
    private var ambientListening = false
    private var ambientSessionToken: String? = nil
    /// Those this listening stretch had before the one it has now. Mutes are kept by them.
    private var earlierAmbientSessionTokens: [String] = []
    /// Who this Mac is while it hides: made anew each time it does, and never saved. With one for each
    /// connection, somebody who muted themselves could not tell that it is still the same Mac.
    private(set) var passingIdentity = CollabIdentity.generate()
    private var wasAnonymous = false
    /// Listener-side inbound `.ambientPrivacy` callbacks (wired by `AppDelegate` to `AmbientRecordingController`).
    var onInboundAmbientMuteRequest: ((_ request: AmbientMuteRequest, _ sessionToken: String?) async -> AmbientMuteAck)?
    var onInboundAmbientVadSpan: ((_ span: AmbientVadSpan, _ clockOffsetSeconds: Double) -> Void)?
    var onAmbientListeningSessionEnded: ((_ previousToken: String?) -> Void)?
    /// Peer-side callbacks for UI / menu bar badge / first-sighting toast.
    var onNearbyAmbientListenersChanged: (([NearbyAmbientListener]) -> Void)?
    var onAmbientMuteAck: ((_ peerId: String, _ listenerName: String, _ scope: AmbientMuteScope, _ erasedSegmentsCount: Int?) -> Void)?

    struct PeerAmbientMuteState {
        var firstSeenAt: Date?
        var isMuted = false
        var pendingRequest: UUID?
        var lastError: String?
        var isTalkMuteActive = false
        var scope: AmbientMuteScope?
        var expiresAt: Date?
        var sessionToken: String?
        var listenerDeviceId: String?
        var eraseAckAt: Date?
        var lastErasedSegmentsCount: Int?
        var listenerKey: Data?
        var advertisedTag: String?
        var retryAt: Date?

        // Reserve before publishing. Starting a request republishes all listeners,
        // including the remaining targets in a multi-Mac batch.
        mutating func reserveAlwaysMute(saved: Bool, now: Date) -> Bool {
            guard pendingRequest == nil, !isMuted else { return false }
            if let retryAt {
                guard now >= retryAt else { return false }
                self.retryAt = nil
            } else {
                guard saved, scope == nil else { return false }
            }
            scope = .always
            return true
        }

        func accepts(_ remote: CollabPeerInfo, peerId: String) -> Bool {
            if let listenerDeviceId, listenerDeviceId != remote.deviceId { return false }
            if let listenerKey, listenerKey != remote.staticPublicKey { return false }
            if let advertisedTag {
                return advertisedTag == CollabDiscovery.tag(staticPublicKey: remote.staticPublicKey, token: peerId)
            }
            return listenerKey != nil
        }

        mutating func reconcile(session: String, now: Date) {
            if sessionToken != session || expiresAt.map({ $0 <= now }) == true {
                // Hour/day mutes survive a new listening stretch on the listener.
                let timed = isMuted && (expiresAt.map { $0 > now } == true)
                let since = sessionToken == session ? firstSeenAt : now
                self = Self(firstSeenAt: since, isMuted: timed, isTalkMuteActive: timed && isTalkMuteActive,
                            scope: timed ? scope : nil, expiresAt: timed ? expiresAt : nil,
                            sessionToken: session, listenerDeviceId: listenerDeviceId,
                            listenerKey: listenerKey, advertisedTag: advertisedTag)
            }
            if let erased = eraseAckAt, now.timeIntervalSince(erased) >= 12 {
                eraseAckAt = nil
                lastErasedSegmentsCount = nil
            }
        }

        // An Always preference may outlive the local Voice ID. A listener can
        // acknowledge a registry entry even when we supplied no way to match speech.
        func canSendMute(embedding: [Float]?) -> Bool {
            isTalkMuteActive || embedding?.isEmpty == false
        }

        mutating func fail(_ message: String, retryFrom now: Date? = nil) {
            retryAt = scope == .always ? now?.addingTimeInterval(15) : nil
            pendingRequest = nil
            lastError = message
            isMuted = false
            isTalkMuteActive = false
        }
    }
    private var peerAmbientMuteStates: [String: PeerAmbientMuteState] = [:]
    private var ambientPresence = NearbyAmbientPresence()
    private var ambientRefreshWork: DispatchWorkItem?
    private var talkMuteEngine: AVAudioEngine?
    private var talkMuteSpeechStartWall: Double?
    private var talkMuteLastSpeechWall: Double = 0
    private var talkMuteLastPulseWall: Double = 0

    // Host side (main thread)
    private var inboundCount = 0
    var hostChannels: [String: CollabSecureChannel] = [:]
    /// Those of `hostChannels` that are about voices, by request.
    private(set) var voiceHosts: Set<String> = []
    private var pendingApprovals: [String: CheckedContinuation<CollabApproval, Never>] = [:]
    /// Excludes pairing audio (chime, spoken words) from the meeting transcript and Voice ID, in
    /// session seconds of the local recording. Called from any thread.
    var onExcludeSessionSpan: (@Sendable (_ start: Double, _ end: Double) -> Void)?
    /// Same, in `ProcessInfo.systemUptime` (the joining Mac's own recording, if any).
    var onExcludeUptimeSpan: ((_ start: TimeInterval, _ end: TimeInterval) -> Void)?

    // Live rooms (main thread)
    private(set) var roomManager: CollabSessionManager?
    var onRoomManagerReady: ((CollabSessionManager) -> Void)?
    var onRoomSnapshot: ((CollabRoomSnapshot) -> Void)?
    var onRoomLiveSegment: ((MeetingSegment) -> Void)?
    /// M1: Instant host live-transcript catch-up batch on joining an active room.
    var onRoomLiveTranscriptCatchUp: (([MeetingSegment]) -> Void)?
    var onRoomEnded: ((String) -> Void)?
    var onRoomPackageImported: ((String, MeetingTranscriptDocument) -> Void)?
    /// Room speaker auto-sync renamed speakers in a finished room meeting (session id).
    var onRoomSpeakersSynced: ((String) -> Void)?
    /// Called once a room link is up and this Mac must be recording to join (main thread).
    var ensureRecordingForRoom: (() -> Bool)?
    private var roomSnapshot = CollabRoomSnapshot.idle
    private var roomJoinTask: Task<Void, Never>?
    private var roomJoinChannelClose: (() -> Void)?
    private(set) var backgroundDialedAt: [String: Date] = [:]
    private var memberDialing: Set<String> = []
    static let catchUpRedialInterval: TimeInterval = 10 * 60
    static let probeRedialInterval: TimeInterval = 5 * 60

    // Joiner side (main thread)
    private var syncTask: Task<Void, Never>?
    /// The connection of `syncTask`, from before there is anything to say on it.
    var syncTransport: CollabTransport?
    private enum GuestContext: Equatable {
        case room(peerId: String)
        case sync
    }
    private var guestCheck: (context: GuestContext, sas: CollabPairingSAS, check: CollabGuestRoomCheck)?
    private var guestFallbackWork: DispatchWorkItem?
    private var guestSpeakingSince: TimeInterval?

    init(directory: URL = CollabStorage.defaultDirectory) {
        self.directory = directory
        _ = pairings
        discovery.onSnapshot = { [weak self] snapshot in
            guard let self, self.discoveryRunning else { return }
            self.receiveNearbySnapshot(snapshot)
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
            let alwaysMute = AmbientAlwaysMuteStore(directory: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.trustedPeers == nil { self.trustedPeers = trusted }
                if self.alwaysMuteStore == nil { self.alwaysMuteStore = alwaysMute }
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
        roomManager?.update(
            displayName: config.resolvedCollabDisplayName, shareSystemAudio: config.collabShareSystemAudio,
            autoSyncRoomSpeakers: config.collabAutoSyncRoomSpeakers)
        reconcileDiscovery()
    }

    /// AWDL hygiene: active peer-to-peer Wi-Fi browsing only while something that needs it is on
    /// screen (the listener still advertises over AWDL whenever Nearby visibility is on so other
    /// Macs on different Wi-Fi networks can find this Mac without opening Meetings here).
    func setPeerToPeerDemand(_ reason: String, active: Bool) {
        let before = peerToPeerDemands
        if active { peerToPeerDemands.insert(reason) } else { peerToPeerDemands.remove(reason) }
        guard before != peerToPeerDemands, discoveryRunning else { return }
        updateDiscovery()
    }

    static func makeDiscoverySettings(
        visible: Bool,
        hasPeerToPeerBrowseDemand: Bool,
        status: NearbyStatus,
        staticPublicKey: Data? = nil,
        displayName: String? = nil,
        freezeToken: Bool = false,
        ambientListening: Bool = false,
        ambientSessionToken: String? = nil,
        appVersion: String? = nil
    ) -> CollabDiscovery.Settings {
        CollabDiscovery.Settings(
            visible: visible,
            peerToPeer: hasPeerToPeerBrowseDemand,
            peerToPeerAdvertise: visible,
            status: status,
            staticPublicKey: staticPublicKey,
            displayName: displayName,
            freezeToken: freezeToken,
            ambientListening: ambientListening,
            ambientSessionToken: ambientListening ? ambientSessionToken : nil,
            appVersion: appVersion
        )
    }

    /// Updates this Mac's Ambient presence advertisement (`amb=1` + ephemeral `ambSession` token).
    /// Clears immediately when Ambient is stopped, muted, snoozed, paused, or sleeping.
    func setAmbientListening(_ listening: Bool) {
        guard ambientListening != listening else { return }
        ambientListening = listening
        if listening {
            ambientSessionToken = CollabDiscovery.makeAmbientSessionToken()
            passingIdentity = .generate()
        } else {
            let ended = earlierAmbientSessionTokens + [ambientSessionToken].compactMap { $0 }
            ambientSessionToken = nil
            earlierAmbientSessionTokens = []
            for token in ended { onAmbientListeningSessionEnded?(token) }
        }
        reconcileStatus()
    }

    var currentAmbientSessionToken: String? { ambientSessionToken }

    var discoverySettings: CollabDiscovery.Settings {
        let status: NearbyStatus
        if syncTask != nil {
            status = .sync
        } else if roomSnapshot.isHost {
            status = .room
        } else if roomSnapshot.isRecording && roomSnapshot.phase == .idle {
            status = .solo
        } else {
            status = .idle
        }
        let exposure = exposure
        var settings = Self.makeDiscoverySettings(
            visible: config.collabVisible,
            hasPeerToPeerBrowseDemand: !peerToPeerDemands.isEmpty,
            status: status,
            staticPublicKey: identity?.staticPublicKey,
            displayName: config.resolvedCollabDisplayName,
            freezeToken: roomSnapshot.isInLiveRoom,
            ambientListening: advertiseAmbient,
            ambientSessionToken: advertiseAmbient ? ambientSessionToken : nil,
            appVersion: appVersion).limited(to: exposure.allowed)
        // Without a tag nobody can mute themselves: Yap sends a voice only to the Mac it has heard of.
        // This one is of a key that nobody knows.
        if exposure.isAnonymous, settings.ambientListening { settings.staticPublicKey = passingIdentity.staticPublicKey }
        return settings
    }

    /// Active Ambient listening is always advertised to nearby Yappers so nobody can record covertly.
    private var advertiseAmbient: Bool { ambientListening }

    /// Main thread, as everything here. What the user chose for their Yapper ID, if they have one.
    var exposure: CollabExposure {
        CollabExposure(
            allowed: store?.yapper.broadcast(isAmbientRecording: advertiseAmbient), isInLiveRoom: roomSnapshot.isInLiveRoom)
    }

    /// The Yapper ID's visibility changed, or People was locked or unlocked.
    func presenceChanged() {
        reconcileStatus()
        // What was held back while this Mac was hidden.
        if discoveryRunning { evaluateNearby(rawNearbySnapshot) }
    }

    private func updateDiscovery() {
        renewForExposure()
        discovery.update(discoverySettings)
    }

    /// A stretch that goes on while this Mac goes into hiding, or comes out of it, is not to be known by
    /// the token it had before. Whoever muted themselves in it stays muted, until the whole of it ends.
    private func renewForExposure() {
        let isAnonymous = exposure.isAnonymous
        guard isAnonymous != wasAnonymous else { return }
        wasAnonymous = isAnonymous
        passingIdentity = .generate()
        guard let token = ambientSessionToken else { return }
        earlierAmbientSessionTokens.append(token)
        ambientSessionToken = CollabDiscovery.makeAmbientSessionToken()
    }

    private func reconcileDiscovery() {
        let wanted = config.collabEnabled && discoveryAllowed
        if wanted {
            ensureLoaded { [weak self] in
                guard let self, self.config.collabEnabled, self.discoveryAllowed else { return }
                if self.discoveryRunning {
                    self.updateDiscovery()
                } else {
                    self.discoveryRunning = true
                    self.renewForExposure()
                    self.discovery.start(self.discoverySettings)
                    self.makeRoomManagerIfNeeded()
                    Log.info("collab: nearby discovery on")
                }
            }
        } else if discoveryRunning {
            discoveryRunning = false
            discovery.stop()
            cancelVoiceprintSync()
            for channel in hostChannels.values { Task { await channel.close() } }
            hostChannels.removeAll()
            for id in Array(pendingApprovals.keys) { resolveApproval(id: id, with: .deny) }
            rawNearbySnapshot = .empty
            store?.nearbySnapshot = .empty
            store?.nearbyRooms = []
            republishNearbyAmbientListeners()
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
            let alwaysMute = AmbientAlwaysMuteStore(directory: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                self.identity = identity
                if self.trustedPeers == nil { self.trustedPeers = trusted }
                if self.alwaysMuteStore == nil { self.alwaysMuteStore = alwaysMute }
                self.publishTrustedPeers()
                if identity != nil { then() }
            }
        }
    }

    // MARK: Live rooms

    func makeRoomManagerIfNeeded() {
        guard roomManager == nil, let identity else { return }
        var cfg = CollabSessionManager.Configuration(
            identity: identity, displayName: config.resolvedCollabDisplayName, storageDirectory: directory)
        cfg.shareSystemAudio = config.collabShareSystemAudio
        cfg.autoSyncRoomSpeakers = config.collabAutoSyncRoomSpeakers
        cfg.serviceToken = discovery.currentToken
        let manager = CollabSessionManager(configuration: cfg)
        manager.onSnapshot = { [weak self] snapshot in self?.roomSnapshotChanged(snapshot) }
        manager.onNeedLink = { [weak self] entry in self?.dialRoomMember(entry) }
        manager.onLiveSegment = { [weak self] seg in self?.onRoomLiveSegment?(seg) }
        manager.onLiveTranscriptCatchUp = { [weak self] segs in self?.onRoomLiveTranscriptCatchUp?(segs) }
        manager.onRoomEnded = { [weak self] roomId in self?.onRoomEnded?(roomId) }
        manager.onPackageImported = { [weak self] id, doc in self?.onRoomPackageImported?(id, doc) }
        manager.onRoomSpeakersSynced = { [weak self] id in self?.onRoomSpeakersSynced?(id) }
        roomManager = manager
        refreshSelfVoiceCard()
        onRoomManagerReady?(manager)
    }

    // A refresh started before a profile merge must not replace the newer room card.
    private let voiceCardQueue = DispatchQueue(label: "yap.collab.voice-card", qos: .utility)

    /// Re-reads "Your Voice ID" (off the main thread) so it auto-shares when joining a room.
    func refreshSelfVoiceCard() {
        guard let manager = roomManager else { return }
        let displayName = config.resolvedCollabDisplayName
        voiceCardQueue.async {
            let entries = SpeakerVoiceprintStore.load()
            let entry = SpeakerVoiceprintStore.selfEntry(in: entries)
                ?? entries.first { $0.hasVoiceprint && $0.name.caseInsensitiveCompare(displayName) == .orderedSame }
            let card = entry.flatMap { $0.hasVoiceprint ? VoiceprintSyncCard(entry: $0).sanitized() : nil }
            manager.update(voiceCard: .some(card))
        }
    }

    private func roomSnapshotChanged(_ snapshot: CollabRoomSnapshot) {
        let wasLive = roomSnapshot.isInLiveRoom
        roomSnapshot = snapshot
        onRoomSnapshot?(snapshot)
        if wasLive != snapshot.isInLiveRoom {
            // AWDL only while a live room needs it.
            setPeerToPeerDemand("room", active: snapshot.isInLiveRoom)
            roomManager?.update(serviceToken: .some(discovery.currentToken))
        }
        reconcileStatus()
    }

    func receiveNearbySnapshot(_ snapshot: NearbySnapshot) {
        rawNearbySnapshot = snapshot
        publishNearbySnapshot()
        republishNearbyAmbientListeners()
        evaluateNearby(snapshot)
    }

    /// Nearby rooms for the banner, plus background catch-up and Smart Merge probe dials.
    private func evaluateNearby(_ snapshot: NearbySnapshot) {
        guard let store, let manager = roomManager else { return }
        let trusted = trustedPeers?.all ?? []
        var keys: [String: Data] = [:]
        for t in trusted { keys[t.deviceId] = t.staticPublicKey }
        let counterparts = manager.ledger.counterpartKeys
        keys.merge(counterparts) { a, _ in a }

        var rooms: [NearbyRoomAnnouncement] = []
        for peer in snapshot.peers where peer.isCompatible && (peer.status == .room || peer.status == .solo) {
            let known = CollabDiscovery.recognize(peer, among: keys)
            let name = known.flatMap { id in trusted.first { $0.deviceId == id }?.displayName } ?? peer.displayName
            rooms.append(NearbyRoomAnnouncement(
                id: peer.id, hostName: name, isTrusted: known.map { id in trusted.contains { $0.deviceId == id } } ?? false,
                isHostingRoom: peer.status == .room))
        }
        if store.nearbyRooms != rooms { store.nearbyRooms = rooms }

        let now = Date()
        let ownToken = discovery.currentToken
        for peer in snapshot.peers where peer.isCompatible {
            guard let deviceId = CollabDiscovery.recognize(peer, among: keys), !manager.isLinked(deviceId) else { continue }
            let last = backgroundDialedAt[deviceId] ?? .distantPast
            let wantsCatchUp = counterparts[deviceId] != nil
                && now.timeIntervalSince(last) >= Self.catchUpRedialInterval
            // Smart Merge: two solo recordings, both Trusted; only the lower token dials.
            let wantsProbe = peer.status == .solo && roomSnapshot.isRecording && roomSnapshot.phase == .idle
                && trusted.contains { $0.deviceId == deviceId } && ownToken < peer.id
                && now.timeIntervalSince(last) >= Self.probeRedialInterval
            guard wantsCatchUp || wantsProbe else { continue }
            // A ghost does not go to others and say who it is.
            guard exposure.dialsInBackground else { return }
            backgroundDialedAt[deviceId] = now
            dialBackground(peerId: peer.id, expectDeviceId: deviceId)
        }
    }

    private func dial(peerId: String) -> NWCollabConnection? {
        guard let endpoint = discovery.endpoint(for: peerId) else { return nil }
        return NWCollabConnection(connection: NWConnection(to: endpoint, using: NWCollabConnection.parameters(peerToPeer: true)))
    }

    /// Silent link (no prompts on either Mac) for catch-up delivery and Smart Merge probes.
    private func dialBackground(peerId: String, expectDeviceId: String) {
        guard let identity, let trustedPeers, let manager = roomManager, let transport = dial(peerId: peerId) else { return }
        let displayName = config.resolvedCollabDisplayName
        let appVersion = appVersion
        Task {
            do {
                try await transport.start()
                // Getting there may have taken a while.
                guard await MainActor.run(body: { self.exposure.dialsInBackground }) else { return transport.close() }
                let channel = try await CollabSecureChannel.establish(role: .initiator, transport: transport, staticKey: identity.staticKey)
                let peer = try await channel.exchangeHello(identity: identity, displayName: displayName, intent: .catchUp, appVersion: appVersion)
                guard peer.deviceId == expectDeviceId else {
                    await channel.close()
                    return
                }
                _ = try await CollabPairing.join(
                    channel: channel, peer: peer, trustedPeers: trustedPeers,
                    roomCheck: { _ in false }, awaitingApproval: {})
                manager.attach(CollabChannelRoomLink(channel: channel, remote: peer), canJoin: false)
            } catch {
                transport.close()
            }
        }
    }

    /// Links this Mac to a roster member it must stream to (the standby, or a new host).
    private func dialRoomMember(_ entry: CollabRosterEntry) {
        guard let identity, let trustedPeers, let manager = roomManager, !memberDialing.contains(entry.deviceId),
              let token = entry.serviceToken, let transport = dial(peerId: token)
        else { return }
        memberDialing.insert(entry.deviceId)
        let displayName = config.resolvedCollabDisplayName
        let appVersion = appVersion
        Task { [self] in
            defer { DispatchQueue.main.async { self.memberDialing.remove(entry.deviceId) } }
            do {
                try await transport.start()
                let channel = try await CollabSecureChannel.establish(role: .initiator, transport: transport, staticKey: identity.staticKey)
                let peer = try await channel.exchangeHello(identity: identity, displayName: displayName, intent: .joinRoom, appVersion: appVersion)
                // The roster vouches for this Mac: its proven keys must match the signed entry.
                guard peer.deviceId == entry.deviceId, peer.staticPublicKey == entry.staticPublicKey,
                      peer.signingPublicKey == entry.signingPublicKey
                else {
                    await channel.close()
                    return
                }
                _ = try await CollabPairing.join(
                    channel: channel, peer: peer, trustedPeers: trustedPeers,
                    roomCheck: { _ in false }, awaitingApproval: {})
                manager.attach(CollabChannelRoomLink(channel: channel, remote: peer))
            } catch {
                transport.close()
            }
        }
    }

    /// From the Nearby Room banner: join a Yapper's room (PIN + approval the first time, one
    /// click for Trusted Macs). Starts the local recording once the host lets us in.
    func joinRoom(peerId: String) {
        cancelRoomJoin()
        guard let store else { return }
        guard discoveryRunning, let identity, let trustedPeers, let manager = roomManager else {
            store.roomJoinPhase = .failed("Turn on Nearby in Settings ▸ iPhone & Nearby first.")
            return
        }
        guard let transport = dial(peerId: peerId) else {
            store.roomJoinPhase = .failed("That Yapper is no longer nearby.")
            return
        }
        store.roomJoinPhase = .connecting(peerId: peerId)
        let displayName = config.resolvedCollabDisplayName
        let appVersion = appVersion
        roomJoinChannelClose = { transport.close() }
        roomJoinTask = Task { [self] in
            do {
                try await transport.start()
                let channel = try await CollabSecureChannel.establish(role: .initiator, transport: transport, staticKey: identity.staticKey)
                let peer = try await channel.exchangeHello(identity: identity, displayName: displayName, intent: .joinRoom, appVersion: appVersion)
                _ = try await CollabPairing.join(
                    channel: channel, peer: peer, trustedPeers: trustedPeers,
                    roomCheck: { prompt in
                        await MainActor.run { self.updateGuestRoomCheck(prompt, context: .room(peerId: peerId)) }
                        return true
                    },
                    awaitingApproval: {
                        await MainActor.run {
                            guard self.guestCheck == nil else { return }
                            self.setRoomJoinPhase(.waitingForApproval(peerId: peerId, peerName: peer.displayName))
                        }
                    })
                await MainActor.run { self.endGuestRoomCheck() }
                let recording = await MainActor.run { () -> Bool in
                    self.publishTrustedPeers()
                    return self.ensureRecordingForRoom?() ?? false
                }
                guard recording else {
                    await channel.close()
                    await MainActor.run { self.setRoomJoinPhase(.failed("Couldn’t start recording on this Mac.")) }
                    return
                }
                await MainActor.run { if self.exposure.isAnonymous { self.discovery.renewTokenForRoom() } }
                manager.update(serviceToken: .some(self.discovery.currentToken))
                manager.attach(CollabChannelRoomLink(channel: channel, remote: peer))
                manager.requestJoin(hostDeviceId: peer.deviceId)
                await MainActor.run { self.setRoomJoinPhase(.idle) }
            } catch {
                transport.close()
                let message: String? = {
                    if case CollabError.cancelled = error { return nil }
                    return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }()
                await MainActor.run {
                    self.endGuestRoomCheck()
                    self.setRoomJoinPhase(message.map { .failed($0) } ?? .idle)
                }
            }
            await MainActor.run {
                self.roomJoinTask = nil
                self.roomJoinChannelClose = nil
            }
        }
    }

    private func setRoomJoinPhase(_ phase: RoomJoinPhase) {
        if store?.roomJoinPhase != phase { store?.roomJoinPhase = phase }
    }

    func cancelRoomJoin() {
        if case .room? = guestCheck?.context { endGuestRoomCheck() }
        if let task = roomJoinTask {
            // Closing the transport fails the pending receive, which ends the join task.
            task.cancel()
            roomJoinChannelClose?()
        }
        roomJoinChannelClose = nil
        roomJoinTask?.cancel()
        roomJoinTask = nil
        if store?.roomJoinPhase != .idle { store?.roomJoinPhase = .idle }
    }

    /// Inbound `.joinRoom` / `.catchUp`: roster members and catch-up counterparts are admitted by
    /// their proven keys; anyone else must pair (code + Allow) and only while this Mac records.
    private func serveRoomInbound(
        channel: CollabSecureChannel, peer: CollabPeerInfo, requestId: String, identity: CollabIdentity,
        trustedPeers: TrustedPeerStore, autoAcceptTrusted: Bool
    ) async throws {
        guard let manager = roomManager else {
            try? await channel.send(.bye(reason: "Rooms are off on this Mac."))
            await channel.close()
            return
        }
        let known = manager.isKnownRoomMember(deviceId: peer.deviceId, staticPublicKey: peer.staticPublicKey)
        let trusted = trustedPeers.isTrusted(
            deviceId: peer.deviceId, staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
        if known || (peer.intent == .catchUp && trusted) {
            try await channel.send(.hostDecision(CollabHostDecision(allowed: true, trusted: trusted, reason: nil)))
            // A Trusted Mac on a background link may deliver packages or propose a merge, but
            // joining a room still needs the code-or-Allow flow below.
            manager.attach(CollabChannelRoomLink(channel: channel, remote: peer), canJoin: known)
            return
        }
        let (snapshot, requireSameRoom, tapAttached) = await MainActor.run {
            (self.roomSnapshot, self.config.collabRequireSameRoom, self.pairingAudioTapAttached)
        }
        guard peer.intent == .joinRoom, snapshot.isRecording, snapshot.phase == .idle || snapshot.phase == .hosting else {
            try? await channel.send(.bye(reason: "This Mac isn’t recording a meeting right now."))
            await channel.close()
            return
        }
        let outcome = try await CollabPairing.host(
            channel: channel, peer: peer, requestId: requestId, trustedPeers: trustedPeers, pairings: pairings,
            autoAcceptTrusted: autoAcceptTrusted, requireSameRoom: requireSameRoom,
            hostListening: snapshot.isRecording && tapAttached,
            approve: { _ in await self.requestApproval(id: requestId) })
        await MainActor.run { self.publishTrustedPeers() }
        Log.info("collab: room join allowed (\(outcome.verification.rawValue))")
        manager.attach(CollabChannelRoomLink(channel: channel, remote: peer))
    }

    private func publishNearbySnapshot() {
        guard let store else { return }
        let trusted = trustedPeers?.all ?? []
        var trustedKeys: [String: Data] = [:]
        var trustedNames: [String: String] = [:]
        for t in trusted {
            trustedKeys[t.deviceId] = t.staticPublicKey
            trustedNames[t.deviceId] = t.displayName
        }
        var enriched = rawNearbySnapshot
        enriched.peers = rawNearbySnapshot.peers.map { peer in
            var copy = peer
            if let deviceId = CollabDiscovery.recognize(peer, among: trustedKeys) {
                copy.isTrusted = true
                if let name = trustedNames[deviceId], !name.isEmpty {
                    copy.displayName = name
                }
            }
            return copy
        }
        if store.nearbySnapshot != enriched { store.nearbySnapshot = enriched }
    }

    private func publishTrustedPeers() {
        let peers = trustedPeers?.all ?? []
        if store?.trustedPeers != peers { store?.trustedPeers = peers }
        publishNearbySnapshot()
        if discoveryRunning { republishNearbyAmbientListeners() }
    }

    func removeTrustedPeer(deviceId: String) {
        trustedPeers?.remove(deviceId: deviceId)
        publishTrustedPeers()
    }

    // MARK: Nearby Ambient Presence & Self-Mute (Peer side)

    private func publishNearbyAmbientListeners(
        snapshot: NearbySnapshot,
        trusted: [TrustedPeer],
        keys: [String: Data],
        now: Date = Date()
    ) {
        guard let store else { return }
        var listeners: [NearbyAmbientListener] = []
        var autoMuteTargets: [String] = []
        let previousNotice = ambientPresence.notice
        let visible = ambientPresence.update(snapshot, now: now)
        let visibleIDs = Set(visible.map(\.id))
        for (id, state) in peerAmbientMuteStates where !visibleIDs.contains(id) {
            if snapshot.isBrowsing && !snapshot.permissionDenied && state.isMuted,
               let expiry = state.expiresAt, expiry > now, !state.isTalkMuteActive {
                peerAmbientMuteStates[id]?.eraseAckAt = nil
                peerAmbientMuteStates[id]?.pendingRequest = nil
                continue
            }
            peerAmbientMuteStates[id] = nil
        }

        for peer in visible {
            let recognizedId = CollabDiscovery.recognize(peer, among: keys)
            let trustedPeer = trusted.first { $0.deviceId == recognizedId }
            let sessionToken = peer.ambientSessionToken ?? peer.id
            var state = peerAmbientMuteStates[peer.id] ?? PeerAmbientMuteState()
            state.reconcile(session: sessionToken, now: now)
            if let tag = peer.tag {
                if let previous = state.advertisedTag, previous != tag {
                    state = PeerAmbientMuteState(firstSeenAt: now, sessionToken: sessionToken)
                }
                state.advertisedTag = tag
            }
            if let recognizedId {
                state.listenerDeviceId = recognizedId
                state.listenerKey = keys[recognizedId]
            }
            // Never replay a voiceprint based on the name, session or Bonjour ID alone.
            let saved = state.listenerDeviceId.flatMap { alwaysMuteStore?.matches(deviceId: $0, peerId: peer.id) }
            if state.reserveAlwaysMute(saved: saved != nil, now: now) {
                autoMuteTargets.append(peer.id)
            }
            peerAmbientMuteStates[peer.id] = state
            listeners.append(NearbyAmbientListener(
                peerId: peer.id,
                listenerDeviceId: state.listenerDeviceId,
                displayName: trustedPeer?.displayName ?? peer.displayName ?? "Nearby Mac",
                sessionToken: sessionToken,
                firstSeenAt: state.firstSeenAt ?? now,
                lastSeenAt: now,
                isMutedByMe: state.isMuted,
                isPendingMute: state.pendingRequest != nil || autoMuteTargets.contains(peer.id),
                lastMuteError: state.lastError,
                isTalkMuteActive: state.isTalkMuteActive,
                muteScope: state.scope,
                muteExpiresAt: state.expiresAt,
                eraseAckAt: state.eraseAckAt,
                lastErasedSegmentsCount: state.lastErasedSegmentsCount,
                isTrusted: trustedPeer != nil
            ))
        }

        // A quiet network may never send another snapshot. Use a single one-shot
        // wakeup for disappearances, notice dismissal, erase feedback, timed mutes and retries.
        ambientRefreshWork?.cancel()
        ambientRefreshWork = nil
        let deadlines = peerAmbientMuteStates.values.flatMap { state in
            [state.expiresAt, state.eraseAckAt?.addingTimeInterval(12), state.retryAt]
        }
        if let next = (deadlines + [ambientPresence.nextDeadline]).compactMap({ $0 }).min() {
            let work = DispatchWorkItem { [weak self] in self?.republishNearbyAmbientListeners() }
            ambientRefreshWork = work
            DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(0, next.timeIntervalSince(now)), execute: work)
        }
        // Do not resurrect a notice dismissed with × on an unrelated refresh.
        if previousNotice != ambientPresence.notice {
            store.recentlyStoppedAmbientListener = ambientPresence.notice
        }

        // If no remaining listener has talk-mute active, stop the local VAD mic tap cleanly.
        if !listeners.contains(where: \.isTalkMuteActive) {
            stopTalkMuteMonitor()
        }

        if store.nearbyAmbientListeners != listeners {
            store.nearbyAmbientListeners = listeners
            onNearbyAmbientListenersChanged?(listeners)
        }
        for target in autoMuteTargets {
            muteSelfFromAmbient(peerId: target, scope: .always)
        }
    }

    private func ambientListenerKeys() -> [String: Data] {
        let trusted = trustedPeers?.all ?? []
        var keys: [String: Data] = [:]
        for t in trusted { keys[t.deviceId] = t.staticPublicKey }
        if let counterparts = roomManager?.ledger.counterpartKeys {
            keys.merge(counterparts) { a, _ in a }
        }
        for pref in alwaysMuteStore?.all ?? [] where keys[pref.listenerId] == nil {
            keys[pref.listenerId] = pref.listenerKey
        }
        return keys
    }

    private func republishNearbyAmbientListeners() {
        publishNearbyAmbientListeners(snapshot: store?.nearbySnapshot ?? rawNearbySnapshot,
                                      trusted: trustedPeers?.all ?? [], keys: ambientListenerKeys())
    }

    /// Sends a frictionless (no pairing required) self-mute request to a nearby Ambient listener.
    func muteSelfFromAmbient(peerId: String, scope: AmbientMuteScope, eraseLastSeconds: Double? = nil) {
        guard let existing = store?.nearbyAmbientListeners.first(where: { $0.peerId == peerId }),
              var state = peerAmbientMuteStates[peerId], state.pendingRequest == nil else { return }
        let listenerName = existing.displayName
        let knownDeviceId = existing.listenerDeviceId
        let now = Date()
        state.scope = scope
        state.expiresAt = nil
        state.retryAt = nil
        if scope == .always {
            // Save a known target even when it is momentarily unreachable. A new
            // unpaired Mac must first prove its key over the encrypted channel.
            if let knownDeviceId, let key = state.listenerKey,
               alwaysMuteStore?.matches(deviceId: knownDeviceId, peerId: peerId) == nil {
                alwaysMuteStore?.setAlwaysMute(listenerId: knownDeviceId, displayName: listenerName,
                                               peerId: peerId, listenerKey: key)
            }
        } else if !state.isTalkMuteActive {
            alwaysMuteStore?.remove(deviceId: knownDeviceId, peerId: peerId)
        }
        guard discoveryRunning, let identity, let transport = dial(peerId: peerId) else {
            state.fail("Couldn’t reach \(listenerName)’s Mac", retryFrom: now)
            peerAmbientMuteStates[peerId] = state
            republishNearbyAmbientListeners()
            return
        }
        let displayName = config.resolvedCollabDisplayName
        let appVersion = appVersion
        let clampedErase = eraseLastSeconds.map { min(AmbientMuteRequest.maxEraseLastSeconds, max(0, $0)) }
        let expiresAt = scope.resolvedExpiry(requested: clampedErase == nil ? nil : existing.muteExpiresAt, now: now)

        // Show pending state until the listener confirms via ack.
        let requestID = UUID()
        state.pendingRequest = requestID
        state.lastError = nil
        state.expiresAt = expiresAt
        state.sessionToken = existing.sessionToken
        state.listenerDeviceId = knownDeviceId
        peerAmbientMuteStates[peerId] = state
        republishNearbyAmbientListeners()

        let pending = state
        Task { [self] in
            // Load self Voice ID embedding off the main thread so the listener can match us at 60% confidence.
            let selfEntry = SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load())
            let emb = selfEntry.flatMap { $0.hasVoiceprint ? SpeakerVoiceprintStore.normalize($0.centroid) : nil }
            guard pending.canSendMute(embedding: emb) else {
                transport.close()
                await MainActor.run {
                    guard var failed = self.peerAmbientMuteStates[peerId], failed.pendingRequest == requestID else { return }
                    failed.fail("Voice ID needed to mute")
                    self.peerAmbientMuteStates[peerId] = failed
                    self.republishNearbyAmbientListeners()
                }
                return
            }
            let request = AmbientMuteRequest(
                peerId: identity.deviceId,
                displayName: displayName,
                active: true,
                scope: scope,
                expiresAt: expiresAt,
                voiceprintEmbedding: emb,
                voiceprintDim: emb?.count,
                eraseLastSeconds: clampedErase
            )
            do {
                try await transport.start()
                let channel = try await CollabSecureChannel.establish(
                    role: .initiator, transport: transport, staticKey: identity.staticKey)
                let remote = try await channel.exchangeHello(
                    identity: identity, displayName: displayName, intent: .ambientPrivacy, appVersion: appVersion)
                guard pending.accepts(remote, peerId: peerId) else {
                    throw CollabError.invalidHello("different Ambient listener")
                }
                let current = await MainActor.run {
                    guard var live = self.peerAmbientMuteStates[peerId], live.pendingRequest == requestID else { return false }
                    let key = remote.staticPublicKey
                    if let known = self.ambientListenerKeys()[remote.deviceId], known != key { return false }
                    if let pinned = self.alwaysMuteStore?.matches(deviceId: remote.deviceId, peerId: peerId)?.listenerKey,
                       pinned != key { return false }
                    live.listenerDeviceId = remote.deviceId
                    live.listenerKey = key
                    self.peerAmbientMuteStates[peerId] = live
                    if scope == .always {
                        self.alwaysMuteStore?.setAlwaysMute(listenerId: remote.deviceId, displayName: listenerName,
                                                           peerId: peerId, listenerKey: key)
                    }
                    return true
                }
                guard current else { throw CollabError.invalidHello("stale Ambient listener") }
                let ack = try await AmbientPrivacyEngine.sendMuteRequest(request, channel: channel)
                await MainActor.run {
                    guard var updated = self.peerAmbientMuteStates[peerId], updated.pendingRequest == requestID else { return }
                    guard ack.listenerPeerId.lowercased() == remote.deviceId, existing.confirms(ack) else {
                        updated.fail("Mute not confirmed by \(listenerName)’s Mac", retryFrom: Date())
                        self.peerAmbientMuteStates[peerId] = updated
                        self.republishNearbyAmbientListeners()
                        return
                    }
                    updated.pendingRequest = nil
                    updated.isMuted = true
                    updated.expiresAt = ack.expiresAt ?? expiresAt
                    if let erased = ack.erasedSegmentsCount {
                        updated.eraseAckAt = Date()
                        updated.lastErasedSegmentsCount = erased
                    }
                    self.peerAmbientMuteStates[peerId] = updated
                    self.republishNearbyAmbientListeners()
                    if self.store?.nearbyAmbientListeners.contains(where: { $0.peerId == peerId && $0.isConfirmedMuted }) == true {
                        self.onAmbientMuteAck?(peerId, listenerName, scope, ack.erasedSegmentsCount)
                    }
                }
            } catch {
                transport.close()
                Log.info("collab: ambient self-mute request failed (\(error.localizedDescription))")
                await MainActor.run {
                    guard var failed = self.peerAmbientMuteStates[peerId], failed.pendingRequest == requestID else { return }
                    failed.fail("Couldn’t reach \(listenerName)’s Mac", retryFrom: Date())
                    self.peerAmbientMuteStates[peerId] = failed
                    self.republishNearbyAmbientListeners()
                }
            }
        }
    }

    /// Mutes this user on every currently listening nearby Ambient Mac.
    func muteSelfFromAllAmbient(scope: AmbientMuteScope, eraseLastSeconds: Double? = nil) {
        let targets = (store?.nearbyAmbientListeners ?? []).map(\.peerId)
        for peerId in targets {
            muteSelfFromAmbient(peerId: peerId, scope: scope, eraseLastSeconds: eraseLastSeconds)
        }
    }

    /// Unmutes this user on every currently listening nearby Ambient Mac.
    func unmuteSelfFromAllAmbient() {
        let targets = (store?.nearbyAmbientListeners ?? []).map(\.peerId)
        for peerId in targets {
            unmuteSelfFromAmbient(peerId: peerId)
        }
    }

    /// Fallback when this Mac has no enrolled Voice ID: toggles local RMS VAD pulsing so the
    /// listener redacts every moment we speak while active. Keeps the local mic open while active
    /// without recording any audio samples.
    func setAmbientTalkMute(peerIds: [String], active: Bool, scope: AmbientMuteScope = .session) {
        let targets = peerIds.isEmpty ? (store?.nearbyAmbientListeners ?? []).map(\.peerId) : peerIds
        for peerId in targets {
            guard var state = peerAmbientMuteStates[peerId], state.pendingRequest == nil else { continue }
            if active {
                startTalkMuteMonitor()
                guard talkMuteEngine != nil else {
                    state.fail("Couldn’t open the microphone")
                    peerAmbientMuteStates[peerId] = state
                    continue
                }
            }
            state.isTalkMuteActive = active
            state.lastError = nil
            peerAmbientMuteStates[peerId] = state
            if active {
                // A live microphone fallback cannot be replayed as a saved Voice ID.
                muteSelfFromAmbient(peerId: peerId, scope: scope == .always ? .session : scope)
            } else {
                unmuteSelfFromAmbient(peerId: peerId)
            }
        }
        republishNearbyAmbientListeners()
    }

    private func startTalkMuteMonitor() {
        guard talkMuteEngine == nil else { return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        talkMuteSpeechStartWall = nil
        talkMuteLastSpeechWall = 0
        talkMuteLastPulseWall = 0
        let onBuffer: AVAudioNodeTapBlock = { [weak self] buffer, _ in
            guard let self, let ch = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            guard n > 0 else { return }
            var sumSq: Float = 0
            for i in 0..<n { let s = ch[i]; sumSq += s * s }
            let rms = sqrtf(sumSq / Float(n))
            let now = Date().timeIntervalSince1970
            DispatchQueue.main.async { [weak self] in
                self?.processTalkMuteRMS(rms, at: now)
            }
        }
        do {
            try safeInstallTap(on: input, bufferSize: 1024, format: format, block: onBuffer)
            try safeStart(engine)
            talkMuteEngine = engine
            Log.info("collab: started local VAD talk-mute monitor")
        } catch {
            safeRemoveTap(on: input)
            AudioEngineRetirementDrain.shared.schedule(engine)
            Log.info("collab: talk-mute monitor failed to start (\(error.localizedDescription))")
        }
    }

    private func stopTalkMuteMonitor() {
        guard let engine = talkMuteEngine else { return }
        if let start = talkMuteSpeechStartWall {
            let end = max(start + 0.1, talkMuteLastSpeechWall)
            talkMuteSpeechStartWall = nil
            broadcastAmbientVadSpan(startWallClock: start, endWallClock: end)
        }
        talkMuteEngine = nil
        safeRemoveTap(on: engine.inputNode)
        AudioEngineRetirementDrain.shared.schedule(engine)
        Log.info("collab: stopped local VAD talk-mute monitor")
    }

    private func processTalkMuteRMS(_ rms: Float, at now: Double) {
        let speechThreshold: Float = 0.014
        let hangoverSeconds: Double = 0.65
        let pulseInterval: Double = 1.2
        if rms >= speechThreshold {
            if talkMuteSpeechStartWall == nil {
                talkMuteSpeechStartWall = now - 0.15
                talkMuteLastPulseWall = now
            }
            talkMuteLastSpeechWall = now
            if let start = talkMuteSpeechStartWall, now - talkMuteLastPulseWall >= pulseInterval {
                talkMuteLastPulseWall = now
                broadcastAmbientVadSpan(startWallClock: start, endWallClock: now + 0.25)
            }
        } else if let start = talkMuteSpeechStartWall, now - talkMuteLastSpeechWall >= hangoverSeconds {
            let end = max(start + 0.1, talkMuteLastSpeechWall + 0.15)
            talkMuteSpeechStartWall = nil
            broadcastAmbientVadSpan(startWallClock: start, endWallClock: end)
        }
    }

    /// Cancels self-mute (and removes any persisted `"Always"` preference) for a nearby Ambient listener.
    func unmuteSelfFromAmbient(peerId: String) {
        let existing = store?.nearbyAmbientListeners.first { $0.peerId == peerId }
        let knownDeviceId = peerAmbientMuteStates[peerId]?.listenerDeviceId ?? existing?.listenerDeviceId
        alwaysMuteStore?.remove(deviceId: knownDeviceId, peerId: peerId)

        var state = peerAmbientMuteStates[peerId] ?? PeerAmbientMuteState()
        state.isMuted = false
        state.pendingRequest = nil
        state.lastError = nil
        state.isTalkMuteActive = false
        state.scope = nil
        state.expiresAt = nil
        state.retryAt = nil
        peerAmbientMuteStates[peerId] = state
        if !peerAmbientMuteStates.values.contains(where: \.isTalkMuteActive) {
            stopTalkMuteMonitor()
        }
        republishNearbyAmbientListeners()

        guard discoveryRunning, let identity, let transport = dial(peerId: peerId) else { return }
        let displayName = config.resolvedCollabDisplayName
        let appVersion = appVersion
        Task {
            let request = AmbientMuteRequest(
                peerId: identity.deviceId,
                displayName: displayName,
                active: false,
                scope: .session
            )
            do {
                try await transport.start()
                let channel = try await CollabSecureChannel.establish(
                    role: .initiator, transport: transport, staticKey: identity.staticKey)
                _ = try await channel.exchangeHello(
                    identity: identity, displayName: displayName, intent: .ambientPrivacy, appVersion: appVersion)
                _ = try await AmbientPrivacyEngine.sendMuteRequest(request, channel: channel)
            } catch {
                transport.close()
                Log.info("collab: ambient self-unmute request failed (\(error.localizedDescription))")
            }
        }
    }

    /// Requests retroactive erasure of the last `minutes` (clamped to 15 min) of this user's speech
    /// on `peerId`, preserving their current mute scope (or muting for `.session` if not yet muted).
    func eraseLastAmbientMinutes(peerId: String, minutes: Double) {
        let seconds = min(AmbientMuteRequest.maxEraseLastSeconds, max(0, minutes * 60.0))
        guard seconds > 0 else { return }
        let scope = peerAmbientMuteStates[peerId]?.scope ?? .session
        muteSelfFromAmbient(peerId: peerId, scope: scope, eraseLastSeconds: seconds)
    }

    /// Fallback when this Mac has no enrolled Voice ID: broadcasts a real-time speech window to
    /// any nearby Ambient listener where we are currently self-muted.
    func broadcastAmbientVadSpan(startWallClock: Double, endWallClock: Double) {
        guard discoveryRunning, let identity, endWallClock >= startWallClock else { return }
        let targets = (store?.nearbyAmbientListeners ?? []).filter(\.isMutedByMe).map(\.peerId)
        guard !targets.isEmpty else { return }
        let displayName = config.resolvedCollabDisplayName
        let appVersion = appVersion
        let span = AmbientVadSpan(peerId: identity.deviceId, startWallClock: startWallClock, endWallClock: endWallClock)
        for peerId in targets {
            guard let transport = dial(peerId: peerId) else { continue }
            Task {
                do {
                    try await transport.start()
                    let channel = try await CollabSecureChannel.establish(
                        role: .initiator, transport: transport, staticKey: identity.staticKey)
                    _ = try await channel.exchangeHello(
                        identity: identity, displayName: displayName, intent: .ambientPrivacy, appVersion: appVersion)
                    try await AmbientPrivacyEngine.sendVadSpans([span], channel: channel)
                } catch {
                    transport.close()
                }
            }
        }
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
        let transport = NWCollabConnection(connection: connection)
        serveInbound(transport, identity: identity, trustedPeers: trustedPeers) { try await transport.start() }
    }

    /// Main thread.
    @discardableResult
    func serveInbound(
        _ transport: CollabTransport, identity own: CollabIdentity, trustedPeers: TrustedPeerStore,
        start: @escaping @Sendable () async throws -> Void = {}
    ) -> Task<Void, Never> {
        inboundCount += 1
        let requestId = UUID().uuidString
        let displayName = config.resolvedCollabDisplayName
        let autoAccept = config.collabAutoAcceptTrusted
        let requireSameRoom = config.collabRequireSameRoom
        let isAnonymous = exposure.isAnonymous
        let identity = isAnonymous ? passingIdentity : own
        let appVersion = isAnonymous ? "" : appVersion
        return Task { [self] in
            defer { DispatchQueue.main.async { self.inboundFinished(requestId) } }
            do {
                try await start()
                // The handshake already shows them this Mac's key.
                guard await MainActor.run(body: { isAnonymous || !self.exposure.isAnonymous }) else { throw CollabError.cancelled }
                let channel = try await CollabSecureChannel.establish(
                    role: .responder, transport: transport, staticKey: identity.staticKey)
                let theirKey = channel.remoteStaticPublicKey
                // Nil when this Mac went into hiding since: the hello would say who it is.
                let name = await MainActor.run { () -> String? in
                    self.hostChannels[requestId] = channel
                    guard isAnonymous || !self.exposure.isAnonymous else { return nil }
                    return self.exposure.name(displayName, toKnown: self.knows(theirKey, among: trustedPeers))
                }
                guard let name else { throw CollabError.cancelled }
                let peer = try await channel.exchangeHello(
                    identity: identity, displayName: name, intent: .voiceprintSync, appVersion: appVersion)
                // Passing keys are good for nothing else, whatever was chosen since.
                guard await MainActor.run(body: { self.exposure.serves(peer.intent) }),
                      !isAnonymous || peer.intent == .ambientPrivacy
                else {
                    try? await channel.send(.bye(reason: "That Mac isn’t available right now."))
                    await channel.close()
                    throw CollabError.denied("Not visible to others.")
                }
                if peer.intent == .ambientPrivacy {
                    let tokenSnapshot = await MainActor.run { self.ambientSessionToken ?? "" }
                    await AmbientPrivacyEngine.serve(
                        channel: channel,
                        peer: peer,
                        listenerDeviceId: identity.deviceId,
                        sessionTokenProvider: { tokenSnapshot },
                        rateLimiter: self.ambientPrivacyRateLimiter,
                        onMuteRequest: { [weak self] request, token in
                            guard let self, let handler = self.onInboundAmbientMuteRequest else {
                                return AmbientMuteAck(
                                    listenerPeerId: identity.deviceId,
                                    sessionToken: token,
                                    active: false,
                                    expiresAt: nil,
                                    erasedSegmentsCount: nil
                                )
                            }
                            return await handler(request, token.isEmpty ? nil : token)
                        },
                        onVadSpan: { [weak self] span, offset in
                            self?.onInboundAmbientVadSpan?(span, offset)
                        }
                    )
                    return
                }
                guard peer.intent == .voiceprintSync else {
                    try await self.serveRoomInbound(
                        channel: channel, peer: peer, requestId: requestId, identity: identity, trustedPeers: trustedPeers,
                        autoAcceptTrusted: autoAccept)
                    return
                }
                // While People & Voices is locked nobody is asked, and not even a trusted Mac is let in.
                guard await MainActor.run(body: { self.admitVoiceHost(requestId) }) else {
                    try? await channel.send(.hostDecision(CollabHostDecision(
                        allowed: false, trusted: false, reason: "People & Voices is locked on the other Mac. Open it there first.")))
                    await channel.close()
                    throw CollabError.denied("People & Voices is locked.")
                }
                let listening = await MainActor.run { self.roomSnapshot.isRecording && self.pairingAudioTapAttached }
                let outcome = try await CollabPairing.host(
                    channel: channel, peer: peer, requestId: requestId, trustedPeers: trustedPeers, pairings: self.pairings,
                    autoAcceptTrusted: autoAccept, requireSameRoom: requireSameRoom, hostListening: listening,
                    approve: { _ in await self.requestApproval(id: requestId) })
                await MainActor.run { self.publishTrustedPeers() }
                Log.info("collab: \(outcome.trusted ? "trusted" : "approved") Mac connected for Voice ID sync (\(outcome.verification.rawValue))")
                try await VoiceprintSyncEngine.serve(
                    channel: channel, peerName: peer.displayName, peerId: peer.deviceId,
                    isVaultOn: { [weak self] in await MainActor.run { self?.config.ambientEncryptWithSecureEnclave ?? true } },
                    isShut: { [weak self] in await MainActor.run { self?.voiceSharing.isShut() ?? true } }
                ) { result in
                    await MainActor.run {
                        self.store?.reloadMeetings()
                        if !(result.added.isEmpty && result.samplesAdded.isEmpty && (result.held ?? []).isEmpty) {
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

    /// A Trusted Mac, or one this Mac is or was in a room with, by the key it has just proven.
    private func knows(_ staticPublicKey: Data, among trustedPeers: TrustedPeerStore) -> Bool {
        trustedPeers.all.contains { $0.staticPublicKey == staticPublicKey }
            || roomManager?.knowsRoomMember(staticPublicKey: staticPublicKey) == true
    }

    /// Lets a Mac that asks for voices go on, unless People & Voices is locked. In one step with
    /// noting it, so that `cancelVoiceprintSync` misses none. Main thread.
    func admitVoiceHost(_ id: String) -> Bool {
        guard !voiceSharing.isShut() else { return false }
        voiceHosts.insert(id)
        return true
    }

    private func inboundFinished(_ id: String) {
        inboundCount = max(0, inboundCount - 1)
        hostChannels[id] = nil
        voiceHosts.remove(id)
        pairings.remove(id: id)
        resolveApproval(id: id, with: .deny)
    }

    // MARK: Pending requests & room check (host)

    /// Set once the meeting recorder's audio reaches `ingestPairingAudio`.
    var pairingAudioTapAttached = false

    private func pairingsChanged() {
        guard let store else { return }
        let snapshot = pairings.all
        pinNotices = pinNotices.filter { id, _ in snapshot.contains { $0.id == id } }
        let requests = snapshot.map { CollabPairingRequest($0, pinNotice: pinNotices[$0.id]) }
        if store.pendingPairingRequests != requests { store.pendingPairingRequests = requests }
        if requests.isEmpty {
            approvalPanel.hide()
        } else {
            approvalPanel.show(store: store)
        }
        updateListening()
    }

    /// Scans the mic only while some request waits for its chime.
    private func updateListening() {
        let wanted = pairings.needsListening
        listener.setActive(wanted)
        if wanted, scanTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: scanQueue)
            timer.schedule(deadline: .now() + Self.chimeScanInterval, repeating: Self.chimeScanInterval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.scanForChimes() }
            timer.resume()
            scanTimer = timer
        } else if !wanted, let timer = scanTimer {
            timer.cancel()
            scanTimer = nil
        }
    }

    /// Scan queue.
    private func scanForChimes() {
        let candidates = pairings.chimeCandidates
        guard !candidates.isEmpty else { return }
        let result = listener.scan(candidates: candidates)
        if result.rejectedLoopback > 0 {
            Log.info("collab: ignored a Yap Chime that also played through system audio (call or speaker bridge)")
        }
        for detection in result.detections where pairings.markVerified(id: detection.requestId, as: .heardChime) {
            onExcludeSessionSpan?(detection.startSessionSeconds - 0.15, detection.endSessionSeconds + 0.15)
            Log.info("collab: heard the joining Mac's Yap Chime in this room")
        }
    }

    /// The recorder's 16 kHz batches (writer queue). Returns at once unless a request is waiting.
    func ingestPairingAudio(channel: MeetingChannel, samples: [Float], sessionSeconds: Double) {
        listener.ingest(channel: channel, samples: samples, sessionSeconds: sessionSeconds)
    }

    /// Spoken fallback over the host mic's live transcript (any thread). Returns true when the text
    /// was a pairing phrase, so the caller drops it from the live transcript.
    func consumePairingSpeech(text: String, startSessionSeconds: Double, endSessionSeconds: Double) -> Bool {
        guard !pairings.chimeCandidates.isEmpty else { return false }
        switch pairings.matchSpoken(text: text) {
        case .matched(let id):
            onExcludeSessionSpan?(startSessionSeconds, endSessionSeconds)
            Log.info("collab: heard the joining Mac's two words in this room")
            estimateVoiceHint(requestId: id, start: startSessionSeconds, end: endSessionSeconds)
            return true
        case .wrongWords:
            Log.info("collab: heard pairing words that match no waiting Mac")
            return false
        case .rejected(let why):
            Log.info("collab: ignored spoken pairing words (\(why))")
            return false
        case .none:
            return false
        }
    }

    /// "Sounds like …" from the spoken words, off the main thread. Informational only.
    private func estimateVoiceHint(requestId: String, start: Double, end: Double) {
        let audio = listener.micAudio(from: start, to: end)
        guard audio.count >= Int(CollabChimeModem.decodeSampleRate) else { return }
        let embedder = voiceHintEmbedder
        let pairings = pairings
        Task.detached(priority: .utility) {
            let entries = SpeakerVoiceprintStore.load()
            guard entries.contains(where: { !$0.isSelfProfile && !$0.centroid.isEmpty }),
                  let embedding = try? await embedder.embedding(for: MeetingEmbeddingRequest(
                      trackId: "pairing", audio: audio, startSeconds: start, endSeconds: end)),
                  let name = CollabVoiceHint.bestMatch(embedding: embedding, entries: entries)
            else { return }
            pairings.setVoiceHint(id: requestId, name: name)
        }
    }

    private func requestApproval(id: String) async -> CollabApproval {
        await withCheckedContinuation { (continuation: CheckedContinuation<CollabApproval, Never>) in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingApprovals[id] == nil else {
                    continuation.resume(returning: .deny)
                    return
                }
                self.pendingApprovals[id] = continuation
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.approvalTimeout) { [weak self] in
                    self?.resolveApproval(id: id, with: .deny)
                }
            }
        }
    }

    private func resolveApproval(id: String, with approval: CollabApproval) {
        guard let continuation = pendingApprovals.removeValue(forKey: id) else { return }
        continuation.resume(returning: approval)
    }

    /// From the approval panel: Allow / Deny (with "Trust this Mac"). Allow is ignored for an
    /// unverified request while "Require same room to join" is on (the pairing task enforces it too).
    func respondToPairingRequest(id: String, allow: Bool, trust: Bool) {
        if allow {
            guard let request = store?.pendingPairingRequests.first(where: { $0.id == id }),
                  request.canAllow(requireSameRoom: config.collabRequireSameRoom)
            else { return }
            resolveApproval(id: id, with: .allow(trust: trust))
        } else if pendingApprovals[id] != nil {
            resolveApproval(id: id, with: .deny)
        } else if let channel = hostChannels[id] {
            pairings.remove(id: id)
            Task { await channel.close() }
        }
    }

    /// Last resort: the host types the code shown on the joining Mac.
    func submitHostPairingCode(id: String, code: String) {
        let result = pairings.verifyTypedPin(id: id, pin: code)
        switch result {
        case .verified, .notFound:
            pinNotices[id] = nil
        case .wrong(let remaining, _):
            pinNotices[id] = "That code doesn’t match. \(remaining) \(remaining == 1 ? "try" : "tries") left."
        case .tooSoon(let after):
            pinNotices[id] = "Wait \(max(1, Int(after.rounded(.up)))) s before trying again."
        case .lockedOut:
            pinNotices[id] = nil
            Log.info("collab: pairing locked out after repeated wrong codes")
            resolveApproval(id: id, with: .deny)
        }
        pairingsChanged()
    }

    // MARK: Joiner side

    /// Whether voices may be shared from here, and what the user picks. Main thread.
    let voiceSharing = VoiceprintSyncSelection()

    func startVoiceprintSync(peerId: String) {
        endJoining()
        guard let store, !voiceSharing.isShut() else { return }
        guard discoveryRunning, let identity, let trustedPeers else {
            store.voiceprintSyncPhase = .failed("Turn on Nearby in Settings ▸ iPhone & Nearby first.")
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
        syncTransport = transport
        syncTask = Task { [self] in
            do {
                try await transport.start()
                let channel = try await CollabSecureChannel.establish(
                    role: .initiator, transport: transport, staticKey: identity.staticKey)
                let peer = try await channel.exchangeHello(
                    identity: identity, displayName: displayName, intent: .voiceprintSync, appVersion: appVersion)
                let outcome = try await CollabPairing.join(
                    channel: channel, peer: peer, trustedPeers: trustedPeers,
                    roomCheck: { prompt in
                        await MainActor.run { self.updateGuestRoomCheck(prompt, context: .sync) }
                        return true
                    },
                    awaitingApproval: {
                        await MainActor.run {
                            guard self.guestCheck == nil else { return }
                            self.setSyncPhase(.waitingForApproval(peerName: peer.displayName))
                        }
                    })
                await MainActor.run {
                    self.endGuestRoomCheck()
                    self.publishTrustedPeers()
                }

                let remote = try await VoiceprintSyncEngine.fetchRemoteCards(channel: channel)
                try await self.checkSharingIsOpen()
                let isVaultOn = await MainActor.run { self.config.ambientEncryptWithSecureEnclave }
                let local = SpeakerVoiceprintStore.load()
                let review = VoiceprintSyncReview(
                    peerName: peer.displayName,
                    peerTrusted: outcome.trusted,
                    incoming: VoiceprintSyncEngine.diff(remote: remote, local: local),
                    outgoing: VoiceprintSyncEngine.cards(from: AmbientVoiceTraces.shareable(isVaultOn: isVaultOn)),
                    selfProfileId: SpeakerVoiceprintStore.selfEntry(in: local)?.id)
                guard let selection = await self.awaitSelection(review) else {
                    await VoiceprintSyncEngine.finish(channel: channel)
                    return
                }
                await MainActor.run { self.setSyncPhase(.applying) }
                // Right before each: it may have been shut since "Sync" was clicked.
                try await self.checkSharingIsOpen()
                let received = VoiceprintSyncEngine.receive(
                    selection.pull, from: SyncPeer(id: peer.deviceId, name: peer.displayName, kind: .mac), accepted: true)
                try await self.checkSharingIsOpen()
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
                    // Called off, and perhaps begun anew: what became of this one is no news.
                    guard self.syncTransport === transport else { return }
                    if case .sync? = self.guestCheck?.context { self.endGuestRoomCheck() }
                    if let message { self.setSyncPhase(.failed(message)) }
                }
            }
            await MainActor.run {
                guard self.syncTransport === transport else { return }
                self.syncTransport = nil
                self.syncTask = nil
                self.reconcileStatus()
            }
        }
        reconcileStatus()
    }

    private func reconcileStatus() {
        renewForExposure()
        if discoveryRunning { updateDiscovery() }
        // Members dial the standby by this name, so the engine always advertises the current one.
        if let roomManager, discoveryRunning { roomManager.update(serviceToken: .some(discovery.currentToken)) }
    }

    private func setSyncPhase(_ phase: VoiceprintSyncPhase) {
        guard syncTask != nil || phase == .idle else { return }
        if store?.voiceprintSyncPhase != phase { store?.voiceprintSyncPhase = phase }
    }

    // MARK: Room check (joining Mac)

    /// Plays the Yap Chime on the first signal, falls back to the two words after
    /// `chimeFallbackDelay`, and shows the code throughout as the last resort. Main thread.
    private func updateGuestRoomCheck(_ prompt: CollabRoomCheckPrompt, context: GuestContext) {
        var check: CollabGuestRoomCheck
        if let current = guestCheck, current.context == context, current.sas == prompt.sas {
            check = current.check
        } else {
            endGuestRoomCheck()
            check = CollabGuestRoomCheck(
                peerName: prompt.peerName, evenWord: prompt.sas.evenWord, oddWord: prompt.sas.oddWord, pin: prompt.sas.pin,
                stage: prompt.hostListening ? .chiming : .readCode, verification: prompt.verification)
            if prompt.hostListening {
                playGuestChime(token: prompt.sas.chimeToken)
                let work = DispatchWorkItem { [weak self] in self?.guestChimeNotHeard() }
                guestFallbackWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.chimeFallbackDelay, execute: work)
            }
        }
        check.verification = prompt.verification
        if prompt.verification.isVerified {
            guestFallbackWork?.cancel()
            guestFallbackWork = nil
            closeGuestSpeakingSpan()
        }
        guestCheck = (context, prompt.sas, check)
        publishGuestCheck()
    }

    private func guestChimeNotHeard() {
        guestFallbackWork = nil
        guard var current = guestCheck, !current.check.verification.isVerified, current.check.stage == .chiming else { return }
        current.check.stage = .sayWords
        guestCheck = current
        guestSpeakingSince = ProcessInfo.processInfo.systemUptime
        publishGuestCheck()
    }

    /// "Play again" on the joining Mac.
    func replayRoomChime() {
        guard let current = guestCheck, !current.check.verification.isVerified, current.check.stage != .readCode else { return }
        playGuestChime(token: current.sas.chimeToken)
    }

    private func playGuestChime(token: UInt32) {
        let start = ProcessInfo.processInfo.systemUptime
        chimePlayer.play(token: token)
        // Keep the chime out of this Mac's own recording too, if one is running.
        onExcludeUptimeSpan?(start, start + CollabChimeModem.durationSeconds + 0.6)
    }

    private func closeGuestSpeakingSpan() {
        guard let since = guestSpeakingSince else { return }
        guestSpeakingSince = nil
        onExcludeUptimeSpan?(since, ProcessInfo.processInfo.systemUptime + 0.3)
    }

    private func publishGuestCheck() {
        guard let current = guestCheck else { return }
        switch current.context {
        case .room(let peerId): setRoomJoinPhase(.roomCheck(peerId: peerId, current.check))
        case .sync: setSyncPhase(.roomCheck(current.check))
        }
    }

    private func endGuestRoomCheck() {
        guestFallbackWork?.cancel()
        guestFallbackWork = nil
        closeGuestSpeakingSpan()
        if guestCheck != nil { chimePlayer.stop() }
        guestCheck = nil
    }

    private func checkSharingIsOpen() async throws {
        guard await MainActor.run(body: { !self.voiceSharing.isShut() }) else { throw CollabError.cancelled }
    }

    private func awaitSelection(_ review: VoiceprintSyncReview) async -> (pull: [VoiceprintSyncCard], push: [VoiceprintSyncCard])? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.syncTask != nil else {
                    continuation.resume(returning: nil)
                    return
                }
                self.voiceSharing.ask(review) { continuation.resume(returning: $0) }
                if self.voiceSharing.isWaiting { self.setSyncPhase(.review(review)) }
            }
        }
    }

    /// From the review checklist: which incoming profiles to keep and which of ours to send.
    func applyVoiceprintSync(pullIds: Set<String>, pushIds: Set<String>) {
        guard case .review = store?.voiceprintSyncPhase else { return }
        // Shut meanwhile: nothing is taken or sent, and the names leave the screen.
        if !voiceSharing.choose(pullIds: pullIds, pushIds: pushIds) { cancelVoiceprintSync() }
    }

    /// People & Voices was locked, or the user called sharing off: nothing more is taken or sent,
    /// neither where this Mac asked nor where it was asked. The connections are closed before this
    /// returns. Main thread.
    func cancelVoiceprintSync() {
        endJoining()
        let ids = voiceHosts
        voiceHosts = []
        for id in ids {
            hostChannels[id]?.transport.close()
            pairings.remove(id: id)
            resolveApproval(id: id, with: .deny)
        }
    }

    /// Ends what this Mac asked another one for.
    private func endJoining() {
        if case .sync? = guestCheck?.context { endGuestRoomCheck() }
        voiceSharing.cancel()
        syncTransport?.close()
        syncTransport = nil
        syncTask?.cancel()
        syncTask = nil
        if store?.voiceprintSyncPhase != .idle { store?.voiceprintSyncPhase = .idle }
        reconcileStatus()
    }

    func shutdown() {
        cancelVoiceprintSync()
        cancelRoomJoin()
        roomManager?.shutdown()
        discovery.stop()
        discoveryRunning = false
        rawNearbySnapshot = .empty
        store?.nearbySnapshot = .empty
        store?.nearbyRooms = []
        republishNearbyAmbientListeners()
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
        let visible = FloatingOverlaySpaces.activeScreen()?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: visible.maxX - panel.frame.width - 14, y: visible.maxY - panel.frame.height - 10))
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func makePanel(store: AppStore) -> NSPanel {
        let panel = CollabPromptPanel(
            contentRect: NSRect(origin: .zero, size: CollabPairingPromptView.size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Sets the level too, so it comes before `adopt`.
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        FloatingOverlaySpaces.shared.adopt(panel, as: .chip)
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
