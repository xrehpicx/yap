import XCTest

@testable import YapCore

/// Which of a Mac and an iPhone is too old for the other, how that travels, and an update of the Mac
/// followed from here. `native/` compares the two copies of the gate.
final class YapSyncVersionGateTests: XCTestCase {
    private let phone = YapSyncPeerInfo.current(role: .iPhone, appVersion: "0.1.87 (20)")
    private let mac = YapSyncPeerInfo.current(role: .mac, appVersion: "0.1.90", updateCapable: true)
    private let gate = YapSyncVersionGate.strict

    // MARK: The gate

    func testTheCurrentTwoSync() {
        XCTAssertGreaterThanOrEqual(YapSyncVersionGate.currentSyncVersion, YapSyncVersionGate.minPeerSyncVersion)
        XCTAssertEqual(gate.evaluate(local: phone, peer: mac, peerRole: .mac), .compatible)
        XCTAssertEqual(gate.evaluate(local: mac, peer: phone, peerRole: .iPhone), .compatible)
    }

    func testAMacThatSaysNothingIsFromBeforeThis() {
        let expected = YapSyncCompatibility.peerTooOld(
            peerRole: .mac, peerVersion: nil, requiredVersion: "0.1.90", canTriggerRemoteUpdate: false)
        XCTAssertEqual(gate.evaluate(local: phone, peer: nil, peerRole: .mac), expected)
        XCTAssertEqual(gate.evaluate(local: phone, peer: YapSyncPeerInfo(role: .mac), peerRole: .mac), expected)
        XCTAssertEqual(YapSyncVersionGate.lenient.evaluate(local: phone, peer: nil, peerRole: .mac), .compatible)
        XCTAssertEqual(
            gate.evaluate(local: mac, peer: nil, peerRole: .iPhone),
            .peerTooOld(peerRole: .iPhone, peerVersion: nil, requiredVersion: "Build 20", canTriggerRemoteUpdate: false))
    }

    func testEachEndNamesTheSameOne() {
        // A release from the future that no longer syncs with this one.
        let newPhone = YapSyncPeerInfo(
            role: .iPhone, appVersion: "0.3 (40)", syncCompatibilityVersion: 3, minPeerSyncVersion: 3, minPeerAppVersion: "0.3.0")
        XCTAssertEqual(
            gate.evaluate(local: newPhone, peer: mac, peerRole: .mac),
            .peerTooOld(peerRole: .mac, peerVersion: "0.1.90", requiredVersion: "0.3.0", canTriggerRemoteUpdate: true))
        XCTAssertEqual(
            gate.evaluate(local: mac, peer: newPhone, peerRole: .iPhone),
            .selfTooOld(localRole: .mac, localVersion: "0.1.90", requiredVersion: "0.3.0"))
        // One that still takes the older one is fine for both.
        let kind = YapSyncPeerInfo(role: .iPhone, syncCompatibilityVersion: 3, minPeerSyncVersion: 2)
        XCTAssertEqual(gate.evaluate(local: mac, peer: kind, peerRole: .iPhone), .compatible)
        XCTAssertEqual(gate.evaluate(local: kind, peer: mac, peerRole: .mac), .compatible)
    }

    /// A Mac's 0.1.90 and an iPhone's 0.1.87 (20) are from the same day.
    func testAppVersionsAreNeverCompared() {
        var odd = mac
        for version in [nil, "", "0.0.1", "99", "dev"] as [String?] {
            odd.appVersion = version
            XCTAssertEqual(gate.evaluate(local: phone, peer: odd, peerRole: .mac), .compatible)
        }
    }

    // MARK: On the wire

