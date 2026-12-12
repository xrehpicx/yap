import CryptoKit
import Foundation

// MARK: - Nearby Ambient Listener Presence Model

/// A nearby Yap Mac currently advertising active Always-On Ambient listening over Bonjour/AWDL.
struct NearbyAmbientListener: Identifiable, Equatable, Sendable {
    /// Current Bonjour peer token (used to dial this Mac).
    var peerId: String
    /// Stable Collab device ID when known (Trusted Mac recognition or received from `ambientMuteAck`).
    var listenerDeviceId: String? = nil
    var displayName: String
    /// Ephemeral session token from the Bonjour TXT `ambSession` key (or `peerId` fallback).
    var sessionToken: String
    /// When this Mac first noticed this listening stretch (for `"since 2:41 PM"`).
    var firstSeenAt: Date
    var lastSeenAt: Date
    var isMutedByMe: Bool = false
    var isPendingMute: Bool = false
    var lastMuteError: String? = nil
    var isTalkMuteActive: Bool = false
    var muteScope: AmbientMuteScope? = nil
    var muteExpiresAt: Date? = nil
    var eraseAckAt: Date? = nil
    var lastErasedSegmentsCount: Int? = nil
    var isTrusted: Bool = false

    init(
        peerId: String,
        listenerDeviceId: String? = nil,
        displayName: String,
        sessionToken: String,
        firstSeenAt: Date? = nil,
        lastSeenAt: Date,
        isMutedByMe: Bool = false,
        isPendingMute: Bool = false,
        lastMuteError: String? = nil,
        isTalkMuteActive: Bool = false,
        muteScope: AmbientMuteScope? = nil,
        muteExpiresAt: Date? = nil,
        eraseAckAt: Date? = nil,
        lastErasedSegmentsCount: Int? = nil,
        isTrusted: Bool = false
    ) {
        self.peerId = peerId
        self.listenerDeviceId = listenerDeviceId
        self.displayName = displayName
        self.sessionToken = sessionToken
        self.firstSeenAt = firstSeenAt ?? lastSeenAt
        self.lastSeenAt = lastSeenAt
        self.isMutedByMe = isMutedByMe
        self.isPendingMute = isPendingMute
        self.lastMuteError = lastMuteError
        self.isTalkMuteActive = isTalkMuteActive
        self.muteScope = muteScope
        self.muteExpiresAt = muteExpiresAt
        self.eraseAckAt = eraseAckAt
        self.lastErasedSegmentsCount = lastErasedSegmentsCount
        self.isTrusted = isTrusted
    }

    var id: String { peerId }

    func confirms(_ ack: AmbientMuteAck) -> Bool {
        // A blank token is valid only for a peer that never advertised a session.
        ack.active && (ack.sessionToken == sessionToken || (ack.sessionToken.isEmpty && sessionToken == peerId))
    }

    var canPromptForMute: Bool {
        !isMutedByMe && !isPendingMute && lastMuteError == nil && muteScope != .always
    }

    /// Confirmed muted on the listener (ack received, not pending, no delivery error).
    var isConfirmedMuted: Bool {
        isMutedByMe && !isPendingMute && lastMuteError == nil
    }
}

/// Read-only summary of one nearby peer who self-muted from this Mac's Ambient listener.
struct AmbientMutedPeerSummary: Identifiable, Equatable, Sendable {
    var id: String
    var displayName: String
    var since: Date
    var scope: AmbientMuteScope
    var expiresAt: Date? = nil
    var didEraseRecent: Bool = false
}

/// Short transient notice shown in the status rail for ~4 s when a nearby Ambient listener stops.
struct NearbyAmbientStoppedNotice: Equatable, Sendable {
    var displayName: String
    var stoppedAt: Date
}

/// Stabilize only the Ambient UI. Never keep a stale endpoint available for dialing.
/// Missing Bonjour results (including a browser restart) are not evidence of a stop.
struct NearbyAmbientPresence {
    static let grace: TimeInterval = 5
    static let noticeDuration: TimeInterval = 4
    private var peers: [String: NearbyPeer] = [:]
    private var deadlines: [String: Date] = [:]
    private var inactiveSince: [String: Date] = [:]
    private(set) var notice: NearbyAmbientStoppedNotice?

    var nextDeadline: Date? {
        let dismissal = notice?.stoppedAt.addingTimeInterval(Self.noticeDuration)
        return [deadlines.values.min(), dismissal].compactMap { $0 }.min()
    }

    mutating func update(_ snapshot: NearbySnapshot, now: Date) -> [NearbyPeer] {
        guard snapshot.isBrowsing, !snapshot.permissionDenied else {
            self = Self()
            return []
        }
        let compatible = snapshot.peers.filter(\.isCompatible)
        let active = compatible.filter(\.isAmbientListening)
        let liveIDs = Set(active.map(\.id))
        let sessions = Set(active.compactMap(\.ambientSessionToken))
        for var peer in active {
            // Preserve the listening stretch through a partial TXT refresh.
            if peer.ambientSessionToken == nil { peer.ambientSessionToken = peers[peer.id]?.ambientSessionToken }
            if peer.displayName == nil { peer.displayName = peers[peer.id]?.displayName }
            peers[peer.id] = peer
            deadlines[peer.id] = nil
            inactiveSince[peer.id] = nil
        }
        var stopped: NearbyPeer?
        for (id, peer) in peers where !liveIDs.contains(id) {
            // Advertised peer IDs rotate every 15 minutes. Do not retain a ghost row
            // for a stretch now advertised under another token or transfer its trust.
            let rotated = peer.ambientSessionToken.map(sessions.contains) == true
            let inactive = compatible.contains { $0.id == id && !$0.isAmbientListening }
            if inactive && inactiveSince[id] == nil { inactiveSince[id] = now }
            if !inactive { inactiveSince[id] = nil }
            let deadline = deadlines[id] ?? now.addingTimeInterval(Self.grace)
            if !rotated && now < deadline {
                deadlines[id] = deadline
                continue
            }
            if !rotated, let since = inactiveSince[id], now.timeIntervalSince(since) >= Self.grace {
                stopped = peer
            }
            inactiveSince[id] = nil
            peers[id] = nil
            deadlines[id] = nil
        }
        if !peers.isEmpty || (notice.map { now.timeIntervalSince($0.stoppedAt) >= Self.noticeDuration } ?? false) {
            notice = nil
        } else if let stopped {
            notice = NearbyAmbientStoppedNotice(displayName: stopped.displayName ?? "Nearby Mac", stoppedAt: now)
        }
        return peers.values.sorted { $0.id < $1.id }
    }
}

/// Pending request waiting for the user to finish a 5-second Voice ID check or switch to Talk-mute.
struct NearbyAmbientVoiceCheckRequest: Identifiable, Equatable, Sendable {
    var id = UUID()
    /// Peer IDs to mute once enrollment finishes (empty means all currently listening peers).
    var peerIds: [String]
    var primaryDisplayName: String
    var scope: AmbientMuteScope
    var eraseLastSeconds: Double? = nil

    enum DeliveryStatus { case pending, confirmed, unconfirmed }

    func deliveryStatus(in listeners: [NearbyAmbientListener]) -> DeliveryStatus {
        let targets = listeners.filter { peerIds.contains($0.peerId) }
        guard !targets.isEmpty, targets.count == peerIds.count else { return .unconfirmed }
        if targets.contains(where: \.isPendingMute) { return .pending }
        return targets.allSatisfy { $0.isConfirmedMuted && $0.muteScope == scope } ? .confirmed : .unconfirmed
    }
}

