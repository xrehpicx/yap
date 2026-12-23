import CryptoKit
import Network
import XCTest

@testable import yap_helper

/// Phase 1 of collaborative rooms: Noise transport, pairing codes, identity and Trusted Macs,
/// signed rosters, Voice ID sync, and the backwards-compatible meeting model additions.
final class CollabPhase1Tests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        super.tearDown()
    }

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yap-collab-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - Noise XX

    /// Runs the three XX messages between two sessions and returns them ready for transport.
    private func handshake(
        initiatorKey: Curve25519.KeyAgreement.PrivateKey = .init(),
        responderKey: Curve25519.KeyAgreement.PrivateKey = .init()
    ) throws -> (NoiseXXSession, NoiseXXSession) {
        let initiator = NoiseXXSession(role: .initiator, staticKey: initiatorKey)
        let responder = NoiseXXSession(role: .responder, staticKey: responderKey)
        let m1 = try initiator.writeHandshakeMessage(payload: Data("hi".utf8))
        XCTAssertEqual(try responder.readHandshakeMessage(m1), Data("hi".utf8))
        let m2 = try responder.writeHandshakeMessage(payload: Data("from responder".utf8))
        XCTAssertEqual(try initiator.readHandshakeMessage(m2), Data("from responder".utf8))
        let m3 = try initiator.writeHandshakeMessage(payload: Data("from initiator".utf8))
        XCTAssertEqual(try responder.readHandshakeMessage(m3), Data("from initiator".utf8))
        return (initiator, responder)
    }

    func testNoiseXXHandshakeAuthenticatesStaticKeysAndRoundTripsBothWays() throws {
        let iKey = Curve25519.KeyAgreement.PrivateKey()
        let rKey = Curve25519.KeyAgreement.PrivateKey()
        let (initiator, responder) = try handshake(initiatorKey: iKey, responderKey: rKey)

        XCTAssertTrue(initiator.isHandshakeComplete)
        XCTAssertTrue(responder.isHandshakeComplete)
        XCTAssertEqual(initiator.handshakeHash, responder.handshakeHash)
        XCTAssertEqual(initiator.handshakeHash.count, 32)
        XCTAssertEqual(initiator.remoteStaticPublicKey, rKey.publicKey.rawRepresentation)
        XCTAssertEqual(responder.remoteStaticPublicKey, iKey.publicKey.rawRepresentation)

        // Several frames each way exercise the 64-bit counter nonces.
        for i in 0..<5 {
            let outbound = Data("initiator frame \(i)".utf8)
            let sealed = try initiator.encryptFrame(type: CollabFrameType.control.rawValue, flags: UInt8(i), payload: outbound)
            XCTAssertFalse(sealed.range(of: outbound) != nil, "payload must not appear in clear")
            var reader = CollabFrameReader()
            reader.append(sealed)
            let frame = try XCTUnwrap(try reader.nextFrame())
            XCTAssertEqual(frame.flags, UInt8(i))
            XCTAssertEqual(try responder.decryptFrame(frame), outbound)

            let reply = Data(repeating: UInt8(i), count: 1000 + i)
            var back = CollabFrameReader()
            back.append(try responder.encryptFrame(type: CollabFrameType.audio.rawValue, payload: reply))
            XCTAssertEqual(try initiator.decryptFrame(try XCTUnwrap(try back.nextFrame())), reply)
        }
    }

    func testNoiseProtocolNameIsExactlyOneHashLong() {
        // A 32-byte name is used as h directly (no hashing), per the Noise spec.
        XCTAssertEqual(Data(NoiseXXSession.protocolName.utf8).count, 32)
        let state = NoiseSymmetricState(protocolName: NoiseXXSession.protocolName)
        XCTAssertEqual(state.handshakeHash, Data(NoiseXXSession.protocolName.utf8))
        XCTAssertEqual(state.chainingKey, state.handshakeHash)
    }

    func testNoiseRejectsFlippedCiphertextAndHeaderBytes() throws {
        let (initiator, responder) = try handshake()
        let payload = Data("Speaker cards".utf8)

        // Flipped ciphertext byte.
        var sealed = try initiator.encryptFrame(type: CollabFrameType.control.rawValue, payload: payload)
        sealed[sealed.count - 20] ^= 0x01
        var reader = CollabFrameReader()
        reader.append(sealed)
        XCTAssertThrowsError(try responder.decryptFrame(try XCTUnwrap(try reader.nextFrame()))) { error in
            XCTAssertEqual(error as? CollabError, .decryptionFailed)
        }

        // Flipped header (associated data) byte: same ciphertext, different flags.
        let (i2, r2) = try handshake()
        var sealed2 = try i2.encryptFrame(type: CollabFrameType.control.rawValue, flags: 0, payload: payload)
        sealed2[1] ^= 0x80
        var reader2 = CollabFrameReader()
        reader2.append(sealed2)
        XCTAssertThrowsError(try r2.decryptFrame(try XCTUnwrap(try reader2.nextFrame()))) { error in
            XCTAssertEqual(error as? CollabError, .decryptionFailed)
        }

        // A replayed frame fails because the receive nonce has moved on.
        let (i3, r3) = try handshake()
        let once = try i3.encryptFrame(type: CollabFrameType.control.rawValue, payload: payload)
        var reader3 = CollabFrameReader()
        reader3.append(once + once)
        XCTAssertEqual(try r3.decryptFrame(try XCTUnwrap(try reader3.nextFrame())), payload)
        XCTAssertThrowsError(try r3.decryptFrame(try XCTUnwrap(try reader3.nextFrame())))
    }

    func testNoiseHandshakeFailsWhenMessageTwoIsTampered() throws {
        let initiator = NoiseXXSession(role: .initiator, staticKey: .init())
        let responder = NoiseXXSession(role: .responder, staticKey: .init())
        _ = try responder.readHandshakeMessage(try initiator.writeHandshakeMessage())
        var m2 = try responder.writeHandshakeMessage()
        m2[40] ^= 0x01  // inside the encrypted static key
        XCTAssertThrowsError(try initiator.readHandshakeMessage(m2))
        XCTAssertFalse(initiator.isHandshakeComplete)
        // Out-of-turn calls are refused.
        XCTAssertThrowsError(try responder.writeHandshakeMessage())
    }

    func testOversizedFramesAreRejectedBeforeAllocation() throws {
        var reader = CollabFrameReader()
        let header = CollabFrameHeader(
            type: CollabFrameType.audio.rawValue, flags: 0,
            length: UInt32(CollabProtocolConstants.maxFramePayload + 1))
        reader.append(header.encoded)  // only 6 bytes buffered
        XCTAssertThrowsError(try reader.nextFrame()) { error in
            XCTAssertEqual(error as? CollabError, .frameTooLarge(CollabProtocolConstants.maxFramePayload + 1))
        }
        XCTAssertEqual(reader.bufferedByteCount, CollabFrameHeader.byteCount)

        let (initiator, _) = try handshake()
        let tooBig = Data(count: CollabProtocolConstants.maxFramePayload)
        XCTAssertThrowsError(try initiator.encryptFrame(type: CollabFrameType.audio.rawValue, payload: tooBig)) { error in
            guard case .frameTooLarge = error as? CollabError else { return XCTFail("\(error)") }
        }

        // Handshake messages have Noise's 64 KiB cap.
        let responder = NoiseXXSession(role: .responder, staticKey: .init())
        XCTAssertThrowsError(try responder.readHandshakeMessage(Data(count: 70_000)))
    }

    func testFrameReaderReassemblesSplitAndCoalescedChunks() throws {
        let a = CollabFrame(type: 2, flags: 1, payload: Data("alpha".utf8)).encoded()
        let b = CollabFrame(type: 3, flags: 0, payload: Data(repeating: 7, count: 300)).encoded()
        let stream = a + b
        var reader = CollabFrameReader()
        var frames: [CollabFrame] = []
        for byte in stream {
            reader.append(Data([byte]))
            while let frame = try reader.nextFrame() { frames.append(frame) }
        }
        XCTAssertEqual(frames.map(\.type), [2, 3])
        XCTAssertEqual(frames[0].payload, Data("alpha".utf8))
        XCTAssertEqual(frames[1].payload.count, 300)
        XCTAssertEqual(reader.bufferedByteCount, 0)
    }

    // MARK: - Pairing code & limiter

    func testPinAttemptLimiterBacksOffThenLocksOutAndRotates() {
        var now = Date(timeIntervalSince1970: 1_000_000)
        let limiter = PinAttemptLimiter(now: { now })
        let peer = "peer-a"
        XCTAssertEqual(limiter.check(peer: peer), .allowed(attemptsRemaining: 5))

        let expectedWaits: [TimeInterval] = [1, 2, 5, 15]
        for (i, wait) in expectedWaits.enumerated() {
            XCTAssertEqual(limiter.recordFailure(peer: peer), .tooSoon(retryAfter: wait))
            XCTAssertEqual(limiter.attemptsRemaining(peer: peer), 4 - i)
            XCTAssertEqual(limiter.check(peer: peer), .tooSoon(retryAfter: wait))
            now += wait
            XCTAssertEqual(limiter.check(peer: peer), .allowed(attemptsRemaining: 4 - i))
        }
        XCTAssertEqual(limiter.codeGeneration, 0)
        XCTAssertEqual(limiter.recordFailure(peer: peer), .lockedOut(retryAfter: 300))
        XCTAssertEqual(limiter.codeGeneration, 1, "a lockout rotates to a fresh code")
        // Rotating identities does not buy more guesses: the global counter is locked too.
        XCTAssertEqual(limiter.check(peer: "peer-b"), .lockedOut(retryAfter: 300))

        now += 299
        if case .lockedOut = limiter.check(peer: peer) {} else { XCTFail("still locked") }
        now += 1
        XCTAssertEqual(limiter.check(peer: peer), .allowed(attemptsRemaining: 5))

        limiter.recordFailure(peer: peer)
        limiter.recordSuccess(peer: peer)
        XCTAssertEqual(limiter.check(peer: peer), .allowed(attemptsRemaining: 5))
    }

    func testPairingCodeIsFourDigitsBoundToChannelAndNonces() {
        let h = Data(repeating: 1, count: 32)
        let nh = Data(repeating: 2, count: 16)
        let nj = Data(repeating: 3, count: 16)
        let code = CollabPairingCode.derive(handshakeHash: h, hostNonce: nh, joinerNonce: nj)
        XCTAssertEqual(code.count, 4)
        XCTAssertTrue(code.allSatisfy(\.isNumber))
        XCTAssertEqual(code, CollabPairingCode.derive(handshakeHash: h, hostNonce: nh, joinerNonce: nj))

        var distinct: Set<String> = []
        for i in 0..<64 {
            var other = h
            other[0] = UInt8(i)
            distinct.insert(CollabPairingCode.derive(handshakeHash: other, hostNonce: nh, joinerNonce: nj))
        }
        XCTAssertGreaterThan(distinct.count, 50, "a different channel gives a different code")
        XCTAssertEqual(CollabPairingCode.normalize(" 4-8 2 1 9"), "4821")
        XCTAssertEqual(CollabPairingCode.randomNonce().count, 16)
        XCTAssertNotEqual(CollabPairingCode.randomNonce(), CollabPairingCode.randomNonce())
    }

    // MARK: - Pairing over the in-memory transport

    /// What the joining Mac showed, and how often the host's user was asked.
    private actor CodeBoard {
        private var sas: CollabPairingSAS?
        private var waiters: [CheckedContinuation<CollabPairingSAS, Never>] = []
        private(set) var prompts: [CollabRoomCheckPrompt] = []
        private(set) var approvals = 0

        func record(_ prompt: CollabRoomCheckPrompt) {
            prompts.append(prompt)
            if sas == nil {
                sas = prompt.sas
                waiters.forEach { $0.resume(returning: prompt.sas) }
                waiters.removeAll()
            }
        }

        func shownSAS() async -> CollabPairingSAS {
            if let sas { return sas }
            return await withCheckedContinuation { waiters.append($0) }
        }

        func recordApproval() { approvals += 1 }
    }

    private struct Side {
        let identity: CollabIdentity
        let trusted: TrustedPeerStore
        let dir: URL
    }

    private func makeSide() -> Side {
        let dir = makeTempDir()
        return Side(identity: .generate(), trusted: TrustedPeerStore(directory: dir), dir: dir)
    }

    private func connect(_ host: Side, _ joiner: Side) async throws -> (host: CollabSecureChannel, joiner: CollabSecureChannel, hostTransport: InMemoryCollabTransport, joinerTransport: InMemoryCollabTransport) {
        let (hostTransport, joinerTransport) = InMemoryCollabTransport.makePair()
        async let hostChannel = CollabSecureChannel.establish(role: .responder, transport: hostTransport, staticKey: host.identity.staticKey)
        let joinerChannel = try await CollabSecureChannel.establish(role: .initiator, transport: joinerTransport, staticKey: joiner.identity.staticKey)
        return (try await hostChannel, joinerChannel, hostTransport, joinerTransport)
    }

    private func hello(_ host: Side, _ joiner: Side, _ channels: (host: CollabSecureChannel, joiner: CollabSecureChannel)) async throws -> (peerSeenByHost: CollabPeerInfo, peerSeenByJoiner: CollabPeerInfo) {
        async let seenByHost = channels.host.exchangeHello(identity: host.identity, displayName: "Host Mac", intent: .voiceprintSync, appVersion: "test")
        let seenByJoiner = try await channels.joiner.exchangeHello(identity: joiner.identity, displayName: "Joiner\nMac", intent: .voiceprintSync, appVersion: "test")
        return (try await seenByHost, seenByJoiner)
    }

    func testReversedCodePairingWithWrongThenRightCodeAndAllowTrustsBothMacs() async throws {
        let host = makeSide()
        let joiner = makeSide()
        let channels = try await connect(host, joiner)
        XCTAssertEqual(channels.host.handshakeHash, channels.joiner.handshakeHash)
        let peers = try await hello(host, joiner, (channels.host, channels.joiner))
        XCTAssertEqual(peers.peerSeenByHost.deviceId, joiner.identity.deviceId)
        XCTAssertEqual(peers.peerSeenByHost.displayName, "JoinerMac", "control characters are stripped")
        XCTAssertEqual(peers.peerSeenByHost.staticPublicKey, joiner.identity.staticPublicKey)
        XCTAssertEqual(peers.peerSeenByJoiner.signingPublicKey, host.identity.signingPublicKey)

        let board = CodeBoard()
        let clock = TestClock()
        let limiter = PinAttemptLimiter(now: { clock.now })
        let pairings = CollabPendingPairings(limiter: limiter)
        let limiterKey = peers.peerSeenByHost.limiterKey
        async let hostOutcome = CollabPairing.host(
            channel: channels.host, peer: peers.peerSeenByHost, requestId: "r1", trustedPeers: host.trusted,
            pairings: pairings, autoAcceptTrusted: false, requireSameRoom: true, hostListening: false,
            approve: { isTrusted in
                XCTAssertFalse(isTrusted)
                await board.recordApproval()
                // The host's user reads the code off the joining Mac's screen: a typo first.
                let shown = await board.shownSAS()
                XCTAssertEqual(pairings.verifyTypedPin(id: "r1", pin: shown.pin == "1234" ? "4321" : "1234"),
                               .wrong(attemptsRemaining: 4, retryAfter: 1))
                XCTAssertEqual(pairings.request(id: "r1")?.lastPinWrong, true)
                clock.advance(by: 2)
                XCTAssertEqual(pairings.verifyTypedPin(id: "r1", pin: shown.pin), .verified)
                return .allow(trust: true)
            })
        let joinOutcome = try await CollabPairing.join(
            channel: channels.joiner, peer: peers.peerSeenByJoiner, trustedPeers: joiner.trusted,
            roomCheck: { prompt in
                await board.record(prompt)
                return true
            },
            awaitingApproval: {})
        let hosted = try await hostOutcome

        XCTAssertTrue(joinOutcome.usedCode)
        XCTAssertTrue(joinOutcome.trusted)
        XCTAssertEqual(joinOutcome.verification, .typedCode)
        XCTAssertTrue(hosted.usedCode)
        XCTAssertTrue(hosted.trusted)
        XCTAssertEqual(hosted.verification, .typedCode)
        let prompts = await board.prompts
        XCTAssertEqual(prompts.map(\.verification), [.unverified, .typedCode], "the joining Mac learns it was verified")
        XCTAssertEqual(prompts.first?.hostListening, false)
        let approvals = await board.approvals
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(limiter.attemptsRemaining(peer: limiterKey), 5, "a right code clears the counter")
        XCTAssertTrue(pairings.all.isEmpty, "the request leaves the host's list once decided")

        XCTAssertTrue(host.trusted.isTrusted(
            deviceId: joiner.identity.deviceId, staticPublicKey: joiner.identity.staticPublicKey,
            signingPublicKey: joiner.identity.signingPublicKey))
        XCTAssertTrue(joiner.trusted.isTrusted(
            deviceId: host.identity.deviceId, staticPublicKey: host.identity.staticPublicKey,
            signingPublicKey: host.identity.signingPublicKey))
        // Persisted with owner-only permissions.
        let reloaded = TrustedPeerStore(directory: host.dir)
        XCTAssertEqual(reloaded.peer(deviceId: joiner.identity.deviceId)?.displayName, "JoinerMac")
    }

    func testTrustedMacSkipsCodeAndAutoAcceptSkipsPrompt() async throws {
        let host = makeSide()
        let joiner = makeSide()
        host.trusted.trust(
            deviceId: joiner.identity.deviceId, displayName: "Joiner", staticPublicKey: joiner.identity.staticPublicKey,
            signingPublicKey: joiner.identity.signingPublicKey)
        joiner.trusted.trust(
            deviceId: host.identity.deviceId, displayName: "Host", staticPublicKey: host.identity.staticPublicKey,
            signingPublicKey: host.identity.signingPublicKey)

        for autoAccept in [false, true] {
            let channels = try await connect(host, joiner)
            let peers = try await hello(host, joiner, (channels.host, channels.joiner))
            let board = CodeBoard()
            let pairings = CollabPendingPairings(limiter: PinAttemptLimiter())
            async let hostOutcome = CollabPairing.host(
                channel: channels.host, peer: peers.peerSeenByHost, requestId: "t", trustedPeers: host.trusted,
                pairings: pairings, autoAcceptTrusted: autoAccept, requireSameRoom: true, hostListening: true,
                approve: { isTrusted in
                    XCTAssertTrue(isTrusted)
                    XCTAssertEqual(pairings.request(id: "t")?.verification, .trustedMac)
                    XCTAssertNil(pairings.request(id: "t")?.sas, "a Trusted Mac has no room check")
                    await board.recordApproval()
                    return .allow(trust: false)
                })
            let joined = try await CollabPairing.join(
                channel: channels.joiner, peer: peers.peerSeenByJoiner, trustedPeers: joiner.trusted,
                roomCheck: { _ in
                    XCTFail("no room check for a Trusted Mac")
                    return false
                },
                awaitingApproval: {})
            let hosted = try await hostOutcome
            XCTAssertFalse(joined.usedCode)
            XCTAssertFalse(hosted.usedCode)
            XCTAssertTrue(hosted.trusted)
            XCTAssertEqual(hosted.verification, .trustedMac)
            let approvals = await board.approvals
            XCTAssertEqual(approvals, autoAccept ? 0 : 1)
        }
    }

    func testTrustedDeviceIdWithDifferentKeysStillNeedsCode() {
        let store = TrustedPeerStore(directory: makeTempDir())
        let real = CollabIdentity.generate()
        store.trust(deviceId: real.deviceId, displayName: "Real", staticPublicKey: real.staticPublicKey, signingPublicKey: real.signingPublicKey)
        let impostor = CollabIdentity.generate()
        XCTAssertTrue(store.isTrusted(deviceId: real.deviceId, staticPublicKey: real.staticPublicKey, signingPublicKey: real.signingPublicKey))
        XCTAssertFalse(store.isTrusted(deviceId: real.deviceId, staticPublicKey: impostor.staticPublicKey, signingPublicKey: real.signingPublicKey))
        XCTAssertFalse(store.isTrusted(deviceId: real.deviceId, staticPublicKey: real.staticPublicKey, signingPublicKey: impostor.signingPublicKey))
    }

    func testHostDenialReachesJoiner() async throws {
        let host = makeSide()
        let joiner = makeSide()
        let channels = try await connect(host, joiner)
        let peers = try await hello(host, joiner, (channels.host, channels.joiner))
        let pairings = CollabPendingPairings(limiter: PinAttemptLimiter())
        async let hostOutcome: CollabPairingOutcome? = try? CollabPairing.host(
            channel: channels.host, peer: peers.peerSeenByHost, requestId: "d", trustedPeers: host.trusted,
            pairings: pairings, autoAcceptTrusted: false, requireSameRoom: true, hostListening: true,
            approve: { _ in .deny })
        do {
            _ = try await CollabPairing.join(
                channel: channels.joiner, peer: peers.peerSeenByJoiner, trustedPeers: joiner.trusted,
                roomCheck: { _ in true }, awaitingApproval: {})
            XCTFail("expected denial")
        } catch {
            guard case .denied = error as? CollabError else { return XCTFail("\(error)") }
        }
        let hosted = await hostOutcome
        XCTAssertNil(hosted)
        XCTAssertNil(host.trusted.peer(deviceId: joiner.identity.deviceId))
        XCTAssertTrue(pairings.all.isEmpty)
    }

    func testTamperedBytesOnTheWireDropTheChannel() async throws {
        let host = makeSide()
        let joiner = makeSide()
        let channels = try await connect(host, joiner)
        channels.joinerTransport.setOutboundTamper { data in
            var copy = data
            copy[copy.count - 1] ^= 0xFF
            return copy
        }
        try await channels.joiner.send(.bye(reason: "hello?"))
        do {
            _ = try await channels.host.receiveMessage(timeout: 5)
            XCTFail("tampered frame must not decrypt")
        } catch {
            XCTAssertEqual(error as? CollabError, .decryptionFailed)
        }
        // The channel is closed for good afterwards.
        do {
            _ = try await channels.host.receiveMessage(timeout: 1)
            XCTFail("closed")
        } catch {
            XCTAssertEqual(error as? CollabError, .closed)
        }
    }

    func testHelloFromSelfOrWithForeignSignatureIsRejected() throws {
        let me = CollabIdentity.generate()
        let other = CollabIdentity.generate()
        let h = Data(repeating: 4, count: 32)
        let goodSig = try other.signingKey.signature(for: CollabHello.signedPayload(handshakeHash: h))
        var hello = CollabHello(
            protocolVersion: CollabProtocolConstants.version, deviceId: other.deviceId, displayName: "Other",
            appVersion: "1", intent: .voiceprintSync, signingPublicKey: other.signingPublicKey, channelSignature: goodSig)
        XCTAssertNoThrow(try CollabSecureChannel.validate(hello, handshakeHash: h, remoteStatic: other.staticPublicKey, localDeviceId: me.deviceId))
        // Signature from another channel (replayed hello).
        XCTAssertThrowsError(try CollabSecureChannel.validate(hello, handshakeHash: Data(repeating: 5, count: 32), remoteStatic: other.staticPublicKey, localDeviceId: me.deviceId))
        // Our own id coming back (self-discovery).
        XCTAssertThrowsError(try CollabSecureChannel.validate(hello, handshakeHash: h, remoteStatic: other.staticPublicKey, localDeviceId: other.deviceId))
        hello.deviceId = "../../etc"
        XCTAssertThrowsError(try CollabSecureChannel.validate(hello, handshakeHash: h, remoteStatic: other.staticPublicKey, localDeviceId: me.deviceId))
        hello.deviceId = other.deviceId
        hello.protocolVersion = 99
        XCTAssertThrowsError(try CollabSecureChannel.validate(hello, handshakeHash: h, remoteStatic: other.staticPublicKey, localDeviceId: me.deviceId)) { error in
            XCTAssertEqual(error as? CollabError, .unsupportedVersion(99))
        }
    }

    // MARK: - Identity, Trusted Macs, rosters

    private func permissions(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testIdentityAndTrustedPeersPersistOwnerOnly() throws {
        let dir = makeTempDir().appendingPathComponent("collab", isDirectory: true)
        let identity = try CollabIdentity.loadOrCreate(directory: dir)
        XCTAssertNotNil(UUID(uuidString: identity.deviceId))
        XCTAssertEqual(try permissions(dir), 0o700)
        XCTAssertEqual(try permissions(dir.appendingPathComponent(CollabIdentity.fileName)), 0o600)

        let again = try CollabIdentity.loadOrCreate(directory: dir)
        XCTAssertEqual(again.deviceId, identity.deviceId)
        XCTAssertEqual(again.staticPublicKey, identity.staticPublicKey)
        XCTAssertEqual(again.signingPublicKey, identity.signingPublicKey)
        XCTAssertEqual(again.fingerprint.count, 9)

        let peer = CollabIdentity.generate()
        let store = TrustedPeerStore(directory: dir)
        store.trust(deviceId: peer.deviceId.uppercased(), displayName: "Studio Mac", staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
        store.trust(deviceId: "not-a-uuid", displayName: "Bad", staticPublicKey: Data(), signingPublicKey: Data())
        XCTAssertEqual(try permissions(store.url), 0o600)
        let reloaded = TrustedPeerStore(directory: dir)
        XCTAssertEqual(reloaded.all.map(\.displayName), ["Studio Mac"])
        XCTAssertTrue(reloaded.isTrusted(deviceId: peer.deviceId, staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey))
        reloaded.remove(deviceId: peer.deviceId)
        XCTAssertTrue(TrustedPeerStore(directory: dir).all.isEmpty)
        // No temp files left behind by the atomic writes.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])
    }

    func testRosterSignatureVerifiesAndRejectsTampering() throws {
        let host = CollabIdentity.generate()
        let peerA = CollabIdentity.generate()
        let roster = CollabRoster(
            roomId: UUID().uuidString, hostDeviceId: host.deviceId, hostEpoch: 3, issuedAt: "2026-12-07T10:00:00Z",
            participants: [
                CollabRosterEntry(deviceId: host.deviceId, displayName: "Host", staticPublicKey: host.staticPublicKey, signingPublicKey: host.signingPublicKey, role: .host),
                CollabRosterEntry(deviceId: peerA.deviceId, displayName: "A", staticPublicKey: peerA.staticPublicKey, signingPublicKey: peerA.signingPublicKey, role: .standbyHost),
            ])
        let signed = try SignedCollabRoster.sign(roster, with: host.signingKey)
        XCTAssertEqual(try signed.verify(), roster)
        XCTAssertEqual(try signed.verify(expectedHostSigningKey: host.signingPublicKey), roster)
        XCTAssertThrowsError(try signed.verify(expectedHostSigningKey: peerA.signingPublicKey))

        // Promote a peer to host in the payload: the signature no longer matches.
        var tampered = signed
        let text = String(decoding: tampered.payload, as: UTF8.self).replacingOccurrences(of: "\"hostEpoch\":3", with: "\"hostEpoch\":4")
        tampered.payload = Data(text.utf8)
        XCTAssertThrowsError(try tampered.verify())

        // A roster signed by someone other than the host it names is rejected.
        let forged = try SignedCollabRoster.sign(roster, with: peerA.signingKey)
        XCTAssertThrowsError(try forged.verify())

        // It travels as a control message unchanged.
        let wire = try CollabMessage.roster(signed).encoded()
        XCTAssertEqual(try CollabMessage.decode(wire), .roster(signed))
    }

    // MARK: - Voiceprint store model

    func testVoiceprintEntryRoundTripsNewFieldsAndDecodesLegacyJSON() throws {
        let sample = SpeakerVoiceprintStore.VoiceSample(
            id: "s1", label: "Synced from Studio", embedding: [0.6, 0.8], createdAt: "2026-12-01T00:00:00Z",
            modelVersion: "wespeaker-v1", syncedFrom: "Studio")
        let entry = SpeakerVoiceprintStore.Entry(
            id: "e1", name: "Raj", notes: "private", samples: [sample], updatedAt: "2026-12-01T00:00:00Z", isSelf: true)
        let data = try JSONEncoder().encode([entry])
        let decoded = try JSONDecoder().decode([SpeakerVoiceprintStore.Entry].self, from: data)
        XCTAssertEqual(decoded, [entry])
        XCTAssertTrue(decoded[0].isSelfProfile)
        XCTAssertEqual(decoded[0].samples[0].syncedFrom, "Studio")

        // Others are written without an isSelf key at all.
        let other = SpeakerVoiceprintStore.Entry(id: "e2", name: "Sam", centroid: [1, 0])
        let otherJSON = String(decoding: try JSONEncoder().encode(other), as: UTF8.self)
        XCTAssertFalse(otherJSON.contains("isSelf"))

        let legacy = #"""
        [{"id":"x","name":"Priya","role":"PM","centroid":[0.6,0.8],"samples":[{"id":"a","label":"Meeting sample","embedding":[0.6,0.8],"createdAt":"2025-01-01T00:00:00Z"}],"sampleCount":1,"updatedAt":"2025-01-01T00:00:00Z"}]
        """#
        let old = try JSONDecoder().decode([SpeakerVoiceprintStore.Entry].self, from: Data(legacy.utf8))
        XCTAssertNil(old[0].isSelf)
        XCTAssertFalse(old[0].isSelfProfile)
        XCTAssertNil(old[0].samples[0].modelVersion)
        XCTAssertNil(old[0].samples[0].syncedFrom)
        XCTAssertEqual(old[0].samples[0].resolvedModelVersion, "wespeaker-v1")

        let centroidOnly = #"[{"name":"Old","centroid":[1,0],"updatedAt":"2024"}]"#
        let older = try JSONDecoder().decode([SpeakerVoiceprintStore.Entry].self, from: Data(centroidOnly.utf8))
        XCTAssertEqual(older[0].samples.count, 1)
        XCTAssertTrue(older[0].hasVoiceprint)
    }

    func testUpsertSelfSampleKeepsExactlyOneSelfProfile() {
        let root = makeTempDir()
        SpeakerVoiceprintStore.enroll(name: "Raj", embedding: [1, 0, 0], root: root)
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: [0, 1, 0], root: root)
        var entries = SpeakerVoiceprintStore.upsertSelfSample(name: "raj", embedding: [0.9, 0.1, 0], label: "Voice ID", root: root)
        XCTAssertEqual(entries.filter(\.isSelfProfile).map(\.name), ["Raj"], "adopts the existing profile with the same name")
        XCTAssertEqual(SpeakerVoiceprintStore.selfEntry(in: entries)?.sampleCount, 2)

        // Renaming (via a different name) still updates the same self profile.
        entries = SpeakerVoiceprintStore.upsertSelfSample(name: "Rajesh", embedding: [1, 0.05, 0], label: "Voice ID", root: root)
        XCTAssertEqual(entries.filter(\.isSelfProfile).count, 1)
        XCTAssertEqual(SpeakerVoiceprintStore.selfEntry(in: entries)?.name, "Raj")
        XCTAssertEqual(SpeakerVoiceprintStore.selfEntry(in: entries)?.sampleCount, 3)
    }

    // MARK: - Voice ID sync

    private func unit(_ v: [Float]) -> [Float] { SpeakerVoiceprintStore.normalize(v) }

    /// A vector at a chosen cosine from `base` (both unit length, 4-D).
    private func vector(cosine c: Float, from base: [Float], toward other: [Float]) -> [Float] {
        let s = (1 - c * c).squareRoot()
        return unit(zip(base, other).map { c * $0 + s * $1 })
    }

    func testVoiceprintSyncEndToEndOverInMemoryTransport() async throws {
        let hostRoot = makeTempDir()
        let joinerRoot = makeTempDir()
        let e1: [Float] = [1, 0, 0, 0], e2: [Float] = [0, 1, 0, 0], e3: [Float] = [0, 0, 1, 0], e4: [Float] = [0, 0, 0, 1]
        let secret = "Prefers async updates; private note XYZZY"

        // Host Mac: Priya (only there), Sam (also on the joiner, different mic), Alex (sounds like the joiner's Jordan).
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: e1, root: hostRoot)
        SpeakerVoiceprintStore.ensureProfile(name: "Priya", role: "Design", notes: secret, root: hostRoot)
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: e2, root: hostRoot)
        SpeakerVoiceprintStore.enroll(name: "Alex", embedding: e3, root: hostRoot)
        SpeakerVoiceprintStore.ensureProfile(name: "NoVoice", notes: secret, root: hostRoot)

        // Joiner Mac: Sam at cosine 0.9 (same person, another mic), Jordan at cosine 0.85 to Alex, and the user.
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: vector(cosine: 0.9, from: e2, toward: e4), root: joinerRoot)
        SpeakerVoiceprintStore.enroll(name: "Jordan", embedding: vector(cosine: 0.85, from: e3, toward: e4), root: joinerRoot)
        SpeakerVoiceprintStore.upsertSelfSample(name: "Raj", embedding: e4, label: "Voice ID", root: joinerRoot)

        // Cards never carry notes.
        let hostCards = VoiceprintSyncEngine.cards(from: SpeakerVoiceprintStore.load(root: hostRoot))
        XCTAssertEqual(Set(hostCards.map(\.name)), ["Priya", "Sam", "Alex"], "profiles without a voice are not shared")
        let wire = String(decoding: try CollabMessage.voiceprintResponse(.cards(hostCards)).encoded(), as: UTF8.self)
        XCTAssertFalse(wire.contains(secret))
        XCTAssertFalse(wire.contains("notes"))
        XCTAssertFalse(wire.contains("samples"))

        let host = makeSide()
        let joiner = makeSide()
        let channels = try await connect(host, joiner)
        let hostChannel = channels.host
        let serving = Task { try await VoiceprintSyncEngine.serve(channel: hostChannel, peerName: "Joiner Mac", root: hostRoot) }

        let remote = try await VoiceprintSyncEngine.fetchRemoteCards(channel: channels.joiner)
        XCTAssertEqual(Set(remote.map(\.name)), ["Priya", "Sam", "Alex"])
        let diff = VoiceprintSyncEngine.diff(remote: remote, local: SpeakerVoiceprintStore.load(root: joinerRoot))
        let byName = Dictionary(uniqueKeysWithValues: diff.map { ($0.card.name, $0) })
        XCTAssertEqual(byName["Priya"]?.kind, .new)
        XCTAssertEqual(byName["Sam"]?.kind, .addsSample(localName: "Sam"))
        guard case .nameConflict(let local, let similarity)? = byName["Alex"]?.kind else {
            return XCTFail("Alex should conflict with Jordan, got \(String(describing: byName["Alex"]?.kind))")
        }
        XCTAssertEqual(local, "Jordan")
        XCTAssertEqual(similarity, 0.85, accuracy: 0.01)
        XCTAssertFalse(byName["Alex"]!.isSelectable)

        // Pull everything selectable; conflicts are never applied even if asked.
        let pulled = VoiceprintSyncEngine.apply(diff.map(\.card), from: "Host Mac", root: joinerRoot)
        XCTAssertEqual(pulled.added, ["Priya"])
        XCTAssertEqual(pulled.samplesAdded, ["Sam"])
        XCTAssertEqual(pulled.skipped, ["Alex"])
        let joinerAfter = SpeakerVoiceprintStore.load(root: joinerRoot)
        let priya = try XCTUnwrap(joinerAfter.first { $0.name == "Priya" })
        XCTAssertNil(priya.notes, "notes stay on the Mac they were written on")
        XCTAssertEqual(priya.role, "Design")
        XCTAssertEqual(priya.samples.first?.syncedFrom, "Host Mac")
        let sam = try XCTUnwrap(joinerAfter.first { $0.name == "Sam" })
        XCTAssertEqual(sam.samples.count, 2)
        XCTAssertEqual(sam.samples.last?.syncedFrom, "Host Mac")
        XCTAssertNil(joinerAfter.first { $0.name == "Alex" })

        // Syncing the same cards again changes nothing.
        let again = VoiceprintSyncEngine.apply(diff.map(\.card), from: "Host Mac", root: joinerRoot)
        XCTAssertTrue(again.added.isEmpty && again.samplesAdded.isEmpty)

        // Push the joiner's own Voice ID to the host.
        let mine = try XCTUnwrap(SpeakerVoiceprintStore.selfEntry(in: joinerAfter))
        let pushed = try await VoiceprintSyncEngine.push([VoiceprintSyncCard(entry: mine)], channel: channels.joiner)
        XCTAssertEqual(pushed.held, ["Raj"], "nobody on the host asked for it, so it waits there")
        XCTAssertTrue(pushed.added.isEmpty)
        await VoiceprintSyncEngine.finish(channel: channels.joiner)
        try await serving.value

        XCTAssertNil(SpeakerVoiceprintStore.load(root: hostRoot).first { $0.name == "Raj" })
        let ledger = SyncProvenanceLedger.forMeetings(hostRoot)
        let receipt = try XCTUnwrap(try ledger.history().first)
        XCTAssertEqual(receipt.peer.name, "Joiner Mac")
        XCTAssertEqual(receipt.status, .needsReview)
        try ledger.keep(receipt.syncId, items: nil, targets: .files(meetingsRoot: hostRoot))

        let hostAfter = SpeakerVoiceprintStore.load(root: hostRoot)
        let raj = try XCTUnwrap(hostAfter.first { $0.name == "Raj" })
        XCTAssertFalse(raj.isSelfProfile, "someone else's Voice ID is just a speaker on this Mac")
        XCTAssertEqual(raj.samples.first?.syncedFrom, "Joiner Mac")
        XCTAssertEqual(hostAfter.first { $0.name == "Priya" }?.notes, secret)
    }

    func testSyncDiffMarksUpToDateAndIncompatibleModels() {
        let root = makeTempDir()
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: [0, 1, 0], root: root)
        let local = SpeakerVoiceprintStore.load(root: root)
        let same = VoiceprintSyncCard(id: "1", name: "sam", role: nil, colorHex: nil, centroid: [0, 1, 0], modelVersion: "wespeaker-v1", updatedAt: "")
        let otherModel = VoiceprintSyncCard(id: "2", name: "Kim", role: nil, colorHex: nil, centroid: [1, 0, 0], modelVersion: "ecapa-v9", updatedAt: "")
        let garbage = VoiceprintSyncCard(id: "3", name: "  ", role: nil, colorHex: nil, centroid: [.nan], modelVersion: "wespeaker-v1", updatedAt: "")
        let diff = VoiceprintSyncEngine.diff(remote: [same, otherModel, garbage], local: local)
        XCTAssertEqual(diff.map(\.kind), [.upToDate, .incompatible])
    }

    // MARK: - Voice ID enrollment checks

    func testSelfVoiceEnrollmentRejectsShortAndSilentClips() {
        let rate = Int(SelfVoiceEnrollment.sampleRate)
        XCTAssertEqual(SelfVoiceEnrollment.evaluate(samples16k: [Float](repeating: 0.2, count: rate * 2)), .tooShort(seconds: 2))
        XCTAssertEqual(SelfVoiceEnrollment.evaluate(samples16k: [Float](repeating: 0.0005, count: rate * 10)), .noSpeech)
        let speechy = (0..<(rate * 10)).map { Float(sin(Double($0) * 0.05) * 0.1) }
        XCTAssertNil(SelfVoiceEnrollment.evaluate(samples16k: speechy))
    }

    // MARK: - Discovery helpers

    func testDiscoveryFiltersSelfAndParsesTXT() {
        let own = ["yap-aaaa", "yap-bbbb"]
        XCTAssertNil(CollabDiscovery.peer(serviceName: "yap-aaaa", txt: ["id": "yap-aaaa", "v": "1"], ownTokens: own))
        XCTAssertNil(CollabDiscovery.peer(serviceName: "x", txt: ["id": "yap-bbbb"], ownTokens: own), "a previous token is still us")
        let v = String(CollabProtocolConstants.version)
        let peer = CollabDiscovery.peer(serviceName: "yap-cccc", txt: ["id": "yap-cccc", "v": v, "st": "room", "n": "Bishal"], ownTokens: own)
        XCTAssertEqual(peer, NearbyPeer(id: "yap-cccc", status: .room, protocolVersion: CollabProtocolConstants.version, displayName: "Bishal"))
        XCTAssertTrue(peer?.isCompatible == true)
        let v1 = CollabDiscovery.peer(serviceName: "yap-eeee", txt: ["id": "yap-eeee", "v": "1", "st": "room"], ownTokens: own)
        XCTAssertEqual(v1?.isCompatible, false, "a pairing-v1 Yap is listed as needing an update")
        XCTAssertEqual(CollabDiscovery.peer(serviceName: "yap-dddd", txt: [:], ownTokens: own)?.isCompatible, false)

        let txt = CollabDiscovery.txtRecord(token: "yap-1234", status: .idle).dictionary
        XCTAssertEqual(txt, ["v": v, "id": "yap-1234", "st": "idle", "cap": "amb"])
        let namedTxt = CollabDiscovery.txtRecord(token: "yap-1234", status: .idle, displayName: "  Bishal\n", appVersion: "0.1.47").dictionary
        XCTAssertEqual(namedTxt, ["v": v, "id": "yap-1234", "st": "idle", "n": "Bishal", "app": "0.1.47", "cap": "amb"])
        XCTAssertTrue(CollabDiscovery.makeToken().hasPrefix("yap-"))
        XCTAssertNotEqual(CollabDiscovery.makeToken(), CollabDiscovery.makeToken())

        XCTAssertTrue(CollabDiscovery.shouldKeepOutbound(localDeviceId: "0A", remoteDeviceId: "0b"))
        XCTAssertFalse(CollabDiscovery.shouldKeepOutbound(localDeviceId: "0c", remoteDeviceId: "0B"))
        XCTAssertTrue(CollabDiscovery.isPolicyDenied(.dns(-65570)))
        XCTAssertFalse(CollabDiscovery.isPolicyDenied(.posix(.ECONNREFUSED)))
    }

    func testDiscoverySettingsKeepListenerAWDLEnabledWhileBrowserIsDemandGated() {
        // Default idle settings: visible Mac with no active browse demand advertises over AWDL
        // (so nearby Macs on different Wi-Fi networks can find it) while keeping AWDL browse off.
        let idle = CollabService.makeDiscoverySettings(
            visible: true,
            hasPeerToPeerBrowseDemand: false,
            status: .idle
        )
        XCTAssertTrue(idle.visible)
        XCTAssertFalse(idle.peerToPeer)
        XCTAssertTrue(idle.peerToPeerAdvertise)
        XCTAssertFalse(idle.browserIncludesPeerToPeer)
        XCTAssertTrue(idle.listenerIncludesPeerToPeer)
        XCTAssertFalse(CollabDiscovery.browserParameters(for: idle).includePeerToPeer)
        XCTAssertTrue(CollabDiscovery.listenerParameters(for: idle).includePeerToPeer)

        // Active browse demand (e.g. Meetings window or Sync sheet open): both browser and listener use AWDL.
        let browsing = CollabService.makeDiscoverySettings(
            visible: true,
            hasPeerToPeerBrowseDemand: true,
            status: .sync
        )
        XCTAssertTrue(browsing.browserIncludesPeerToPeer)
        XCTAssertTrue(browsing.listenerIncludesPeerToPeer)
        XCTAssertTrue(CollabDiscovery.browserParameters(for: browsing).includePeerToPeer)
        XCTAssertTrue(CollabDiscovery.listenerParameters(for: browsing).includePeerToPeer)

        // Hidden Mac (visible == false): listener AWDL is off, while browser AWDL stays independently demand-gated.
        let hiddenIdle = CollabService.makeDiscoverySettings(
            visible: false,
            hasPeerToPeerBrowseDemand: false,
            status: .idle
        )
        XCTAssertFalse(hiddenIdle.browserIncludesPeerToPeer)
        XCTAssertFalse(hiddenIdle.listenerIncludesPeerToPeer)
        XCTAssertFalse(CollabDiscovery.browserParameters(for: hiddenIdle).includePeerToPeer)
        XCTAssertFalse(CollabDiscovery.listenerParameters(for: hiddenIdle).includePeerToPeer)

        let hiddenBrowsing = CollabService.makeDiscoverySettings(
            visible: false,
            hasPeerToPeerBrowseDemand: true,
            status: .sync
        )
        XCTAssertTrue(hiddenBrowsing.browserIncludesPeerToPeer)
        XCTAssertFalse(hiddenBrowsing.listenerIncludesPeerToPeer)
        XCTAssertTrue(CollabDiscovery.browserParameters(for: hiddenBrowsing).includePeerToPeer)
        XCTAssertFalse(CollabDiscovery.listenerParameters(for: hiddenBrowsing).includePeerToPeer)

        // Explicit peerToPeerAdvertise = false disables listener AWDL even when visible == true.
        var noAdvertise = CollabDiscovery.Settings()
        XCTAssertTrue(noAdvertise.listenerIncludesPeerToPeer)
        XCTAssertFalse(noAdvertise.browserIncludesPeerToPeer)
        noAdvertise.peerToPeerAdvertise = false
        XCTAssertFalse(noAdvertise.listenerIncludesPeerToPeer)
        XCTAssertFalse(CollabDiscovery.listenerParameters(for: noAdvertise).includePeerToPeer)
    }

    // MARK: - Meeting model compatibility

    func testCaptureModeStaysTwoCases() {
        XCTAssertEqual(MeetingCaptureMode.allCases, [.dualChannel, .singleMic])
        XCTAssertEqual(MeetingCaptureMode.allCases.map(\.rawValue), ["dual-channel", "single-mic"])
    }

    func testManifestRoundTripsCollabEventsAndOldReadersSkipThem() throws {
        let dir = makeTempDir()
        let peerId = UUID().uuidString.lowercased()
        let participant = CollabParticipantInfo(deviceId: peerId, displayName: "Studio", role: .standbyHost, joinedAtSessionSeconds: 4)
        let info = MeetingCollabInfo(
            roomId: UUID().uuidString, hostDeviceId: UUID().uuidString, hostEpoch: 1,
            participants: [participant], localDeviceId: peerId, role: .peer)
        let chunk = MeetingChunkRecord(
            channel: .mic, index: 0, filename: "peers/\(peerId)/mic-0000.wav", startSampleIndex: 0, frameCount: 16_000,
            sampleRate: 16_000, anchors: [], peerId: peerId)
        let events: [MeetingManifestEvent] = [
            .sessionStart(id: "m1", title: "Room", createdAt: "2026-12-07T10:00:00Z", captureMode: .singleMic, languageMode: .auto, startHostTime: 42),
            .collabStarted(info),
            .peerJoined(participant: participant, sessionSeconds: 4),
            .clockSyncAnchor(MeetingClockSyncAnchor(peerId: peerId, offsetSeconds: 0.012, roundTripSeconds: 0.004, sessionSeconds: 5)),
            .peerChunk(chunk),
            .peerMuteSpan(deviceId: peerId, startSessionSeconds: 10, endSessionSeconds: 12),
            .dictationMutedSpan(deviceId: peerId, span: MeetingDictationSpan(startSessionSeconds: 20, endSessionSeconds: 22)),
            .hostHandoff(fromDeviceId: info.hostDeviceId, toDeviceId: peerId, hostEpoch: 2, sessionSeconds: 30),
            .peerLeft(deviceId: peerId, sessionSeconds: 40, reason: "sleep"),
            .sessionEnd(endedAt: "2026-12-07T10:01:00Z", durationSeconds: 60),
        ]
        for event in events { try MeetingStore.appendManifestEvent(event, in: dir) }
        XCTAssertEqual(MeetingStore.readManifest(in: dir), events)

        // A line from a future version is skipped, and everything else (sessionStart included) survives.
        let url = dir.appendingPathComponent("manifest.jsonl")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"futureEvent":{"x":1}}"#.utf8 + [0x0A]))
        try handle.close()
        XCTAssertEqual(MeetingStore.readManifest(in: dir), events)

        // An old-style chunk line (no peerId) still decodes, and new chunk lines omit nil peerId.
        let legacyChunk = #"{"chunkClosed":{"_0":{"anchors":[],"channel":"mic","filename":"mic/0.wav","frameCount":10,"index":0,"sampleRate":16000,"startSampleIndex":0}}}"#
        let decoded = try JSONDecoder().decode(MeetingManifestEvent.self, from: Data(legacyChunk.utf8))
        guard case .chunkClosed(let rec) = decoded else { return XCTFail() }
        XCTAssertNil(rec.peerId)
        let reencoded = String(decoding: try JSONEncoder().encode(MeetingManifestEvent.chunkClosed(rec)), as: UTF8.self)
        XCTAssertFalse(reencoded.contains("peerId"))
    }

    func testPeerIdsAreValidatedBeforeBecomingPaths() {
        let session = URL(fileURLWithPath: "/tmp/yap-session", isDirectory: true)
        let good = UUID().uuidString
        XCTAssertEqual(
            MeetingStore.peerDirectory(sessionDirectory: session, peerId: good)?.path,
            "/tmp/yap-session/peers/\(good.lowercased())")
        for bad in ["../../etc", "peer/../../x", "", "~", UUID().uuidString + "/.."] {
            XCTAssertNil(MeetingStore.peerDirectory(sessionDirectory: session, peerId: bad), bad)
            let chunk = MeetingChunkRecord(channel: .mic, index: 0, filename: "x", startSampleIndex: 0, frameCount: 0, sampleRate: 16_000, anchors: [], peerId: bad)
            XCTAssertNil(chunk.validatedPeerId, bad)
        }
    }

    func testTranscriptCollabInfoRoundTripsAndResolvesYouPerMac() throws {
        let hostId = UUID().uuidString.lowercased()
        let peerId = UUID().uuidString.lowercased()
        let doc = MeetingTranscriptDocument(
            id: "m", title: "Room", createdAt: "2026-12-07T10:00:00Z", captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Raj", isYou: true, deviceId: hostId),
                MeetingSpeaker(id: "S1", displayName: "Priya", deviceId: peerId, participantId: peerId),
                MeetingSpeaker(id: "S2", displayName: "Guest"),
            ],
            collab: MeetingCollabInfo(
                roomId: "r", hostDeviceId: hostId, hostEpoch: 1,
                participants: [CollabParticipantInfo(deviceId: peerId, displayName: "Priya’s Mac", role: .peer)],
                localDeviceId: hostId, role: .host))
        let data = try JSONEncoder().encode(doc)
        XCTAssertEqual(try JSONDecoder().decode(MeetingTranscriptDocument.self, from: data), doc)

        // Opened on Priya's Mac, she is "you" and Raj is not; speakers without a device keep their flag.
        let onPeer = doc.speakersResolved(localDeviceId: peerId.uppercased())
        XCTAssertEqual(onPeer.map(\.isYou), [false, true, false])
        XCTAssertEqual(doc.speakersResolved(localDeviceId: nil).map(\.isYou), [true, false, false])

        // Solo transcripts written before collab decode unchanged; a damaged collab block is ignored.
        let legacy = #"{"id":"old","title":"T","createdAt":"2025","status":"completed","captureMode":"dual-channel","languageMode":"auto","speakers":[{"id":"YOU","displayName":"You","isYou":true,"totalSpeakingSeconds":1,"turnCount":1,"wordCount":3}]}"#
        let old = try JSONDecoder().decode(MeetingTranscriptDocument.self, from: Data(legacy.utf8))
        XCTAssertNil(old.collab)
        XCTAssertNil(old.speakers[0].deviceId)
        let damaged = legacy.replacingOccurrences(of: #""speakers""#, with: #""collab":{"roomId":7},"speakers""#)
        XCTAssertNil(try JSONDecoder().decode(MeetingTranscriptDocument.self, from: Data(damaged.utf8)).collab)
    }
}

/// A settable clock for limiter tests.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 2_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current += seconds
        lock.unlock()
    }
}
