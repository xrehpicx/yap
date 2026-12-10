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
    var lastSeenAt: Date
    var isMutedByMe: Bool = false
    var muteScope: AmbientMuteScope? = nil
    var muteExpiresAt: Date? = nil
    var eraseAckAt: Date? = nil
    var lastErasedSegmentsCount: Int? = nil
    var isTrusted: Bool = false

    var id: String { peerId }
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
    var updatedAt: Date

    func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }
}

/// Thread-safe registry owned by `AmbientRecordingController` tracking nearby peers who have muted
/// themselves from Ambient recording. Automatically prunes expired entries and publishes active
/// peer display names for the listener's UI.
final class AmbientMutedPeerRegistry: @unchecked Sendable {
    /// High-recall cosine threshold (`0.50`, vs `0.62` for naming) — errs on the side of protecting
    /// a muted peer's privacy while never muting `"YOU"` / the listener's own voiceprint.
    static let voiceprintRecallThreshold: Float = 0.50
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
            let entry = AmbientMutedPeer(
                peerId: request.peerId,
                displayName: request.displayName,
                embedding: normalizedEmb ?? peers[key]?.embedding,
                scope: request.scope,
                expiresAt: expires,
                sessionToken: sessionToken ?? peers[key]?.sessionToken,
                vadSpans: existingSpans,
                updatedAt: t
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

    func vadSpans(for peerId: String, now: Date? = nil) -> [AmbientMutedPeer.WallClockSpan] {
        let t = now ?? nowProvider()
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(at: t)
        return peers[peerId.lowercased()]?.vadSpans ?? []
    }

    // MARK: Voiceprint & VAD Matching

    /// Evaluates whether a speaker matches any active muted peer's voiceprint at the privacy-safe
    /// high-recall threshold (`0.50`), while **never** muting `"YOU"` / the listener's own voice
    /// when `YOU` is closer to the listener's own voiceprint (or marked `isYou` without a closer peer).
    static func matchMutedPeer(
        speakerId: String,
        isYou: Bool,
        embedding: [Float]?,
        mutedPeers: [AmbientMutedPeer],
        selfVoiceprint: [Float]?,
        threshold: Float = voiceprintRecallThreshold
    ) -> AmbientMutedPeer? {
        let unitSelf: [Float]? = selfVoiceprint.flatMap { raw in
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

        var bestPeer: AmbientMutedPeer? = nil
        var bestSim: Float = threshold - 1e-6
        for peer in mutedPeers {
            guard let peerEmb = peer.embedding, peerEmb.count == unitEmb.count else { continue }
            let sim = SpeakerVoiceprintStore.cosine(unitEmb, peerEmb)
            if sim >= threshold, sim > bestSim {
                bestSim = sim
                bestPeer = peer
            }
        }
        guard let matched = bestPeer else { return nil }

        // Self-protection: never mute the listener's own voice if this speaker is closer (or tied)
        // to the listener's enrolled Voice ID than to the muted peer's voiceprint.
        if let selfSim, selfSim >= bestSim {
            return nil
        }
        // Extra safety for dual-channel YOU: require a clear margin above self if selfSim is already strong.
        if isListenerYou, let selfSim, selfSim >= threshold {
            return nil
        }
        return matched
    }

    /// Evaluates whether a speaker matches a single target peer embedding (used for retroactive erase).
    static func matchesTargetEmbedding(
        speakerId: String,
        isYou: Bool,
        embedding: [Float]?,
        targetEmbedding: [Float]?,
        selfVoiceprint: [Float]?,
        threshold: Float = voiceprintRecallThreshold
    ) -> Bool {
        guard let targetEmbedding, !targetEmbedding.isEmpty else { return false }
        let unitTarget = SpeakerVoiceprintStore.normalize(targetEmbedding)
        guard !unitTarget.isEmpty else { return false }
        let synthetic = AmbientMutedPeer(
            peerId: "target",
            displayName: "target",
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
        now: Date? = nil
    ) -> AmbientMutedPeer? {
        Self.matchMutedPeer(
            speakerId: speakerId,
            isYou: isYou,
            embedding: embedding,
            mutedPeers: activeMutedPeers(now: now),
            selfVoiceprint: selfVoiceprint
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
enum AmbientSliceScrubber {
    /// Raised-cosine fade edge duration around every zeroed audio span (`15 ms`).
    static let fadeDurationSeconds: Double = 0.015

    struct Result: Sendable {
        var doc: MeetingTranscriptDocument
        var primarySamples: [Float]
        var secondaryMicSamples: [Float]?
        var scrubbedSpeakerIds: Set<String>
        var removedSegmentCount: Int
        var zeroedSpans: [(start: Double, end: Double)]
        /// True when all remaining speech was scrubbed away (zero words remain).
        var isAllSpeechMuted: Bool
    }

    /// Scrubs a finalized slice document + its PCM audio buffers against `mutedPeers`.
    static func scrubSlice(
        doc: MeetingTranscriptDocument,
        primarySamples: [Float],
        secondaryMicSamples: [Float]?,
        sliceWallClockStart: Double,
        sampleRate: Double = SealedAudioSlice.sampleRate,
        mutedPeers: [AmbientMutedPeer],
        selfVoiceprint: [Float]?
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

        // 1. Voiceprint-matched muted speakers (entire speaker stripped, never enrolled).
        var voiceprintMutedSpeakerIds: Set<String> = []
        for spk in doc.speakers {
            if AmbientMutedPeerRegistry.matchMutedPeer(
                speakerId: spk.id,
                isYou: spk.isYou,
                embedding: spk.embedding,
                mutedPeers: mutedPeers,
                selfVoiceprint: selfVoiceprint
            ) != nil {
                voiceprintMutedSpeakerIds.insert(spk.id)
            }
        }

        // 2. Filter segments by voiceprint match AND fallback wall-clock VAD spans.
        var keptSegments: [MeetingSegment] = []
        keptSegments.reserveCapacity(doc.segments.count)
        var removedCount = 0
        var zeroedSpans: [(start: Double, end: Double)] = []
        var scrubbedSpeakerIds = voiceprintMutedSpeakerIds

        for seg in doc.segments {
            if voiceprintMutedSpeakerIds.contains(seg.speakerId) {
                removedCount += 1
                zeroedSpans.append((max(0, seg.start), min(sliceDuration, seg.end)))
                continue
            }

            let spk = speakersById[seg.speakerId]
            let isYou = spk?.isYou ?? (seg.speakerId == "YOU")
            let segWallStart = sliceWallClockStart + seg.start
            let segWallEnd = sliceWallClockStart + seg.end

            if AmbientMutedPeerRegistry.matchMutedVadSpan(
                wallClockStart: segWallStart,
                wallClockEnd: segWallEnd,
                speakerId: seg.speakerId,
                isYou: isYou,
                speakerEmbedding: spk?.embedding,
                mutedPeers: mutedPeers,
                selfVoiceprint: selfVoiceprint
            ) != nil {
                // If word-level timestamps exist, strip only words overlapping the VAD span so
                // an adjacent unmuted turn merged into the same segment is preserved cleanly.
                if !seg.words.isEmpty {
                    var keptWords: [MeetingWord] = []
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
                        } else {
                            keptWords.append(w)
                        }
                    }
                    if keptWords.isEmpty {
                        removedCount += 1
                        scrubbedSpeakerIds.insert(seg.speakerId)
                        zeroedSpans.append((max(0, seg.start), min(sliceDuration, seg.end)))
                    } else {
                        var trimmed = seg
                        trimmed.words = keptWords
                        trimmed.start = keptWords[0].start
                        trimmed.end = keptWords[keptWords.count - 1].end
                        trimmed.text = keptWords.map(\.text).joined(separator: " ")
                        keptSegments.append(trimmed)
                    }
                } else {
                    removedCount += 1
                    scrubbedSpeakerIds.insert(seg.speakerId)
                    zeroedSpans.append((max(0, seg.start), min(sliceDuration, seg.end)))
                }
                continue
            }

            keptSegments.append(seg)
        }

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

        // 4. Rebuild document metadata strictly from remaining segments (muted speakers completely gone).
        let scrubbedDoc = rebuildDocument(doc, keptSegments: keptSegments, droppedSpeakerIds: voiceprintMutedSpeakerIds)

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
    /// voiceprint and/or VAD spans within the trailing `[cutoffSeconds, +∞)` episode window.
    static func scrubDocumentRetroactively(
        _ doc: MeetingTranscriptDocument,
        docStartDate: Date,
        cutoffEpisodeSeconds: Double,
        targetEmbedding: [Float]?,
        vadSpans: [AmbientMutedPeer.WallClockSpan],
        extraSpeakerEmbeddings: [String: [Float]] = [:],
        selfVoiceprint: [Float]?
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
                selfVoiceprint: selfVoiceprint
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
                selfVoiceprint: selfVoiceprint
            ) {
                matchedSpeakerIds.insert(sid)
            }
        }

        let syntheticPeer: AmbientMutedPeer? = vadSpans.isEmpty ? nil : AmbientMutedPeer(
            peerId: "target",
            displayName: "target",
            embedding: nil,
            scope: .session,
            expiresAt: nil,
            sessionToken: nil,
            vadSpans: vadSpans,
            updatedAt: Date()
        )

        var keptSegments: [MeetingSegment] = []
        keptSegments.reserveCapacity(doc.segments.count)
        var removedCount = 0
        var zeroedSpans: [(start: Double, end: Double)] = []

        for seg in doc.segments {
            // Earlier turns completely before the trailing erase window are always preserved!
            guard seg.end >= cutoffEpisodeSeconds else {
                keptSegments.append(seg)
                continue
            }

            if matchedSpeakerIds.contains(seg.speakerId) {
                removedCount += 1
                zeroedSpans.append((max(0, seg.start), max(seg.start, seg.end)))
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
                    continue
                }
            }

            keptSegments.append(seg)
        }

        guard removedCount > 0 else {
            return (doc, 0, [])
        }
        let updated = rebuildDocument(doc, keptSegments: keptSegments, droppedSpeakerIds: [])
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
            partial + (seg.words.isEmpty ? seg.text.split(whereSeparator: \.isWhitespace).count : seg.words.count)
        }
    }

    private static func rebuildDocument(
        _ original: MeetingTranscriptDocument,
        keptSegments: [MeetingSegment],
        droppedSpeakerIds: Set<String>
    ) -> MeetingTranscriptDocument {
        var doc = original
        doc.segments = keptSegments

        var speakingSec: [String: Double] = [:]
        var turns: [String: Int] = [:]
        var words: [String: Int] = [:]
        var presentIds: Set<String> = []
        for seg in keptSegments {
            presentIds.insert(seg.speakerId)
            speakingSec[seg.speakerId, default: 0] += max(0, seg.end - seg.start)
            turns[seg.speakerId, default: 0] += 1
            let wc = seg.words.isEmpty ? seg.text.split(whereSeparator: \.isWhitespace).count : seg.words.count
            words[seg.speakerId, default: 0] += wc
        }

        doc.speakers = original.speakers.compactMap { spk -> MeetingSpeaker? in
            guard presentIds.contains(spk.id), !droppedSpeakerIds.contains(spk.id) else { return nil }
            var copy = spk
            copy.totalSpeakingSeconds = speakingSec[spk.id] ?? 0
            copy.turnCount = turns[spk.id] ?? 0
            copy.wordCount = words[spk.id] ?? 0
            return copy
        }
        doc.speakerRenames = original.speakerRenames.filter { presentIds.contains($0.key) && !droppedSpeakerIds.contains($0.key) }
        doc.speakerSuggestions = original.speakerSuggestions?.filter { presentIds.contains($0.key) && !droppedSpeakerIds.contains($0.key) }
        doc.speakerMatchDecisions = original.speakerMatchDecisions?.filter { presentIds.contains($0.key) && !droppedSpeakerIds.contains($0.key) }
        doc.metrics.wordCount = wordCount(in: doc)
        doc.metrics.speakerCount = doc.speakers.count
        return doc
    }
}