/// Live state of the 5-second inline voice check sheet/popover.
enum NearbyAmbientQuickVoiceCheckState: Equatable, Sendable {
    case choose
    case recording(startedAt: Date, duration: TimeInterval, level: Double)
    case processing
    case enrolled
    case failed(String)
}

// MARK: - Persistent "Always Mute Me Around <Listener>" Store

/// Local preference remembering a listener around whom this Mac should automatically self-mute
/// whenever that listener starts Ambient again.
struct AmbientAlwaysMutePreference: Codable, Equatable, Sendable {
    /// Stable listener key: `listenerDeviceId` (lowercased UUID) once learned, or Bonjour `peerId` fallback.
    var listenerId: String
    /// Display name at the time the preference was saved (for UX and fallback matching).
    var displayName: String
    /// Optional Bonjour host tag (`hk`) if the listener wasn't a Trusted Mac yet.
    var lastKnownPeerId: String? = nil
    var createdAt: Date
}

/// Owner-only JSON store (`~/Library/Application Support/yap/collab/ambient_always_mute.json`, mode 0600)
/// for peer-side `"Always mute me around <listener>"` preferences.
final class AmbientAlwaysMuteStore: @unchecked Sendable {
    static let fileName = "ambient_always_mute.json"

    let url: URL
    private let lock = NSLock()
    private var entries: [AmbientAlwaysMutePreference]

    init(directory: URL = CollabStorage.defaultDirectory) {
        url = directory.appendingPathComponent(Self.fileName)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([AmbientAlwaysMutePreference].self, from: data)
        {
            entries = decoded.filter { !$0.listenerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        } else {
            entries = []
        }
    }

    var all: [AmbientAlwaysMutePreference] {
        lock.lock()
        defer { lock.unlock() }
        return entries.sorted { $0.createdAt > $1.createdAt }
    }

    func matches(deviceId: String?, peerId: String) -> AmbientAlwaysMutePreference? {
        lock.lock()
        defer { lock.unlock() }
        let normDevice = deviceId?.lowercased()
        let normPeer = peerId.lowercased()
        if let normDevice,
           let hit = entries.first(where: { $0.listenerId.lowercased() == normDevice })
        {
            return hit
        }
        return entries.first {
            $0.listenerId.lowercased() == normPeer
                || $0.lastKnownPeerId?.lowercased() == normPeer
        }
    }

    /// Saves or updates an always-mute preference. If an earlier placeholder existed under `peerId`
    /// and we now know `listenerDeviceId`, upgrades it cleanly in place.
    func setAlwaysMute(listenerId: String, displayName: String, peerId: String? = nil, now: Date = Date()) {
        let cleanId = listenerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanId.isEmpty else { return }
        let cleanPeer = peerId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanName = CollabNames.sanitize(displayName)
        let finalName = cleanName.isEmpty ? "Nearby Mac" : cleanName

        lock.lock()
        // Deduplicate any prior entry stored under the ephemeral peerId when upgrading to deviceId.
        if let cleanPeer, cleanPeer != cleanId {
            entries.removeAll { $0.listenerId.lowercased() == cleanPeer }
        }
        if let idx = entries.firstIndex(where: { $0.listenerId.lowercased() == cleanId }) {
            entries[idx].displayName = finalName
            if let cleanPeer { entries[idx].lastKnownPeerId = cleanPeer }
        } else {
            entries.append(AmbientAlwaysMutePreference(
                listenerId: cleanId,
                displayName: finalName,
                lastKnownPeerId: cleanPeer,
                createdAt: now
            ))
        }
        let snapshot = entries
        lock.unlock()
        persist(snapshot)
    }

    func remove(deviceId: String?, peerId: String?) {
        let normDevice = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normPeer = peerId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        let before = entries.count
        entries.removeAll { entry in
            let id = entry.listenerId.lowercased()
            let lp = entry.lastKnownPeerId?.lowercased()
            if let normDevice, id == normDevice { return true }
            if let normPeer, id == normPeer || lp == normPeer { return true }
            return false
        }
        let changed = entries.count != before
        let snapshot = entries
        lock.unlock()
        if changed { persist(snapshot) }
    }

    private func persist(_ snapshot: [AmbientAlwaysMutePreference]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        do {
            try CollabStorage.writeSecure(data, to: url)
        } catch {
            Log.info("collab: could not save ambient always-mute prefs (\(error.localizedDescription))")
        }
    }
}

// MARK: - Unpaired Privacy Rate Limiter

/// Sliding-window rate limiter protecting the listener from floods over the unpaired `.ambientPrivacy`
/// channel. Keys are proven Noise static public keys (`CollabPeerInfo.limiterKey`).
final class AmbientPrivacyRateLimiter: @unchecked Sendable {
    enum Kind: Sendable {
        case muteRequest
        case vadSpan
    }

    static let windowSeconds: TimeInterval = 60
    static let maxMuteRequestsPerPeer = 12
    static let maxVadSpansPerPeer = 60
    static let maxGlobalEvents = 180

    private let lock = NSLock()
    private let now: () -> Date
    private var muteHistory: [String: [Date]] = [:]
    private var vadHistory: [String: [Date]] = [:]
    private var globalHistory: [Date] = []

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    func allow(peerKey: String, kind: Kind) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let t = now()
        let cutoff = t.addingTimeInterval(-Self.windowSeconds)

        globalHistory.removeAll { $0 < cutoff }
        guard globalHistory.count < Self.maxGlobalEvents else { return false }

        switch kind {
        case .muteRequest:
            var list = muteHistory[peerKey] ?? []
            list.removeAll { $0 < cutoff }
            guard list.count < Self.maxMuteRequestsPerPeer else {
                muteHistory[peerKey] = list
                return false
            }
            list.append(t)
            muteHistory[peerKey] = list
        case .vadSpan:
            var list = vadHistory[peerKey] ?? []
            list.removeAll { $0 < cutoff }
            guard list.count < Self.maxVadSpansPerPeer else {
                vadHistory[peerKey] = list
                return false
            }
            list.append(t)
            vadHistory[peerKey] = list
        }
        globalHistory.append(t)
        return true
    }
}

// MARK: - Zero-Pairing-Barrier Ambient Privacy Wire Engine

/// Runs one-way, strictly privacy-reducing Ambient self-mute / VAD-span exchanges over a
/// Noise-encrypted `CollabSecureChannel` without requiring pairing codes or Trusted Mac status.
///
/// Security invariants:
/// - Frame payloads are capped at `CollabProtocolConstants.maxAmbientPrivacyPayload` (16 KB + tag).
/// - All peer identities are bound to `peer.deviceId` proven during Noise + `exchangeHello`.
/// - Only `.ambientMuteRequest`, `.ambientVadSpan`, `.clockPing`, and `.bye` are accepted; any
///   attempt to request transcripts, voiceprints, or room state closes the channel immediately.
/// - Rate-limited per Noise static key and globally via `AmbientPrivacyRateLimiter`.
enum AmbientPrivacyEngine {
    static let idleTimeout: TimeInterval = 8.0
    static let maxMessagesPerConnection = 16

