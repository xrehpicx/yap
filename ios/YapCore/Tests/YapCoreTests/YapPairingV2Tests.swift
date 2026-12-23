import Network
import XCTest
@testable import YapCore

/// Pairing v2 and what it leads to, against a Mac that is really on the other end of a socket.
final class YapPairingV2Tests: XCTestCase {
    private typealias Pair = YapPhoneSyncPairV2
    private typealias E2EE = YapPhoneSyncE2EE

    private static let pin = "731904"
    private static let token = String(repeating: "c4", count: 32)
    private let nearby = YapSyncEndpoint(bonjourName: "Raj’s MacBook Pro")

    private final class Pins: YapE2EEPinStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: Set<UUID> = []
        var refuses = false
        var count: Int { lock.withLock { kept.count } }
        func hasPin(_ id: UUID) throws -> Bool { lock.withLock { kept.contains(id) } }
        func savePin(_ id: UUID) throws {
            if refuses { throw CocoaError(.fileWriteNoPermission) }
            lock.withLock { _ = kept.insert(id) }
        }
    }

    /// An HTTP server on loopback that answers as a Mac does, or as something that would like to
    /// be taken for one.
    private final class LoopbackMac: @unchecked Sendable {
        enum Kind {
            case genuine
            /// Knows nothing of the PIN, and answers as if it did.
            case rogue
            /// From before pairing v2, and before encryption.
            case old
        }

        struct Request { var path: String; var headers: String; var body: Data }

        let kind: Kind
        let lasting = Pair.PrivateKey()
        /// What the person at this Mac says, shown the code.
        var approves: @Sendable (String) async -> Bool = { _ in true }
        private let listener: NWListener
        private let queue = DispatchQueue(label: "yap.tests.loopback-mac")
        private let lock = NSLock()
        private var sessions: [Data: Pair.MacSession] = [:]
        private var _requests: [Request] = []
        private var _wire = Data()
        private var _codes: [String] = []
        private var _introductions: [Pair.Introduction] = []
        private let window = E2EE.ReplayWindow()

        init(_ kind: Kind = .genuine) throws {
            self.kind = kind
            let parameters = NWParameters.tcp
            parameters.acceptLocalOnly = true
            listener = try NWListener(using: parameters)
        }

        var requests: [Request] { lock.withLock { _requests } }
        var paths: [String] { requests.map(\.path) }
        /// Every byte that went either way.
        var wire: Data { lock.withLock { _wire } }
        var codes: [String] { lock.withLock { _codes } }
        var introductions: [Pair.Introduction] { lock.withLock { _introductions } }

        func start() async throws -> YapSyncEndpoint {
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: queue)
                read(connection, Data())
            }
            let ready = YapOneAnswer<Bool>()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: ready.give(true)
                case .failed: ready.give(false)
                default: break
                }
            }
            listener.start(queue: queue)
            let isUp = await ready.wait()
            XCTAssertTrue(isUp)
            return YapSyncEndpoint(host: "127.0.0.1", port: Int(try XCTUnwrap(listener.port).rawValue))
        }

        func stop() { listener.cancel() }

        private func read(_ connection: NWConnection, _ so: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                let all = so + (data ?? Data())
                if let end = all.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
                    let length = head.components(separatedBy: "\r\n").lazy
                        .compactMap { $0.lowercased().hasPrefix("content-length:") ? Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) : nil }
                        .first ?? 0
                    let body = Data(all[end.upperBound...])
                    if body.count >= length {
                        let request = Request(
                            path: String(head.split(separator: " ")[1]), headers: head, body: body)
                        lock.withLock { self._requests.append(request); self._wire.append(all) }
                        Task {
                            let answer = await self.answer(request)
                            var reply = Data("HTTP/1.1 \(answer.status) X\r\nContent-Length: \(answer.body.count)\r\nConnection: close\r\n".utf8)
                            if self.kind != .old { reply.append(Data("X-Yap-E2EE: 2\r\n".utf8)) }
                            reply.append(Data("\r\n".utf8) + answer.body)
                            self.lock.withLock { self._wire.append(reply) }
                            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
                        }
                        return
                    }
                }
                if isComplete || error != nil { connection.cancel() } else { read(connection, all) }
            }
        }

        private func answer(_ request: Request) async -> YapHTTPResponse {
            switch (request.path, kind) {
            case (Pair.challengePath, .genuine), (Pair.challengePath, .rogue):
                guard let body = try? JSONDecoder().decode(Pair.ChallengeRequest.self, from: request.body),
                      let session = try? Pair.MacSession(
                        answering: body, pin: kind == .genuine ? YapPairingV2Tests.pin : "000000", macId: "mac-id",
                        lasting: lasting)
                else { return YapHTTPResponse(status: 400) }
                lock.withLock { sessions[session.response.macNonce] = session }
                return Self.json(session.response)
            case (Pair.finishPath, .genuine), (Pair.finishPath, .rogue):
                guard let body = try? JSONDecoder().decode(Pair.FinishRequest.self, from: request.body),
                      let session = lock.withLock({ sessions.removeValue(forKey: body.macNonce) }),
                      let phone = try? session.verify(body)
                else { return YapHTTPResponse(status: 403) }
                lock.withLock { _codes.append(phone.matchCode); _introductions.append(phone.introduction) }
                guard await approves(phone.matchCode) else { return YapHTTPResponse(status: 403) }
                var grant = YapSyncPairResponse(
                    token: YapPairingV2Tests.token, macName: "Raj’s MacBook Pro", host: "", port: 48391, macId: "mac-id")
                grant.macE2EEPubKey = lasting.publicKey.rawRepresentation
                guard let plain = try? JSONEncoder().encode(grant), let sealed = try? phone.seal(plain)
                else { return YapHTTPResponse(status: 500) }
                return Self.json(sealed)
            case ("/v1/pair", .old):
                return YapHTTPResponse(
                    status: 200, body: Data(#"{"token":"\#(YapPairingV2Tests.token)","macName":"Old Mac"}"#.utf8))
            case (_, .old):
                // What it does not know is not found; what it does takes a token.
                return YapHTTPResponse(status: request.path == "/v1/sync" ? 401 : 404)
            default:
                return sealed(request) ?? YapHTTPResponse(status: 401)
            }
        }

        /// The Mac's end of a sealed request.
        private func sealed(_ request: Request) -> YapHTTPResponse? {
            let line = request.headers.components(separatedBy: "\r\n").first { $0.hasPrefix("Authorization: ") }
            guard let raw = E2EE.Header.raw(inAuthorization: line.map { String($0.dropFirst(15)) }) else { return nil }
            let keys = E2EE.Keys(token: YapPairingV2Tests.token)
            var context = E2EE.Context(method: "POST", target: request.path)
            guard let opened = try? E2EE.open(
                .init(header: raw, body: request.body), direction: .toMac, context: context, keys: keys)
            else { return nil }
            context.requestSalt = opened.header.salt
            var frame = E2EE.Frame(status: 200)
            if request.path == "/v1/sync" {
                frame.body = (try? JSONEncoder().encode(YapSyncResponse(serverTime: 42.5, macName: "Raj’s MacBook Pro"))) ?? Data()
            }
            let header = E2EE.Header(
                direction: .toPhone, keys: keys, instance: window.instance, sequence: 0,
                timestamp: E2EE.milliseconds(Date()))
            return (try? E2EE.seal(frame, header: header, context: context, keys: keys))
                .map { YapHTTPResponse(status: 200, body: $0.header + $0.body) }
        }

        private static func json<Value: Encodable>(_ value: Value) -> YapHTTPResponse {
            YapHTTPResponse(status: 200, body: (try? JSONEncoder().encode(value)) ?? Data())
        }
    }

    /// The app's own transport, with a Bonjour name leading to the socket on loopback.
    private struct Redirect: YapSyncTransport {
        let endpoint: YapSyncEndpoint
        func send(_ request: YapHTTPRequest, to _: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try await YapNetworkTransport().send(request, to: endpoint, timeout: timeout)
        }
    }

    private struct Rig {
        let mac: LoopbackMac
        let address: YapSyncEndpoint
        let pins = Pins()
        let transport: YapPhoneSyncE2EETransport
        let client: YapPeerSyncClient

        init(_ kind: LoopbackMac.Kind) async throws {
            mac = try LoopbackMac(kind)
            address = try await mac.start()
            transport = YapPhoneSyncE2EETransport(base: Redirect(endpoint: address), pins: pins)
            client = YapPeerSyncClient(transport: transport)
        }
    }

    private func assertRefused(
        _ expected: YapPeerSyncError, _ work: () async throws -> YapSyncPairResponse, line: UInt = #line
    ) async {
        do {
            _ = try await work()
            XCTFail("paired", line: line)
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, expected, line: line)
        }
    }

    // MARK: -

    func testAMacNearbyIsPairedAndSyncedWithoutAWordInTheClear() async throws {
        let rig = try await Rig(.genuine)
        defer { rig.mac.stop() }
        let tokens = YapInMemoryTokenStore()
        let shown = YapOneAnswer<String>()
        let paired = try await rig.client.pair(
            nearby, pin: Self.pin, deviceName: "Raj’s iPhone", deviceId: "IPHONE-1", tokens: tokens,
            confirm: { shown.give($0); return true })
        XCTAssertEqual(paired.token, Self.token)
        XCTAssertEqual(paired.macE2EEPubKey, rig.mac.lasting.publicKey.rawRepresentation)
        let code = await shown.wait()
        XCTAssertEqual(rig.mac.codes, [code], "the same on both")
        XCTAssertEqual(code.count, 4)
        XCTAssertEqual(rig.pins.count, 1, "held to encryption before anyone has the token")
        let introduction = try XCTUnwrap(rig.mac.introductions.first)
        XCTAssertEqual(introduction.deviceName, "Raj’s iPhone")
        XCTAssertEqual(
            introduction.phoneE2EEPubKey, YapSyncIdentity.key(in: tokens).publicKey.rawRepresentation, "one key, kept")

        // A client that knows nothing but what was kept, as after Yap was closed.
        let later = YapPeerSyncClient(
            transport: YapPhoneSyncE2EETransport(base: Redirect(endpoint: rig.address), pins: rig.pins))
        let answer = try await later.sync(
            nearby, token: paired.token,
            payload: YapSyncPayload(deviceId: "IPHONE-1", deviceName: "Raj’s iPhone", since: 0))
        XCTAssertEqual(answer.serverTime, 42.5)

        XCTAssertEqual(rig.mac.paths, [Pair.challengePath, Pair.finishPath, "/v1/e2ee", "/v1/sync"])
        for secret in [Self.pin, Self.token, "Raj’s iPhone", "IPHONE-1", "Bearer", code] {
            // Four or six digits may turn up in base64 by chance, but not as a value of their own.
            XCTAssertNil(rig.mac.wire.range(of: Data((secret == code || secret == Self.pin ? "\"\(secret)\"" : secret).utf8)), secret)
        }
    }

    /// Nothing that is worth anything leaves the iPhone, and nothing is kept.
    func testAMacThatDoesNotKnowThePINGetsNothing() async throws {
        for (kind, pin) in [(LoopbackMac.Kind.rogue, Self.pin), (.genuine, "731905")] {
            let rig = try await Rig(kind)
            defer { rig.mac.stop() }
            await assertRefused(.unauthorized) {
                try await rig.client.pair(
                    nearby, pin: pin, deviceName: "Raj’s iPhone", deviceId: "IPHONE-1",
                    confirm: { _ in XCTFail("nothing to compare"); return true })
            }
            XCTAssertEqual(rig.mac.paths, [Pair.challengePath], "stopped there: no name, no proof, no sync")
            XCTAssertEqual(rig.pins.count, 0)
        }
    }

    func testDifferentNumbersEndThePairingOnBothSides() async throws {
        let rig = try await Rig(.genuine)
        defer { rig.mac.stop() }
        // Nobody has answered at the Mac yet.
        rig.mac.approves = { _ in
            try? await Task.sleep(for: .seconds(20))
            return true
        }
        let startedAt = Date()
        await assertRefused(YapPeerSyncClient.declinedHere) {
            try await rig.client.pair(
                nearby, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1", confirm: { _ in false })
        }
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 8, "the Mac is not waited for")
        // With nobody to ask, the answer is no.
        await assertRefused(YapPeerSyncClient.declinedHere) {
            try await rig.client.pair(nearby, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1")
        }
        rig.mac.approves = { _ in false }
        await assertRefused(YapPeerSyncClient.declinedOnMac) {
            try await rig.client.pair(
                nearby, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1",
                confirm: { _ in
                    // Still looking when the Mac says no.
                    try? await Task.sleep(for: .seconds(20))
                    return false
                })
        }
        XCTAssertEqual(rig.pins.count, 0)
    }

    func testAPairingThatCannotBeHeldToEncryptionIsNotMade() async throws {
        let rig = try await Rig(.genuine)
        defer { rig.mac.stop() }
        rig.pins.refuses = true
        await assertRefused(YapPhoneSyncE2EETransport.pinUnavailable) {
            try await rig.client.pair(
                nearby, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1", confirm: { _ in true })
        }
        // A transport that knows nothing of encryption is not given a token to use.
        await assertRefused(.badResponse) {
            try await YapPeerSyncClient(transport: Redirect(endpoint: rig.address)).pair(
                nearby, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1", confirm: { _ in true })
        }
        XCTAssertEqual(rig.mac.introductions.count, 1, "the second never got as far as saying who it is")
    }

    /// Someone in between who has worked the PIN out talks to both as the other. Each side is then
    /// in an exchange of its own, and shows a number of its own.
    func testSomeoneInBetweenWithThePINIsGivenAwayByTheNumbers() throws {
        var differed = 0
        for _ in 0..<3 {
            let phone = Pair.Phone(lasting: Pair.PrivateKey())
            let asMac = try Pair.MacSession(
                answering: phone.request, pin: Self.pin, macId: "mac-id", lasting: Pair.PrivateKey())
            let onPhone = try phone.verify(asMac.response, pin: Self.pin)

            let asPhone = Pair.Phone(lasting: Pair.PrivateKey())
            let mac = try Pair.MacSession(
                answering: asPhone.request, pin: Self.pin, macId: "mac-id", lasting: Pair.PrivateKey())
            let onMac = try mac.verify(
                asPhone.verify(mac.response, pin: Self.pin).finish(deviceId: "IPHONE-1", deviceName: "iPhone"))
            if onPhone.matchCode != onMac.matchCode { differed += 1 }

            // What the iPhone sent cannot be handed on: it opens in no other exchange.
            let passedOn = try onPhone.finish(deviceId: "IPHONE-1", deviceName: "iPhone")
            XCTAssertThrowsError(try mac.verify(passedOn))
        }
        // One in ten thousand is the same by chance. Not two in a row.
        XCTAssertGreaterThanOrEqual(differed, 2)
    }

    /// The iPhone fixed its last word before it heard from the Mac. Another one is not accepted.
    func testTheRevealedNonceHasToBeTheOneCommittedTo() throws {
        let phone = Pair.Phone(lasting: Pair.PrivateKey())
        var swapped = phone.request
        swapped.clientCommitment = Data(count: 32)
        let mac = try Pair.MacSession(answering: swapped, pin: Self.pin, macId: "mac-id", lasting: Pair.PrivateKey())
        XCTAssertThrowsError(try phone.verify(mac.response, pin: Self.pin), "changed on the way")

        for key in [Data(count: 32), Data(count: 31), Data()] {
            var weak = phone.request
            weak.clientEphemeralPubKey = key
            XCTAssertThrowsError(
                try Pair.MacSession(answering: weak, pin: Self.pin, macId: "mac-id", lasting: Pair.PrivateKey()))
        }
    }

    // MARK: Macs from before

    func testAnOldMacIsPairedInTheClearOnlyAtAnAddressThatWasTyped() async throws {
        let rig = try await Rig(.old)
        defer { rig.mac.stop() }
        for endpoint in [nearby, YapSyncEndpoint(host: "fe80::1"), YapSyncEndpoint(host: "169.254.7.7")] {
            await assertRefused(YapPeerSyncClient.needsNewerMac) {
                try await rig.client.pair(endpoint, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1")
            }
        }
        // Nor at one of a Mac that is known to do better.
        await assertRefused(YapPeerSyncClient.needsNewerMac) {
            try await rig.client.pair(
                rig.address, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1", allowsLegacy: false)
        }
        XCTAssertEqual(Set(rig.mac.paths), [Pair.challengePath])

        let paired = try await rig.client.pair(rig.address, pin: Self.pin, deviceName: "iPhone", deviceId: "IPHONE-1")
        XCTAssertEqual(paired.macName, "Old Mac")
        XCTAssertNil(paired.macE2EEPubKey)
        XCTAssertEqual(rig.mac.paths.last, "/v1/pair")
    }

    /// A pairing from before all this, on an iPhone that now looks for its Mac nearby as well.
    func testAnOldPairingSendsItsTokenToNobodyNearby() async throws {
        let rig = try await Rig(.old)
        defer { rig.mac.stop() }
        let payload = YapSyncPayload(deviceId: "IPHONE-1", deviceName: "iPhone", since: 0)
        do {
            _ = try await rig.client.sync(nearby, token: Self.token, payload: payload)
            XCTFail("synced")
        } catch {
            guard case YapPeerSyncError.unreachable = error else { return XCTFail("\(error): the next address is tried") }
        }
        XCTAssertEqual(rig.mac.paths, ["/v1/e2ee"])
        XCTAssertNil(rig.mac.wire.range(of: Data(Self.token.utf8)))
        // At its address it is spoken to as ever.
        do {
            _ = try await rig.client.sync(rig.address, token: Self.token, payload: payload)
            XCTFail("it says 401")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .unauthorized)
        }
        XCTAssertNotNil(rig.mac.wire.range(of: Data("Bearer \(Self.token)".utf8)))
    }

    /// 401 from something nearby is no reason to forget a Mac.
    func testNobodyNearbyCanEndAnOldPairing() async throws {
        let rig = try await Rig(.rogue)
        defer { rig.mac.stop() }
        do {
            _ = try await rig.client.sync(
                nearby, token: String(repeating: "ab", count: 32),
                payload: YapSyncPayload(deviceId: "IPHONE-1", deviceName: "iPhone", since: 0))
            XCTFail("synced")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .unauthenticatedRefusal)
        }
    }

    func testThePairedMacRemembersThatItIsEncrypted() throws {
        var mac = YapPairedMac(macName: "Mac")
        XCTAssertFalse(mac.e2eeRequired)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(mac), as: UTF8.self).contains("e2eeRequired"))
        let key = Pair.PrivateKey().publicKey.rawRepresentation
        mac.noteSealedPairing(key: key)
        let kept = try JSONDecoder().decode(YapPairedMac.self, from: JSONEncoder().encode(mac))
        XCTAssertTrue(kept.e2eeRequired)
        XCTAssertEqual(kept.macE2EEPubKey, key)
    }
}
