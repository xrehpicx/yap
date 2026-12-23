import Foundation
import XCTest

@testable import yap_helper

/// Receipts for what other devices changed, what is held for the user, and taking it back.
final class SyncProvenanceLedgerTests: XCTestCase {
    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_790_000_000) }

    private var tmp: URL!
    private var root: URL { tmp.appendingPathComponent("Meetings", isDirectory: true) }
    private let clock = Clock()
    private var ledger: SyncProvenanceLedger!
    private var targets: SyncLedgerTargets!
    private let phone = SyncPeer(id: "IPHONE-1", name: "Raj’s iPhone", kind: .iPhone)
    private let mac = SyncPeer(id: "mac-a", name: "Ana’s Mac", kind: .mac)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-sync-ledger-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let clock = clock
        ledger = SyncProvenanceLedger(directory: tmp.appendingPathComponent("sync-ledger"), now: { clock.now })
        targets = .files(
            config: tmp.appendingPathComponent("config.json"), learned: tmp.appendingPathComponent("learned.json"),
            meetingsRoot: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func axis(_ i: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 16)
        v[i] = 1
        return v
    }

    private func card(_ name: String, _ i: Int) -> VoiceprintSyncCard {
        VoiceprintSyncCard(id: "card-\(name)", name: name, role: nil, colorHex: nil, centroid: axis(i),
                           modelVersion: SpeakerVoiceprintStore.currentModelVersion, updatedAt: "")
    }

    private var people: [SpeakerVoiceprintStore.Entry] { SpeakerVoiceprintStore.load(root: root) }

    /// Applies a change to the config the way a sync does, and keeps the receipt.
    private func syncConfig(from peer: SyncPeer, _ change: (inout Config) -> Void) throws -> SyncReceipt {
        let before = targets.readConfig()
        var after = before
        change(&after)
        targets.writeConfig(after)
        return try XCTUnwrap(try ledger.record(
            peer: peer, items: SyncLedgerDiff.config(from: before, to: after), protocolVersion: "1", deviceId: "me", deviceName: "Mac"))
    }

    @discardableResult
    private func run(_ arguments: String...) throws -> [String: Any] {
        let output = try SyncCLI.execute(arguments, ledger: ledger, targets: targets)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.json.utf8)) as? [String: Any])
    }

    func testAnOwnDevicesChangesApplyAndRevertToExactlyWhatWasThere() throws {
        var config = Config()
        config.vocabulary = ["Alpha", "Beta", "Gamma"]
        config.replacements = ["teh": "the"]
        config.snippets = ["sig": "Raj"]
        targets.writeConfig(config)
        let before = targets.readConfig()

        let receipt = try syncConfig(from: phone) {
            $0.vocabulary = ["Alpha", "Gamma", "Delta"]
            $0.replacements = ["teh": "THE", "btw": "by the way"]
            $0.snippets = [:]
        }
        XCTAssertEqual(receipt.trust, .ownDevice)
        XCTAssertEqual(receipt.status, .added)
        XCTAssertEqual(receipt.items.count, 5)
        XCTAssertEqual(try ledger.show(receipt.syncId), receipt, "read back as it was written")

        try run("revert", receipt.syncId, "--json")
        XCTAssertEqual(targets.readConfig(), before, "order of the words included")
        XCTAssertEqual(try ledger.show(receipt.syncId).status, .reverted)
        XCTAssertThrowsError(try run("revert", receipt.syncId))

        // And back again.
        try run("keep", receipt.syncId, "--items", "all")
        XCTAssertEqual(Set(targets.readConfig().vocabulary), ["Alpha", "Gamma", "Delta"])
        XCTAssertEqual(try ledger.show(receipt.syncId).operationIds.count, 2)
    }

    func testRevertLeavesAloneWhatTheUserChangedSince() throws {
        let receipt = try syncConfig(from: phone) { $0.replacements = ["btw": "by the way", "imo": "in my opinion"] }
        var config = targets.readConfig()
        config.replacements["btw"] = "mine"
        targets.writeConfig(config)
        let outcome = try ledger.revert(receipt.syncId, items: nil, targets: targets)
        XCTAssertEqual(outcome.applied.count, 1)
        XCTAssertEqual(outcome.skipped.count, 1)
        XCTAssertEqual(targets.readConfig().replacements, ["btw": "mine"])
    }

    func testAppliedChangesCanBeTakenBackForThirtyDays() throws {
        let receipt = try syncConfig(from: phone) { $0.vocabulary = ["Yap"] }
        clock.now += 31 * 24 * 3600
        XCTAssertThrowsError(try run("revert", receipt.syncId)) { XCTAssertTrue($0.localizedDescription.contains("30 days")) }
        XCTAssertEqual(targets.readConfig().vocabulary, ["Yap"])
        // The next receipt clears the words of the old one away. That it happened stays on record.
        _ = try syncConfig(from: phone) { $0.vocabulary = ["Yap", "Lyla"] }
        let old = try ledger.show(receipt.syncId)
        XCTAssertNil(old.items[0].key)
        XCTAssertNotEqual(old.items[0].sourceHash, "none")
        let lines = try String(contentsOf: ledger.directory.appendingPathComponent(SyncProvenanceLedger.fileName), encoding: .utf8)
        XCTAssertFalse(lines.contains("Yap\""), "the ledger itself never holds the words")
    }

    func testAnotherPersonsMacChangesNothingUntilItIsKept() throws {
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: axis(0), root: root)
        let before = people
        let result = VoiceprintSyncEngine.receive([card("Priya", 1), card("Sam", 0)], from: mac, accepted: false, root: root, ledger: ledger)
        XCTAssertEqual(result.held, ["Priya"])
        XCTAssertEqual(people, before)
        let receipt = try XCTUnwrap(try ledger.history().first)
        XCTAssertEqual(receipt.trust, .otherPeer)
        XCTAssertEqual(receipt.items.map(\.status), [.needsReview])

        // The same offer is not made twice.
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        XCTAssertEqual(try ledger.history().count, 1)

        let item = receipt.items[0].id
        XCTAssertEqual(try ledger.keep(receipt.syncId, items: [item], targets: targets).applied, [item])
        XCTAssertEqual(people.first { $0.name == "Priya" }?.samples.first?.syncedFrom, "Ana’s Mac")
        try ledger.revert(receipt.syncId, items: [item], reason: "wrong person", targets: targets)
        XCTAssertEqual(people, before, "exactly who was there before")
    }

    func testWhatTheUserPickedInTheSheetIsAppliedWithAReceipt() throws {
        let result = VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: true, root: root, ledger: ledger)
        XCTAssertEqual(result.added, ["Priya"])
        XCTAssertNil(result.held)
        XCTAssertEqual(try ledger.history().first?.status, .added)
        XCTAssertEqual(people.map(\.name), ["Priya"])
    }

    func testAnAgentsViewOfAPersonIsOnlyNoted() throws {
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        let receipt = try XCTUnwrap(try ledger.history().first)
        let reply = try run("accept", receipt.syncId, "--item", receipt.items[0].id, "--by", "codex", "--reason", "met her")
        XCTAssertEqual((reply["awaitingUser"] as? [String])?.count, 1)
        XCTAssertEqual((reply["applied"] as? [String])?.count, 0)
        XCTAssertTrue(people.isEmpty)
        let noted = try ledger.show(receipt.syncId).items[0]
        XCTAssertEqual(noted.status, .needsReview)
        XCTAssertEqual(noted.recommendation?.keep, true)
        XCTAssertEqual(noted.recommendation?.agent, "codex")
        XCTAssertEqual(noted.recommendation?.reason, "met her")
        // The user agrees.
        try run("keep", receipt.syncId, "--items", receipt.items[0].id)
        XCTAssertEqual(people.map(\.name), ["Priya"])
        XCTAssertNil(try ledger.show(receipt.syncId).items[0].recommendation)
    }

    func testHeldWordsAndTheHashTheyWereLookedAtWith() throws {
        let item = SyncLedgerDiff.config(from: Config(), to: { var c = Config(); c.vocabulary = ["Kubernetes"]; return c }())
        let receipt = try XCTUnwrap(try ledger.record(peer: mac, items: item, protocolVersion: "2", deviceId: "me", deviceName: "Mac"))
        XCTAssertEqual(receipt.status, .needsReview)
        XCTAssertEqual(targets.readConfig().vocabulary, [])

        let ledgerFile = ledger.directory.appendingPathComponent(SyncProvenanceLedger.fileName)
        let lines = try Data(contentsOf: ledgerFile)
        let shown = try run("review", receipt.syncId, "--json")
        XCTAssertEqual(try Data(contentsOf: ledgerFile), lines, "looking changes nothing")
        let hash = try XCTUnwrap((shown["items"] as? [[String: Any]])?.first?["currentHash"] as? String)
        XCTAssertThrowsError(try run("keep", receipt.syncId, "--items", "all", "--base-hash", "stale", "--by", "codex"))
        XCTAssertEqual(targets.readConfig().vocabulary, [])
        try run("keep", receipt.syncId, "--items", receipt.items[0].id, "--base-hash", hash, "--by", "codex")
        XCTAssertEqual(targets.readConfig().vocabulary, ["Kubernetes"], "a word is not a voice: an agent may keep it")
        XCTAssertTrue(try Data(contentsOf: ledgerFile).starts(with: lines), "only ever added to")
        XCTAssertThrowsError(try run("keep", receipt.syncId))
        XCTAssertThrowsError(try run("show", "sync-nope"))
    }

    func testTheUsersOwnVoiceIsNeverChangedByASync() throws {
        SpeakerVoiceprintStore.upsertSelfSample(name: "Raj", embedding: axis(3), label: "Voice ID", root: root)
        let before = people
        VoiceprintSyncEngine.receive([card("Raj", 5)], from: mac, accepted: false, root: root, ledger: ledger)
        for receipt in try ledger.history() { _ = try? ledger.keep(receipt.syncId, items: nil, targets: targets) }
        XCTAssertEqual(people, before)
    }

    func testAPhoneSyncLeavesAReceiptThatUndoesIt() async throws {
        final class App: @unchecked Sendable { var config = Config(); var learned = LearnedStore() }
        let app = App()
        app.config.vocabulary = ["Alpha"]
        let clock = clock
        let host = PhoneSyncEngine.Host(
            readConfig: { app.config }, applyConfig: { app.config = $0 }, historyURL: tmp.appendingPathComponent("history.jsonl"),
            macName: { "Mac" }, macId: { "mac-id" }, fallbackHost: { nil }, now: { clock.now },
            readLearned: { app.learned }, applyLearned: { app.learned = $0 })
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("devices.json")),
            stateURL: tmp.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("iphone.log")))
        let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.2", port: 1)
        func post(_ path: String, _ body: [String: Any], token: String? = nil) async throws -> [String: Any] {
            var headers: [String: String] = [:]
            if let token { headers["authorization"] = "Bearer \(token)" }
            let response = await engine.respond(to: PhoneSyncHTTPRequest(
                method: "POST", path: path, headers: headers, body: try JSONSerialization.data(withJSONObject: body)), connection: connection)
            XCTAssertEqual(response.status, 200)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }
        let paired = try await post("/v1/pair", [
            "pin": engine.pairing.begin().pin, "deviceName": "Raj’s iPhone", "deviceId": "IPHONE-1"])
        let token = try XCTUnwrap(paired["token"] as? String)
        let stamp = clock.now.timeIntervalSince1970
        let payload: [String: Any] = [
            "deviceId": "IPHONE-1", "deviceName": "Raj’s iPhone", "since": 0,
            "vocabulary": [["id": "v1", "spoken": "Yap", "replacement": "Yap", "updatedAt": stamp, "deleted": false]],
            "snippets": [["id": "s1", "trigger": "sig", "expansion": "Raj", "updatedAt": stamp, "deleted": false]],
            "learnedCorrections": [["id": "c1", "heard": "Ania", "intended": "Anya", "count": 3, "updatedAt": stamp, "deleted": false]],
            "dictations": [["id": "d1", "text": "hello there", "rawText": "hello there", "createdAt": stamp, "source": "app", "wordCount": 2]],
        ]
        let learnedBefore = app.learned
        _ = try await post("/v1/sync", payload, token: token)
        XCTAssertEqual(app.config.vocabulary, ["Alpha", "Yap"])
        XCTAssertEqual(app.learned.entries.count, 1)

        let receipt = try XCTUnwrap(try engine.ledger.history().first)
        XCTAssertEqual(receipt.peer, phone)
        XCTAssertEqual(receipt.trust, .ownDevice)
        XCTAssertEqual(receipt.deviceId, "mac-id")
        XCTAssertEqual(Set(receipt.receivedItemIds), ["v1", "s1", "c1", "d1"])
        XCTAssertEqual(receipt.status, .added)
        XCTAssertEqual(engine.ledger.directory.deletingLastPathComponent().path, tmp.path, "beside the sync state")

        // Nothing new, no receipt.
        _ = try await post("/v1/sync", payload, token: token)
        XCTAssertEqual(try engine.ledger.history().count, 1)

        let here = SyncLedgerTargets(
            readConfig: { app.config }, writeConfig: { app.config = $0 }, readLearned: { app.learned },
            writeLearned: { app.learned = $0 }, meetingsRoot: root)
        try engine.ledger.revert(receipt.syncId, items: nil, targets: here)
        XCTAssertEqual(app.config.vocabulary, ["Alpha"])
        XCTAssertEqual(app.config.snippets, [:])
        XCTAssertEqual(app.learned, learnedBefore)
        // The iPhone sends the same again, and does not bring it back.
        _ = try await post("/v1/sync", payload, token: token)
        XCTAssertEqual(app.config.vocabulary, ["Alpha"])
    }
}