    /// Listener-side handler for an inbound `.ambientPrivacy` connection.
    static func serve(
        channel: CollabSecureChannel,
        peer: CollabPeerInfo,
        listenerDeviceId: String,
        sessionTokenProvider: @escaping @Sendable () -> String,
        rateLimiter: AmbientPrivacyRateLimiter,
        onMuteRequest: @escaping @Sendable (AmbientMuteRequest, String) async -> AmbientMuteAck,
        onVadSpan: @escaping @Sendable (AmbientVadSpan, Double) -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) async {
        // Enforce tight frame cap before reading any untrusted payload.
        await channel.setMaxPayload(CollabProtocolConstants.maxAmbientPrivacyPayload + NoiseXXSession.tagLength)
        defer { Task { await channel.close() } }

        for _ in 0..<maxMessagesPerConnection {
            let frame: (type: UInt8, flags: UInt8, payload: Data)
            do {
                frame = try await channel.receiveFrame(timeout: idleTimeout)
            } catch {
                return
            }
            guard frame.type == CollabFrameType.control.rawValue,
                  frame.payload.count <= CollabProtocolConstants.maxAmbientPrivacyPayload,
                  let message = try? CollabMessage.decode(frame.payload)
            else {
                return
            }

            switch message {
            case .ambientMuteRequest(let raw):
                guard rateLimiter.allow(peerKey: peer.limiterKey, kind: .muteRequest) else {
                    try? await channel.send(.bye(reason: "Rate limit exceeded."))
                    return
                }
                let t = now()
                guard let sanitized = raw.sanitized(authenticatedPeerId: peer.deviceId, now: t) else {
                    try? await channel.send(.bye(reason: "Invalid mute request."))
                    return
                }
                let token = sessionTokenProvider()
                let ack = await onMuteRequest(sanitized, token)
                let stampedAck = AmbientMuteAck(
                    listenerPeerId: listenerDeviceId,
                    sessionToken: ack.sessionToken.isEmpty ? token : ack.sessionToken,
                    active: ack.active,
                    expiresAt: ack.expiresAt,
                    erasedSegmentsCount: ack.erasedSegmentsCount
                )
                do {
                    try await channel.send(.ambientMuteAck(stampedAck))
                } catch {
                    return
                }

            case .ambientVadSpan(let raw):
                guard rateLimiter.allow(peerKey: peer.limiterKey, kind: .vadSpan) else {
                    try? await channel.send(.bye(reason: "Rate limit exceeded."))
                    return
                }
                let t = now()
                guard let sanitized = raw.sanitized(
                    authenticatedPeerId: peer.deviceId,
                    clockOffsetSeconds: 0,
                    nowWallClock: t.timeIntervalSince1970
                ) else {
                    continue
                }
                onVadSpan(sanitized, 0)

            case .clockPing(let ping):
                let recv = CollabMonotonicClock.nowNanoseconds()
                let pong = CollabClockPong(sequence: ping.sequence, t0: ping.t0, t1: recv, t2: CollabMonotonicClock.nowNanoseconds())
                try? await channel.send(.clockPong(pong))

            case .bye:
                return

            default:
                // Strictly one-way privacy-reducing: reject any other control message immediately.
                try? await channel.send(.bye(reason: "Unsupported message on ambient privacy channel."))
                return
            }
        }
    }

    /// Peer-side client: sends one `ambientMuteRequest` over `channel` and awaits `ambientMuteAck`.
    static func sendMuteRequest(
        _ request: AmbientMuteRequest,
        channel: CollabSecureChannel,
        timeout: TimeInterval = 8.0
    ) async throws -> AmbientMuteAck {
        try await channel.send(.ambientMuteRequest(request))
        let reply = try await channel.receiveMessage(timeout: timeout)
        switch reply {
        case .ambientMuteAck(let ack):
            try? await channel.send(.bye(reason: nil))
            await channel.close()
            return ack
        case .bye(let reason):
            await channel.close()
            throw CollabError.denied(reason)
        default:
            await channel.close()
            throw CollabError.unexpectedMessage(reply.kind)
        }
    }

    /// Peer-side client: sends one or more `ambientVadSpan` windows and closes cleanly.
    static func sendVadSpans(
        _ spans: [AmbientVadSpan],
        channel: CollabSecureChannel
    ) async throws {
        for span in spans {
            try await channel.send(.ambientVadSpan(span))
        }
        try? await channel.send(.bye(reason: nil))
        await channel.close()
    }
}

// MARK: - Listener-Side Active Muted-Peer Registry

/// One nearby peer currently muted on this listener's Ambient recording pipeline.
struct AmbientMutedPeer: Equatable, Sendable {
    struct WallClockSpan: Equatable, Sendable {
        var start: Double
        var end: Double

        var duration: Double { max(0, end - start) }
    }

    var peerId: String
    var displayName: String
    /// L2-normalized WeSpeaker embedding (nil when the peer has no enrolled Voice ID yet).
    var embedding: [Float]?
    var scope: AmbientMuteScope
    var expiresAt: Date?
    var sessionToken: String?
    var vadSpans: [WallClockSpan]
    var createdAt: Date
    var updatedAt: Date
    var didEraseRecent: Bool = false

    init(
        peerId: String,
        displayName: String,
        embedding: [Float]?,
        scope: AmbientMuteScope,
        expiresAt: Date?,
        sessionToken: String?,
        vadSpans: [WallClockSpan],
        createdAt: Date? = nil,
        updatedAt: Date,
        didEraseRecent: Bool = false
    ) {
        self.peerId = peerId
        self.displayName = displayName
        self.embedding = embedding
        self.scope = scope
        self.expiresAt = expiresAt
        self.sessionToken = sessionToken
        self.vadSpans = vadSpans
        self.createdAt = createdAt ?? updatedAt
        self.updatedAt = updatedAt
        self.didEraseRecent = didEraseRecent
    }

    func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }
}

/// Thread-safe registry owned by `AmbientRecordingController` tracking nearby peers who have muted
/// themselves from Ambient recording. Automatically prunes expired entries and publishes active
/// peer display names for the listener's UI.
final class AmbientMutedPeerRegistry: @unchecked Sendable {
    /// Privacy-safe 60% confidence cosine threshold (`0.38` → `SpeakerMatchSuggestion.percent(forCosine: 0.38) == 60`,
    /// vs `0.62` / 84% for speaker naming) — errs on the side of protecting a muted peer's privacy
    /// while guarding `"YOU"` and clearly-matched non-muted enrolled speakers from false muting.
    static let voiceprintRecallThreshold: Float = 0.38
    static let voiceprintRecallConfidencePercent: Int = 60
    /// Smart false-positive guard: if a speaker matches a different, non-muted enrolled voiceprint
    /// at `>= 0.62` AND at least `0.10` higher than the muted peer score, do not mute them.
    static let nonMutedOverrideThreshold: Float = 0.62
    static let nonMutedOverrideMargin: Float = 0.10
    /// Wall-clock padding around fallback VAD spans (`±0.35 s`) to absorb network/clock jitter.
    static let vadSpanPaddingSeconds: Double = 0.35
    /// Retain VAD spans long enough for both active slices and 15-minute retroactive erasures.
    static let maxVadSpanRetentionSeconds: TimeInterval = 20 * 60
    static let maxVadSpansPerPeer = 256

    private let lock = NSLock()
    private let nowProvider: () -> Date
    private var peers: [String: AmbientMutedPeer] = [:]
    private var lastPublishedNames: [String] = []

    /// Fired whenever the sorted list of active muted peer display names changes.
    var onMutedPeersChanged: (([String]) -> Void)?

    init(now: @escaping () -> Date = Date.init) {
        self.nowProvider = now
    }

