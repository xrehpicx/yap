import Network
import XCTest
@testable import YapCore

/// A Mac reached without a network between it and this iPhone: over Apple's peer-to-peer Wi-Fi,
/// by its Bonjour name alone.
final class YapProximityTests: XCTestCase {
    private let bonjour = YapSyncEndpoint(bonjourName: "Raj’s MacBook Pro")
    private let lan = YapSyncEndpoint(host: "192.168.1.20")
    private let tailscale = YapSyncEndpoint(host: "100.101.102.103")

    /// Notes what it was asked and how long it was given. An address in `dead` takes its whole
    /// connect time to fail, on a clock of its own.
    private final class Recorder: YapSyncTransport, @unchecked Sendable {
        struct Call: Equatable {
            var host: String
            var path: String
            var timeout: TimeInterval
            var connectTimeout: TimeInterval
        }

        private let lock = NSLock()
        private var stored: [Call] = []
        private let answer: @Sendable (YapSyncEndpoint, YapHTTPRequest) throws -> YapHTTPResponse

        init(_ answer: @escaping @Sendable (YapSyncEndpoint, YapHTTPRequest) throws -> YapHTTPResponse) {
            self.answer = answer
        }

        var calls: [Call] { lock.withLock { stored } }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try await send(request, to: endpoint, timeout: timeout, connectTimeout: timeout)
        }

