import CryptoKit
import XCTest

@testable import yap_helper

/// Pairing v2: the Yap Chime modem, the host's mic listener (multi-request matching and loopback
/// rejection), the PGP two-word spoken fallback, and the reversed host-verified code with
/// `PinAttemptLimiter` and "Require same room to join".
final class CollabChimePairingTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        super.tearDown()
    }

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yap-chime-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - 1. Modem roundtrip

    func testChimeIsShortAudibleBandAndCarriesTokenWithCRC() {
        XCTAssertEqual(CollabChimeModem.durationSeconds, 0.792, accuracy: 0.001, "≈0.8 s")
        XCTAssertTrue(CollabChimeModem.toneFrequencies.allSatisfy { $0 >= 1_500 && $0 <= 7_000 })
        XCTAssertGreaterThanOrEqual(CollabChimeModem.chirpStartHz, 1_500)
        XCTAssertLessThanOrEqual(CollabChimeModem.chirpEndHz, 7_000)
        let audio = CollabChimeModem.synthesize(token: 0xDEAD_BEEF, sampleRate: 48_000)
        XCTAssertEqual(audio.count, Int((0.792 * 48_000).rounded()))
        XCTAssertLessThanOrEqual(audio.map(abs).max() ?? 1, CollabChimeModem.defaultAmplitude + 1e-4, "never clips")

        var noise = SeededNoise(seed: 7)
        for token in [UInt32(0), .max, 0x1234_5678] + (0..<200).map({ _ in UInt32(truncatingIfNeeded: noise.nextUInt64()) }) {
            let symbols = CollabChimeModem.symbols(for: token)
            XCTAssertEqual(symbols.count, 14)
            XCTAssertEqual(CollabChimeModem.token(fromSymbols: symbols), token)
            // Every single-symbol error is caught by the CRC.
            for k in symbols.indices {
                var corrupted = symbols
                corrupted[k] = (corrupted[k] + 1 + Int(noise.nextUInt64() % 7)) % 8
                XCTAssertNil(CollabChimeModem.token(fromSymbols: corrupted), "token \(token) symbol \(k)")
            }
        }
    }

    func testChimeRoundtripClean16kAndThrough48kPlayback() {
        let token: UInt32 = 0xC0FF_EE42
        let clean = buffer(CollabChimeModem.synthesize(token: token, sampleRate: 16_000), offset: 4_000, snrDB: nil)
        let detections = CollabChimeModem.detect(in: clean)
        XCTAssertEqual(detections.first?.token, token)
        XCTAssertEqual(detections.first?.startSample ?? -1, 4_000, accuracy: 2)
        XCTAssertGreaterThan(detections.first?.preambleScore ?? 0, 0.95)

        let played = decimate3(CollabChimeModem.synthesize(token: token, sampleRate: 48_000))
        let detectionsFrom48k = CollabChimeModem.detect(in: buffer(played, offset: 9_123, snrDB: 10))
        XCTAssertEqual(detectionsFrom48k.first?.token, token)
    }

    func testChimeDecodesThroughNoiseDriftAndRandomOffsetsIn2sBuffer() {
        var rng = SeededNoise(seed: 42)
        let chimeLength = Int(CollabChimeModem.durationSeconds * 16_000 * 1.01)
        for trial in 0..<12 {
            let token = UInt32(truncatingIfNeeded: rng.nextUInt64())
            // ±0.3 % speaker/mic clock drift: pitch and tempo both shift.
            let drift = [0.997, 1.0, 1.003][trial % 3]
            let chime = CollabChimeModem.synthesize(token: token, sampleRate: 16_000 * drift)
            let offset = Int(rng.nextUInt64() % UInt64(32_000 - chimeLength))
            let snr: Float = trial < 6 ? 0 : -6
            let audio = buffer(chime, offset: offset, snrDB: snr, seed: rng.nextUInt64())
            let candidates = [
                CollabChimeCandidate(id: "right", token: token),
                CollabChimeCandidate(id: "other", token: token ^ 0x0F0F_F0F0),
            ]
            let detection = CollabChimeModem.detect(in: audio).first { $0.match(candidates) != nil }
            XCTAssertEqual(detection?.match(candidates)?.id, "right", "trial \(trial) drift \(drift) snr \(snr)")
            XCTAssertEqual(Double(detection?.startSample ?? -10_000), Double(offset), accuracy: 40, "trial \(trial)")
        }
    }

    func testNoiseAndSpeechLikeAudioNeverMatchAWaitingRequest() {
        let candidates = (0..<4).map { CollabChimeCandidate(id: "r\($0)", token: 0xA5A5_0000 &+ UInt32($0) &* 7_919) }
        for seed in 0..<6 {
            var noise = SeededNoise(seed: UInt64(seed) &* 31)
            var audio = (0..<32_000).map { _ in 0.2 * noise.gaussian() }
            // Add a vowel-like harmonic stack in the same band.
            for i in audio.indices {
                let t = Double(i) / 16_000
                audio[i] += Float(0.15 * sin(2 * .pi * 220 * t) + 0.1 * sin(2 * .pi * 2_640 * t) + 0.05 * sin(2 * .pi * 3_520 * t))
            }
            XCTAssertTrue(CollabChimeModem.detect(in: audio).allSatisfy { $0.match(candidates) == nil }, "seed \(seed)")
        }
        // A chime for some other session matches none of these requests.
        let foreign = buffer(CollabChimeModem.synthesize(token: 0x1357_9BDF, sampleRate: 16_000), offset: 3_000, snrDB: 6)
        let detections = CollabChimeModem.detect(in: foreign)
        XCTAssertEqual(detections.first?.token, 0x1357_9BDF)
        XCTAssertNil(detections.first?.match(candidates))
    }

    // MARK: - 2. Multi-request disambiguation

    private func feed(_ listener: CollabRoomAudioListener, mic: [Float], system: [Float]? = nil, startSeconds: Double = 100) {
        let batch = 1_600
        var i = 0
        while i < mic.count {
            let end = min(mic.count, i + batch)
            let seconds = startSeconds + Double(i) / 16_000
            listener.ingest(channel: .mic, samples: Array(mic[i..<end]), sessionSeconds: seconds)
            if let system, i < system.count {
                listener.ingest(channel: .system, samples: Array(system[i..<min(system.count, end)]), sessionSeconds: seconds)
            }
            i = end
        }
    }

    private func pendingRequest(_ id: String, sas: CollabPairingSAS?, at seconds: TimeInterval, listening: Bool = true) -> CollabPendingPairing {
        CollabPendingPairing(
            id: id, peerName: "Mac \(id)", fingerprint: "FP-\(id)", intent: .joinRoom, isTrusted: sas == nil,
            limiterKey: "key-\(id)", sas: sas, hostListening: listening,
            verification: sas == nil ? .trustedMac : .unverified, voiceHint: nil,
            receivedAt: Date(timeIntervalSince1970: seconds))
    }

    private func sas(_ seed: UInt8) -> CollabPairingSAS {
        CollabPairingSAS.derive(
            handshakeHash: Data(repeating: seed, count: 32), hostNonce: Data(repeating: seed &+ 1, count: 16),
            joinerNonce: Data(repeating: seed &+ 2, count: 16))
    }

    func testTwoWaitingMacsChimeBindsOnlyToTheMatchingRequest() {
        let pairings = CollabPendingPairings(limiter: PinAttemptLimiter())
        let a = sas(1), b = sas(2)
        XCTAssertNotEqual(a.chimeToken, b.chimeToken)
        _ = pairings.register(pendingRequest("A", sas: a, at: 1))
        _ = pairings.register(pendingRequest("B", sas: b, at: 2))
        XCTAssertEqual(pairings.all.map(\.id), ["A", "B"], "both requests are kept, oldest first")
        XCTAssertTrue(pairings.needsListening)

        let listener = CollabRoomAudioListener(scanWindowSeconds: 2)
        feed(listener, mic: buffer(CollabChimeModem.synthesize(token: b.chimeToken, sampleRate: 16_000), offset: 5_000, snrDB: 3))
        XCTAssertTrue(listener.scan(candidates: pairings.chimeCandidates).detections.isEmpty, "inactive listeners ignore audio")

        listener.setActive(true)
        feed(listener, mic: buffer(CollabChimeModem.synthesize(token: b.chimeToken, sampleRate: 16_000), offset: 5_000, snrDB: 3))
        let result = listener.scan(candidates: pairings.chimeCandidates)
        XCTAssertEqual(result.detections.map(\.requestId), ["B"])
        XCTAssertEqual(result.detections.first?.startSessionSeconds ?? 0, 100 + 5_000.0 / 16_000, accuracy: 0.01)
        for d in result.detections { pairings.markVerified(id: d.requestId, as: .heardChime) }
        XCTAssertEqual(pairings.request(id: "B")?.verification, .heardChime)
        XCTAssertEqual(pairings.request(id: "A")?.verification, .unverified)
        XCTAssertEqual(pairings.chimeCandidates.map(\.id), ["A"])
        XCTAssertTrue(listener.scan(candidates: pairings.chimeCandidates).detections.isEmpty, "the same chime never verifies twice")

        // Two chimes back to back each verify their own request.
        let pairings2 = CollabPendingPairings(limiter: PinAttemptLimiter())
        _ = pairings2.register(pendingRequest("A", sas: a, at: 1))
        _ = pairings2.register(pendingRequest("B", sas: b, at: 2))
        let both = CollabRoomAudioListener(scanWindowSeconds: 3)
        both.setActive(true)
        var audio = buffer(CollabChimeModem.synthesize(token: a.chimeToken, sampleRate: 16_000), seconds: 3, offset: 2_000, snrDB: 6)
        for (i, v) in CollabChimeModem.synthesize(token: b.chimeToken, sampleRate: 16_000).enumerated() { audio[24_000 + i] += v }
        feed(both, mic: audio)
        XCTAssertEqual(Set(both.scan(candidates: pairings2.chimeCandidates).detections.map(\.requestId)), ["A", "B"])

        // The exact-token path refuses a token nobody is waiting for.
        XCTAssertNil(pairings2.matchChime(token: 0x0BAD_F00D))
        XCTAssertEqual(pairings2.matchChime(token: a.chimeToken), "A")
        XCTAssertNil(pairings2.matchChime(token: a.chimeToken), "already verified")
    }

    // MARK: - 3. System-audio loopback rejection

    func testChimeAlsoInSystemAudioIsRejected() {
        let token: UInt32 = 0x5EED_CAFE
        let chime = CollabChimeModem.synthesize(token: token, sampleRate: 16_000)
        let candidates = [CollabChimeCandidate(id: "r", token: token)]
        let mic = buffer(chime, offset: 6_000, snrDB: 6)

        // Played by a call (system audio) and picked up by the mic ~40 ms later.
        let looped = CollabRoomAudioListener(scanWindowSeconds: 2)
        looped.setActive(true)
        feed(looped, mic: mic, system: buffer(chime, offset: 6_000 - 640, snrDB: 20, seed: 9))
        let rejected = looped.scan(candidates: candidates)
        XCTAssertTrue(rejected.detections.isEmpty)
        XCTAssertEqual(rejected.rejectedLoopback, 1)
        XCTAssertEqual(looped.scan(candidates: candidates).rejectedLoopback, 0, "handled once, not re-counted")

        // System audio with something else in it (a call, no chime) does not block a real chime.
        var noise = SeededNoise(seed: 3)
        let callAudio = (0..<32_000).map { i in Float(0.2 * sin(2 * Double.pi * 300 * Double(i) / 16_000)) + 0.05 * noise.gaussian() }
        let clear = CollabRoomAudioListener(scanWindowSeconds: 2)
        clear.setActive(true)
        feed(clear, mic: mic, system: callAudio)
        XCTAssertEqual(clear.scan(candidates: candidates).detections.map(\.requestId), ["r"])

        // A mic-only recording (no system track) cannot be checked and is accepted.
        let micOnly = CollabRoomAudioListener(scanWindowSeconds: 2)
        micOnly.setActive(true)
        feed(micOnly, mic: mic)
        XCTAssertEqual(micOnly.scan(candidates: candidates).detections.map(\.requestId), ["r"])
    }

    // MARK: - 4. PGP word list & spoken fallback

    func testPGPWordListsAreCompleteDistinctAndRoundtrip() {
        XCTAssertEqual(CollabPGPWords.even.count, 256)
        XCTAssertEqual(CollabPGPWords.odd.count, 256)
        let even = CollabPGPWords.even.map { $0.lowercased() }
        let odd = CollabPGPWords.odd.map { $0.lowercased() }
        XCTAssertEqual(Set(even).count, 256)
        XCTAssertEqual(Set(odd).count, 256)
        XCTAssertTrue(Set(even).isDisjoint(with: odd))
        XCTAssertEqual(CollabPGPWords.even[0], "aardvark")
        XCTAssertEqual(CollabPGPWords.even[0xDE], "tactics")
        XCTAssertEqual(CollabPGPWords.odd[0], "adroitness")
        XCTAssertEqual(CollabPGPWords.odd[0xA4], "Pandora")
        XCTAssertEqual(CollabPGPWords.even[255], "Zulu")
        XCTAssertEqual(CollabPGPWords.odd[255], "Yucatan")

        for i in 0..<256 {
            XCTAssertEqual(CollabSpokenSAS.resolve(even[i], even: true), UInt8(i), even[i])
            XCTAssertEqual(CollabSpokenSAS.resolve(odd[i], even: false), UInt8(i), odd[i])
            // Even words are spoken first, odd words second, so every pair reads back.
            let j = 255 - i
            let pairs = CollabSpokenSAS.pairs(in: "\(CollabPGPWords.even[i]) \(CollabPGPWords.odd[j])").pairs
            XCTAssertTrue(pairs.contains(CollabSpokenSAS.Pair(even: UInt8(i), odd: UInt8(j))), "\(even[i]) \(odd[j])")
        }
    }

    func testSASIsDeterministicAndSessionBound() {
        let h = Data(repeating: 1, count: 32), nh = Data(repeating: 2, count: 16), nj = Data(repeating: 3, count: 16)
        let s = CollabPairingSAS.derive(handshakeHash: h, hostNonce: nh, joinerNonce: nj)
        XCTAssertEqual(s, CollabPairingSAS.derive(handshakeHash: h, hostNonce: nh, joinerNonce: nj))
        XCTAssertEqual(s.pin, CollabPairingCode.derive(handshakeHash: h, hostNonce: nh, joinerNonce: nj))
        XCTAssertEqual(s.spokenWords, "\(s.evenWord) · \(s.oddWord)")
        var tokens = Set<UInt32>(), words = Set<String>()
        for i in 0..<64 {
            var other = h
            other[5] = UInt8(i)
            let x = CollabPairingSAS.derive(handshakeHash: other, hostNonce: nh, joinerNonce: nj)
            tokens.insert(x.chimeToken)
            words.insert(x.spokenWords)
        }
        XCTAssertEqual(tokens.count, 64, "a different channel gives a different chime")
        XCTAssertGreaterThan(words.count, 60)
        XCTAssertNotEqual(s, CollabPairingSAS.derive(handshakeHash: h, hostNonce: nh, joinerNonce: Data(repeating: 4, count: 16)))
    }

    func testSpokenMatchingIsFuzzyButConstrained() {
        func heard(_ text: String) -> [CollabSpokenSAS.Pair] { CollabSpokenSAS.pairs(in: text).pairs }
        let target = CollabSpokenSAS.Pair(even: 0xDE, odd: 0xA4)  // tactics · Pandora
        XCTAssertEqual(heard("Tactics, Pandora."), [target])
        XCTAssertEqual(heard("okay so it says tactics pandora right"), [target])
        XCTAssertTrue(heard("tactic pandorra").contains(target), "ASR spelling slips")
        XCTAssertTrue(heard("tacktics pan dora").contains(target), "split and sound-alike tokens")
        XCTAssertTrue(heard("tactics uh Pandora").contains(target), "one filler word")
        XCTAssertTrue(heard("Pandora tactics").isEmpty, "order matters: even word first")
        XCTAssertTrue(heard("tactics and then later on Pandora").isEmpty, "the words must be adjacent")
        XCTAssertTrue(heard("let's review the quarterly numbers and the hiring plan").isEmpty)
        XCTAssertNil(CollabSpokenSAS.resolve("the", even: true))
        XCTAssertGreaterThan(CollabSpokenSAS.pairs(in: "aardvark adroitness absurd adviser accrue aftermath acme aggregate").listWordCount,
                             CollabSpokenSAS.maxListWordsPerAttempt)
    }

    func testSpokenWordsVerifyTheRightRequestAndWrongPairsHitTheLimiter() {
        let clock = ChimeTestClock()
        let limiter = PinAttemptLimiter(now: { clock.now })
        let pairings = CollabPendingPairings(limiter: limiter)
        let a = sas(10), b = sas(20)
        _ = pairings.register(pendingRequest("A", sas: a, at: 1))
        _ = pairings.register(pendingRequest("B", sas: b, at: 2))

        XCTAssertEqual(pairings.matchSpoken(text: "sounds good to me"), .none)
        XCTAssertEqual(pairings.matchSpoken(text: "Okay: \(b.evenWord), \(b.oddWord)."), .matched(requestId: "B"))
        XCTAssertEqual(pairings.request(id: "B")?.verification, .heardVoice)
        XCTAssertEqual(pairings.request(id: "A")?.verification, .unverified)

        // A word spray is refused and counted.
        let spray = CollabPGPWords.even.prefix(4).enumerated().map { "\($0.element) \(CollabPGPWords.odd[$0.offset])" }.joined(separator: " ")
        XCTAssertEqual(pairings.matchSpoken(text: spray), .rejected("too many words"))
        XCTAssertEqual(limiter.attemptsRemaining(peer: CollabPendingPairings.spokenLimiterKey), 4)
        XCTAssertEqual(pairings.matchSpoken(text: "\(a.evenWord) \(a.oddWord)"), .rejected("too soon"), "backoff applies to speech too")
        clock.advance(by: 2)

        // Wrong pairs (for nobody) lock spoken pairing out after five in total.
        let wrongEven = (Int(a.evenWordIndex) + 1) % 256
        let wrong = "\(CollabPGPWords.even[wrongEven]) \(CollabPGPWords.odd[Int(a.oddWordIndex)])"
        for expectedRemaining in [3, 2, 1] {
            XCTAssertEqual(pairings.matchSpoken(text: wrong), .wrongWords)
            XCTAssertEqual(limiter.attemptsRemaining(peer: CollabPendingPairings.spokenLimiterKey), expectedRemaining)
            clock.advance(by: 20)
        }
        XCTAssertEqual(pairings.matchSpoken(text: wrong), .wrongWords)
        XCTAssertEqual(pairings.matchSpoken(text: "\(a.evenWord) \(a.oddWord)"), .rejected("locked out"))
        XCTAssertEqual(pairings.request(id: "A")?.verification, .unverified)
    }

    // MARK: - 5. Reversed code, limiter, Require same room

    func testHostTypedCodeIsCheckedOnTheHostUnderTheLimiter() {
        let clock = ChimeTestClock()
        let limiter = PinAttemptLimiter(now: { clock.now })
        let pairings = CollabPendingPairings(limiter: limiter)
        let a = sas(30), b = sas(40)
        _ = pairings.register(pendingRequest("A", sas: a, at: 1))
        _ = pairings.register(pendingRequest("B", sas: b, at: 2))
        _ = pairings.register(pendingRequest("T", sas: nil, at: 3))
        let wrong = a.pin == "0000" ? "1111" : "0000"

        XCTAssertEqual(pairings.verifyTypedPin(id: "T", pin: "1234"), .notFound, "Trusted Macs have no code")
        XCTAssertEqual(pairings.verifyTypedPin(id: "A", pin: b.pin == a.pin ? wrong : b.pin), .wrong(attemptsRemaining: 4, retryAfter: 1),
                       "another request's code does not verify this one")
        XCTAssertEqual(pairings.verifyTypedPin(id: "A", pin: a.pin), .tooSoon(retryAfter: 1), "too soon costs nothing")
        clock.advance(by: 1)
        XCTAssertEqual(pairings.verifyTypedPin(id: "A", pin: " \(a.pin.prefix(2))-\(a.pin.suffix(2)) "), .verified)
        XCTAssertEqual(pairings.request(id: "A")?.verification, .typedCode)
        XCTAssertEqual(pairings.request(id: "B")?.verification, .unverified)
        XCTAssertEqual(pairings.verifyTypedPin(id: "A", pin: a.pin), .notFound, "already verified")

        // Five wrong codes lock the request (and every other joiner, via the global counter).
        let wrongB = b.pin == "0000" ? "1111" : "0000"
        for remaining in [4, 3, 2, 1] {
            guard case .wrong(let left, _) = pairings.verifyTypedPin(id: "B", pin: wrongB) else { return XCTFail("wrong") }
            XCTAssertEqual(left, remaining)
            XCTAssertEqual(pairings.request(id: "B")?.pinAttemptsRemaining, remaining)
            clock.advance(by: 20)
        }
        XCTAssertEqual(pairings.verifyTypedPin(id: "B", pin: wrongB), .lockedOut(retryAfter: 300))
        XCTAssertEqual(pairings.request(id: "B")?.lockedOut, true)
        XCTAssertEqual(pairings.verifyTypedPin(id: "B", pin: b.pin), .lockedOut(retryAfter: 300), "even the right code is refused now")
        XCTAssertFalse(pairings.markVerified(id: "B", as: .heardChime), "a locked request can't be verified by sound either")
        XCTAssertEqual(limiter.check(peer: "someone-else"), .lockedOut(retryAfter: 300))
    }

    func testRequireSameRoomGatesTheAllowButton() {
        var request = CollabPairingRequest(pendingRequest("A", sas: sas(1), at: 1))
        XCTAssertFalse(request.canAllow(requireSameRoom: true))
        XCTAssertTrue(request.canAllow(requireSameRoom: false), "\"Allow Without Room Check\"")
        request.verification = .heardChime
        XCTAssertTrue(request.canAllow(requireSameRoom: true))
        request.lockedOut = true
        XCTAssertFalse(request.canAllow(requireSameRoom: false))
        XCTAssertTrue(CollabPairingRequest(pendingRequest("T", sas: nil, at: 1)).canAllow(requireSameRoom: true))
        XCTAssertEqual(CollabRoomVerification.heardChime.badge, "Heard in this room ✓")
        XCTAssertEqual(CollabRoomVerification.heardVoice.badge, "Heard in this room ✓")
        XCTAssertEqual(CollabRoomVerification.unverified.badge, "⚠️ Not verified in this room")
        XCTAssertTrue(Config().collabRequireSameRoom, "on by default")
        let decoded = try? JSONDecoder().decode(Config.self, from: Data(#"{"collabRequireSameRoom": false}"#.utf8))
        XCTAssertEqual(decoded?.collabRequireSameRoom, false)
    }

    // MARK: - Conversation over the encrypted channel

    private struct Side {
        let identity: CollabIdentity
        let trusted: TrustedPeerStore
    }

    private func makeSide() -> Side {
        Side(identity: .generate(), trusted: TrustedPeerStore(directory: makeTempDir()))
    }

    private func connect(_ host: Side, _ joiner: Side) async throws -> (host: CollabSecureChannel, joiner: CollabSecureChannel, hostPeer: CollabPeerInfo, joinerPeer: CollabPeerInfo) {
        let (hostTransport, joinerTransport) = InMemoryCollabTransport.makePair()
        async let hostChannel = CollabSecureChannel.establish(role: .responder, transport: hostTransport, staticKey: host.identity.staticKey)
        let joinerChannel = try await CollabSecureChannel.establish(role: .initiator, transport: joinerTransport, staticKey: joiner.identity.staticKey)
        let hostSide = try await hostChannel
        async let seenByHost = hostSide.exchangeHello(identity: host.identity, displayName: "Host", intent: .joinRoom, appVersion: "test")
        let seenByJoiner = try await joinerChannel.exchangeHello(identity: joiner.identity, displayName: "Guest", intent: .joinRoom, appVersion: "test")
        return (hostSide, joinerChannel, try await seenByHost, seenByJoiner)
    }

    private actor Prompts {
        private(set) var all: [CollabRoomCheckPrompt] = []
        private var waiters: [CheckedContinuation<CollabRoomCheckPrompt, Never>] = []

        func record(_ p: CollabRoomCheckPrompt) {
            all.append(p)
            waiters.forEach { $0.resume(returning: p) }
            waiters.removeAll()
        }

        func first() async -> CollabRoomCheckPrompt {
            if let p = all.first { return p }
            return await withCheckedContinuation { waiters.append($0) }
        }
    }

    private func runPairing(
        requireSameRoom: Bool,
        limiter: PinAttemptLimiter = PinAttemptLimiter(),
        host: Side? = nil,
        approve: @escaping @Sendable (CollabPendingPairings, Prompts) async -> CollabApproval
    ) async throws -> (host: Result<CollabPairingOutcome, Error>, joiner: Result<CollabPairingOutcome, Error>, prompts: [CollabRoomCheckPrompt]) {
        let hostSide = host ?? makeSide()
        let joinerSide = makeSide()
        let c = try await connect(hostSide, joinerSide)
        let pairings = CollabPendingPairings(limiter: limiter)
        let prompts = Prompts()
        async let hosted: Result<CollabPairingOutcome, Error> = {
            do {
                return .success(try await CollabPairing.host(
                    channel: c.host, peer: c.hostPeer, requestId: "req", trustedPeers: hostSide.trusted, pairings: pairings,
                    autoAcceptTrusted: false, requireSameRoom: requireSameRoom, hostListening: true,
                    approve: { _ in await approve(pairings, prompts) }))
            } catch {
                return .failure(error)
            }
        }()
        let joined: Result<CollabPairingOutcome, Error>
        do {
            joined = .success(try await CollabPairing.join(
                channel: c.joiner, peer: c.joinerPeer, trustedPeers: joinerSide.trusted,
                roomCheck: { p in
                    await prompts.record(p)
                    return true
                },
                awaitingApproval: {}))
        } catch {
            joined = .failure(error)
        }
        return (await hosted, joined, await prompts.all)
    }

    func testRequireSameRoomRefusesAnUnverifiedAllow() async throws {
        let run = try await runPairing(requireSameRoom: true) { _, _ in .allow(trust: true) }
        guard case .failure(let joinError) = run.joiner, case .denied(let reason) = joinError as? CollabError else {
            return XCTFail("joiner must be refused, got \(run.joiner)")
        }
        XCTAssertEqual(reason, CollabError.notVerifiedInRoom.errorDescription)
        guard case .failure(let hostError) = run.host, case .denied = hostError as? CollabError else { return XCTFail("\(run.host)") }
        XCTAssertEqual(run.prompts.map(\.verification), [.unverified])
        XCTAssertEqual(run.prompts.first?.hostListening, true, "the joiner is told to play its chime")
    }

    func testAllowWithoutRoomCheckWhenTheSettingIsOff() async throws {
        let run = try await runPairing(requireSameRoom: false) { _, _ in .allow(trust: false) }
        guard case .success(let joined) = run.joiner, case .success(let hosted) = run.host else {
            return XCTFail("\(run.joiner) / \(run.host)")
        }
        XCTAssertEqual(joined.verification, .unverified)
        XCTAssertEqual(hosted.verification, .unverified)
        XCTAssertFalse(hosted.trusted)
    }

    func testChimeHeardWhileWaitingVerifiesAndTellsTheJoiningMac() async throws {
        let run = try await runPairing(requireSameRoom: true) { pairings, prompts in
            let shown = await prompts.first()
            // The host's mic decodes the chime the joining Mac played.
            let audio = buffer(CollabChimeModem.synthesize(token: shown.sas.chimeToken, sampleRate: 16_000), offset: 2_500, snrDB: 6)
            let detection = CollabChimeModem.detect(in: audio).first { $0.match(pairings.chimeCandidates) != nil }
            guard let id = detection?.match(pairings.chimeCandidates)?.id, pairings.markVerified(id: id, as: .heardChime) else {
                return .deny
            }
            return .allow(trust: true)
        }
        guard case .success(let joined) = run.joiner, case .success(let hosted) = run.host else {
            return XCTFail("\(run.joiner) / \(run.host)")
        }
        XCTAssertEqual(hosted.verification, .heardChime)
        XCTAssertEqual(joined.verification, .heardChime)
        XCTAssertEqual(run.prompts.map(\.verification), [.unverified, .heardChime])
        XCTAssertTrue(hosted.trusted && joined.trusted)
    }

    func testTypedCodeLockoutDeniesTheJoinerAndBlocksTheNextOne() async throws {
        let clock = ChimeTestClock()
        let limiter = PinAttemptLimiter(now: { clock.now })
        let host = makeSide()
        let run = try await runPairing(requireSameRoom: true, limiter: limiter, host: host) { pairings, prompts in
            let shown = await prompts.first()
            let wrong = shown.sas.pin == "0000" ? "1111" : "0000"
            for _ in 0..<5 {
                _ = pairings.verifyTypedPin(id: "req", pin: wrong)
                clock.advance(by: 20)
            }
            return .allow(trust: true)  // too late: locked out
        }
        guard case .failure(let joinError) = run.joiner, case .denied(let reason) = joinError as? CollabError else {
            return XCTFail("\(run.joiner)")
        }
        XCTAssertTrue(reason?.contains("Too many wrong codes") == true, reason ?? "nil")
        guard case .failure(let hostError) = run.host, case .pinLockedOut = hostError as? CollabError else { return XCTFail("\(run.host)") }

        // Another Mac asking during the lockout is turned away before any room check.
        let next = try await runPairing(requireSameRoom: true, limiter: limiter, host: host) { _, _ in
            XCTFail("never asked")
            return .deny
        }
        guard case .failure(let nextHostError) = next.host, case .pinLockedOut = nextHostError as? CollabError else {
            return XCTFail("\(next.host)")
        }
        XCTAssertTrue(next.prompts.isEmpty)
    }

    // MARK: - Protocol version

    func testProtocolV2RefusesV1PeersWithAClearMessage() throws {
        XCTAssertEqual(CollabProtocolConstants.version, 2)
        let me = CollabIdentity.generate(), other = CollabIdentity.generate()
        let h = Data(repeating: 4, count: 32)
        let hello = CollabHello(
            protocolVersion: 1, deviceId: other.deviceId, displayName: "Old Mac", appVersion: "0.1.33", intent: .joinRoom,
            signingPublicKey: other.signingPublicKey,
            channelSignature: try other.signingKey.signature(for: CollabHello.signedPayload(handshakeHash: h)))
        XCTAssertThrowsError(try CollabSecureChannel.validate(hello, handshakeHash: h, remoteStatic: Data(count: 32), localDeviceId: me.deviceId)) {
            XCTAssertEqual($0 as? CollabError, .unsupportedVersion(1))
            XCTAssertTrue(($0 as? CollabError)?.errorDescription?.contains("older Yap") == true)
        }
        XCTAssertTrue(CollabError.unsupportedVersion(3).errorDescription?.contains("newer Yap") == true)
        XCTAssertFalse(NearbyPeer(id: "yap-old", status: .room, protocolVersion: 1, displayName: "Old").isCompatible)
        XCTAssertTrue(NearbyPeer(id: "yap-new", status: .room, protocolVersion: 2, displayName: "New").isCompatible)
    }

    // MARK: - Soft Voice ID hint

    func testVoiceHintIsASoftBestMatchThatSkipsYourOwnVoice() {
        let me = SpeakerVoiceprintStore.Entry(name: "Raj", centroid: [1, 0, 0], isSelf: true)
        let mayank = SpeakerVoiceprintStore.Entry(name: "Mayank", centroid: [0, 1, 0])
        let sam = SpeakerVoiceprintStore.Entry(name: "Sam", centroid: [0, 0, 1])
        XCTAssertEqual(CollabVoiceHint.bestMatch(embedding: [0.1, 0.95, 0.1], entries: [me, mayank, sam]), "Mayank")
        XCTAssertNil(CollabVoiceHint.bestMatch(embedding: [1, 0, 0], entries: [me, mayank, sam]), "never 'sounds like' yourself")
        XCTAssertNil(CollabVoiceHint.bestMatch(embedding: [0, 0.7, 0.7], entries: [mayank, sam]), "ambiguous → no label")
        XCTAssertNil(CollabVoiceHint.bestMatch(embedding: [0.5, 0.5], entries: [mayank]), "other embedder → no label")
    }
}

private final class ChimeTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 3_000_000)

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current += seconds
        lock.unlock()
    }
}