    @discardableResult
    func upsertMute(
        request: AmbientMuteRequest,
        sessionToken: String? = nil,
        now: Date? = nil
    ) -> AmbientMutedPeer? {
        let t = now ?? nowProvider()
        let key = request.peerId.lowercased()
        let (result, changedNames): (AmbientMutedPeer?, [String]?) = {
            lock.lock()
            defer { lock.unlock() }
            pruneExpiredLocked(at: t)
            guard request.active else {
                peers.removeValue(forKey: key)
                return (nil, computeChangedNamesLocked())
            }
            let expires = request.scope.resolvedExpiry(requested: request.expiresAt, now: t)
            if let expires, expires <= t {
                peers.removeValue(forKey: key)
                return (nil, computeChangedNamesLocked())
            }
            let normalizedEmb: [Float]? = request.voiceprintEmbedding.flatMap { raw in
                let u = SpeakerVoiceprintStore.normalize(raw)
                return u.isEmpty ? nil : u
            }
            let existingSpans = peers[key]?.vadSpans ?? []
            let existingCreatedAt = peers[key]?.createdAt ?? t
            let existingErased = peers[key]?.didEraseRecent ?? false
            let entry = AmbientMutedPeer(
                peerId: request.peerId,
                displayName: request.displayName,
                embedding: normalizedEmb ?? peers[key]?.embedding,
                scope: request.scope,
                expiresAt: expires,
                sessionToken: sessionToken ?? peers[key]?.sessionToken,
                vadSpans: existingSpans,
                createdAt: existingCreatedAt,
                updatedAt: t,
                didEraseRecent: existingErased || ((request.eraseLastSeconds ?? 0) > 0)
            )
            peers[key] = entry
            return (entry, computeChangedNamesLocked())
        }()
        if let changedNames { onMutedPeersChanged?(changedNames) }
        return result
    }

    func removeMute(peerId: String, now: Date? = nil) {
        let t = now ?? nowProvider()
        let key = peerId.lowercased()
        let changedNames: [String]? = {
            lock.lock()
            defer { lock.unlock() }
            pruneExpiredLocked(at: t)
            peers.removeValue(forKey: key)
            return computeChangedNamesLocked()
        }()
        if let changedNames { onMutedPeersChanged?(changedNames) }
    }

    /// Records a fallback speech window for an actively muted peer (used when the peer has no
    /// Voice ID yet). Spans are shifted by `clockOffsetSeconds`, merged, and retention-capped.
    @discardableResult
    func recordVadSpan(
        peerId: String,
        startWallClock: Double,
        endWallClock: Double,
        clockOffsetSeconds: Double = 0,
        now: Date? = nil
    ) -> Bool {
        let t = now ?? nowProvider()
        let key = peerId.lowercased()
        guard startWallClock.isFinite, endWallClock.isFinite, clockOffsetSeconds.isFinite,
              endWallClock >= startWallClock
        else { return false }

        let shiftedStart = startWallClock + clockOffsetSeconds
        let shiftedEnd = min(endWallClock + clockOffsetSeconds, shiftedStart + AmbientVadSpan.maxDurationSeconds)
        let retentionCutoff = t.timeIntervalSince1970 - Self.maxVadSpanRetentionSeconds

        let changedNames: [String]?
        let accepted: Bool
        lock.lock()
        pruneExpiredLocked(at: t)
        if var entry = peers[key] {
            var spans = entry.vadSpans.filter { $0.end >= retentionCutoff }
            spans.append(AmbientMutedPeer.WallClockSpan(start: shiftedStart, end: shiftedEnd))
            spans = Self.mergeWallClockSpans(spans)
            if spans.count > Self.maxVadSpansPerPeer {
                spans = Array(spans.suffix(Self.maxVadSpansPerPeer))
            }
            entry.vadSpans = spans
            entry.updatedAt = t
            peers[key] = entry
            accepted = true
        } else {
            accepted = false
        }
        changedNames = computeChangedNamesLocked()
        lock.unlock()
        if let changedNames { onMutedPeersChanged?(changedNames) }
        return accepted
    }

    /// Clears `.session`-scoped mutes when an Ambient listening session ends or rotates.
    func clearSessionScopedMutes(forSessionToken token: String? = nil, now: Date? = nil) {
        let t = now ?? nowProvider()
        let changedNames: [String]? = {
            lock.lock()
            defer { lock.unlock() }
            pruneExpiredLocked(at: t)
            peers = peers.filter { _, entry in
                guard entry.scope == .session else { return true }
                if let token, let existing = entry.sessionToken {
                    return existing != token
                }
                return false
            }
            return computeChangedNamesLocked()
        }()
        if let changedNames { onMutedPeersChanged?(changedNames) }
    }

    func pruneExpired(now: Date? = nil) {
        let t = now ?? nowProvider()
        let changedNames: [String]? = {
            lock.lock()
            defer { lock.unlock() }
            pruneExpiredLocked(at: t)
            return computeChangedNamesLocked()
        }()
        if let changedNames { onMutedPeersChanged?(changedNames) }
    }

    func activeMutedPeers(now: Date? = nil) -> [AmbientMutedPeer] {
        let t = now ?? nowProvider()
        let (snapshot, changedNames): ([AmbientMutedPeer], [String]?) = {
            lock.lock()
            defer { lock.unlock() }
            pruneExpiredLocked(at: t)
            let list = peers.values.sorted {
                if $0.displayName.caseInsensitiveCompare($1.displayName) != .orderedSame {
                    return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                }
                return $0.peerId < $1.peerId
            }
            return (list, computeChangedNamesLocked())
        }()
        if let changedNames { onMutedPeersChanged?(changedNames) }
        return snapshot
    }

    func activeMutedPeerNames(now: Date? = nil) -> [String] {
        activeMutedPeers(now: now).map(\.displayName)
    }

    func activeMutedPeerSummaries(now: Date? = nil) -> [AmbientMutedPeerSummary] {
        activeMutedPeers(now: now).map { peer in
            AmbientMutedPeerSummary(
                id: peer.peerId,
                displayName: peer.displayName,
                since: peer.createdAt,
                scope: peer.scope,
                expiresAt: peer.expiresAt,
                didEraseRecent: peer.didEraseRecent
            )
        }
    }

    func vadSpans(for peerId: String, now: Date? = nil) -> [AmbientMutedPeer.WallClockSpan] {
        let t = now ?? nowProvider()
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(at: t)
        return peers[peerId.lowercased()]?.vadSpans ?? []
    }

    func peer(for peerId: String, now: Date? = nil) -> AmbientMutedPeer? {
        let t = now ?? nowProvider()
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(at: t)
        return peers[peerId.lowercased()]
    }

    // MARK: Voiceprint & VAD Matching

    /// Evaluates whether a speaker matches any active muted peer at `>= 60%` confidence
    /// (`cosine >= 0.38`, checking both the peer's transmitted embedding AND any locally enrolled
    /// voiceprint matching that muted peer's name), while:
    /// 1. **Never** muting `"YOU"` / the listener's own voiceprint.
    /// 2. **Smart false-positive guard:** if the speaker matches a *different*, non-muted enrolled
    ///    voiceprint clearly better (`otherScore >= 0.62 && otherScore >= mutedScore + 0.10`),
    ///    treating them as that other person rather than falsely muting them.
    static func matchMutedPeer(
        speakerId: String,
        isYou: Bool,
        embedding: [Float]?,
        mutedPeers: [AmbientMutedPeer],
        selfVoiceprint: [Float]?,
        enrolledVoiceprints: [SpeakerVoiceprintStore.Entry] = [],
        threshold: Float = voiceprintRecallThreshold
    ) -> AmbientMutedPeer? {
        let effectiveSelf = selfVoiceprint ?? SpeakerVoiceprintStore.selfEntry(in: enrolledVoiceprints)?.centroid
        let unitSelf: [Float]? = effectiveSelf.flatMap { raw in
            let u = SpeakerVoiceprintStore.normalize(raw)
            return u.isEmpty ? nil : u
        }
        guard let rawEmb = embedding, !rawEmb.isEmpty else {
            return nil
        }
        let unitEmb = SpeakerVoiceprintStore.normalize(rawEmb)
        guard !unitEmb.isEmpty else { return nil }

        // If this speaker is explicitly tagged as YOU and we have no self-voiceprint to compare
        // against, protect the listener's own dedicated mic channel unconditionally.
        let isListenerYou = isYou || speakerId == "YOU"
        if isListenerYou && unitSelf == nil {
            return nil
        }

        let selfSim: Float? = unitSelf.flatMap { s in
            s.count == unitEmb.count ? SpeakerVoiceprintStore.cosine(unitEmb, s) : nil
        }

        // Pre-normalize non-self local enrolled voiceprints for muted-name boost & false-positive guard.
        let normalizedEnrolled: [(nameLower: String, unit: [Float])] = enrolledVoiceprints.compactMap { entry in
            guard !entry.isSelfProfile, entry.hasVoiceprint else { return nil }
            let u = SpeakerVoiceprintStore.normalize(entry.centroid)
            guard u.count == unitEmb.count else { return nil }
            return (entry.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), u)
        }