    func testHeadersAndBonjourAndJSONSayTheSame() throws {
        let lowered = Dictionary(uniqueKeysWithValues: phone.headers.map { ($0.key.lowercased(), $0.value) })
        let heard = try XCTUnwrap(YapSyncPeerInfo(headers: lowered))
        XCTAssertEqual(heard.role, .iPhone)
        XCTAssertEqual(heard.appVersion, "0.1.87 (20)")
        XCTAssertEqual(gate.evaluate(local: mac, peer: heard, peerRole: .iPhone), .compatible)
        XCTAssertNil(YapSyncPeerInfo(headers: ["user-agent": "Yap-iOS/1"]))
        XCTAssertEqual(YapSyncPeerInfo(macBonjourFields: mac.bonjourFields), mac)
        XCTAssertEqual(YapSyncPeerInfo(macBonjourFields: ["v": "1"]), YapSyncPeerInfo(role: .mac))
        XCTAssertEqual(try JSONDecoder().decode(YapSyncPeerInfo.self, from: JSONEncoder().encode(mac)), mac)
    }

    /// A ping and a Bonjour record are anyone's to make up, and this is shown on screen.
    func testWhatItSaysIsKeptToAVersion() throws {
        let raw = #"{"role":"mac","appVersion":"0.1‮.90<script>\n\#(String(repeating: "9", count: 400))","syncCompatibilityVersion":-4,"minPeerSyncVersion":"x","updateCapable":"yes"}"#
        let heard = try JSONDecoder().decode(YapSyncPeerInfo.self, from: Data(raw.utf8))
        XCTAssertEqual(heard.appVersion?.count, 32)
        XCTAssertEqual(heard.appVersion?.hasPrefix("0.1.90script9"), true)
        XCTAssertNil(heard.syncCompatibilityVersion)
        XCTAssertNil(heard.minPeerSyncVersion)
        XCTAssertFalse(heard.updateCapable)
    }