// MARK: - Signal helpers

/// Deterministic noise (SplitMix64 + Box–Muller) so failures reproduce.
private struct SeededNoise {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func uniform() -> Double { Double(nextUInt64() >> 11) / Double(1 << 53) }

    mutating func gaussian() -> Float {
        let u1 = max(uniform(), 1e-12), u2 = uniform()
        return Float(sqrt(-2 * log(u1)) * cos(2 * .pi * u2))
    }
}

private func rms(_ x: [Float]) -> Float {
    guard !x.isEmpty else { return 0 }
    return sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count))
}

/// `chime` placed at `offset` inside `seconds` of 16 kHz audio, plus white noise at `snrDB`
/// relative to the chime's own RMS (nil = silent background).
private func buffer(
    _ chime: [Float], seconds: Double = 2, offset: Int, snrDB: Float?, seed: UInt64 = 1
) -> [Float] {
    var out = [Float](repeating: 0, count: Int(seconds * 16_000))
    for (i, v) in chime.enumerated() where offset + i < out.count { out[offset + i] += v }
    if let snrDB {
        var noise = SeededNoise(seed: seed)
        let sigma = rms(chime) / pow(10, snrDB / 20)
        for i in out.indices { out[i] += sigma * noise.gaussian() }
    }
    return out
}

/// Downsample by 3 with a 3-tap boxcar (a crude 48 kHz → 16 kHz playback path).
private func decimate3(_ x: [Float]) -> [Float] {
    stride(from: 0, to: x.count - 2, by: 3).map { (x[$0] + x[$0 + 1] + x[$0 + 2]) / 3 }
}