        func send(
            _ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval, connectTimeout: TimeInterval
        ) async throws -> YapHTTPResponse {
            lock.withLock {
                stored.append(Call(host: endpoint.name, path: request.path, timeout: timeout, connectTimeout: connectTimeout))
            }
            return try answer(endpoint, request)
        }
    }

    private static let ping = YapHTTPResponse(
        status: 200, body: Data(#"{"app":"yap","version":"1","macName":"Raj’s MacBook Pro","pairingActive":true}"#.utf8))

    // MARK: - The connection

    func testOnlyABonjourNameIsDialedPeerToPeer() {
        XCTAssertTrue(YapNetworkTransport.parameters(for: bonjour).includePeerToPeer)
        for endpoint in [lan, tailscale, YapSyncEndpoint(host: "mac.tailnet.ts.net"), YapSyncEndpoint(host: "mac.local")] {
            XCTAssertFalse(YapNetworkTransport.parameters(for: endpoint).includePeerToPeer, endpoint.name)
        }
        guard case .service(let name, let type, let domain, let interface)? = YapNetworkTransport.nwEndpoint(for: bonjour) else {
            return XCTFail("a Bonjour name is dialed as a service")
        }
        XCTAssertEqual(name, bonjour.name)
        XCTAssertEqual(type, YapPeerSyncConstants.bonjourServiceType)
        XCTAssertEqual(domain, "local.")
        XCTAssertNil(interface, "whichever way it is found first")
    }

    func testABonjourConnectionHasTimeToComeUp() {
        func connect(_ requested: TimeInterval, _ endpoint: YapSyncEndpoint, _ timeout: TimeInterval) -> TimeInterval {
            YapProximity.connectTimeout(requested, to: endpoint, timeout: timeout)
        }
        XCTAssertGreaterThanOrEqual(YapProximity.connectFloor, 4)
        XCTAssertEqual(connect(1, bonjour, 8), YapProximity.connectFloor)
        XCTAssertEqual(connect(6, bonjour, 8), 6, "a longer wait is left alone")
        XCTAssertEqual(connect(1, bonjour, 2), 2, "never past the time for the whole request")
        XCTAssertEqual(connect(1, lan, 8), 1)
        XCTAssertEqual(connect(1, tailscale, 8), 1)
        XCTAssertEqual(connect(8, lan, 3), 3)
    }

    func testOnlyABonjourNameMakesAnyoneWaitLonger() {
        XCTAssertEqual(YapProximity.budget(2.5, reaching: [lan, tailscale]), 2.5)
        XCTAssertEqual(YapProximity.budget(2.5, reaching: [lan, bonjour]), YapProximity.connectFloor)
        XCTAssertEqual(YapProximity.budget(8, reaching: [bonjour]), 8)

        XCTAssertEqual(YapProximity.walkBudget(3, trying: [lan, tailscale], connectTimeout: 1), 3)
        XCTAssertEqual(YapProximity.walkBudget(3, trying: [bonjour, lan], connectTimeout: 1), 6)
        XCTAssertEqual(YapProximity.walkBudget(8, trying: [bonjour], connectTimeout: 8), 8)

        XCTAssertEqual(YapPeerSyncClient.pasteBudget(preferring: nil), YapPeerSyncClient.pasteBudget)
        XCTAssertEqual(YapPeerSyncClient.pasteBudget(preferring: tailscale), YapPeerSyncClient.pasteBudget)
        XCTAssertGreaterThan(YapPeerSyncClient.pasteBudget(preferring: bonjour), YapProximity.connectFloor)
    }

    /// The real transport, to a name nobody answers to: not given up on after the second that
    /// an address gets.
    func testTheTransportWaitsOutTheFloorForABonjourName() async {
        let nobody = YapSyncEndpoint(bonjourName: "yap-test-\(UUID().uuidString)")
        let startedAt = Date()
        do {
            _ = try await YapNetworkTransport().send(
                YapHTTPRequest(method: "GET", path: "/v1/ping"), to: nobody, timeout: 9, connectTimeout: 0.5)
            XCTFail("nobody is there")
        } catch {
            guard case YapPeerSyncError.unreachable = error else { return XCTFail("\(error)") }
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(startedAt), YapProximity.connectFloor - 0.1)
    }

    // MARK: - The other addresses

    /// Bonjour is tried before Tailscale. What it is given on top may not come out of
    /// Tailscale's time.
    func testAMacAwayFromHomeIsStillReachedOverTailscale() async throws {
        let mac = YapPairedMac(
            macName: "Raj’s MacBook Pro", token: "token", bonjourServiceName: bonjour.name,
            lastHost: lan.name, manualHost: tailscale.name)
        let floor = YapProximity.connectFloor
        let away = tailscale.name
        let recorder = Recorder { endpoint, _ in
            guard endpoint.name == away else { throw YapPeerSyncError.unreachable("no route") }
            return YapHTTPResponse(status: 200, body: Data(#"{"mode":"idle"}"#.utf8))
        }
        _ = try await YapRemoteMacAPI(transport: recorder).fetchRemoteStatus(from: mac)
        XCTAssertEqual(recorder.calls.map(\.host), [bonjour.name, lan.name, tailscale.name])
        let first = try XCTUnwrap(recorder.calls.first)
        XCTAssertGreaterThanOrEqual(
            first.timeout - floor, YapRemoteMacTiming.statusTimeout - YapRemoteMacTiming.connectTimeout - 0.1,
            "with Bonjour timed out, the rest have what they always had")
    }

    // MARK: - Pairing with no network

    /// What a Mac that is on no network answers, as this and earlier builds of it write it.
    func testPairingWithoutAnAddressKeepsTheBonjourName() async throws {
        for host in [nil, #""""#, #""fe80::1c2a:3bff:fe4d:5e6f""#, #""fe80::1%awdl0""#, #""169.254.10.1""#] as [String?] {
            let body = #"{"token":"token","macName":"Raj’s MacBook Pro","port":48391"#
                + (host.map { #","host":\#($0)"# } ?? "") + "}"
            let recorder = Recorder { _, request in
                request.path == "/v1/pair" ? YapHTTPResponse(status: 200, body: Data(body.utf8)) : Self.ping
            }
            let client = YapPeerSyncClient(transport: recorder)
            let ping = try await client.ping(bonjour)
            XCTAssertTrue(ping.pairingActive)
            let response = try await client.pair(bonjour, pin: "123456", deviceName: "iPhone", deviceId: "iphone-1")

            var mac = YapPairedMac(macName: response.macName)
            mac.notePairing(via: bonjour, reportedHost: response.host, reportedPort: response.port)
            XCTAssertEqual(mac.bonjourServiceName, bonjour.name)
            XCTAssertEqual(mac.bonjourDomain, "local.")
            XCTAssertNil(mac.lastHost, host ?? "none")
            XCTAssertNil(mac.localEndpoint)
            XCTAssertEqual(mac.endpointCandidates(), [bonjour])

            var state = YapSyncState(deviceId: "iphone-1")
            state.upsertPairedMac(mac, makePrimary: true)
            XCTAssertTrue(state.isPaired)
            XCTAssertEqual(state.endpoint, bonjour, "without one, nothing syncs")
            XCTAssertNil(state.fallbackEndpoint)
            XCTAssertEqual(state.endpointCandidates(), [bonjour])

            // And after Yap was closed.
            let kept = try JSONDecoder().decode(YapSyncState.self, from: JSONEncoder().encode(state))
            XCTAssertEqual(kept.endpointCandidates(), [bonjour])
            XCTAssertEqual(kept.primaryMac?.endpointCandidates(), [bonjour])
        }
    }

    func testAnAddressThatLastsIsStillKept() {
        for host in ["192.168.1.20", "100.101.102.103", "fd7a:115c:a1e0::1", "feb-mac.local"] {
            var mac = YapPairedMac(macName: "Mac")
            mac.notePairing(via: bonjour, reportedHost: host, reportedPort: nil)
            XCTAssertEqual(mac.lastHost, host)
        }
    }

    /// Paired at home, last reached over Tailscale, now on a plane: the name is still tried.
    func testTheBonjourNameStaysAmongTheAddresses() {
        var mac = YapPairedMac(macName: "Raj’s MacBook Pro")
        mac.notePairing(via: bonjour, reportedHost: lan.name, reportedPort: nil)
        mac.manualHost = tailscale.name
        mac.lastWorkingEndpoint = tailscale
        XCTAssertEqual(mac.endpointCandidates(), [tailscale, bonjour, lan])

        var state = YapSyncState(deviceId: "iphone-1")
        state.upsertPairedMac(mac, makePrimary: true)
        XCTAssertEqual(state.endpointCandidates(extra: tailscale), [tailscale, bonjour, lan])
    }

    /// Nothing here asks what the iPhone is connected to: peer-to-peer Wi-Fi works with none.
    func testNothingWaitsForAWiFiNetwork() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for path in [
            "YapCore/Sources/YapCore/YapPeerSync.swift", "Yap/Services/YapSyncManager.swift",
            "Yap/Services/YapMacComputeClient.swift", "Yap/Services/YapVisualMediaSync.swift"
        ] {
            let source = try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            for guardian in ["NWPathMonitor", "requiredInterfaceType", "prohibitedInterfaceTypes", "SCNetworkReachability"] {
                XCTAssertFalse(source.contains(guardian), "\(path): \(guardian)")
            }
        }
    }
}