    func testAnOlderMacsAnswersStillRead() throws {
        let ping = try JSONDecoder().decode(YapSyncPing.self, from: Data(#"{"app":"yap","version":"1","macName":"Mac","pairingActive":false}"#.utf8))
        XCTAssertNil(ping.peer)
        let odd = try JSONDecoder().decode(YapSyncResponse.self, from: Data(#"{"serverTime":1,"macName":"Mac","peer":7}"#.utf8))
        XCTAssertEqual(odd.serverTime, 1)
    }

    // MARK: 426

    func testOnlyA426AboutVersionsIsAboutVersions() throws {
        let body = try JSONEncoder().encode(YapSyncUpdateRequired(error: "Update Yap on this phone", peer: mac))
        XCTAssertThrowsError(try YapPeerSyncClient.check(YapHTTPResponse(status: 426, body: body))) {
            XCTAssertEqual($0 as? YapPeerSyncError, .updateRequired(self.mac))
        }
        let other = Data(#"{"error":"Update Yap on your iPhone to sync with a Mac nearby."}"#.utf8)
        XCTAssertThrowsError(try YapPeerSyncClient.check(YapHTTPResponse(status: 426, body: other))) {
            XCTAssertEqual(($0 as? YapPeerSyncError)?.diagnosticCode, "http_426")
        }
        // A photo waits for the update. It is not one the Mac will never take.
        let upload = YapVisualMediaClient.outcome(for: YapHTTPResponse(status: 426, body: body), sentID: "a")
        XCTAssertEqual(upload, .unsupported)
        XCTAssertTrue(upload.shouldRetry)
    }

    // MARK: Every request says it

    private final class Recorder: YapSyncTransport, @unchecked Sendable {
        var sent: [YapHTTPRequest] = []
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            sent.append(request)
            return YapHTTPResponse(status: 404)
        }
    }

    private struct NoPins: YapE2EEPinStoring {
        func hasPin(_ id: UUID) throws -> Bool { false }
        func savePin(_ id: UUID) throws {}
    }

    func testAPairedRequestCarriesTheVersionAndAPingDoesNot() async throws {
        let wire = Recorder()
        let client = YapPeerSyncClient(transport: YapPhoneSyncE2EETransport(base: wire, pins: NoPins(), identity: phone))
        let address = YapSyncEndpoint(host: "192.168.1.20")
        _ = try? await client.ping(address)
        let report = try await client.macUpdateStatus(address, token: "t")
        XCTAssertNil(report, "404: a Mac from before this")
        XCTAssertEqual(wire.sent.map(\.path), ["/v1/ping", "/v1/update/status"])
        XCTAssertTrue(wire.sent[0].headers.isEmpty)
        XCTAssertEqual(wire.sent[1].headers["X-Yap-Sync-Version"], "2")
        XCTAssertEqual(wire.sent[1].headers["Authorization"], "Bearer t")
    }

    // MARK: Following an update

    private func report(
        _ status: YapMacUpdatePhase, _ version: String = "0.1.90", _ available: String? = nil, _ progress: Double? = nil
    ) -> YapMacUpdateReport {
        YapMacUpdateReport(
            status: status, currentVersion: version, availableVersion: available, progress: progress, message: "said", peer: mac)
    }

    func testAnUpdateIsFollowedThroughTheRestart() {
        var tracker = YapRemoteMacUpdateTracker()
        tracker.note(report(.checking))
        XCTAssertEqual(tracker.state.label, "Checking…")
        tracker.note(report(.downloading, "0.1.90", "0.1.91", 0.42))
        XCTAssertEqual(tracker.state.label, "Downloading 0.1.91… 42%")
        tracker.note(report(.readyToInstall, "0.1.90", "0.1.91"))
        for _ in 0..<5 { tracker.noteSilence() }
        XCTAssertEqual(tracker.state.label, "Restarting Mac to finish update…")
        XCTAssertFalse(tracker.isFinished)
        tracker.note(report(.idle, "0.1.91"))
        XCTAssertEqual(tracker.state, .updated(version: "0.1.91"))
        XCTAssertTrue(tracker.isFinished)
        tracker.noteSilence()
        XCTAssertEqual(tracker.state, .updated(version: "0.1.91"))
    }

    func testEveryOtherWayItCanEnd() {
        var same = YapRemoteMacUpdateTracker()
        same.note(report(.upToDate))
        XCTAssertEqual(same.state, .upToDate(version: "0.1.90"))

        var failed = YapRemoteMacUpdateTracker()
        failed.note(report(.failed))
        XCTAssertEqual(failed.state, .failed("said"))

        var away = YapRemoteMacUpdateTracker()
        away.noteSilence()
        XCTAssertTrue(away.isFinished, "nothing was started")

        var old = YapRemoteMacUpdateTracker()
        old.noteUnsupported()
        XCTAssertEqual(old.state.label, YapPeerUpdateRequirement.macInstruction)

        var rolledBack = YapRemoteMacUpdateTracker()
        rolledBack.note(report(.downloading, "0.1.90", "0.1.91", 1))
        rolledBack.noteSilence()
        rolledBack.note(report(.idle))
        guard case .failed = rolledBack.state else { return XCTFail("\(rolledBack.state)") }

        var lost = YapRemoteMacUpdateTracker()
        lost.note(report(.readyToInstall))
        for _ in 0..<1_000 { lost.noteSilence() }
        guard case .failed = lost.state else { return XCTFail("\(lost.state)") }

        var stuck = YapRemoteMacUpdateTracker()
        for _ in 0..<1_000 { stuck.note(report(.readyToInstall)) }
        XCTAssertTrue(stuck.isFinished)
        XCTAssertFalse(stuck.state.isWorking, "the button can be used again")
    }

    // MARK: Words

    func testTheBannerNamesTheEndAndTheVersions() throws {
        let old = try XCTUnwrap(YapPeerUpdateRequirement(gate.evaluate(local: phone, peer: nil, peerRole: .mac)))
        XCTAssertEqual(old.title, "Mac Needs Update")
        XCTAssertFalse(old.canTriggerRemoteUpdate)
        XCTAssertTrue(old.detail(macName: "Mac Studio").contains("before 0.1.90"))
        let behind = YapPeerUpdateRequirement(side: .iPhone, currentVersion: "0.1.87 (20)", requiredVersion: "Build 31")
        XCTAssertEqual(behind.title, "Update Yap on iPhone")
        XCTAssertTrue(behind.detail(macName: "Mac Studio").contains("0.1.87 (20)"))
        XCTAssertTrue(behind.detail(macName: "Mac Studio").contains("Build 31"))
        XCTAssertNil(YapPeerUpdateRequirement(.compatible))
    }
}