        let useDefaultConfidenceGate = abs(threshold - voiceprintRecallThreshold) < 1e-5
        var bestPeer: AmbientMutedPeer? = nil
        var bestSim: Float = -2.0

        for peer in mutedPeers {
            var peerBest: Float? = nil
            if let peerEmb = peer.embedding, peerEmb.count == unitEmb.count {
                peerBest = SpeakerVoiceprintStore.cosine(unitEmb, peerEmb)
            }
            // Also check any locally enrolled profile with the same name as this active muted peer.
            let peerNameLower = peer.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !peerNameLower.isEmpty {
                for local in normalizedEnrolled where local.nameLower == peerNameLower {
                    let s = SpeakerVoiceprintStore.cosine(unitEmb, local.unit)
                    peerBest = peerBest.map { max($0, s) } ?? s
                }
            }
            guard let sim = peerBest else { continue }
            let passesThreshold: Bool
            if useDefaultConfidenceGate {
                passesThreshold = sim >= (threshold - 1e-4)
                    && SpeakerMatchSuggestion.percent(forCosine: sim) >= voiceprintRecallConfidencePercent
            } else {
                passesThreshold = sim >= (threshold - 1e-4)
            }
            if passesThreshold, sim > bestSim {
                bestSim = sim
                bestPeer = peer
            }
        }
        guard let matched = bestPeer else { return nil }

        // 1. Self-protection: never mute the listener's own voice if this speaker is closer (or tied)
        //    to the listener's enrolled Voice ID than to the muted peer's voiceprint.
        if let selfSim, selfSim >= bestSim {
            return nil
        }
        if isListenerYou, let selfSim, selfSim >= (threshold - 1e-4) {
            return nil
        }

        // 2. Smart false-positive guard at 60%: if the listener has other enrolled non-muted
        //    voiceprints and this speaker clearly matches a different non-muted person
        //    (`otherScore >= 0.62 && otherScore >= mutedScore + 0.10`), do NOT mute them.
        if !normalizedEnrolled.isEmpty {
            let mutedNameSet = Set(mutedPeers.map {
                $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }.filter { !$0.isEmpty })

            for local in normalizedEnrolled {
                if mutedNameSet.contains(local.nameLower) { continue }
                // Skip if this local profile is actually the same person saved under a nickname.
                if let matchedEmb = matched.embedding,
                   matchedEmb.count == local.unit.count,
                   SpeakerVoiceprintStore.cosine(local.unit, matchedEmb) >= 0.70
                {
                    continue
                }
                let otherScore = SpeakerVoiceprintStore.cosine(unitEmb, local.unit)
                if otherScore >= nonMutedOverrideThreshold,
                   otherScore >= bestSim + nonMutedOverrideMargin
                {
                    return nil
                }
            }
        }

        return matched
    }

    /// Evaluates whether a speaker matches a single target peer (embedding and/or local enrolled
    /// voiceprint matching `targetDisplayName`), honoring self-protection and non-muted guards.
    static func matchesTargetEmbedding(
        speakerId: String,
        isYou: Bool,
        embedding: [Float]?,
        targetEmbedding: [Float]?,
        targetDisplayName: String = "",
        selfVoiceprint: [Float]?,
        enrolledVoiceprints: [SpeakerVoiceprintStore.Entry] = [],
        threshold: Float = voiceprintRecallThreshold
    ) -> Bool {
        let unitTarget: [Float]? = targetEmbedding.flatMap { raw in
            let u = SpeakerVoiceprintStore.normalize(raw)
            return u.isEmpty ? nil : u
        }
        guard unitTarget != nil || !targetDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let synthetic = AmbientMutedPeer(
            peerId: "target",
            displayName: targetDisplayName,
            embedding: unitTarget,
            scope: .session,
            expiresAt: nil,
            sessionToken: nil,
            vadSpans: [],
            updatedAt: Date()
        )
        return matchMutedPeer(
            speakerId: speakerId,
            isYou: isYou,
            embedding: embedding,
            mutedPeers: [synthetic],
            selfVoiceprint: selfVoiceprint,
            enrolledVoiceprints: enrolledVoiceprints,
            threshold: threshold
        ) != nil
    }

    /// Evaluates whether `[wallClockStart, wallClockEnd]` overlaps any muted peer's padded VAD span
    /// (`±0.35 s`). Protects explicit `"YOU"` / strongly self-matched speakers from false drops.
    static func matchMutedVadSpan(
        wallClockStart: Double,
        wallClockEnd: Double,
        speakerId: String,
        isYou: Bool,
        speakerEmbedding: [Float]?,
        mutedPeers: [AmbientMutedPeer],
        selfVoiceprint: [Float]?,
        padding: Double = vadSpanPaddingSeconds
    ) -> AmbientMutedPeer? {
        if isYou || speakerId == "YOU" { return nil }
        if let emb = speakerEmbedding, let selfEmb = selfVoiceprint {
            let u1 = SpeakerVoiceprintStore.normalize(emb)
            let u2 = SpeakerVoiceprintStore.normalize(selfEmb)
            if !u1.isEmpty, u1.count == u2.count, SpeakerVoiceprintStore.cosine(u1, u2) >= 0.62 {
                return nil
            }
        }
        for peer in mutedPeers where !peer.vadSpans.isEmpty {
            for span in peer.vadSpans {
                let lo = span.start - padding
                let hi = span.end + padding
                if wallClockEnd >= lo && wallClockStart <= hi {
                    return peer
                }
            }
        }
        return nil
    }

    func matchMutedPeer(
        speakerId: String,
        isYou: Bool,
        embedding: [Float]?,
        selfVoiceprint: [Float]?,
        enrolledVoiceprints: [SpeakerVoiceprintStore.Entry] = [],
        now: Date? = nil
    ) -> AmbientMutedPeer? {
        Self.matchMutedPeer(
            speakerId: speakerId,
            isYou: isYou,
            embedding: embedding,
            mutedPeers: activeMutedPeers(now: now),
            selfVoiceprint: selfVoiceprint,
            enrolledVoiceprints: enrolledVoiceprints
        )
    }

    func matchMutedVadSpan(
        wallClockStart: Double,
        wallClockEnd: Double,
        speakerId: String,
        isYou: Bool,
        speakerEmbedding: [Float]?,
        selfVoiceprint: [Float]?,
        now: Date? = nil
    ) -> AmbientMutedPeer? {
        Self.matchMutedVadSpan(
            wallClockStart: wallClockStart,
            wallClockEnd: wallClockEnd,
            speakerId: speakerId,
            isYou: isYou,
            speakerEmbedding: speakerEmbedding,
            mutedPeers: activeMutedPeers(now: now),
            selfVoiceprint: selfVoiceprint
        )
    }

    static func mergeWallClockSpans(_ spans: [AmbientMutedPeer.WallClockSpan], maxGap: Double = 0.25) -> [AmbientMutedPeer.WallClockSpan] {
        guard !spans.isEmpty else { return [] }
        let sorted = spans.sorted { $0.start < $1.start }
        var out: [AmbientMutedPeer.WallClockSpan] = [sorted[0]]
        for span in sorted.dropFirst() {
            if span.start <= out[out.count - 1].end + maxGap {
                out[out.count - 1].end = max(out[out.count - 1].end, span.end)
            } else {
                out.append(span)
            }
        }
        return out
    }

    private func pruneExpiredLocked(at now: Date) {
        peers = peers.filter { !$0.value.isExpired(at: now) }
    }

    private func computeChangedNamesLocked() -> [String]? {
        let names = peers.values
            .sorted {
                if $0.displayName.caseInsensitiveCompare($1.displayName) != .orderedSame {
                    return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                }
                return $0.peerId < $1.peerId
            }
            .map(\.displayName)
        guard names != lastPublishedNames else { return nil }
        lastPublishedNames = names
        return names
    }
}

