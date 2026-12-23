import Network
import XCTest
@testable import yap_helper

/// iPhone Sync with no network between the two: over peer-to-peer Wi-Fi, by Bonjour name.
@MainActor
final class PhoneSyncProximityTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-proximity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func makeEngine(approve: (@Sendable (PhoneSyncPairingRequest) async -> Bool)? = nil) -> PhoneSyncEngine {
        var host = PhoneSyncEngine.Host(
            readConfig: { Config() }, applyConfig: { _ in },
            historyURL: tmp.appendingPathComponent("history.jsonl"),
            macName: { "Raj’s MacBook Pro" }, macId: { "mac-id" }, fallbackHost: { nil })
        host.approvePairing = approve
        return PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("devices.json")),
            stateURL: tmp.appendingPathComponent("state.json"), pairing: PhoneSyncPairing(makePIN: { "731904" }),
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("iphone.log")))
    }

    private func start(_ engine: PhoneSyncEngine, peerToPeer: Bool?) async throws -> (YapPhoneSyncServer, UInt16) {
        let none: () -> PhoneSyncNetwork.Addresses = { PhoneSyncNetwork.Addresses() }
        let server = peerToPeer.map {
            YapPhoneSyncServer(engine: engine, preferredPort: 0, advertise: false, peerToPeer: $0, addresses: none)
        } ?? YapPhoneSyncServer(engine: engine, preferredPort: 0, advertise: false, addresses: none)
        server.start()
        for _ in 0..<400 where server.status.port == nil { try await Task.sleep(nanoseconds: 15_000_000) }
        return (server, try XCTUnwrap(server.status.port))
    }

    private func post(_ path: String, port: UInt16, token: String? = nil, json: [String: Any]) async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, body)
    }

    // MARK: - The listener

    func testTheListenerIncludesPeerToPeer() async throws {
        XCTAssertTrue(YapPhoneSyncServer.listenerParameters(peerToPeer: true).includePeerToPeer)
        XCTAssertFalse(YapPhoneSyncServer.listenerParameters(peerToPeer: false).includePeerToPeer)

        let (standard, _) = try await start(makeEngine(), peerToPeer: nil)
        defer { standard.stop() }
        XCTAssertTrue(standard.status.peerToPeer, "unless told otherwise")
        let (plain, _) = try await start(makeEngine(), peerToPeer: false)
        defer { plain.stop() }
        XCTAssertFalse(plain.status.peerToPeer)
    }

    func testWhatBecomesOfAListenerThatFails() {
        typealias Server = YapPhoneSyncServer
        let full = Server.Mode(port: 48391, advertise: true, peerToPeer: true)
        let lan = Server.Mode(port: 48391, advertise: true, peerToPeer: false)
        let silent = Server.Mode(port: 48391, advertise: false, peerToPeer: false)
        func after(
            _ error: NWError, _ mode: Server.Mode = full, failed: Bool = true, cameUp: Bool = false, bonjour: Int = 0
        ) -> Server.Recovery {
            Server.recovery(from: error, failed: failed, mode: mode, cameUp: cameUp, bonjourFailures: bonjour)
        }
        let gone = NWError.dns(-65563)
        let denied = NWError.dns(CollabDiscovery.policyDeniedCode)
        for cameUp in [false, true] {
            for failed in [false, true] {
                XCTAssertEqual(after(gone, failed: failed, cameUp: cameUp), .reopen(lan, after: 0))
                XCTAssertEqual(after(gone, lan, failed: failed, cameUp: cameUp, bonjour: 1), .reopen(lan, after: 1))
                XCTAssertEqual(after(gone, lan, failed: failed, cameUp: cameUp, bonjour: 2), .reopen(lan, after: 5))
                XCTAssertEqual(after(gone, lan, failed: failed, cameUp: cameUp, bonjour: 3), .reopen(silent, after: 0))
                XCTAssertEqual(after(denied, failed: failed, cameUp: cameUp), .reopen(silent, after: 0), "Local Network is off")
            }
        }
        XCTAssertEqual(after(.posix(.EPERM)), .reopen(lan, after: 0))
        XCTAssertEqual(after(.posix(.ENETDOWN), failed: false), .wait, "no network is what peer-to-peer is for")
        // Allowed peer-to-peer before, so that is not why. Another port, with it.
        XCTAssertEqual(
            after(.posix(.EPERM), cameUp: true), .reopen(.init(port: 0, advertise: true, peerToPeer: true), after: 0))
        for failed in [false, true] {
            XCTAssertEqual(
                after(.posix(.EADDRINUSE), failed: failed), .reopen(.init(port: 0, advertise: true, peerToPeer: true), after: 0))
        }
        XCTAssertEqual(after(.posix(.EPERM), .init(port: 0, advertise: false, peerToPeer: false)), .giveUp)
    }

    private func settle(_ server: YapPhoneSyncServer, line: UInt = #line, _ done: (YapPhoneSyncServer.Status) -> Bool) async throws {
        for _ in 0..<800 where !done(server.status) { try await Task.sleep(nanoseconds: 15_000_000) }
        XCTAssertTrue(done(server.status), "\(server.status)", line: line)
    }

    /// A real listener that was up and is told that Bonjour failed: it is announced again, on the
    /// port it had, and still answers.
    func testAListenerThatLosesBonjourIsAnnouncedAgain() async throws {
        let server = YapPhoneSyncServer(
            engine: makeEngine(), preferredPort: 0, advertise: true, serviceName: "yap-test-\(UUID().uuidString)",
            addresses: { PhoneSyncNetwork.Addresses() })
        server.start()
        defer { server.stop() }
        try await settle(server) { $0.isRunning }
        try XCTSkipUnless(server.status.advertising, "Local Network access is off here")
        XCTAssertTrue(server.status.peerToPeer)

        server.simulateListenerFailure(.dns(-65563))
        try await settle(server) { $0.isRunning && !$0.peerToPeer }
        XCTAssertTrue(server.status.advertising, "on the network, by name")
        let port = try XCTUnwrap(server.status.port)
        let stranger = try await post("/v1/sync", port: port, json: [:])
        XCTAssertEqual(stranger.0, 401, "and it answers")

        // Refused by the person at this Mac: served by address, and not asked for again.
        server.simulateListenerFailure(.dns(CollabDiscovery.policyDeniedCode))
        try await settle(server) { $0.isRunning && !$0.advertising }
        let still = try await post("/v1/sync", port: try XCTUnwrap(server.status.port), json: [:])
        XCTAssertEqual(still.0, 401)
    }

    /// Not for ever: a Mac without Bonjour is served by address in the end.
    func testBonjourThatStaysAwayIsGivenUp() async throws {
        let server = YapPhoneSyncServer(
            engine: makeEngine(), preferredPort: 0, advertise: true, serviceName: "yap-test-\(UUID().uuidString)",
            addresses: { PhoneSyncNetwork.Addresses() })
        server.start()
        defer { server.stop() }
        try await settle(server) { $0.isRunning }
        try XCTSkipUnless(server.status.advertising, "Local Network access is off here")
        for (tries, delay) in YapPhoneSyncServer.bonjourRetryDelays.enumerated() {
            server.simulateListenerFailure(.dns(-65563))
            if delay > 0 { try await settle(server) { !$0.isRunning } }
            try await settle(server) { $0.isRunning && !$0.peerToPeer }
            XCTAssertTrue(server.status.advertising, "try \(tries + 1)")
        }
        server.simulateListenerFailure(.dns(-65563))
        try await settle(server) { $0.isRunning && !$0.advertising }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    // MARK: - Who may ask

    func testCallersOverPeerToPeerAreLocalAndTheInternetIsNot() throws {
        for address in ["fe80::1", "fe80::1c2a:3bff:fe4d:5e6f", "febf::1", "::ffff:169.254.7.7"] {
            XCTAssertTrue(PhoneSyncNetwork.isLocalPeer(.ipv6(try XCTUnwrap(IPv6Address(address)))), address)
        }
        // As a connection over peer-to-peer Wi-Fi has it, with the interface it came in on.
        if let scoped = IPv6Address("fe80::1c2a:3bff:fe4d:5e6f%awdl0") {
            XCTAssertTrue(PhoneSyncNetwork.isLocalPeer(.ipv6(scoped)))
        }
        XCTAssertTrue(PhoneSyncNetwork.isLocalPeer(.ipv4(try XCTUnwrap(IPv4Address("169.254.7.7")))))
        for address in ["fec0::1", "fe00::1", "2001:4860:4860::8888", "2606:4700:4700::1111", "::ffff:1.1.1.1"] {
            XCTAssertFalse(PhoneSyncNetwork.isLocalPeer(.ipv6(try XCTUnwrap(IPv6Address(address)))), address)
        }
        for address in ["1.1.1.1", "169.253.1.1", "169.255.1.1"] {
            XCTAssertFalse(PhoneSyncNetwork.isLocalPeer(.ipv4(try XCTUnwrap(IPv4Address(address)))), address)
        }
    }

    // MARK: - The address a paired iPhone keeps

    func testALinkLocalAddressIsNeverHandedBack() throws {
        let dialed: [NWEndpoint.Host] = [
            .ipv6(try XCTUnwrap(IPv6Address("fe80::1c2a:3bff:fe4d:5e6f"))),
            .ipv4(try XCTUnwrap(IPv4Address("169.254.7.7"))),
            .ipv6(try XCTUnwrap(IPv6Address("::ffff:169.254.7.7")))
        ]
        let selfAssigned = PhoneSyncNetwork.Addresses(lan: ["169.254.7.7"])
        XCTAssertNil(selfAssigned.preferred)
        XCTAssertNil(PhoneSyncNetwork.pairingHost(dialed: nil, addresses: selfAssigned))
        for host in dialed {
            func handed(_ addresses: PhoneSyncNetwork.Addresses) -> String? {
                PhoneSyncNetwork.pairingHost(dialed: host, addresses: addresses)
            }
            XCTAssertNil(handed(PhoneSyncNetwork.Addresses()), "\(host)")
            XCTAssertNil(handed(selfAssigned), "\(host)")
            XCTAssertEqual(handed(.init(lan: ["169.254.7.7", "192.168.1.20"])), "192.168.1.20")
            XCTAssertEqual(handed(.init(lan: ["169.254.7.7"], tailscale: "100.101.102.103")), "100.101.102.103")
        }
    }

    // MARK: - Pairing and syncing

    func testPairingWithNoNetworkHandsBackNoAddress() async throws {
        let engine = makeEngine()
        engine.pairing.begin()
        let body = try JSONSerialization.data(
            withJSONObject: ["pin": "731904", "deviceName": "iPhone", "deviceId": "IPHONE-1"])
        let response = await engine.respond(
            to: PhoneSyncHTTPRequest(method: "POST", path: "/v1/pair", body: body),
            connection: PhoneSyncConnectionInfo(localHost: nil, port: 48391, tailscaleHost: nil))
        XCTAssertEqual(response.status, 200)
        let paired = try JSONDecoder().decode(YapSyncPairResponse.self, from: response.body)
        XCTAssertEqual(paired.host, "", "the iPhone reads this as none, in every build of it")
        XCTAssertNil(paired.tailscaleHost)
        XCTAssertEqual(paired.token.count, 64)
    }

    func testAPeerToPeerListenerAsksForAllThatAnyOtherDoes() async throws {
        let engine = makeEngine()
        let (server, port) = try await start(engine, peerToPeer: true)
        defer { server.stop() }
        XCTAssertTrue(server.status.peerToPeer)

        let sync: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "iPhone", "since": 0]
        let pair: [String: Any] = ["pin": "731904", "deviceName": "iPhone", "deviceId": "IPHONE-1"]
        let stranger = try await post("/v1/sync", port: port, json: sync)
        XCTAssertEqual(stranger.0, 401)
        let forged = try await post("/v1/sync", port: port, token: PhoneSyncCrypto.makeToken(), json: sync)
        XCTAssertEqual(forged.0, 401)
        let uninvited = try await post("/v1/pair", port: port, json: pair)
        XCTAssertEqual(uninvited.0, 403, "no code is showing")

        engine.pairing.begin()
        let paired = try await post("/v1/pair", port: port, json: pair)
        XCTAssertEqual(paired.0, 200)
        let token = try XCTUnwrap(paired.1["token"] as? String)
        let synced = try await post("/v1/sync", port: port, token: token, json: sync)
        XCTAssertEqual(synced.0, 200)

        // Once the pairing is sealed, its token in the clear is worth nothing here either.
        let device = try XCTUnwrap(engine.devices.authenticate(token: token))
        XCTAssertTrue(try engine.devices.markEncrypted(device))
        let inTheClear = try await post("/v1/sync", port: port, token: token, json: sync)
        XCTAssertEqual(inTheClear.0, 401)
    }

    // MARK: - Pairing v2

    private typealias Pair = PhoneSyncPairV2

    private func json<Value: Encodable>(_ value: Value) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private func decoded<Value: Decodable>(_ type: Value.Type, _ body: [String: Any]) throws -> Value {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: body))
    }

    /// The iPhone's first request and its check of what came back, over a socket.
    private func challenge(
        port: UInt16, pin: String = "731904", phone: Pair.Phone = Pair.Phone(lasting: Pair.PrivateKey())
    ) async throws -> Pair.VerifiedMac {
        let answer = try await post(Pair.challengePath, port: port, json: json(phone.request))
        XCTAssertEqual(answer.0, 200)
        return try phone.verify(decoded(Pair.ChallengeResponse.self, answer.1), pin: pin)
    }

    func testAnIPhoneIsPairedEncryptedAndStaysThatWay() async throws {
        let asked = Asked()
        let engine = makeEngine { asked.note($0); return true }
        let (server, port) = try await start(engine, peerToPeer: true)
        defer { server.stop() }
        engine.pairing.begin()
        let lasting = Pair.PrivateKey()
        let mac = try await challenge(port: port, phone: Pair.Phone(lasting: lasting))
        XCTAssertEqual(mac.macId, "mac-id")
        XCTAssertTrue(engine.pairing.isActive)

        let finish = try mac.finish(deviceId: "IPHONE-1", deviceName: "Raj’s iPhone")
        let answer = try await post(Pair.finishPath, port: port, json: json(finish))
        XCTAssertEqual(answer.0, 200)
        XCTAssertEqual(Set(answer.1.keys), ["sealed"], "no token to be seen")
        let grant = try JSONDecoder().decode(
            YapSyncPairResponse.self, from: mac.open(decoded(Pair.FinishResponse.self, answer.1)))
        XCTAssertEqual(grant.macE2EEPubKey, mac.macE2EEPubKey)
        XCTAssertEqual(asked.all.map(\.matchCode), [mac.matchCode], "asked with the number the iPhone shows")
        XCTAssertEqual(asked.all.map(\.deviceName), ["Raj’s iPhone"])
        XCTAssertFalse(engine.pairing.isActive, "one use")

        let device = try XCTUnwrap(engine.devices.devices.first)
        XCTAssertEqual(device.e2eeVersion, 2)
        XCTAssertEqual(device.publicKey, lasting.publicKey.rawRepresentation)
        // Its token in the clear was never worth anything.
        let sync: [String: Any] = ["deviceId": "IPHONE-1", "deviceName": "iPhone", "since": 0]
        let inTheClear = try await post("/v1/sync", port: port, token: grant.token, json: sync)
        XCTAssertEqual(inTheClear.0, 401)
        let keys = PhoneSyncE2EE.Keys(token: grant.token)
        let context = PhoneSyncE2EE.Context(method: "POST", target: "/v1/sync")
        let sealed = try PhoneSyncE2EE.seal(
            .init(body: JSONSerialization.data(withJSONObject: sync)),
            header: .init(
                direction: .toMac, keys: keys, instance: engine.sealedWindow.instance, sequence: 1,
                timestamp: PhoneSyncE2EE.milliseconds(Date())),
            context: context, keys: keys)
        let synced = await engine.respond(
            to: PhoneSyncHTTPRequest(
                method: "POST", path: "/v1/sync",
                headers: ["authorization": PhoneSyncE2EE.Header.authorization(sealed.header)], body: sealed.body),
            connection: PhoneSyncConnectionInfo(port: port, isLinkLocal: true, isPeerToPeer: true))
        XCTAssertEqual(synced.status, 200, "sealed, it is served over peer-to-peer")

        // Used up, and the same request again does nothing.
        let again = try await post(Pair.finishPath, port: port, json: json(finish))
        XCTAssertEqual(again.0, 403)
        XCTAssertEqual(engine.devices.devices.count, 1)

        // The same key the next time, from the same file, for nobody else to read.
        let file = tmp.appendingPathComponent("phone-sync-identity")
        XCTAssertEqual(
            try PhoneSyncIdentity(url: file).key().publicKey.rawRepresentation, mac.macE2EEPubKey)
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [PhoneSyncPairingRequest] = []
        var all: [PhoneSyncPairingRequest] { lock.withLock { requests } }
        func note(_ request: PhoneSyncPairingRequest) { lock.withLock { requests.append(request) } }
    }

    func testAWrongPINIsRefusedAndTheFifthEndsTheCode() async throws {
        let engine = makeEngine { _ in XCTFail("nobody is asked"); return true }
        let (server, port) = try await start(engine, peerToPeer: false)
        defer { server.stop() }
        let phone = Pair.Phone(lasting: Pair.PrivateKey())
        let uninvited = try await post(Pair.challengePath, port: port, json: json(phone.request))
        XCTAssertEqual(uninvited.0, 403, "no code is showing")

        engine.pairing.begin()
        do {
            _ = try await challenge(port: port, pin: "731905")
            XCTFail("this Mac's proof is for another PIN")
        } catch {
            XCTAssertEqual(error as? Pair.Failure, .notAuthentic)
        }
        // An iPhone that goes on regardless.
        for attempt in 1...PhoneSyncProtocol.maxPinAttempts {
            XCTAssertTrue(engine.pairing.isActive, "\(attempt)")
            var forged = try await challenge(port: port).finish(deviceId: "IPHONE-1", deviceName: "iPhone")
            forged.clientProof = Data(count: 32)
            let refused = try await post(Pair.finishPath, port: port, json: json(forged))
            XCTAssertEqual(refused.0, 403)
            forged.clientProof = Data()
            let gone = try await post(Pair.finishPath, port: port, json: json(forged))
            XCTAssertEqual(gone.0, 403, "each challenge is good for one answer")
        }
        XCTAssertFalse(engine.pairing.isActive)
        XCTAssertTrue(engine.devices.devices.isEmpty)
    }

    func testACodeIsNotAnsweredForEver() async throws {
        let engine = makeEngine()
        engine.pairing.begin()
        let request = PhoneSyncHTTPRequest(
            method: "POST", path: Pair.challengePath,
            body: try JSONEncoder().encode(Pair.Phone(lasting: Pair.PrivateKey()).request))
        for _ in 0..<PhoneSyncPairing.maxChallenges { XCTAssertEqual(engine.pairChallenge(request).status, 200) }
        XCTAssertEqual(engine.pairChallenge(request).status, 403)
        XCTAssertFalse(engine.pairing.isActive)
    }

    /// Nobody is paired by knowing the PIN alone.
    func testSomeoneAtThisMacHasTheLastWord() async throws {
        let engine = makeEngine()
        let (server, port) = try await start(engine, peerToPeer: false)
        defer { server.stop() }
        func finishing() async throws -> (Pair.VerifiedMac, Task<Int, Error>) {
            engine.pairing.begin()
            let mac = try await challenge(port: port)
            let body = try JSONEncoder().encode(mac.finish(deviceId: "IPHONE-1", deviceName: "iPhone"))
            let task = Task { () -> Int in
                var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(Pair.finishPath)")!)
                request.httpMethod = "POST"
                request.httpBody = body
                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }
                let (_, response) = try await session.data(for: request)
                return try XCTUnwrap(response as? HTTPURLResponse).statusCode
            }
            for _ in 0..<400 where engine.approvals.current == nil { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(engine.approvals.current?.matchCode, mac.matchCode)
            XCTAssertTrue(engine.devices.devices.isEmpty, "not before a yes")
            return (mac, task)
        }

        let (_, declined) = try await finishing()
        engine.approvals.answer(false)
        let no = try await declined.value
        XCTAssertEqual(no, 403)
        XCTAssertTrue(engine.devices.devices.isEmpty)

        // The numbers differed on the iPhone, and it hung up. A yes after that pairs nobody.
        let (_, hungUp) = try await finishing()
        hungUp.cancel()
        _ = try? await hungUp.value
        for _ in 0..<400 where engine.approvals.current != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(engine.approvals.current, "the question goes away")
        engine.approvals.answer(true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(engine.devices.devices.isEmpty)

        let (_, approved) = try await finishing()
        engine.approvals.answer(true, to: engine.approvals.current?.id)
        let yes = try await approved.value
        XCTAssertEqual(yes, 200)
        XCTAssertEqual(engine.devices.devices.map(\.deviceId), ["IPHONE-1"])

        let unanswered = await PhoneSyncPairingApprovals(timeout: 0.05).ask(.init(deviceName: "iPhone", matchCode: "0000"))
        XCTAssertFalse(unanswered)
    }

    // MARK: - Pairing and syncing in the clear

    func testPairingInTheClearIsForANetworkOnly() async throws {
        let engine = makeEngine()
        engine.pairing.begin()
        let body = try JSONSerialization.data(
            withJSONObject: ["pin": "731904", "deviceName": "iPhone", "deviceId": "IPHONE-1"])
        let request = PhoneSyncHTTPRequest(method: "POST", path: "/v1/pair", body: body)
        let refused = await engine.respond(
            to: request, connection: PhoneSyncConnectionInfo(port: 48391, isLinkLocal: true, isPeerToPeer: true))
        XCTAssertEqual(refused.status, 426)
        XCTAssertTrue(refused.serialized().starts(with: Data("HTTP/1.1 426 Upgrade Required\r\n".utf8)))
        XCTAssertTrue(engine.pairing.isActive, "the PIN was not looked at")

        // Asked over v2 first, by someone who then has all the time there is to work the PIN out.
        let phone = Pair.Phone(lasting: Pair.PrivateKey())
        XCTAssertEqual(
            engine.pairChallenge(
                PhoneSyncHTTPRequest(method: "POST", path: Pair.challengePath, body: try JSONEncoder().encode(phone.request))
            ).status, 200)
        let network = PhoneSyncConnectionInfo(port: 48391)
        let workedOut = await engine.respond(to: request, connection: network)
        XCTAssertEqual(workedOut.status, 426, "there is no way around the question at this Mac")
        XCTAssertFalse(engine.pairing.redeem("731904"))
        XCTAssertTrue(engine.devices.devices.isEmpty)

        engine.pairing.begin()
        let older = await engine.respond(to: request, connection: network)
        XCTAssertEqual(older.status, 200, "Build 12 and Android, on a network, as ever")
        XCTAssertNil(engine.devices.devices.first?.e2eeVersion)

        // Such an iPhone syncs in the clear on a network, and not over peer-to-peer.
        let token = try JSONDecoder().decode(YapSyncPairResponse.self, from: older.body).token
        let sync = PhoneSyncHTTPRequest(
            method: "POST", path: "/v1/sync", headers: ["authorization": "Bearer \(token)"], body: Data("{}".utf8))
        let nearby = await engine.respond(
            to: sync, connection: PhoneSyncConnectionInfo(port: 48391, isLinkLocal: true, isPeerToPeer: true))
        XCTAssertEqual(nearby.status, 426)
        let synced = await engine.respond(to: sync, connection: network)
        XCTAssertEqual(synced.status, 200)
    }

    /// A real caller with a link-local address, over the loopback interface's own.
    func testTheServerKnowsALinkLocalCaller() async throws {
        let engine = makeEngine()
        let (server, port) = try await start(engine, peerToPeer: true)
        defer { server.stop() }
        engine.pairing.begin()
        let body = #"{"pin":"731904","deviceName":"iPhone","deviceId":"IPHONE-1"}"#
        let request = "POST /v1/pair HTTP/1.1\r\nHost: mac\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        func ask(_ host: String) async -> String? {
            let connection = NWConnection(
                host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            defer { connection.cancel() }
            return await withCheckedContinuation { continuation in
                let once = Counter()
                func give(_ text: String?) {
                    if once.value == 0 { once.add(); continuation.resume(returning: text) }
                }
                let queue = DispatchQueue(label: "yap.tests.link-local")
                connection.stateUpdateHandler = { if case .failed = $0 { give(nil) } }
                connection.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    give(data.map { String(decoding: $0, as: UTF8.self) })
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 5) { give(nil) }
            }
        }
        guard let answer = await ask("fe80::1%lo0") else { throw XCTSkip("no link-local address on loopback") }
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 426 "), answer)
        XCTAssertTrue(engine.devices.devices.isEmpty)
        let network = await ask("127.0.0.1")
        XCTAssertEqual(network?.hasPrefix("HTTP/1.1 200 "), true)
    }

    func testWhatCountsAsPeerToPeer() throws {
        func host(_ address: String) throws -> NWEndpoint.Host {
            address.contains(":") ? .ipv6(try XCTUnwrap(IPv6Address(address))) : .ipv4(try XCTUnwrap(IPv4Address(address)))
        }
        for address in ["fe80::1", "169.254.7.7", "::ffff:169.254.7.7"] {
            XCTAssertTrue(PhoneSyncNetwork.isLinkLocal(try host(address)), address)
            XCTAssertTrue(PhoneSyncNetwork.isPeerToPeer(try host(address), interface: nil), address)
            XCTAssertTrue(PhoneSyncNetwork.isPeerToPeer(try host(address), interface: "awdl0"), address)
        }
        XCTAssertTrue(PhoneSyncNetwork.isPeerToPeer(try host("fe80::1"), interface: "llw0"))
        XCTAssertFalse(PhoneSyncNetwork.isPeerToPeer(try host("fe80::1"), interface: "en0"), "Bonjour on the same Wi-Fi")
        XCTAssertFalse(PhoneSyncNetwork.isPeerToPeer(try host("fe80::1"), interfaces: ["en0"]))
        XCTAssertTrue(PhoneSyncNetwork.isPeerToPeer(try host("fe80::1"), interfaces: ["en0", "awdl0"]), "ambiguous multi-interface fails closed")
        XCTAssertTrue(PhoneSyncNetwork.isPeerToPeer(try host("fe80::1"), interfaces: []), "unknown interface fails closed")
        for address in ["192.168.1.20", "100.101.102.103", "fd7a:115c:a1e0::1", "127.0.0.1", "::1"] {
            XCTAssertFalse(PhoneSyncNetwork.isLinkLocal(try host(address)), address)
            XCTAssertFalse(PhoneSyncNetwork.isPeerToPeer(try host(address), interface: "awdl0"), address)
        }
    }
}
