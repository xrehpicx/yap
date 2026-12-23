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

    private func makeEngine() -> PhoneSyncEngine {
        let host = PhoneSyncEngine.Host(
            readConfig: { Config() }, applyConfig: { _ in },
            historyURL: tmp.appendingPathComponent("history.jsonl"),
            macName: { "Raj’s MacBook Pro" }, macId: { "mac-id" }, fallbackHost: { nil })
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

    func testWhatIsTriedAgainWithoutPeerToPeer() {
        func retried(_ error: NWError, failed: Bool) -> Bool { YapPhoneSyncServer.mayBePeerToPeer(error, failed: failed) }
        XCTAssertTrue(retried(.posix(.EPERM), failed: true))
        XCTAssertTrue(retried(.posix(.EINVAL), failed: true))
        XCTAssertTrue(retried(.dns(-65537), failed: true))
        XCTAssertFalse(retried(.posix(.EADDRINUSE), failed: true), "another port is the answer to that")
        XCTAssertFalse(retried(.dns(CollabDiscovery.policyDeniedCode), failed: true), "Local Network access is off")
        XCTAssertFalse(retried(.posix(.ENETDOWN), failed: false), "no network is what peer-to-peer is for")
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
}