// MARK: - Slice & Audio Scrubber

/// Scrubs muted peers' transcript turns, speaker metadata, and PCM audio spans (with smooth 15 ms
/// raised-cosine fade-in/out) BEFORE a slice is stitched, saved, summarized, or spooled to disk.
/// Replaced turns become zero-text, zero-audio redacted placeholder segments (`isPeerMutedRedaction = true`).
enum AmbientSliceScrubber {
    /// Raised-cosine fade edge duration around every zeroed audio span (`15 ms`).
    static let fadeDurationSeconds: Double = 0.015
    /// Synthetic speaker ID prefix for redacted placeholder turns (never enrolled or counted as a speaker).
    static let mutedSpeakerIdPrefix = "MUTED_PEER_"
    /// Consecutive redacted turns by the same muted peer within this gap collapse into one placeholder.
    static let consecutiveRedactionCollapseGapSeconds: Double = 5.0

    struct Result: Sendable {
        var doc: MeetingTranscriptDocument
        var primarySamples: [Float]
        var secondaryMicSamples: [Float]?
        var scrubbedSpeakerIds: Set<String>
        var removedSegmentCount: Int
        var zeroedSpans: [(start: Double, end: Double)]
        /// True when zero unmuted words remain after scrubbing (only redacted placeholders or nothing).
        var isAllSpeechMuted: Bool
    }

    static func mutedSpeakerId(for peerId: String) -> String {
        let clean = peerId.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return mutedSpeakerIdPrefix + (clean.isEmpty ? "unknown" : String(clean.prefix(48)))
    }

    /// Creates a zero-text, zero-words, zero-emotion redacted placeholder segment for a muted peer.
    static func makeRedactedPlaceholder(
        peerId: String,
        displayName: String,
        start: Double,
        end: Double,
        channel: MeetingChannel = .mixed
    ) -> MeetingSegment {
        let cleanName = CollabNames.sanitize(displayName)
        let label = cleanName.isEmpty ? "Nearby peer" : cleanName
        return MeetingSegment(
            speakerId: mutedSpeakerId(for: peerId),
            speakerLabel: label,
            start: max(0, start),
            end: max(max(0, start), end),
            text: "",
            words: [],
            channel: channel,
            isOverlap: false,
            isProvisional: false,
            emotion: nil,
            emotionScore: nil,
            isPeerMutedRedaction: true
        )
    }

    /// Collapses adjacent redacted placeholder turns by the same muted peer separated by
    /// `<= maxGapSeconds` (default `5.0 s`) into a single clean placeholder span.
    static func collapseConsecutiveRedactions(
        _ segments: [MeetingSegment],
        maxGapSeconds: Double = consecutiveRedactionCollapseGapSeconds
    ) -> [MeetingSegment] {
        guard !segments.isEmpty else { return [] }
        var out: [MeetingSegment] = []
        out.reserveCapacity(segments.count)
        for seg in segments {
            if seg.isPeerMuted,
               var prev = out.last,
               prev.isPeerMuted,
               (prev.speakerId == seg.speakerId
                   || prev.speakerLabel.caseInsensitiveCompare(seg.speakerLabel) == .orderedSame),
               seg.start - prev.end <= maxGapSeconds
            {
                prev.start = min(prev.start, seg.start)
                prev.end = max(prev.end, seg.end)
                prev.text = ""
                prev.words = []
                prev.emotion = nil
                prev.emotionScore = nil
                prev.isPeerMutedRedaction = true
                out[out.count - 1] = prev
            } else {
                out.append(seg)
            }
        }
        return out
    }

