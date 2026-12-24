import XCTest

@testable import yap_helper

/// Who may sync with this Mac, and a paired iPhone asking it to update itself.
final class PhoneSyncUpdatesTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    @MainActor private final class FakeUpdater {
        var asked = 0
        var phase = YapMacUpdatePhase.idle
    }

    private var tmp: URL!
    private let clock = Clock()
    private let old = [String: String]()
    private let new = YapSyncPeerInfo.current(role: .iPhone, appVersion: "0.1.87 (20)").headers

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-updates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func engine(
        gate: YapSyncVersionGate = .strict, updates: PhoneSyncUpdateHost? = nil
    ) -> PhoneSyncEngine {
        let clock = clock
        let host = PhoneSyncEngine.Host(
            readConfig: { Config() }, applyConfig: { _ in }, historyURL: tmp.appendingPathComponent("history.jsonl"),
            macName: { "Mac Studio" }, macId: { "mac" }, now: { clock.now }, versionGate: gate, appVersion: "0.1.90",
            updates: updates)
        return PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("devices.json")),
            stateURL: tmp.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("iphone.log")))
    }

    private func ask(
        _ engine: PhoneSyncEngine, _ method: String, _ path: String, token: String?, says: [String: String] = [:],
        body: String = ""
    ) async -> PhoneSyncHTTPResponse {
        var headers = Dictionary(uniqueKeysWithValues: says.map { ($0.key.lowercased(), $0.value) })
        headers["authorization"] = token.map { "Bearer \($0)" }
        return await engine.respond(
            to: PhoneSyncHTTPRequest(method: method, path: path, headers: headers, body: Data(body.utf8)),
            connection: PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391))
    }

    private let word = #"{"vocabulary":[{"id":"v1","spoken":"","replacement":"Supabase","updatedAt":1}]}"#

    // MARK: The gate

    func testAnOlderIPhoneSyncsNothingAndIsToldWhy() async throws {
        let engine = engine()
        let token = try engine.devices.pair(deviceId: "A", deviceName: "iPhone")
        for (method, path) in [
            ("POST", "/v1/sync"), ("GET", "/v1/vibes"), ("POST", "/v1/media"),
            ("GET", "/v1/artwork/" + String(repeating: "a", count: 32)),
        ] {
            let answer = await ask(engine, method, path, token: token, says: old, body: word)
            XCTAssertEqual(answer.status, 426, path)
            let refusal = try XCTUnwrap(YapSyncUpdateRequired(body: answer.body), path)
            XCTAssertEqual(refusal.peer.appVersion, "0.1.90")
            // What Build 19 shows, as it is.
            XCTAssertEqual(refusal.error, "Update Yap on this phone to sync with your Mac.")
        }
        XCTAssertNil(engine.devices.devices.first?.lastSyncedAt, "nothing was taken in")
        XCTAssertEqual(engine.versions.problems["A"], .peerTooOld(
            peerRole: .iPhone, peerVersion: nil, requiredVersion: "Build 20", canTriggerRemoteUpdate: false))

        // Updated: it syncs, and the note in Settings goes.
        let synced = await ask(engine, "POST", "/v1/sync", token: token, says: new, body: word)
        XCTAssertEqual(synced.status, 200)
        XCTAssertEqual(try JSONDecoder().decode(YapSyncResponse.self, from: synced.body).peer?.syncCompatibilityVersion, 2)
        XCTAssertEqual(engine.versions.problems, [:])
    }

    func testAnOlderIPhoneStillPairsAndSeesTheUpdateAndCanTakeAPhotoBack() async throws {
        let engine = engine()
        let code = engine.pairing.begin()
        let ping = await ask(engine, "GET", "/v1/ping", token: nil)
        XCTAssertEqual(try JSONDecoder().decode(YapSyncPing.self, from: ping.body).peer?.appVersion, "0.1.90")
        let paired = await ask(
            engine, "POST", "/v1/pair", token: nil, body: #"{"pin":"\#(code.pin)","deviceName":"iPhone","deviceId":"A"}"#)
        XCTAssertEqual(paired.status, 200)
        let grant = try JSONDecoder().decode(YapSyncPairResponse.self, from: paired.body)
        XCTAssertEqual(grant.peer?.minPeerSyncVersion, 2)
        for (method, path) in [
            ("GET", "/v1/update/status"), ("DELETE", "/v1/media/" + UUID().uuidString.lowercased()),
            ("GET", "/v1/compute/capabilities"), ("POST", "/v1/paste"),
        ] {
            let answer = await ask(engine, method, path, token: grant.token, says: old)
            XCTAssertNotEqual(answer.status, 426, path)
            XCTAssertNotEqual(answer.status, 401, path)
        }
    }

    func testANewerIPhoneFindsThisMacTooOld() async throws {
        let engine = engine()
        let token = try engine.devices.pair(deviceId: "A", deviceName: "iPhone")
        let ahead = YapSyncPeerInfo(role: .iPhone, appVersion: "0.2 (31)", syncCompatibilityVersion: 3, minPeerSyncVersion: 3)
        let answer = await ask(engine, "POST", "/v1/sync", token: token, says: ahead.headers, body: word)
        XCTAssertEqual(answer.status, 426)
        guard case .selfTooOld(.mac, "0.1.90", _)? = engine.versions.problems["A"] else {
            return XCTFail("\(engine.versions.problems)")
        }
    }

    /// Nobody unpaired learns anything from the gate, or gets a note about themselves in Settings.
    func testAnyoneElseIsStillJustUnauthorized() async {
        let engine = engine()
        for path in ["/v1/sync", "/v1/update/status", "/v1/update/trigger"] {
            for token in [nil, String(repeating: "ab", count: 32)] {
                let method = path.hasSuffix("status") ? "GET" : "POST"
                let answer = await ask(engine, method, path, token: token, says: old)
                XCTAssertEqual(answer.status, 401, path)
            }
            XCTAssertEqual(
                engine.refusalBeforeBody(for: PhoneSyncHTTPRequest(method: "POST", path: path))?.status, 401, path)
        }
        XCTAssertEqual(engine.versions.problems, [:])
    }

    func testWithoutTheStrictGateSilenceIsNoReasonToRefuse() async throws {
        let engine = engine(gate: .lenient)
        let token = try engine.devices.pair(deviceId: "A", deviceName: "iPhone")
        let quiet = await ask(engine, "POST", "/v1/sync", token: token, says: old, body: word)
        XCTAssertEqual(quiet.status, 200)
        let says = YapSyncPeerInfo(role: .iPhone, syncCompatibilityVersion: 1).headers
        let honest = await ask(engine, "POST", "/v1/sync", token: token, says: says, body: word)
        XCTAssertEqual(honest.status, 426)
    }

    // MARK: Updating from the iPhone

    @MainActor
    func testAPairedIPhoneStartsAnUpdateOnceAndFollowsIt() async throws {
        let updater = FakeUpdater()
        let engine = engine(updates: PhoneSyncUpdateHost(
            report: { peer in
                YapMacUpdateReport(status: updater.phase, currentVersion: "0.1.90", message: "", peer: peer)
            },
            checkAndInstall: { updater.asked += 1; updater.phase = .checking }))
        let token = try engine.devices.pair(deviceId: "A", deviceName: "iPhone")
        // An iPhone too old to sync can still have the Mac updated.
        let first = await ask(engine, "POST", "/v1/update/trigger", token: token, says: old)
        XCTAssertEqual(first.status, 200)
        let report = try JSONDecoder().decode(YapMacUpdateReport.self, from: first.body)
        XCTAssertEqual(report.status, .checking)
        XCTAssertTrue(report.peer.updateCapable)

        clock.now += 14
        let again = await ask(engine, "POST", "/v1/update/trigger", token: token, says: new)
        XCTAssertEqual(again.status, 200, "told how the first is doing")
        XCTAssertEqual(updater.asked, 1)
        clock.now += 2
        _ = await ask(engine, "POST", "/v1/update/trigger", token: token, says: new)
        XCTAssertEqual(updater.asked, 2)
        // The clock was set back an hour: no longer wait for that.
        clock.now -= 3_600
        _ = await ask(engine, "POST", "/v1/update/trigger", token: token, says: new)
        XCTAssertEqual(updater.asked, 3)

        // Looking starts nothing, whichever way it is asked.
        clock.now += 60
        _ = await ask(engine, "GET", "/v1/update/status", token: token, says: new)
        let wrong = await ask(engine, "GET", "/v1/update/trigger", token: token, says: new)
        XCTAssertEqual(wrong.status, 405)
        XCTAssertEqual(updater.asked, 3)
        XCTAssertEqual(engine.contentsLimit(for: PhoneSyncHTTPRequest(method: "POST", path: "/v1/update/trigger")), 4096)
    }

    func testAMacWithoutAnUpdaterSaysSo() async throws {
        let engine = engine()
        let token = try engine.devices.pair(deviceId: "A", deviceName: "iPhone")
        let trigger = await ask(engine, "POST", "/v1/update/trigger", token: token, says: new)
        XCTAssertEqual(trigger.status, 501)
        let status = await ask(engine, "GET", "/v1/update/status", token: token, says: new)
        XCTAssertEqual(try JSONDecoder().decode(YapMacUpdateReport.self, from: status.body).peer.updateCapable, false)
    }

    // MARK: Settings

    func testSettingsNamesTheEndThatHasToBeUpdated() {
        func device(_ id: String, _ name: String) -> PhoneSyncDevice {
            PhoneSyncDevice(deviceId: id, deviceName: name, tokenHash: "", pairedAt: 0)
        }
        var snapshot = PhoneSyncSnapshot()
        snapshot.devices = [device("A", "Raj’s iPhone"), device("B", "iPhone Air"), device("C", "Pixel"), device("D", "Fine")]
        XCTAssertEqual(PhoneSyncVersionNotice.all(in: snapshot), [])
        snapshot.versionProblems = [
            "A": .peerTooOld(peerRole: .iPhone, peerVersion: nil, requiredVersion: "Build 20", canTriggerRemoteUpdate: false),
            "B": .selfTooOld(localRole: .mac, localVersion: "0.1.90", requiredVersion: "0.2"),
            "C": .peerTooOld(peerRole: .android, peerVersion: "0.1.81", requiredVersion: "Build 20", canTriggerRemoteUpdate: false),
            "gone": .selfTooOld(localRole: .mac, localVersion: nil, requiredVersion: nil),
        ]
        let notices = PhoneSyncVersionNotice.all(in: snapshot)
        XCTAssertEqual(notices.map(\.id), ["update-mac", "update-A", "update-C"])
        XCTAssertTrue(Set(notices.map(\.id)).isDisjoint(with: snapshot.devices.map(\.id)), "rows of one section")
        XCTAssertEqual(notices.map(\.updatesMac), [true, false, false])
        XCTAssertEqual(notices.map(\.offersTestFlight), [false, true, false])
        XCTAssertTrue(notices[1].detail.contains("Build 20"))
        XCTAssertFalse(notices[2].detail.contains("Build 20"))
    }

    // MARK: Both copies

    func testTheTwoCopiesOfTheGateAreTheSame() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let copies = try ["native/Sources/yap-helper", "ios/YapCore/Sources/YapCore"].map {
            try String(contentsOf: root.appendingPathComponent("\($0)/PureYap/YapSyncVersionGate.swift"), encoding: .utf8)
        }
        XCTAssertEqual(copies[0], copies[1], "change one, copy it over the other")
    }
}
