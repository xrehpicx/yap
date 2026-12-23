import XCTest
@testable import YapCore

/// The Mac reports its Tailscale address in `POST /v1/pair` and `POST /v1/sync`. Yap uses it
/// to fill in the "Away From This Wi-Fi" host, without ever replacing one that was typed.
final class YapTailscaleAutoFillTests: XCTestCase {
    /// Answers `/v1/pair` and `/v1/sync` the way the Mac does, with whatever Tailscale
    /// address it currently has.
    private final class MacTransport: YapSyncTransport, @unchecked Sendable {
        var tailscaleHost: String?

        init(tailscaleHost: String?) {
            self.tailscaleHost = tailscaleHost
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            var json: [String: Any]
            switch (request.method, request.path) {
            case ("POST", "/v1/pair"):
                json = ["token": "tok-1", "macName": "Mac Studio", "host": "192.168.1.20", "port": 48391]
            case ("POST", "/v1/sync"):
                json = ["dictations": [], "serverTime": 42.5, "macName": "Mac Studio"]
            default:
                return YapHTTPResponse(status: 404)
            }
            if let tailscaleHost {
                json["tailscaleHost"] = tailscaleHost
            }
            return YapHTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: json))
        }
    }

    private let bonjour = YapSyncEndpoint(bonjourName: "Mac Studio")
    private let payload = YapSyncPayload(deviceId: "dev-1", deviceName: "iPhone", since: 0)

    private func pair(_ transport: MacTransport) async throws -> YapSyncPairResponse {
        try await YapPeerSyncClient(transport: transport)
            .pair(YapSyncEndpoint(host: "192.168.1.20"), pin: "123456", deviceName: "iPhone", deviceId: "dev-1")
    }

    private func sync(_ transport: MacTransport) async throws -> YapSyncResponse {
        try await YapPeerSyncClient(transport: transport).sync(bonjour, token: "tok-1", payload: payload)
    }

    // MARK: - Decoding

    func testPairAndSyncResponsesDecodeTailscaleHost() throws {
        let pair = try JSONDecoder().decode(
            YapSyncPairResponse.self,
            from: Data(#"{"token":"tok-1","macName":"Mac Studio","host":"192.168.1.20","port":48391,"tailscaleHost":"100.64.0.7"}"#.utf8)
        )
        XCTAssertEqual(pair.tailscaleHost, "100.64.0.7")
        XCTAssertEqual(pair.host, "192.168.1.20")

        let sync = try JSONDecoder().decode(
            YapSyncResponse.self,
            from: Data(#"{"dictations":[],"serverTime":42.5,"macName":"Mac Studio","tailscaleHost":"100.64.0.7"}"#.utf8)
        )
        XCTAssertEqual(sync.tailscaleHost, "100.64.0.7")
        XCTAssertEqual(sync.serverTime, 42.5)

        // A Mac from before this field, or one that is not on Tailscale, sends nothing.
        let olderPair = try JSONDecoder().decode(
            YapSyncPairResponse.self,
            from: Data(#"{"token":"tok-1","macName":"Mac Studio"}"#.utf8)
        )
        XCTAssertNil(olderPair.tailscaleHost)
        let olderSync = try JSONDecoder().decode(
            YapSyncResponse.self,
            from: Data(#"{"serverTime":42.5,"macName":"Mac Studio"}"#.utf8)
        )
        XCTAssertNil(olderSync.tailscaleHost)

        // The field survives a round trip, and stays out of the JSON when absent.
        XCTAssertEqual(try JSONDecoder().decode(YapSyncResponse.self, from: JSONEncoder().encode(sync)), sync)
        let encodedOlder = String(decoding: try JSONEncoder().encode(olderSync), as: UTF8.self)
        XCTAssertFalse(encodedOlder.contains("tailscaleHost"))
    }

    // MARK: - Auto-Fill

    func testPairingFillsInAnEmptyExtraHost() async throws {
        var settings = YapSettings()
        var state = YapSyncState()
        XCTAssertEqual(settings.macCompanionHost, "")

        let response = try await pair(MacTransport(tailscaleHost: "100.64.0.7"))
        XCTAssertEqual(response.tailscaleHost, "100.64.0.7")
        let changed = YapTailscaleAutoFill.apply(
            reported: response.tailscaleHost,
            port: response.port ?? state.knownPort,
            settings: &settings,
            state: &state
        )

        XCTAssertTrue(changed)
        XCTAssertEqual(settings.macCompanionHost, "100.64.0.7")
        XCTAssertEqual(settings.macCompanionPort, 48391)
        XCTAssertEqual(state.autoFilledTailscaleHost, "100.64.0.7")
    }

    func testSyncFillsInAnEmptyExtraHostAndFollowsTheMacToANewAddress() async throws {
        var settings = YapSettings()
        var state = YapSyncState(endpoint: bonjour, isPaired: true)
        let mac = MacTransport(tailscaleHost: nil)

        // Not on Tailscale yet: nothing to fill in.
        var response = try await sync(mac)
        XCTAssertNil(response.tailscaleHost)
        XCTAssertFalse(YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "")
        XCTAssertNil(state.autoFilledTailscaleHost)

        // Tailscale comes up on the Mac; the next sync fills the field in.
        mac.tailscaleHost = "100.64.0.7"
        response = try await sync(mac)
        XCTAssertTrue(YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "100.64.0.7")
        XCTAssertEqual(state.autoFilledTailscaleHost, "100.64.0.7")

        // The same answer again changes nothing, so Settings is not rewritten on every sync.
        response = try await sync(mac)
        XCTAssertFalse(YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "100.64.0.7")

        // The Mac's address changes. The saved host is still the one Yap filled in, so it follows.
        mac.tailscaleHost = "100.99.1.2"
        response = try await sync(mac)
        XCTAssertTrue(YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "100.99.1.2")
        XCTAssertEqual(state.autoFilledTailscaleHost, "100.99.1.2")
    }

    func testATypedHostIsNeverOverwrittenOnPairOrSync() async throws {
        var settings = YapSettings(macCompanionHost: "mac-studio.tailnet.ts.net", macCompanionPort: 5000)
        var state = YapSyncState()
        let mac = MacTransport(tailscaleHost: "100.64.0.7")

        let paired = try await pair(mac)
        XCTAssertFalse(YapTailscaleAutoFill.apply(reported: paired.tailscaleHost, port: paired.port ?? state.knownPort, settings: &settings, state: &state))
        let synced = try await sync(mac)
        XCTAssertFalse(YapTailscaleAutoFill.apply(reported: synced.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))

        XCTAssertEqual(settings.macCompanionHost, "mac-studio.tailnet.ts.net")
        XCTAssertEqual(settings.macCompanionPort, 5000)
        XCTAssertNil(state.autoFilledTailscaleHost, "nothing was filled in, so nothing is remembered as filled in")
    }

    func testReplacingAnAutoFilledHostByHandMakesItTheUsers() async throws {
        var settings = YapSettings()
        var state = YapSyncState(endpoint: bonjour, isPaired: true)
        let mac = MacTransport(tailscaleHost: "100.64.0.7")

        var response = try await sync(mac)
        XCTAssertTrue(YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))

        // The user types their own name over what Yap filled in.
        settings.macCompanionHost = "studio.example.com"
        mac.tailscaleHost = "100.99.1.2"
        response = try await sync(mac)
        XCTAssertFalse(YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "studio.example.com")

        // Clearing the field hands it back to Yap.
        settings.macCompanionHost = ""
        response = try await sync(mac)
        XCTAssertTrue(YapTailscaleAutoFill.apply(reported: response.tailscaleHost, port: state.knownPort, settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "100.99.1.2")
    }

    func testBlankReportsAreIgnoredAndThePortFollowsTheMac() {
        var settings = YapSettings()
        var state = YapSyncState()

        for blank in [nil, "", "   "] as [String?] {
            XCTAssertFalse(YapTailscaleAutoFill.apply(reported: blank, settings: &settings, state: &state))
        }
        XCTAssertEqual(settings.macCompanionHost, "")
        XCTAssertNil(state.autoFilledTailscaleHost)

        // A Mac serving on another port is reached on that port over Tailscale too.
        state.fallbackEndpoint = YapSyncEndpoint(host: "192.168.1.20", port: 5000)
        XCTAssertEqual(state.knownPort, 5000)
        XCTAssertTrue(YapTailscaleAutoFill.apply(reported: " 100.64.0.7 ", port: state.knownPort, settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "100.64.0.7")
        XCTAssertEqual(settings.macCompanionPort, 5000)

        // A Bonjour pairing carries no port of its own.
        XCTAssertEqual(YapSyncState(endpoint: bonjour).knownPort, YapPeerSyncConstants.defaultPort)

        // Unpairing keeps the note of what was filled in, so the next Mac can replace it.
        state.resetPairing()
        XCTAssertEqual(state.autoFilledTailscaleHost, "100.64.0.7")
        XCTAssertTrue(YapTailscaleAutoFill.apply(reported: "100.70.0.9", settings: &settings, state: &state))
        XCTAssertEqual(settings.macCompanionHost, "100.70.0.9")
        XCTAssertEqual(settings.macCompanionPort, YapPeerSyncConstants.defaultPort)
    }

    func testAutoFilledHostSurvivesSavingTheSyncState() throws {
        let state = YapSyncState(deviceId: "dev-1", autoFilledTailscaleHost: "100.64.0.7")
        let reloaded = try JSONDecoder().decode(YapSyncState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(reloaded, state)

        // Sync state saved by an earlier build has no such field.
        let older = try JSONDecoder().decode(
            YapSyncState.self,
            from: Data(#"{"deviceId":"dev-1","isPaired":true,"lastServerTime":0,"deletedDictationIds":[]}"#.utf8)
        )
        XCTAssertNil(older.autoFilledTailscaleHost)
        XCTAssertTrue(older.isPaired)
    }
}