    /// Scrubs a finalized slice document + its PCM audio buffers against `mutedPeers`.
    static func scrubSlice(
        doc: MeetingTranscriptDocument,
        primarySamples: [Float],
        secondaryMicSamples: [Float]?,
        sliceWallClockStart: Double,
        sampleRate: Double = SealedAudioSlice.sampleRate,
        mutedPeers: [AmbientMutedPeer],
        selfVoiceprint: [Float]?,
        enrolledVoiceprints: [SpeakerVoiceprintStore.Entry] = []
    ) -> Result {
        guard !mutedPeers.isEmpty else {
            let words = wordCount(in: doc)
            return Result(
                doc: doc,
                primarySamples: primarySamples,
                secondaryMicSamples: secondaryMicSamples,
                scrubbedSpeakerIds: [],
                removedSegmentCount: 0,
                zeroedSpans: [],
                isAllSpeechMuted: words == 0
            )
        }

        let sliceDuration = Double(primarySamples.count) / max(1.0, sampleRate)
        let speakersById = Dictionary(doc.speakers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // 1. Voiceprint-matched muted speakers (entire speaker redacted, never enrolled).
        var voiceprintMutedPeersBySpeakerId: [String: AmbientMutedPeer] = [:]
        for spk in doc.speakers {
            if let matched = AmbientMutedPeerRegistry.matchMutedPeer(
                speakerId: spk.id,
                isYou: spk.isYou,
                embedding: spk.embedding,
                mutedPeers: mutedPeers,
                selfVoiceprint: selfVoiceprint,
                enrolledVoiceprints: enrolledVoiceprints
            ) {
                voiceprintMutedPeersBySpeakerId[spk.id] = matched
            }
        }

        // 2. Replace matched segments (voiceprint OR fallback wall-clock VAD spans) with zero-text
        //    redacted placeholders while preserving exact timing and unmuted turns.
        var outSegments: [MeetingSegment] = []
        outSegments.reserveCapacity(doc.segments.count)
        var removedCount = 0
        var zeroedSpans: [(start: Double, end: Double)] = []
        var scrubbedSpeakerIds = Set(voiceprintMutedPeersBySpeakerId.keys)

        for seg in doc.segments {
            if seg.isPeerMuted {
                outSegments.append(seg)
                continue
            }

            if let matchedPeer = voiceprintMutedPeersBySpeakerId[seg.speakerId] {
                removedCount += 1
                zeroedSpans.append((max(0, seg.start), min(sliceDuration, seg.end)))
                outSegments.append(makeRedactedPlaceholder(
                    peerId: matchedPeer.peerId,
                    displayName: matchedPeer.displayName,
                    start: seg.start,
                    end: seg.end,
                    channel: seg.channel
                ))
                continue
            }

            let spk = speakersById[seg.speakerId]
            let isYou = spk?.isYou ?? (seg.speakerId == "YOU")
            let segWallStart = sliceWallClockStart + seg.start
            let segWallEnd = sliceWallClockStart + seg.end

            if let vadPeer = AmbientMutedPeerRegistry.matchMutedVadSpan(
                wallClockStart: segWallStart,
                wallClockEnd: segWallEnd,
                speakerId: seg.speakerId,
                isYou: isYou,
                speakerEmbedding: spk?.embedding,
                mutedPeers: mutedPeers,
                selfVoiceprint: selfVoiceprint
            ) {
                // If word-level timestamps exist, strip only words overlapping the VAD span so
                // an adjacent unmuted turn merged into the same segment is preserved cleanly.
                if !seg.words.isEmpty {
                    var keptWords: [MeetingWord] = []
                    var strippedStart: Double? = nil
                    var strippedEnd: Double? = nil
                    for w in seg.words {
                        let wWallStart = sliceWallClockStart + w.start
                        let wWallEnd = sliceWallClockStart + w.end
                        let hit = AmbientMutedPeerRegistry.matchMutedVadSpan(
                            wallClockStart: wWallStart,
                            wallClockEnd: wWallEnd,
                            speakerId: seg.speakerId,
                            isYou: isYou,
                            speakerEmbedding: spk?.embedding,
                            mutedPeers: mutedPeers,
                            selfVoiceprint: selfVoiceprint
                        ) != nil
                        if hit {
                            zeroedSpans.append((max(0, w.start), min(sliceDuration, w.end)))
                            strippedStart = strippedStart.map { min($0, w.start) } ?? w.start
                            strippedEnd = strippedEnd.map { max($0, w.end) } ?? w.end
                        } else {
                            keptWords.append(w)
                        }
                    }
                    if keptWords.isEmpty {
                        removedCount += 1
                        scrubbedSpeakerIds.insert(seg.speakerId)
                        zeroedSpans.append((max(0, seg.start), min(sliceDuration, seg.end)))
                        outSegments.append(makeRedactedPlaceholder(
                            peerId: vadPeer.peerId,
                            displayName: vadPeer.displayName,
                            start: seg.start,
                            end: seg.end,
                            channel: seg.channel
                        ))
                    } else {
                        var trimmed = seg
                        trimmed.words = keptWords
                        trimmed.start = keptWords[0].start
                        trimmed.end = keptWords[keptWords.count - 1].end
                        trimmed.text = keptWords.map(\.text).joined(separator: " ")
                        if let s0 = strippedStart, let s1 = strippedEnd {
                            let placeholder = makeRedactedPlaceholder(
                                peerId: vadPeer.peerId,
                                displayName: vadPeer.displayName,
                                start: s0,
                                end: s1,
                                channel: seg.channel
                            )
                            if s0 < trimmed.start {
                                outSegments.append(placeholder)
                                outSegments.append(trimmed)
                            } else {
                                outSegments.append(trimmed)
                                outSegments.append(placeholder)
                            }
                        } else {
                            outSegments.append(trimmed)
                        }
                    }
                } else {
                    removedCount += 1
                    scrubbedSpeakerIds.insert(seg.speakerId)
                    zeroedSpans.append((max(0, seg.start), min(sliceDuration, seg.end)))
                    outSegments.append(makeRedactedPlaceholder(
                        peerId: vadPeer.peerId,
                        displayName: vadPeer.displayName,
                        start: seg.start,
                        end: seg.end,
                        channel: seg.channel
                    ))
                }
                continue
            }

            outSegments.append(seg)
        }

        // Collapse consecutive redacted turns by the same muted peer (within 5 s).
        let collapsedSegments = collapseConsecutiveRedactions(outSegments)

        // 3. Also zero any padded VAD span that falls inside this slice's wall-clock window
        //    even if ASR produced no words for it (ensures zero leaked speech in audio).
        let pad = AmbientMutedPeerRegistry.vadSpanPaddingSeconds
        for peer in mutedPeers where !peer.vadSpans.isEmpty {
            for span in peer.vadSpans {
                let localStart = (span.start - pad) - sliceWallClockStart
                let localEnd = (span.end + pad) - sliceWallClockStart
                let clampedStart = max(0, localStart)
                let clampedEnd = min(sliceDuration, localEnd)
                if clampedEnd > clampedStart {
                    zeroedSpans.append((clampedStart, clampedEnd))
                }
            }
        }

        // 4. Rebuild document metadata strictly from unmuted segments (muted speakers completely gone).
        let scrubbedDoc = rebuildDocument(
            doc,
            segments: collapsedSegments,
            droppedSpeakerIds: Set(voiceprintMutedPeersBySpeakerId.keys)
        )

        // 5. Zero matching spans in PCM audio with smooth 15 ms raised-cosine fade-in/out.
        let mergedSpans = mergeSpans(zeroedSpans, minGap: fadeDurationSeconds * 2.0)
        var outPrimary = primarySamples
        var outSecondary = secondaryMicSamples
        if !mergedSpans.isEmpty {
            zeroAudioSpans(&outPrimary, spans: mergedSpans, sampleRate: sampleRate)
            if var sec = outSecondary {
                zeroAudioSpans(&sec, spans: mergedSpans, sampleRate: sampleRate)
                outSecondary = sec
            }
        }

        let remainingWords = wordCount(in: scrubbedDoc)
        return Result(
            doc: scrubbedDoc,
            primarySamples: outPrimary,
            secondaryMicSamples: outSecondary,
            scrubbedSpeakerIds: scrubbedSpeakerIds,
            removedSegmentCount: removedCount,
            zeroedSpans: mergedSpans,
            isAllSpeechMuted: remainingWords == 0
        )
    }

    /// Retroactively scrubs a closed/persisted `MeetingTranscriptDocument` for a single muted peer's
    /// voiceprint and/or VAD spans within the trailing `[cutoffEpisodeSeconds, +∞)` episode window.
    /// Replaces matched recent turns with redacted placeholder markers (`isPeerMutedRedaction = true`).
    static func scrubDocumentRetroactively(
        _ doc: MeetingTranscriptDocument,
        docStartDate: Date,
        cutoffEpisodeSeconds: Double,
        targetPeerId: String = "target",
        targetDisplayName: String = "Nearby peer",
        targetEmbedding: [Float]?,
        vadSpans: [AmbientMutedPeer.WallClockSpan],
        extraSpeakerEmbeddings: [String: [Float]] = [:],
        selfVoiceprint: [Float]?,
        enrolledVoiceprints: [SpeakerVoiceprintStore.Entry] = []
    ) -> (doc: MeetingTranscriptDocument, removedSegments: Int, zeroedSpans: [(start: Double, end: Double)]) {
        let speakersById = Dictionary(doc.speakers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let pad = AmbientMutedPeerRegistry.vadSpanPaddingSeconds
        let docStartWall = docStartDate.timeIntervalSince1970

        var matchedSpeakerIds: Set<String> = []
        for spk in doc.speakers {
            let emb = spk.embedding ?? extraSpeakerEmbeddings[spk.id]
            if AmbientMutedPeerRegistry.matchesTargetEmbedding(
                speakerId: spk.id,
                isYou: spk.isYou,
                embedding: emb,
                targetEmbedding: targetEmbedding,
                targetDisplayName: targetDisplayName,
                selfVoiceprint: selfVoiceprint,
                enrolledVoiceprints: enrolledVoiceprints
            ) {
                matchedSpeakerIds.insert(spk.id)
            }
        }
        // Also check speakers present only in `extraSpeakerEmbeddings`.
        for (sid, emb) in extraSpeakerEmbeddings where !matchedSpeakerIds.contains(sid) && speakersById[sid] == nil {
            if AmbientMutedPeerRegistry.matchesTargetEmbedding(
                speakerId: sid,
                isYou: sid == "YOU",
                embedding: emb,
                targetEmbedding: targetEmbedding,
                targetDisplayName: targetDisplayName,
                selfVoiceprint: selfVoiceprint,
                enrolledVoiceprints: enrolledVoiceprints
            ) {
                matchedSpeakerIds.insert(sid)
            }
        }

        let syntheticPeer: AmbientMutedPeer? = vadSpans.isEmpty ? nil : AmbientMutedPeer(
            peerId: targetPeerId,
            displayName: targetDisplayName,
            embedding: nil,
            scope: .session,
            expiresAt: nil,
            sessionToken: nil,
            vadSpans: vadSpans,
            updatedAt: Date()
        )

        var outSegments: [MeetingSegment] = []
        outSegments.reserveCapacity(doc.segments.count)
        var removedCount = 0
        var zeroedSpans: [(start: Double, end: Double)] = []

        for seg in doc.segments {
            if seg.isPeerMuted {
                outSegments.append(seg)
                continue
            }
            // Earlier turns completely before the trailing erase window are always preserved!
            guard seg.end >= cutoffEpisodeSeconds else {
                outSegments.append(seg)
                continue
            }

            if matchedSpeakerIds.contains(seg.speakerId) {
                removedCount += 1
                zeroedSpans.append((max(0, seg.start), max(seg.start, seg.end)))
                outSegments.append(makeRedactedPlaceholder(
                    peerId: targetPeerId,
                    displayName: targetDisplayName,
                    start: seg.start,
                    end: seg.end,
                    channel: seg.channel
                ))
                continue
            }

            if let peer = syntheticPeer {
                let spk = speakersById[seg.speakerId]
                let isYou = spk?.isYou ?? (seg.speakerId == "YOU")
                let emb = spk?.embedding ?? extraSpeakerEmbeddings[seg.speakerId]
                let segWallStart = docStartWall + seg.start
                let segWallEnd = docStartWall + seg.end
                if AmbientMutedPeerRegistry.matchMutedVadSpan(
                    wallClockStart: segWallStart,
                    wallClockEnd: segWallEnd,
                    speakerId: seg.speakerId,
                    isYou: isYou,
                    speakerEmbedding: emb,
                    mutedPeers: [peer],
                    selfVoiceprint: selfVoiceprint,
                    padding: pad
                ) != nil {
                    removedCount += 1
                    zeroedSpans.append((max(0, seg.start), max(seg.start, seg.end)))
                    outSegments.append(makeRedactedPlaceholder(
                        peerId: targetPeerId,
                        displayName: targetDisplayName,
                        start: seg.start,
                        end: seg.end,
                        channel: seg.channel
                    ))
                    continue
                }
            }

            outSegments.append(seg)
        }

        guard removedCount > 0 else {
            return (doc, 0, [])
        }
        let collapsed = collapseConsecutiveRedactions(outSegments)
        let updated = rebuildDocument(doc, segments: collapsed, droppedSpeakerIds: [])
        return (updated, removedCount, mergeSpans(zeroedSpans, minGap: fadeDurationSeconds * 2.0))
    }

    /// Zeros `[start, end]` spans in `samples` (in seconds at `sampleRate`) and applies a smooth
    /// raised-cosine fade-out before `start` and fade-in after `end` (`fadeSeconds` = 15 ms).
    /// Every sample inside `[startSample, endSample)` is guaranteed strictly `0.0`.
    static func zeroAudioSpans(
        _ samples: inout [Float],
        spans: [(start: Double, end: Double)],
        sampleRate: Double = SealedAudioSlice.sampleRate,
        fadeSeconds: Double = fadeDurationSeconds
    ) {
        guard !samples.isEmpty, !spans.isEmpty, sampleRate > 0 else { return }
        let count = samples.count
        let fadeN = max(1, Int((fadeSeconds * sampleRate).rounded()))
        let merged = mergeSpans(spans, minGap: fadeSeconds * 2.0)

        for span in merged {
            let s0 = max(0, min(count, Int((span.start * sampleRate).rounded(.down))))
            let s1 = max(s0, min(count, Int((span.end * sampleRate).rounded(.up))))
            guard s1 > s0 else { continue }

            // Smooth raised-cosine fade-out immediately preceding the zeroed span.
            if s0 > 0 {
                let fadeStart = max(0, s0 - fadeN)
                let len = s0 - fadeStart
                if len > 0 {
                    for i in 0..<len {
                        let t = Double(i + 1) / Double(len + 1)
                        let gain = Float(0.5 * (1.0 + cos(Double.pi * t)))
                        samples[fadeStart + i] *= gain
                    }
                }
            }

            // Strictly zero the entire muted span so zero speech leaks.
            for idx in s0..<s1 {
                samples[idx] = 0
            }

            // Smooth raised-cosine fade-in immediately following the zeroed span.
            if s1 < count {
                let fadeEnd = min(count, s1 + fadeN)
                let len = fadeEnd - s1
                if len > 0 {
                    for i in 0..<len {
                        let t = Double(i + 1) / Double(len + 1)
                        let gain = Float(0.5 * (1.0 - cos(Double.pi * t)))
                        samples[s1 + i] *= gain
                    }
                }
            }
        }
    }

    static func mergeSpans(
        _ spans: [(start: Double, end: Double)],
        minGap: Double = 0.030
    ) -> [(start: Double, end: Double)] {
        let valid = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        guard !valid.isEmpty else { return [] }
        var out: [(start: Double, end: Double)] = [valid[0]]
        for s in valid.dropFirst() {
            if s.start <= out[out.count - 1].end + minGap {
                out[out.count - 1].end = max(out[out.count - 1].end, s.end)
            } else {
                out.append(s)
            }
        }
        return out
    }

    static func wordCount(in doc: MeetingTranscriptDocument) -> Int {
        doc.segments.reduce(0) { partial, seg in
            guard !seg.isPeerMuted else { return partial }
            return partial + (seg.words.isEmpty ? seg.text.split(whereSeparator: \.isWhitespace).count : seg.words.count)
        }
    }

    private static func rebuildDocument(
        _ original: MeetingTranscriptDocument,
        segments: [MeetingSegment],
        droppedSpeakerIds: Set<String>
    ) -> MeetingTranscriptDocument {
        var doc = original
        doc.segments = segments

        var speakingSec: [String: Double] = [:]
        var turns: [String: Int] = [:]
        var words: [String: Int] = [:]
        var presentUnmutedIds: Set<String> = []
        for seg in segments where !seg.isPeerMuted {
            presentUnmutedIds.insert(seg.speakerId)
            speakingSec[seg.speakerId, default: 0] += max(0, seg.end - seg.start)
            turns[seg.speakerId, default: 0] += 1
            let wc = seg.words.isEmpty ? seg.text.split(whereSeparator: \.isWhitespace).count : seg.words.count
            words[seg.speakerId, default: 0] += wc
        }

        doc.speakers = original.speakers.compactMap { spk -> MeetingSpeaker? in
            guard presentUnmutedIds.contains(spk.id),
                  !droppedSpeakerIds.contains(spk.id),
                  !spk.id.hasPrefix(mutedSpeakerIdPrefix)
            else { return nil }
            var copy = spk
            copy.totalSpeakingSeconds = speakingSec[spk.id] ?? 0
            copy.turnCount = turns[spk.id] ?? 0
            copy.wordCount = words[spk.id] ?? 0
            return copy
        }
        doc.speakerRenames = original.speakerRenames.filter {
            presentUnmutedIds.contains($0.key) && !droppedSpeakerIds.contains($0.key)
        }
        doc.speakerSuggestions = original.speakerSuggestions?.filter {
            presentUnmutedIds.contains($0.key) && !droppedSpeakerIds.contains($0.key)
        }
        doc.speakerMatchDecisions = original.speakerMatchDecisions?.filter {
            presentUnmutedIds.contains($0.key) && !droppedSpeakerIds.contains($0.key)
        }
        doc.metrics.wordCount = wordCount(in: doc)
        doc.metrics.speakerCount = doc.speakers.count
        return doc
    }
}
