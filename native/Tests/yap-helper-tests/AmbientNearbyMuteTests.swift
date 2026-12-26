import CryptoKit
import Foundation
import XCTest

@testable import yap_helper

final class AmbientNearbyMuteTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-ambient-nearby-mute-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    // MARK: - Helpers

    private func makeUnitVector(dim: Int = 256, primaryAxis: Int, secondaryAxis: Int? = nil, secondaryWeight: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[primaryAxis % dim] = 1.0
        if let sec = secondaryAxis {
            v[sec % dim] += secondaryWeight
        }
        return SpeakerVoiceprintStore.normalize(v)
    }

    /// Creates a unit vector with exact cosine similarity `targetCosine` to `base` using an orthogonal axis.
    private func makeVector(cosine targetCosine: Float, to base: [Float], orthoAxis: Int) -> [Float] {
        let u = SpeakerVoiceprintStore.normalize(base)
        var ortho = [Float](repeating: 0, count: u.count)
        ortho[orthoAxis % u.count] = 1.0
        // Gram-Schmidt orthogonalization against u
        let dot = zip(ortho, u).reduce(Float(0)) { $0 + $1.0 * $1.1 }
        for i in ortho.indices { ortho[i] -= dot * u[i] }
        let orthoUnit = SpeakerVoiceprintStore.normalize(ortho)
        let sinPart = sqrtf(max(0, 1.0 - targetCosine * targetCosine))
        var out = [Float](repeating: 0, count: u.count)
        for i in out.indices {
            out[i] = targetCosine * u[i] + sinPart * orthoUnit[i]
        }
        return SpeakerVoiceprintStore.normalize(out)
    }

    private func makeConstantTone(seconds: Double, amplitude: Float = 0.5, sampleRate: Double = 16_000) -> [Float] {
        let count = Int((seconds * sampleRate).rounded())
        return [Float](repeating: amplitude, count: count)
    }

    private func makeStorage() -> AmbientRecordingController.Storage {
        AmbientRecordingController.Storage(
            meetingsRoot: tmpRoot.appendingPathComponent("meetings", isDirectory: true),
            cuesURL: tmpRoot.appendingPathComponent("cues.json"),
            loopsURL: tmpRoot.appendingPathComponent("loops.json")
        )
    }

    // MARK: - 1. Bonjour / AWDL TXT Record & Presence Lifecycle

    func testBonjourTXTRecordEncodesAndClearsAmbientPresence() {
        let activeTxt = CollabDiscovery.txtRecord(
            token: "yap-a1b2c3d4e5",
            status: .idle,
            displayName: "Raj",
            ambientListening: true,
            ambientSessionToken: "sess99ab12cd"
        ).dictionary
        XCTAssertEqual(activeTxt["amb"], "1")
        XCTAssertEqual(activeTxt["ambSession"], "sess99ab12cd")
        XCTAssertEqual(activeTxt["n"], "Raj")
        XCTAssertEqual(activeTxt["id"], "yap-a1b2c3d4e5")

        let decodedActive = CollabDiscovery.peer(serviceName: "yap-a1b2c3d4e5", txt: activeTxt, ownTokens: [])
        XCTAssertNotNil(decodedActive)
        XCTAssertTrue(decodedActive?.isAmbientListening == true)
        XCTAssertEqual(decodedActive?.ambientSessionToken, "sess99ab12cd")
        XCTAssertEqual(decodedActive?.displayName, "Raj")

        // Muting / snoozing / stopping clears `amb` and `ambSession` immediately.
        let clearedTxt = CollabDiscovery.txtRecord(
            token: "yap-a1b2c3d4e5",
            status: .idle,
            displayName: "Raj",
            ambientListening: false,
            ambientSessionToken: "sess99ab12cd"
        ).dictionary
        XCTAssertNil(clearedTxt["amb"])
        XCTAssertNil(clearedTxt["ambSession"])

        let decodedCleared = CollabDiscovery.peer(serviceName: "yap-a1b2c3d4e5", txt: clearedTxt, ownTokens: [])
        XCTAssertEqual(decodedCleared?.isAmbientListening, false)
        XCTAssertNil(decodedCleared?.ambientSessionToken)

        // Malformed or stray ambSession without amb=1 is ignored.
        let strayTxt = ["v": "\(CollabProtocolConstants.version)", "id": "yap-other", "st": "idle", "amb": "0", "ambSession": "evil;drop"]
        let decodedStray = CollabDiscovery.peer(serviceName: "yap-other", txt: strayTxt, ownTokens: [])
        XCTAssertEqual(decodedStray?.isAmbientListening, false)
        XCTAssertNil(decodedStray?.ambientSessionToken)
    }

    func testDiscoverySettingsAndSnapshotActiveListeningGate() {
        // Legacy configs containing `"broadcastAmbientPresence": false` decode cleanly and cannot suppress advertising.
        let legacyData = Data(#"{"broadcastAmbientPresence":false}"#.utf8)
        XCTAssertNoThrow(try JSONDecoder().decode(Config.self, from: legacyData))

        // Snapshot.isActivelyListening is true only when enabled, unmuted, and actively listening/capturing.
        var snap = AmbientRecordingController.Snapshot(isEnabled: true, phase: .idleListening, isPrivacyMuted: false)
        XCTAssertTrue(snap.isActivelyListening)

        snap.phase = .capturingEpisode(sessionId: "ep-1")
        XCTAssertTrue(snap.isActivelyListening)

        snap.isPrivacyMuted = true
        snap.phase = .privacyMuted(until: Date().addingTimeInterval(600))
        XCTAssertFalse(snap.isActivelyListening)

        snap.isPrivacyMuted = false
        for inactivePhase in [
            AmbientRecordingController.Phase.off,
            .pausedClamshell,
            .pausedForManualMeeting,
            .sleeping,
            .finalizing(remainingSlices: 2),
        ] {
            snap.phase = inactivePhase
            XCTAssertFalse(snap.isActivelyListening, "Phase \(inactivePhase) must not advertise amb=1")
        }

        // CollabService.makeDiscoverySettings clears ambientSessionToken when ambientListening is false.
        let offSettings = CollabService.makeDiscoverySettings(
            visible: true,
            hasPeerToPeerBrowseDemand: false,
            status: .idle,
            ambientListening: false,
            ambientSessionToken: "stale-token"
        )
        XCTAssertFalse(offSettings.ambientListening)
        XCTAssertNil(offSettings.ambientSessionToken)

        let onSettings = CollabService.makeDiscoverySettings(
            visible: true,
            hasPeerToPeerBrowseDemand: false,
            status: .idle,
            ambientListening: true,
            ambientSessionToken: "live-token"
        )
        XCTAssertTrue(onSettings.ambientListening)
        XCTAssertEqual(onSettings.ambientSessionToken, "live-token")
    }

    // MARK: - 2. Protocol JSON Round-Trip, Validation & Caps

    func testProtocolMessagesJSONRoundTripAndValidationCaps() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let emb = makeUnitVector(primaryAxis: 7)

        let req = AmbientMuteRequest(
            peerId: "peer-hitesh",
            displayName: "Hitesh",
            active: true,
            scope: .oneHour,
            expiresAt: now.addingTimeInterval(3600),
            voiceprintEmbedding: emb,
            voiceprintDim: emb.count,
            eraseLastSeconds: 300
        )
        let encodedReq = try CollabMessage.ambientMuteRequest(req).encoded()
        let decodedReq = try CollabMessage.decode(encodedReq)
        XCTAssertEqual(decodedReq, .ambientMuteRequest(req))

        let ack = AmbientMuteAck(
            listenerPeerId: "listener-raj",
            sessionToken: "sess-123",
            active: true,
            expiresAt: now.addingTimeInterval(3600),
            erasedSegmentsCount: 4
        )
        let encodedAck = try CollabMessage.ambientMuteAck(ack).encoded()
        let decodedAck = try CollabMessage.decode(encodedAck)
        XCTAssertEqual(decodedAck, .ambientMuteAck(ack))

        let vad = AmbientVadSpan(peerId: "peer-hitesh", startWallClock: 1_750_000_010.25, endWallClock: 1_750_000_014.75)
        let encodedVad = try CollabMessage.ambientVadSpan(vad).encoded()
        let decodedVad = try CollabMessage.decode(encodedVad)
        XCTAssertEqual(decodedVad, .ambientVadSpan(vad))

        // Payload validation & caps:
        // 1. Spoofed peerId is overwritten by authenticatedPeerId; eraseLastSeconds capped at 900s; name sanitized.
        let untrusted = AmbientMuteRequest(
            peerId: "someone-else",
            displayName: "  Hitesh\n\t\u{0007}  ",
            active: true,
            scope: .session,
            voiceprintEmbedding: [3, 4, 0, 0],
            voiceprintDim: 4,
            eraseLastSeconds: 99_999
        )
        let sanitized = try XCTUnwrap(untrusted.sanitized(authenticatedPeerId: "auth-device-uuid", now: now))
        XCTAssertEqual(sanitized.peerId, "auth-device-uuid")
        XCTAssertEqual(sanitized.displayName, "Hitesh")
        XCTAssertEqual(sanitized.eraseLastSeconds, 900.0)
        XCTAssertEqual(sanitized.voiceprintDim, 4)
        // Embedding normalized to unit length.
        let norm = sqrtf((sanitized.voiceprintEmbedding ?? []).reduce(0) { $0 + $1 * $1 })
        XCTAssertEqual(norm, 1.0, accuracy: 1e-4)

        // 2. Oversized embedding (> 512 dims) rejected.
        let oversized = AmbientMuteRequest(
            peerId: "p",
            displayName: "Bad",
            active: true,
            voiceprintEmbedding: [Float](repeating: 0.1, count: 600),
            voiceprintDim: 600
        )
        XCTAssertNil(oversized.sanitized(authenticatedPeerId: "auth", now: now))

        // 3. Mismatched dim / NaN / negative erase rejected.
        let mismatchDim = AmbientMuteRequest(peerId: "p", displayName: "Bad", active: true, voiceprintEmbedding: [1, 0], voiceprintDim: 256)
        XCTAssertNil(mismatchDim.sanitized(authenticatedPeerId: "auth", now: now))

        let nanEmb = AmbientMuteRequest(peerId: "p", displayName: "Bad", active: true, voiceprintEmbedding: [Float.nan, 1], voiceprintDim: 2)
        XCTAssertNil(nanEmb.sanitized(authenticatedPeerId: "auth", now: now))

        let negErase = AmbientMuteRequest(peerId: "p", displayName: "Bad", active: true, eraseLastSeconds: -10)
        XCTAssertNil(negErase.sanitized(authenticatedPeerId: "auth", now: now))

        // 4. VAD span validation: duration capped at 60s, inverted/stale rejected, clock offset applied.
        let longVad = AmbientVadSpan(peerId: "spoof", startWallClock: 10_000, endWallClock: 10_500)
        let cleanVad = try XCTUnwrap(longVad.sanitized(authenticatedPeerId: "auth-peer", clockOffsetSeconds: 2.0, nowWallClock: 10_050))
        XCTAssertEqual(cleanVad.peerId, "auth-peer")
        XCTAssertEqual(cleanVad.startWallClock, 10_002, accuracy: 1e-6)
        XCTAssertEqual(cleanVad.endWallClock, 10_062, accuracy: 1e-6)

        XCTAssertNil(AmbientVadSpan(peerId: "p", startWallClock: 100, endWallClock: 90).sanitized(nowWallClock: 100))
        XCTAssertNil(AmbientVadSpan(peerId: "p", startWallClock: 100, endWallClock: 102).sanitized(nowWallClock: 5_000))
    }

    func testUnpairedPeerOverNoiseChannelOneWayPrivacyAndRateLimit() async throws {
        let listenerId = CollabIdentity.generate()
        let peerId = CollabIdentity.generate()
        let (tListener, tPeer) = InMemoryCollabTransport.makePair()
        let limiter = AmbientPrivacyRateLimiter()
        let registry = AmbientMutedPeerRegistry()
        let peerEmb = makeUnitVector(primaryAxis: 3)

        let serverTask = Task {
            let ch = try await CollabSecureChannel.establish(role: .responder, transport: tListener, staticKey: listenerId.staticKey)
            let remote = try await ch.exchangeHello(identity: listenerId, displayName: "Raj", intent: .voiceprintSync, appVersion: "1.0")
            XCTAssertEqual(remote.intent, .ambientPrivacy)
            await AmbientPrivacyEngine.serve(
                channel: ch,
                peer: remote,
                listenerDeviceId: listenerId.deviceId,
                sessionTokenProvider: { "amb-sess-42" },
                rateLimiter: limiter,
                onMuteRequest: { req, token in
                    let entry = registry.upsertMute(request: req, sessionToken: token)
                    return AmbientMuteAck(
                        listenerPeerId: listenerId.deviceId,
                        sessionToken: token,
                        active: entry != nil,
                        expiresAt: entry?.expiresAt,
                        erasedSegmentsCount: 2
                    )
                },
                onVadSpan: { span, offset in
                    _ = registry.recordVadSpan(
                        peerId: span.peerId,
                        startWallClock: span.startWallClock,
                        endWallClock: span.endWallClock,
                        clockOffsetSeconds: offset
                    )
                }
            )
        }

        let clientCh = try await CollabSecureChannel.establish(role: .initiator, transport: tPeer, staticKey: peerId.staticKey)
        _ = try await clientCh.exchangeHello(identity: peerId, displayName: "Hitesh", intent: .ambientPrivacy, appVersion: "1.0")
        let ack = try await AmbientPrivacyEngine.sendMuteRequest(
            AmbientMuteRequest(
                peerId: "forged-id",
                displayName: "Hitesh",
                active: true,
                scope: .session,
                voiceprintEmbedding: peerEmb,
                voiceprintDim: peerEmb.count,
                eraseLastSeconds: 300
            ),
            channel: clientCh
        )
        _ = await serverTask.result

        XCTAssertEqual(ack.listenerPeerId, listenerId.deviceId)
        XCTAssertEqual(ack.sessionToken, "amb-sess-42")
        XCTAssertTrue(ack.active)
        XCTAssertEqual(ack.erasedSegmentsCount, 2)
        // Bound to authenticated Noise peer deviceId (ignoring "forged-id").
        XCTAssertEqual(registry.activeMutedPeers().map(\.peerId), [peerId.deviceId])
        XCTAssertEqual(registry.activeMutedPeerNames(), ["Hitesh"])

        // Verify strictly one-way privacy: unpaired peer attempting to read catch-up/transcripts is rejected immediately.
        let (tL2, tP2) = InMemoryCollabTransport.makePair()
        let serverTask2 = Task {
            let ch = try await CollabSecureChannel.establish(role: .responder, transport: tL2, staticKey: listenerId.staticKey)
            let remote = try await ch.exchangeHello(identity: listenerId, displayName: "Raj", intent: .voiceprintSync, appVersion: "1.0")
            await AmbientPrivacyEngine.serve(
                channel: ch,
                peer: remote,
                listenerDeviceId: listenerId.deviceId,
                sessionTokenProvider: { "amb-sess-42" },
                rateLimiter: limiter,
                onMuteRequest: { _, token in AmbientMuteAck(listenerPeerId: listenerId.deviceId, sessionToken: token, active: false) },
                onVadSpan: { _, _ in }
            )
        }
        let clientCh2 = try await CollabSecureChannel.establish(role: .initiator, transport: tP2, staticKey: peerId.staticKey)
        _ = try await clientCh2.exchangeHello(identity: peerId, displayName: "Hitesh", intent: .ambientPrivacy, appVersion: "1.0")
        try await clientCh2.send(.catchUpRequest(CollabCatchUpRequest(roomId: "r1", fromSessionSeconds: 0)))
        let reply = try await clientCh2.receiveMessage(timeout: 3)
        if case .bye = reply {
            // Expected rejection
        } else {
            XCTFail("Expected .bye rejecting non-privacy request, got \(reply)")
        }
        await clientCh2.close()
        _ = await serverTask2.result

        // Verify rate limiter enforces per-peer cap cleanly.
        var fakeTime = Date(timeIntervalSince1970: 1_750_000_000)
        let strictLimiter = AmbientPrivacyRateLimiter(now: { fakeTime })
        for _ in 0..<AmbientPrivacyRateLimiter.maxMuteRequestsPerPeer {
            XCTAssertTrue(strictLimiter.allow(peerKey: "peer-a", kind: .muteRequest))
        }
        XCTAssertFalse(strictLimiter.allow(peerKey: "peer-a", kind: .muteRequest))
        // Different peer still allowed within global cap.
        XCTAssertTrue(strictLimiter.allow(peerKey: "peer-b", kind: .muteRequest))
        // After 61 s window slides, peer-a is allowed again.
        fakeTime = fakeTime.addingTimeInterval(61)
        XCTAssertTrue(strictLimiter.allow(peerKey: "peer-a", kind: .muteRequest))

        // Verify oversized payload (> 16 KB) is rejected by the tight frame cap on the ambientPrivacy channel.
        let (tL3, tP3) = InMemoryCollabTransport.makePair()
        let serverTask3 = Task {
            let ch = try await CollabSecureChannel.establish(role: .responder, transport: tL3, staticKey: listenerId.staticKey)
            let remote = try await ch.exchangeHello(identity: listenerId, displayName: "Raj", intent: .voiceprintSync, appVersion: "1.0")
            await AmbientPrivacyEngine.serve(
                channel: ch,
                peer: remote,
                listenerDeviceId: listenerId.deviceId,
                sessionTokenProvider: { "amb-sess-42" },
                rateLimiter: limiter,
                onMuteRequest: { _, token in AmbientMuteAck(listenerPeerId: listenerId.deviceId, sessionToken: token, active: true) },
                onVadSpan: { _, _ in }
            )
        }
        let clientCh3 = try await CollabSecureChannel.establish(role: .initiator, transport: tP3, staticKey: peerId.staticKey)
        _ = try await clientCh3.exchangeHello(identity: peerId, displayName: "Hitesh", intent: .ambientPrivacy, appVersion: "1.0")
        let hugePayload = Data(repeating: 0x41, count: CollabProtocolConstants.maxAmbientPrivacyPayload + 2048)
        try await clientCh3.sendFrame(type: .control, payload: hugePayload)
        do {
            _ = try await clientCh3.receiveMessage(timeout: 2)
            XCTFail("Expected server to close connection on oversized ambient privacy frame")
        } catch {
            // Expected channel close
        }
        await clientCh3.close()
        _ = await serverTask3.result
    }

    func testAlwaysMuteStorePersistsAndUpgradesListenerId() {
        let dir = tmpRoot.appendingPathComponent("collab", isDirectory: true)
        let store1 = AmbientAlwaysMuteStore(directory: dir)
        store1.setAlwaysMute(listenerId: "yap-ephemeral", displayName: "Raj", peerId: "yap-ephemeral")
        XCTAssertNotNil(store1.matches(deviceId: nil, peerId: "yap-ephemeral"))

        // Upgrade to stable listenerDeviceId once learned from ambientMuteAck.
        let deviceUUID = UUID().uuidString.lowercased()
        store1.setAlwaysMute(listenerId: deviceUUID, displayName: "Raj", peerId: "yap-ephemeral")
        XCTAssertEqual(store1.all.count, 1)
        XCTAssertEqual(store1.all.first?.listenerId, deviceUUID)

        // Reload from disk and verify match even after Bonjour peer token rotates.
        let store2 = AmbientAlwaysMuteStore(directory: dir)
        XCTAssertNotNil(store2.matches(deviceId: deviceUUID, peerId: "yap-rotated-token"))

        // Removing clears persistence cleanly.
        store2.remove(deviceId: deviceUUID, peerId: "yap-rotated-token")
        let store3 = AmbientAlwaysMuteStore(directory: dir)
        XCTAssertTrue(store3.all.isEmpty)
    }

    // MARK: - 3. AmbientMutedPeerRegistry (Expiry, 0.50 Recall, Self-Protection, VAD Fallback)

    func testRegistryExpiryAndSessionClearing() {
        var fakeNow = Date(timeIntervalSince1970: 1_750_000_000)
        let registry = AmbientMutedPeerRegistry(now: { fakeNow })
        var publishedHistory: [[String]] = []
        registry.onMutedPeersChanged = { publishedHistory.append($0) }

        registry.upsertMute(
            request: AmbientMuteRequest(peerId: "p1", displayName: "Hitesh", active: true, scope: .oneHour),
            sessionToken: "s1"
        )
        registry.upsertMute(
            request: AmbientMuteRequest(peerId: "p2", displayName: "Ananya", active: true, scope: .session),
            sessionToken: "s1"
        )
        registry.upsertMute(
            request: AmbientMuteRequest(peerId: "p3", displayName: "Mayank", active: true, scope: .always),
            sessionToken: "s1"
        )
        XCTAssertEqual(registry.activeMutedPeerNames(), ["Ananya", "Hitesh", "Mayank"])

        // Ending session s1 clears only `.session` mutes.
        registry.clearSessionScopedMutes(forSessionToken: "s1")
        XCTAssertEqual(registry.activeMutedPeerNames(), ["Hitesh", "Mayank"])

        // Advancing 61 minutes automatically expires `.oneHour`, keeping `.always`.
        fakeNow = fakeNow.addingTimeInterval(61 * 60)
        XCTAssertEqual(registry.activeMutedPeerNames(), ["Mayank"])
        XCTAssertEqual(publishedHistory.last, ["Mayank"])
    }

    func testRegistryVoiceprintThresholdAndSelfProtection() {
        let registry = AmbientMutedPeerRegistry()
        let selfVec = makeUnitVector(primaryAxis: 0)
        let hiteshVec = makeUnitVector(primaryAxis: 1)
        let aliceVec = makeUnitVector(primaryAxis: 2)
        let priyaVec = makeUnitVector(primaryAxis: 5)

        registry.upsertMute(
            request: AmbientMuteRequest(
                peerId: "hitesh-id",
                displayName: "Hitesh",
                active: true,
                scope: .session,
                voiceprintEmbedding: hiteshVec,
                voiceprintDim: hiteshVec.count
            )
        )

        // Verify confidence curve calibration: 0.38 -> 60%, 0.36 -> 58%.
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.38), 60)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.36), 58)

        // 1. 60% confidence (cosine = 0.38) IS muted!
        let at60Percent = makeVector(cosine: 0.38, to: hiteshVec, orthoAxis: 3)
        let hit = registry.matchMutedPeer(
            speakerId: "SPEAKER_01", isYou: false, embedding: at60Percent, selfVoiceprint: selfVec
        )
        XCTAssertEqual(hit?.peerId, "hitesh-id")

        // 2. 58% confidence (cosine = 0.36) is NOT muted!
        let at58Percent = makeVector(cosine: 0.36, to: hiteshVec, orthoAxis: 4)
        XCTAssertNil(registry.matchMutedPeer(
            speakerId: "SPEAKER_02", isYou: false, embedding: at58Percent, selfVoiceprint: selfVec
        ))

        // 3. Smart false-positive guard at 60%: another clearly-matched non-muted enrolled speaker
        //    (Alice at 0.78 vs muted Hitesh at 0.40) is NOT falsely muted!
        let aliceEntry = SpeakerVoiceprintStore.Entry(name: "Alice", centroid: aliceVec)
        let clearlyAlice = SpeakerVoiceprintStore.normalize(
            zip(aliceVec, hiteshVec).map { 0.78 * $0 + 0.40 * $1 }
        )
        // Confirm our synthetic vector satisfies otherScore >= 0.62, mutedScore >= 0.38, and margin >= 0.10.
        let aliceSim = SpeakerVoiceprintStore.cosine(clearlyAlice, aliceVec)
        let hiteshSim = SpeakerVoiceprintStore.cosine(clearlyAlice, hiteshVec)
        XCTAssertGreaterThanOrEqual(aliceSim, 0.75)
        XCTAssertGreaterThanOrEqual(hiteshSim, 0.38)
        XCTAssertGreaterThanOrEqual(aliceSim - hiteshSim, 0.10)
        XCTAssertNil(registry.matchMutedPeer(
            speakerId: "SPEAKER_03",
            isYou: false,
            embedding: clearlyAlice,
            selfVoiceprint: selfVec,
            enrolledVoiceprints: [aliceEntry]
        ))

        // 4. Local enrolled voiceprint matching a muted peer's name ALSO triggers muting even when
        //    the muted peer had no transmitted embedding.
        let priyaEntry = SpeakerVoiceprintStore.Entry(name: "Priya", centroid: priyaVec)
        registry.upsertMute(
            request: AmbientMuteRequest(
                peerId: "priya-id",
                displayName: "Priya",
                active: true,
                scope: .session,
                voiceprintEmbedding: nil
            )
        )
        let priyaHit = registry.matchMutedPeer(
            speakerId: "SPEAKER_04",
            isYou: false,
            embedding: makeVector(cosine: 0.42, to: priyaVec, orthoAxis: 6),
            selfVoiceprint: selfVec,
            enrolledVoiceprints: [aliceEntry, priyaEntry]
        )
        XCTAssertEqual(priyaHit?.peerId, "priya-id")

        // 5. Listener's own voice protection: speaker has 0.85 sim to self and 0.52 sim to muted peer -> NEVER muted!
        let similarToSelfAndPeer = SpeakerVoiceprintStore.normalize(
            zip(selfVec, hiteshVec).map { 0.85 * $0 + 0.52 * $1 }
        )
        XCTAssertGreaterThan(SpeakerVoiceprintStore.cosine(similarToSelfAndPeer, hiteshVec), 0.38)
        XCTAssertGreaterThan(
            SpeakerVoiceprintStore.cosine(similarToSelfAndPeer, selfVec),
            SpeakerVoiceprintStore.cosine(similarToSelfAndPeer, hiteshVec)
        )
        XCTAssertNil(registry.matchMutedPeer(
            speakerId: "SPEAKER_00", isYou: false, embedding: similarToSelfAndPeer, selfVoiceprint: selfVec
        ))

        // 6. Dual-channel "YOU" is never muted when selfVoiceprint is absent.
        XCTAssertNil(registry.matchMutedPeer(
            speakerId: "YOU", isYou: true, embedding: hiteshVec, selfVoiceprint: nil
        ))
    }

    func testRegistryVadSpanFallbackWithPaddingAndClockOffset() {
        let baseWall: Double = 1_750_000_100
        let fakeNow = Date(timeIntervalSince1970: baseWall + 20)
        let registry = AmbientMutedPeerRegistry(now: { fakeNow })
        let selfVec = makeUnitVector(primaryAxis: 0)

        // Peer muted without a voiceprint.
        registry.upsertMute(
            request: AmbientMuteRequest(peerId: "no-vp-peer", displayName: "Guest", active: true, scope: .session)
        )
        // Peer sends VAD span [10.0, 14.0] with a +1.0 s clock offset -> listener wall [base+11.0, base+15.0].
        XCTAssertTrue(registry.recordVadSpan(
            peerId: "no-vp-peer",
            startWallClock: baseWall + 10.0,
            endWallClock: baseWall + 14.0,
            clockOffsetSeconds: 1.0
        ))

        // Segment within 0.35 s padding (ends at base+10.75, within 0.35s of 11.0) matches!
        XCTAssertEqual(
            registry.matchMutedVadSpan(
                wallClockStart: baseWall + 9.0,
                wallClockEnd: baseWall + 10.75,
                speakerId: "SPEAKER_01",
                isYou: false,
                speakerEmbedding: nil,
                selfVoiceprint: selfVec
            )?.peerId,
            "no-vp-peer"
        )

        // Segment well outside padding (base+16.0...18.0) does NOT match.
        XCTAssertNil(registry.matchMutedVadSpan(
            wallClockStart: baseWall + 16.0,
            wallClockEnd: baseWall + 18.0,
            speakerId: "SPEAKER_01",
            isYou: false,
            speakerEmbedding: nil,
            selfVoiceprint: selfVec
        ))

        // Listener's own "YOU" channel is protected from VAD-span muting.
        XCTAssertNil(registry.matchMutedVadSpan(
            wallClockStart: baseWall + 12.0,
            wallClockEnd: baseWall + 13.0,
            speakerId: "YOU",
            isYou: true,
            speakerEmbedding: nil,
            selfVoiceprint: selfVec
        ))
    }

    // MARK: - 4. End-to-End Slice Scrubbing (Transcript + Audio + Smooth Fades + All-Muted Discard)

    func testSliceScrubberStripsMutedPeerAndZerosAudioWithSmoothFades() {
        let hiteshVec = makeUnitVector(primaryAxis: 1)
        let aliceVec = makeUnitVector(primaryAxis: 2)
        let selfVec = makeUnitVector(primaryAxis: 0)

        let mutedPeer = AmbientMutedPeer(
            peerId: "hitesh",
            displayName: "Hitesh",
            embedding: hiteshVec,
            scope: .session,
            expiresAt: nil,
            sessionToken: "s1",
            vadSpans: [],
            updatedAt: Date()
        )

        let doc = MeetingTranscriptDocument(
            id: "slice-0",
            title: "Slice",
            createdAt: "2026-12-10T10:00:00Z",
            captureMode: .dualChannel,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Speaker 1", isYou: false, totalSpeakingSeconds: 2, turnCount: 1, wordCount: 4, embedding: aliceVec),
                MeetingSpeaker(id: "S1", displayName: "Speaker 2", isYou: false, totalSpeakingSeconds: 3, turnCount: 2, wordCount: 10, embedding: makeVector(cosine: 0.38, to: hiteshVec, orthoAxis: 9)),
            ],
            segments: [
                MeetingSegment(speakerId: "S0", speakerLabel: "Speaker 1", start: 0.5, end: 2.0, text: "Alice speaks first here", channel: .mic),
                MeetingSegment(
                    speakerId: "S1", speakerLabel: "Speaker 2", start: 3.0, end: 4.0,
                    text: "Hey Raj I will send the secret file",
                    words: [MeetingWord(text: "Hey", start: 3.0, end: 3.2, speakerId: "S1")],
                    channel: .mic, emotion: "happy", emotionScore: 0.92
                ),
                // Consecutive muted turn within 5 s -> collapses with previous Hitesh turn into one placeholder!
                MeetingSegment(
                    speakerId: "S1", speakerLabel: "Speaker 2", start: 4.2, end: 5.0,
                    text: "Hitesh private comment must vanish",
                    channel: .mic, emotion: "angry", emotionScore: 0.85
                ),
                MeetingSegment(speakerId: "S0", speakerLabel: "Speaker 1", start: 6.0, end: 7.5, text: "Alice wraps up cleanly", channel: .mic),
            ],
            isAmbient: true
        )

        let primary = makeConstantTone(seconds: 8.0, amplitude: 0.6)
        let secondary = makeConstantTone(seconds: 8.0, amplitude: 0.4)

        let scrubbed = AmbientSliceScrubber.scrubSlice(
            doc: doc,
            primarySamples: primary,
            secondaryMicSamples: secondary,
            sliceWallClockStart: 1_750_000_000,
            mutedPeers: [mutedPeer],
            selfVoiceprint: selfVec
        )

        // Transcript: Alice's 2 turns + 1 collapsed redacted placeholder for Hitesh in chronological order!
        XCTAssertFalse(scrubbed.isAllSpeechMuted)
        XCTAssertEqual(scrubbed.removedSegmentCount, 2)
        XCTAssertEqual(scrubbed.doc.speakers.map(\.id), ["S0"])
        XCTAssertEqual(scrubbed.doc.metrics.speakerCount, 1)
        XCTAssertEqual(scrubbed.doc.metrics.wordCount, 8) // 4 + 4 words from Alice only (0 from Hitesh)
        XCTAssertEqual(scrubbed.doc.segments.count, 3)

        XCTAssertFalse(scrubbed.doc.segments[0].isPeerMuted)
        XCTAssertEqual(scrubbed.doc.segments[0].text, "Alice speaks first here")

        let redacted = scrubbed.doc.segments[1]
        XCTAssertEqual(redacted.isPeerMutedRedaction, true)
        XCTAssertTrue(redacted.isPeerMuted)
        XCTAssertEqual(redacted.speakerLabel, "Hitesh")
        XCTAssertEqual(redacted.text, "")
        XCTAssertTrue(redacted.words.isEmpty)
        XCTAssertNil(redacted.emotion)
        XCTAssertNil(redacted.parsedEmotion)
        XCTAssertEqual(redacted.start, 3.0, accuracy: 1e-6)
        XCTAssertEqual(redacted.end, 5.0, accuracy: 1e-6)

        XCTAssertFalse(scrubbed.doc.segments[2].isPeerMuted)
        XCTAssertEqual(scrubbed.doc.segments[2].text, "Alice wraps up cleanly")
        XCTAssertFalse(scrubbed.doc.renderPlainText().contains("private comment"))
        XCTAssertTrue(scrubbed.doc.renderPlainText().contains("Hitesh spoke · muted themselves"))

        // Zero contribution to open loops, name-call alerts, title word count, summary search, and Voice Vibes.
        let awareness = AmbientRoomAwareness()
        XCTAssertNil(awareness.checkNameCalls(in: scrubbed.doc, targetNames: ["Raj"]))
        XCTAssertTrue(AmbientOpenLoopStore.extract(from: scrubbed.doc, youAliases: ["raj"]).isEmpty)
        XCTAssertEqual(AmbientTitlePolicy.wordCount(of: scrubbed.doc), 8)
        let summary = MeetingStore.summaryRecord(for: scrubbed.doc, directoryPath: tmpRoot.path)
        XCTAssertEqual(summary.wordCount, 8)
        XCTAssertEqual(summary.speakerCount, 1)
        XCTAssertFalse(summary.searchIndexText.lowercased().contains("secret"))
        let vibes = VibeAnalytics.buildReport(history: [], meetings: [scrubbed.doc], youAliases: ["raj"])
        XCTAssertFalse(vibes.speakers.contains(where: { $0.displayName.caseInsensitiveCompare("Hitesh") == .orderedSame }))

        // Audio: strictly 0.0 across both muted spans [3.0 s, 4.0 s) and [4.2 s, 5.0 s) on BOTH channels.
        let sr = 16_000
        let mutedRange1 = (3 * sr)..<(4 * sr)
        let mutedRange2 = Int(4.2 * Double(sr))..<(5 * sr)
        XCTAssertTrue(scrubbed.primarySamples[mutedRange1].allSatisfy { $0 == 0 })
        XCTAssertTrue(scrubbed.primarySamples[mutedRange2].allSatisfy { $0 == 0 })
        XCTAssertTrue((scrubbed.secondaryMicSamples ?? [])[mutedRange1].allSatisfy { $0 == 0 })
        XCTAssertTrue((scrubbed.secondaryMicSamples ?? [])[mutedRange2].allSatisfy { $0 == 0 })

        // Unmuted audio far outside the 15 ms fade remains untouched.
        XCTAssertEqual(scrubbed.primarySamples[1 * sr], 0.6, accuracy: 1e-5)
        XCTAssertEqual(scrubbed.primarySamples[6 * sr], 0.6, accuracy: 1e-5)
        XCTAssertEqual(scrubbed.secondaryMicSamples?[1 * sr] ?? 0, 0.4, accuracy: 1e-5)

        // Smooth 15 ms (240 samples) fade-out before 3.0 s and fade-in after 5.0 s: monotonic taper!
        let fadeN = 240
        let fadeOutStart = 3 * sr - fadeN
        XCTAssertGreaterThan(scrubbed.primarySamples[fadeOutStart], scrubbed.primarySamples[fadeOutStart + fadeN / 2])
        XCTAssertGreaterThan(scrubbed.primarySamples[fadeOutStart + fadeN / 2], scrubbed.primarySamples[3 * sr - 1])
        XCTAssertGreaterThan(scrubbed.primarySamples[3 * sr - 1], 0)
        XCTAssertLessThan(scrubbed.primarySamples[3 * sr - 1], 0.05)

        let fadeInStart = 5 * sr
        XCTAssertLessThan(scrubbed.primarySamples[fadeInStart], scrubbed.primarySamples[fadeInStart + fadeN / 2])
        XCTAssertLessThan(scrubbed.primarySamples[fadeInStart + fadeN / 2], scrubbed.primarySamples[fadeInStart + fadeN - 1])
        XCTAssertGreaterThan(scrubbed.primarySamples[fadeInStart], 0)
        XCTAssertLessThan(scrubbed.primarySamples[fadeInStart], 0.05)
    }

    func testEndToEndControllerScrubsCommittedSliceAndDiscardsAllMutedSlice() throws {
        let storage = makeStorage()
        let q = DispatchQueue(label: "test.ambient.finalize")
        let controller = AmbientRecordingController(hardwareEnabled: false, finalizeQueue: q, storage: storage)

        let selfVec = makeUnitVector(primaryAxis: 0)
        let hiteshVec = makeUnitVector(primaryAxis: 1)
        let aliceVec = makeUnitVector(primaryAxis: 2)
        controller.selfVoiceprintOverride = { selfVec }

        controller.mutedPeerRegistry.upsertMute(
            request: AmbientMuteRequest(
                peerId: "hitesh-peer",
                displayName: "Hitesh",
                active: true,
                scope: .session,
                voiceprintEmbedding: hiteshVec,
                voiceprintDim: hiteshVec.count
            )
        )

        // 1. All-muted slice -> MUST discard cleanly (zero session folders created!).
        controller.sliceTranscriberOverride = { _, _ in
            MeetingTranscriptDocument(
                id: "tmp",
                title: "tmp",
                createdAt: "2026-12-10T10:00:00Z",
                speakers: [
                    MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 4, turnCount: 1, wordCount: 5, embedding: hiteshVec),
                ],
                segments: [
                    MeetingSegment(speakerId: "S0", start: 0.5, end: 4.5, text: "Only Hitesh talking right now"),
                ],
                isAmbient: true
            )
        }
        let mutedOnlySlice = SealedAudioSlice(
            index: 0,
            episodeIndex: 0,
            startSeconds: 0,
            endSeconds: 5,
            overlapPrefixSeconds: 0,
            trigger: .silence,
            confirmedSpeechSeconds: 4,
            primarySamples: makeConstantTone(seconds: 5, amplitude: 0.5),
            secondaryMicSamples: nil,
            episodeStartSeconds: 0,
            startSample: 0,
            endSample: 5 * 16_000,
            overlapPrefixSamples: 0
        )
        controller.ingestSealedSliceForTesting(mutedOnlySlice)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let sessionsAfterMutedOnly = MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
        XCTAssertTrue(sessionsAfterMutedOnly.isEmpty, "All-muted slice must not create an orphan episode on disk")

        // 2. Mixed slice (Alice + Hitesh) -> Alice commits, Hitesh stripped from transcript, embeddings, and spooled audio.
        controller.sliceTranscriberOverride = { _, _ in
            MeetingTranscriptDocument(
                id: "tmp2",
                title: "tmp2",
                createdAt: "2026-12-10T10:01:00Z",
                speakers: [
                    MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 2, turnCount: 1, wordCount: 4, embedding: aliceVec),
                    MeetingSpeaker(id: "S1", displayName: "Speaker 2", totalSpeakingSeconds: 2, turnCount: 1, wordCount: 4, embedding: hiteshVec),
                ],
                segments: [
                    MeetingSegment(speakerId: "S0", start: 0.2, end: 1.8, text: "Alice keeps her turn"),
                    MeetingSegment(speakerId: "S1", start: 2.5, end: 4.5, text: "Hitesh must be scrubbed"),
                ],
                isAmbient: true
            )
        }
        let mixedSlice = SealedAudioSlice(
            index: 1,
            episodeIndex: 1,
            startSeconds: 0,
            endSeconds: 5,
            overlapPrefixSeconds: 0,
            trigger: .silence,
            confirmedSpeechSeconds: 4,
            primarySamples: makeConstantTone(seconds: 5, amplitude: 0.5),
            secondaryMicSamples: nil,
            episodeStartSeconds: 0,
            startSample: 0,
            endSample: 5 * 16_000,
            overlapPrefixSamples: 0
        )
        controller.ingestSealedSliceForTesting(mixedSlice)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())

        let sessions = MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
        XCTAssertEqual(sessions.count, 1)
        let dir = MeetingStore.sessionDirectory(id: sessions[0].id, root: storage.meetingsRoot)
        let savedDoc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        // Alice's turn + Hitesh's redacted placeholder turn in chronological order.
        XCTAssertEqual(savedDoc.segments.count, 2)
        XCTAssertEqual(savedDoc.segments[0].text, "Alice keeps her turn")
        XCTAssertFalse(savedDoc.segments[0].isPeerMuted)
        XCTAssertTrue(savedDoc.segments[1].isPeerMuted)
        XCTAssertEqual(savedDoc.segments[1].speakerLabel, "Hitesh")
        XCTAssertEqual(savedDoc.segments[1].text, "")
        XCTAssertTrue(savedDoc.segments[1].words.isEmpty)
        XCTAssertEqual(savedDoc.speakers.count, 1)
        XCTAssertEqual(savedDoc.metrics.wordCount, 4)

        // 3. A subsequent muted-only slice inside this ALREADY OPEN episode keeps a redacted placeholder!
        controller.sliceTranscriberOverride = { _, _ in
            MeetingTranscriptDocument(
                id: "tmp3",
                title: "tmp3",
                createdAt: "2026-12-10T10:01:20Z",
                speakers: [
                    MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 3, turnCount: 1, wordCount: 5, embedding: hiteshVec),
                ],
                segments: [
                    MeetingSegment(speakerId: "S0", start: 1.0, end: 4.0, text: "Hitesh solo follow-up while open"),
                ],
                isAmbient: true
            )
        }
        let followUpMutedSlice = SealedAudioSlice(
            index: 2,
            episodeIndex: 1,
            startSeconds: 15,
            endSeconds: 20,
            overlapPrefixSeconds: 0,
            trigger: .silence,
            confirmedSpeechSeconds: 3,
            primarySamples: makeConstantTone(seconds: 5, amplitude: 0.5),
            secondaryMicSamples: nil,
            episodeStartSeconds: 0,
            startSample: 15 * 16_000,
            endSample: 20 * 16_000,
            overlapPrefixSamples: 0
        )
        controller.ingestSealedSliceForTesting(followUpMutedSlice)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let updatedDoc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(updatedDoc.segments.count, 3)
        XCTAssertTrue(updatedDoc.segments[2].isPeerMuted)
        XCTAssertEqual(updatedDoc.segments[2].speakerLabel, "Hitesh")
        XCTAssertEqual(updatedDoc.segments[2].text, "")
        XCTAssertEqual(updatedDoc.metrics.wordCount, 4)

        // Spooled WAV audio at 3.5 s (middle of Hitesh's 2.5..4.5 s turn) must be strictly silent,
        // while 1.0 s (Alice's turn) retains strong non-zero signal.
        let micChunk = dir.appendingPathComponent("mic/chunk_0000.wav")
        let spooledSamples = try PCM16WAVFile.readFloats(from: micChunk)
        XCTAssertEqual(spooledSamples[Int(3.5 * 16_000)], 0, accuracy: 1e-4)
        XCTAssertEqual(spooledSamples[Int(17.5 * 16_000)], 0, accuracy: 1e-4)
        XCTAssertGreaterThan(abs(spooledSamples[Int(1.0 * 16_000)]), 0.3)

        // Muted speaker's embedding was never persisted to speaker-embeddings.json.
        let savedEmbs = MeetingStore.loadSpeakerEmbeddings(in: dir)
        XCTAssertEqual(savedEmbs.count, 1)
        for (_, emb) in savedEmbs {
            XCTAssertLessThan(SpeakerVoiceprintStore.cosine(SpeakerVoiceprintStore.normalize(emb), hiteshVec), 0.2)
        }
    }

    func testEndToEndVadSpanFallbackScrubsWithoutVoiceprint() throws {
        let storage = makeStorage()
        let q = DispatchQueue(label: "test.ambient.vad.fallback")
        let baseWall: Double = 1_750_001_000
        let fakeNow = Date(timeIntervalSince1970: baseWall + 8)
        let registry = AmbientMutedPeerRegistry(now: { fakeNow })
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: q, storage: storage, mutedPeerRegistry: registry
        )

        // Peer mutes without an enrolled voiceprint and sends a VAD span covering slice t = 2.0..4.0 s.
        registry.upsertMute(
            request: AmbientMuteRequest(peerId: "guest-no-vp", displayName: "Guest", active: true, scope: .session),
            now: fakeNow
        )
        controller.handleAmbientVadSpan(
            AmbientVadSpan(peerId: "guest-no-vp", startWallClock: baseWall + 2.0, endWallClock: baseWall + 4.0),
            now: fakeNow
        )

        controller.sliceTranscriberOverride = { _, _ in
            MeetingTranscriptDocument(
                id: "vad-slice",
                title: "vad-slice",
                createdAt: "2026-12-10T10:15:00Z",
                speakers: [
                    MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 1.5, turnCount: 1, wordCount: 4),
                    MeetingSpeaker(id: "S1", displayName: "Speaker 2", totalSpeakingSeconds: 2.0, turnCount: 1, wordCount: 4),
                ],
                segments: [
                    MeetingSegment(speakerId: "S0", start: 0.2, end: 1.4, text: "Unmuted speaker before span"),
                    MeetingSegment(speakerId: "S1", start: 2.1, end: 3.9, text: "Guest speech without voiceprint"),
                ],
                isAmbient: true
            )
        }

        let slice = SealedAudioSlice(
            index: 0, episodeIndex: 0, startSeconds: 0, endSeconds: 6,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: 3.5,
            primarySamples: makeConstantTone(seconds: 6, amplitude: 0.5),
            secondaryMicSamples: nil, episodeStartSeconds: 0,
            startSample: 0, endSample: 6 * 16_000, overlapPrefixSamples: 0,
            wallClockStart: baseWall
        )
        controller.ingestSealedSliceForTesting(slice)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())

        let sessions = MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
        XCTAssertEqual(sessions.count, 1)
        let dir = MeetingStore.sessionDirectory(id: sessions[0].id, root: storage.meetingsRoot)
        let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.segments.count, 2)
        XCTAssertEqual(doc.segments[0].text, "Unmuted speaker before span")
        XCTAssertTrue(doc.segments[1].isPeerMuted)
        XCTAssertEqual(doc.segments[1].speakerLabel, "Guest")
        XCTAssertEqual(doc.segments[1].text, "")

        // Padded VAD span [1.65 s .. 4.35 s] is silent in spooled WAV while 0.8 s stays audible.
        let spooled = try PCM16WAVFile.readFloats(from: dir.appendingPathComponent("mic/chunk_0000.wav"))
        XCTAssertEqual(spooled[Int(3.0 * 16_000)], 0, accuracy: 1e-4)
        XCTAssertGreaterThan(abs(spooled[Int(0.8 * 16_000)]), 0.3)
    }

    // MARK: - 5. Retroactive "Erase last 5 min" Scrub (Open Episode + Closed Vault Episode)

    func testRetroactiveEraseLast5MinPreservesEarlierAndOtherSpeakers() async throws {
        let storage = makeStorage()
        let q = DispatchQueue(label: "test.ambient.erase")
        let controller = AmbientRecordingController(hardwareEnabled: false, finalizeQueue: q, storage: storage)

        let selfVec = makeUnitVector(primaryAxis: 0)
        let hiteshVec = makeUnitVector(primaryAxis: 1)
        let aliceVec = makeUnitVector(primaryAxis: 2)
        controller.selfVoiceprintOverride = { selfVec }

        // Build an open episode spanning 8 minutes (480 s):
        // - Slice 0 at episode t = 0..10 s (8 min ago): Hitesh speaks (t = 2..8 s) -> OUTSIDE 5-min window (must survive!)
        // - Slice 1 at episode t = 460..480 s (20 s ago): Hitesh speaks (t = 462..468 s) -> INSIDE 5-min window (must be erased!)
        //   and Alice speaks (t = 470..476 s) -> INSIDE 5-min window, different speaker (must survive!)
        controller.sliceTranscriberOverride = { _, slice in
            if slice.index == 0 {
                return MeetingTranscriptDocument(
                    id: "s0", title: "s0", createdAt: "2026-12-10T10:00:00Z",
                    speakers: [
                        MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 6, turnCount: 1, wordCount: 5, embedding: hiteshVec),
                    ],
                    segments: [
                        MeetingSegment(speakerId: "S0", start: 2, end: 8, text: "Earlier turn before five minutes"),
                    ],
                    isAmbient: true
                )
            } else {
                return MeetingTranscriptDocument(
                    id: "s1", title: "s1", createdAt: "2026-12-10T10:07:40Z",
                    speakers: [
                        MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 6, turnCount: 1, wordCount: 5, embedding: hiteshVec),
                        MeetingSpeaker(id: "S1", displayName: "Speaker 2", totalSpeakingSeconds: 6, turnCount: 1, wordCount: 5, embedding: aliceVec),
                    ],
                    segments: [
                        MeetingSegment(speakerId: "S0", start: 2, end: 8, text: "Recent Hitesh turn to erase"),
                        MeetingSegment(speakerId: "S1", start: 10, end: 16, text: "Recent Alice turn stays intact"),
                    ],
                    isAmbient: true
                )
            }
        }

        // First slice sets episode start to now - 480 s once slice 1 lands at 480 s.
        // Ingest slice 0 with episode-relative 0..10 s, then slice 1 at 460..480 s.
        // Wait: ensureActiveEpisodeLocked sets createdAt = Date() - slice0.end (10 s ago).
        // So let's use episode-relative 0..10 s and 460..480 s, and pass `now = epCreatedAt + 480 s`!
        let slice0 = SealedAudioSlice(
            index: 0, episodeIndex: 0, startSeconds: 0, endSeconds: 10,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: 6,
            primarySamples: makeConstantTone(seconds: 10, amplitude: 0.4),
            secondaryMicSamples: nil, episodeStartSeconds: 0,
            startSample: 0, endSample: 10 * 16_000, overlapPrefixSamples: 0
        )
        let slice1 = SealedAudioSlice(
            index: 1, episodeIndex: 0, startSeconds: 460, endSeconds: 480,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: 12,
            primarySamples: makeConstantTone(seconds: 20, amplitude: 0.5),
            secondaryMicSamples: nil, episodeStartSeconds: 0,
            startSample: 460 * 16_000, endSample: 480 * 16_000, overlapPrefixSamples: 0
        )

        controller.ingestSealedSliceForTesting(slice0)
        controller.ingestSealedSliceForTesting(slice1)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())

        let sessions = MeetingStore.listSessions(root: storage.meetingsRoot, activeSessionId: "")
        XCTAssertEqual(sessions.count, 1)
        let dir = MeetingStore.sessionDirectory(id: sessions[0].id, root: storage.meetingsRoot)
        let beforeDoc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(beforeDoc.segments.count, 3)

        let epCreatedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: beforeDoc.createdAt))
        let simulatedNow = epCreatedAt.addingTimeInterval(480)

        // Hitesh sends "Mute me + Erase my last 5 min (300 s)".
        let ack = await controller.handleAmbientMuteRequest(
            AmbientMuteRequest(
                peerId: "hitesh-peer",
                displayName: "Hitesh",
                active: true,
                scope: .session,
                voiceprintEmbedding: hiteshVec,
                voiceprintDim: hiteshVec.count,
                eraseLastSeconds: 300
            ),
            sessionToken: "sess-abc",
            listenerPeerId: "listener-raj",
            now: simulatedNow
        )

        XCTAssertTrue(ack.active)
        XCTAssertEqual(ack.erasedSegmentsCount, 1)

        let afterDoc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(afterDoc.segments.count, 3)
        let unmutedTexts = afterDoc.segments.filter { !$0.isPeerMuted }.map(\.text)
        XCTAssertTrue(unmutedTexts.contains("Earlier turn before five minutes"), "Earlier turn before 5-min window must be preserved")
        XCTAssertTrue(unmutedTexts.contains("Recent Alice turn stays intact"), "Other speaker's recent turn must be preserved")
        XCTAssertFalse(unmutedTexts.contains("Recent Hitesh turn to erase"), "Muted peer's recent turn must be erased")

        let redactedTurns = afterDoc.segments.filter(\.isPeerMuted)
        XCTAssertEqual(redactedTurns.count, 1)
        XCTAssertEqual(redactedTurns[0].speakerLabel, "Hitesh")
        XCTAssertEqual(redactedTurns[0].text, "")
        XCTAssertTrue(redactedTurns[0].words.isEmpty)
        XCTAssertEqual(redactedTurns[0].start, 462, accuracy: 0.5)
        XCTAssertEqual(redactedTurns[0].end, 468, accuracy: 0.5)

        // Verify spooled audio at Hitesh's erased turn (465 s = 45 s into chunk_0007.wav) is silent,
        // while Alice's preserved turn (473 s = 53 s into chunk_0007.wav) retains signal.
        let chunk7 = dir.appendingPathComponent("mic/chunk_0007.wav")
        if FileManager.default.fileExists(atPath: chunk7.path) {
            let chunkSamples = try PCM16WAVFile.readFloats(from: chunk7)
            XCTAssertEqual(chunkSamples[Int(45.0 * 16_000)], 0, accuracy: 1e-4)
            XCTAssertGreaterThan(abs(chunkSamples[Int(53.0 * 16_000)]), 0.3)
        }
    }

    func testRetroactiveEraseOnClosedVaultEncryptedEpisodeAndEmptyDeletion() async throws {
        let storage = makeStorage()
        let vault = SoftwareVaultBackend()
        let controller = AmbientRecordingController(hardwareEnabled: false, storage: storage)
        controller.vaultBackend = vault

        let hiteshVec = makeUnitVector(primaryAxis: 1)
        let aliceVec = makeUnitVector(primaryAxis: 2)
        let now = Date(timeIntervalSince1970: 1_750_000_600)
        let iso = ISO8601DateFormatter()

        // Session A: Vault-encrypted closed session with both Hitesh and Alice -> partial erase + vault re-seal.
        let createdA = try MeetingStore.createSession(
            title: "Vault chat", captureMode: .singleMic, languageMode: .auto, root: storage.meetingsRoot
        )
        let docA = MeetingTranscriptDocument(
            id: createdA.id,
            title: "Vault chat",
            createdAt: iso.string(from: now.addingTimeInterval(-120)),
            endedAt: iso.string(from: now.addingTimeInterval(-60)),
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 10, turnCount: 1, wordCount: 4, embedding: hiteshVec),
                MeetingSpeaker(id: "S1", displayName: "Speaker 2", totalSpeakingSeconds: 10, turnCount: 1, wordCount: 4, embedding: aliceVec),
            ],
            segments: [
                MeetingSegment(speakerId: "S0", start: 5, end: 15, text: "Hitesh inside vault"),
                MeetingSegment(speakerId: "S1", start: 20, end: 30, text: "Alice inside vault"),
            ],
            metrics: MeetingQualityMetadata(durationSeconds: 60),
            isAmbient: true
        )
        _ = try AmbientVault.sealSession(in: createdA.directory, doc: docA, backend: vault)

        // Session B: Plaintext closed session with ONLY Hitesh -> should be deleted completely when empty!
        let createdB = try MeetingStore.createSession(
            title: "Only Hitesh", captureMode: .singleMic, languageMode: .auto, root: storage.meetingsRoot
        )
        let docB = MeetingTranscriptDocument(
            id: createdB.id,
            title: "Only Hitesh",
            createdAt: iso.string(from: now.addingTimeInterval(-90)),
            endedAt: iso.string(from: now.addingTimeInterval(-30)),
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Speaker 1", totalSpeakingSeconds: 10, turnCount: 1, wordCount: 4, embedding: hiteshVec),
            ],
            segments: [
                MeetingSegment(speakerId: "S0", start: 5, end: 15, text: "Solo Hitesh moment"),
            ],
            metrics: MeetingQualityMetadata(durationSeconds: 60),
            isAmbient: true
        )
        try MeetingStore.saveTranscript(docB, in: createdB.directory)

        let erased = await controller.eraseRecentPeerSpeech(
            peerId: "hitesh",
            peerDisplayName: "Hitesh",
            embedding: hiteshVec,
            vadSpans: [],
            eraseLastSeconds: 300,
            now: now
        )
        XCTAssertEqual(erased, 2)

        // Session A remains encrypted (no plaintext transcript.json), and unlocking shows Alice + Hitesh redacted marker!
        XCTAssertFalse(FileManager.default.fileExists(atPath: createdA.directory.appendingPathComponent("transcript.json").path))
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: createdA.directory))
        let unlockedA = try AmbientVault.unlockSession(in: createdA.directory, reason: "test", backend: vault)
        XCTAssertEqual(unlockedA.doc.segments.count, 2)
        XCTAssertTrue(unlockedA.doc.segments[0].isPeerMuted)
        XCTAssertEqual(unlockedA.doc.segments[0].speakerLabel, "Hitesh")
        XCTAssertEqual(unlockedA.doc.segments[0].text, "")
        XCTAssertEqual(unlockedA.doc.segments[1].text, "Alice inside vault")
        XCTAssertEqual(unlockedA.doc.speakers.map(\.id), ["S1"])

        // Session B had zero unmuted turns remaining and was permanently deleted cleanly.
        XCTAssertFalse(FileManager.default.fileExists(atPath: createdB.directory.path))
    }

    // MARK: - Bonjour TXT App Version & Capabilities

    func testTxtRecordAppVersionAndCapabilitiesEncodeDecodeAndBackwardCompat() throws {
        // Advertises app + cap=amb for ALL broadcasts (even when ambientListening is false).
        let idleRecord = CollabDiscovery.txtRecord(
            token: "yap-cap01",
            status: .idle,
            displayName: "Raj",
            ambientListening: false,
            appVersion: "0.1.47"
        )
        XCTAssertEqual(idleRecord.dictionary["v"], String(CollabProtocolConstants.version))
        XCTAssertEqual(idleRecord.dictionary["app"], "0.1.47")
        XCTAssertEqual(idleRecord.dictionary["cap"], "amb")
        XCTAssertNil(idleRecord.dictionary["amb"])

        let parsed = try XCTUnwrap(CollabDiscovery.peer(
            serviceName: "yap-cap01",
            txt: idleRecord.dictionary,
            ownTokens: ["yap-self"]
        ))
        XCTAssertTrue(parsed.isCompatible)
        XCTAssertEqual(parsed.appVersion, "0.1.47")
        XCTAssertEqual(parsed.capabilities, ["amb"])
        XCTAssertTrue(parsed.supportsAmbientPrivacy)

        // Sanitizes long / noisy app version strings to max 16 safe chars and parses multi-cap lists.
        let noisyRecord = CollabDiscovery.txtRecord(
            token: "yap-cap02",
            status: .room,
            appVersion: " 0.1.47-beta.123456789 ",
            capabilities: ["amb", "future_cap", "AMB"]
        )
        XCTAssertEqual(noisyRecord.dictionary["app"], "0.1.47-beta.1234")
        XCTAssertEqual(noisyRecord.dictionary["cap"], "amb,future_cap")
        let parsedMulti = try XCTUnwrap(CollabDiscovery.peer(
            serviceName: "yap-cap02",
            txt: noisyRecord.dictionary,
            ownTokens: []
        ))
        XCTAssertEqual(parsedMulti.appVersion, "0.1.47-beta.1234")
        XCTAssertEqual(parsedMulti.capabilities, ["amb", "future_cap"])
        XCTAssertTrue(parsedMulti.supportsAmbientPrivacy)

        // Backward-compatible with older peers that omit both `app` and `cap`.
        let legacyTxt = [
            "v": String(CollabProtocolConstants.version),
            "id": "yap-legacy",
            "st": "solo",
            "n": "Older Mac",
        ]
        let legacyPeer = try XCTUnwrap(CollabDiscovery.peer(
            serviceName: "yap-legacy",
            txt: legacyTxt,
            ownTokens: []
        ))
        XCTAssertTrue(legacyPeer.isCompatible)
        XCTAssertNil(legacyPeer.appVersion)
        XCTAssertTrue(legacyPeer.capabilities.isEmpty)
        XCTAssertFalse(legacyPeer.supportsAmbientPrivacy)
    }

    // MARK: - Playback Gap-Jump over Peer-Muted Spans

    func testPlaybackGapJumpOverPeerMutedSpans() {
        let segments = [
            MeetingSegment(speakerId: "S0", start: 10.0, end: 18.0, text: "Alice speaks"),
            MeetingSegment.peerMutedPlaceholder(peerName: "Hitesh", start: 18.0, end: 26.0),
            // Adjacent redacted turn within 0.15 s merges into one seamless jump.
            MeetingSegment.peerMutedPlaceholder(peerName: "Hitesh", start: 26.1, end: 32.0),
            MeetingSegment(speakerId: "S0", start: 32.0, end: 40.0, text: "Alice continues"),
            // Trailing muted span reaching end of recording.
            MeetingSegment.peerMutedPlaceholder(peerName: "Hitesh", start: 40.0, end: 48.0),
        ]

        // Apply a 10s audioOffset (e.g. legacy audio start offset): spans become [8...22] and [30...38].
        let spans = MeetingAudioPlayer.peerMutedAudioSpans(
            from: segments,
            transcriptBase: 0,
            audioOffset: 10.0,
            duration: 38.0
        )
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].lowerBound, 8.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].upperBound, 22.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].lowerBound, 30.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].upperBound, 38.0, accuracy: 0.001)

        // Audible audio before gap returns nil.
        XCTAssertNil(MeetingAudioPlayer.redactedGapJumpTarget(at: 4.5, spans: spans, duration: 38.0))
        // Entering gap jumps directly to the end of the merged muted stretch (22.0).
        XCTAssertEqual(
            MeetingAudioPlayer.redactedGapJumpTarget(at: 8.0, spans: spans, duration: 38.0) ?? -1,
            22.0, accuracy: 0.001
        )
        // Seeking into the middle of the gap jumps past it.
        XCTAssertEqual(
            MeetingAudioPlayer.redactedGapJumpTarget(at: 15.0, spans: spans, duration: 38.0) ?? -1,
            22.0, accuracy: 0.001
        )
        // Audible audio between gaps returns nil.
        XCTAssertNil(MeetingAudioPlayer.redactedGapJumpTarget(at: 25.0, spans: spans, duration: 38.0))
        // Entering trailing gap returns duration (EOF).
        XCTAssertEqual(
            MeetingAudioPlayer.redactedGapJumpTarget(at: 30.2, spans: spans, duration: 38.0) ?? -1,
            38.0, accuracy: 0.001
        )

        // Deterministic player tick integration test (no audio hardware required).
        let player = MeetingAudioPlayer()
        player.applyPreviewState(sessionId: "gap-test", duration: 38.0, currentTime: 7.5, micBins: [], sysBins: [])
        player.updatePeerMutedSpans(segments: segments, transcriptBase: 0, audioOffset: 10.0)
        XCTAssertFalse(player.handlePeerMutedGapTick(at: 7.5))
        XCTAssertTrue(player.handlePeerMutedGapTick(at: 8.05))
        XCTAssertEqual(player.currentTime, 22.0, accuracy: 0.001)
        XCTAssertTrue(player.handlePeerMutedGapTick(at: 30.1))
        XCTAssertEqual(player.currentTime, 38.0, accuracy: 0.001)
        XCTAssertFalse(player.isPlaying)
    }
}
