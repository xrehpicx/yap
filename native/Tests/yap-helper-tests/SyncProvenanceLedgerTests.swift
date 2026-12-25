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
        try targets.writeConfig(after)
        return try XCTUnwrap(try ledger.record(
            peer: peer, items: SyncLedgerDiff.config(from: before, to: after), protocolVersion: "1", deviceId: "me", deviceName: "Mac"))
    }

    @discardableResult
    private func run(_ arguments: String...) throws -> [String: Any] {
        let output = try SyncCLI.execute(
            arguments, ledger: ledger, targets: targets, caller: CLICaller(environment: [:], isInteractiveTTY: { true }))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.json.utf8)) as? [String: Any])
    }

    func testAnOwnDevicesChangesApplyAndRevertToExactlyWhatWasThere() throws {
        var config = Config()
        config.vocabulary = ["Alpha", "Beta", "Gamma"]
        config.replacements = ["teh": "the"]
        config.snippets = ["sig": "Raj"]
        try targets.writeConfig(config)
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
        try targets.writeConfig(config)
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
        // The old one is gone, and not only its words.
        let next = try syncConfig(from: phone) { $0.vocabulary = ["Yap", "Makima"] }
        XCTAssertEqual(try ledger.history().map(\.syncId), [next.syncId])
        XCTAssertThrowsError(try ledger.show(receipt.syncId))
        let lines = try String(contentsOf: ledger.directory.appendingPathComponent(SyncProvenanceLedger.fileName), encoding: .utf8)
        XCTAssertFalse(lines.contains(receipt.syncId))
        XCTAssertFalse(lines.contains("Yap\""), "the ledger itself never holds the words")
    }

    /// Everything the ledger keeps, by file name.
    private func onDisk() throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: ledger.directory.path).map {
            ($0, (try? String(contentsOf: ledger.directory.appendingPathComponent($0), encoding: .utf8)) ?? "")
        })
    }

    func testAfterThirtyDaysNothingIsLeftOnDiskAppliedRevertedOrHeld() throws {
        let applied = try syncConfig(from: phone) { $0.vocabulary = ["Yap"] }
        let reverted = try syncConfig(from: phone) { $0.snippets = ["sig": "Raj"] }
        try ledger.revert(reverted.syncId, items: nil, targets: targets)
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        let held = try XCTUnwrap(try ledger.history().first)
        XCTAssertEqual(held.status, .needsReview)
        clock.now += 86_400
        let recent = try syncConfig(from: phone) { $0.vocabulary = ["Yap", "Makima"] }
        try ledger.revert(recent.syncId, items: nil, targets: targets)

        // To the second: all four are still there, and then the three of the first day are not.
        clock.now += 29 * 86_400
        XCTAssertEqual(try ledger.history().count, 4)
        clock.now += 1
        ledger.removeExpiredContent()
        let files = try onDisk()
        for gone in [applied, reverted, held] {
            XCTAssertNil(files["\(gone.syncId).json"])
            XCTAssertFalse(files.values.contains { $0.contains(gone.syncId) })
        }
        XCTAssertFalse(files.values.contains { $0.contains("Priya") || $0.contains("Ana’s Mac") })
        // What is younger is whole, its decision included.
        XCTAssertEqual(try ledger.history().map(\.syncId), [recent.syncId])
        XCTAssertEqual(try ledger.show(recent.syncId).status, .reverted)
        XCTAssertEqual(try ledger.show(recent.syncId).items.map(\.key), ["Makima"])
        XCTAssertEqual(try ledger.show(recent.syncId).operationIds.count, 1)
    }

    func testAHeldPersonOfMoreThanThirtyDaysIsNotKept() throws {
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        let held = try XCTUnwrap(try ledger.history().first)
        clock.now += 30 * 86_400 + 1
        XCTAssertThrowsError(try ledger.keep(held.syncId, items: nil, targets: targets)) {
            XCTAssertEqual($0 as? SyncLedgerError, .expired(held.syncId))
        }
        XCTAssertTrue(people.isEmpty)
        XCTAssertFalse(try onDisk().values.contains { $0.contains("Priya") })
        // Offered again, it is asked about again.
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        XCTAssertEqual(try ledger.history().map(\.status), [.needsReview])
    }

    func testWhatIsKeptForNoReceiptGoesWheneverTheLedgerIsOpened() throws {
        let receipt = try syncConfig(from: phone) { $0.vocabulary.append("Yap") }
        let live = ledger.directory.appendingPathComponent("\(receipt.syncId).json"), kept = try Data(contentsOf: live)
        let id = "sync-\(UUID().uuidString.lowercased())"
        let orphans = ["\(id).json", ".\(id).json.tmp", ".\(receipt.syncId).json.tmp"].map(ledger.directory.appendingPathComponent)
        let other = ledger.directory.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: other)
        let ways: [(String, () throws -> Void)] = [
            ("read", { _ = try self.ledger.history() }), ("cleaned", { self.ledger.removeExpiredContent() }),
            ("sealed", { try self.ledger.forgetVoices(of: ["amb-1"], stamp: "") }),
            ("written", { _ = try self.syncConfig(from: self.phone) { $0.vocabulary.append("Word\($0.vocabulary.count)") } }),
        ]
        for (name, open) in ways {
            for orphan in orphans { try Data("Supabase".utf8).write(to: orphan) }
            try open()
            for orphan in orphans { XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "\(name) \(orphan.lastPathComponent)") }
            XCTAssertEqual(try Data(contentsOf: live), kept, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), name)
        }
        // The line is gone too, as when the ledger was lost.
        try FileManager.default.removeItem(at: ledger.directory.appendingPathComponent(SyncProvenanceLedger.fileName))
        XCTAssertEqual(try ledger.history().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
    }

    func testAReceiptThatCannotBeWrittenLeavesNoCopyBehind() throws {
        // The ledger can be read and not written: the copy can be written, and its line cannot.
        try FileManager.default.createDirectory(at: ledger.directory, withIntermediateDirectories: true)
        try Data().write(to: ledgerFile)
        setMode(0o400, ledgerFile)
        let before = targets.readConfig()
        var after = before
        after.vocabulary.append("Yap")
        XCTAssertThrowsError(try ledger.record(peer: phone, items: SyncLedgerDiff.config(from: before, to: after), protocolVersion: "1")) {
            XCTAssertEqual($0 as? SyncLedgerError, .unsaved)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ledger.directory.path).filter { $0.contains("sync-") }, [])
    }

    /// A copy no receipt speaks of, which cannot be deleted though the ledger itself can be written.
    func testWhileACopyForNoReceiptCannotBeDeletedTheLedgerStaysClosed() throws {
        let receipt = try syncConfig(from: phone) { $0.vocabulary = ["Yap"] }
        let orphan = ledger.directory.appendingPathComponent("sync-\(UUID().uuidString.lowercased()).json")
        try Data("Priya".utf8).write(to: orphan)
        func setStuck(_ isStuck: Bool) { XCTAssertEqual(chflags(orphan.path, isStuck ? UInt32(UF_IMMUTABLE) : 0), 0) }
        setStuck(true)
        defer { if FileManager.default.fileExists(atPath: orphan.path) { setStuck(false) } }
        let before = try onDisk(), config = targets.readConfig()

        var applied = false
        let items = SyncLedgerDiff.config(from: Config(), to: { var c = Config(); c.vocabulary = ["Makima"]; return c }())
        XCTAssertFalse(items.isEmpty)
        let uses: [(String, () throws -> Void)] = [
            ("read", { _ = try self.ledger.history() }), ("shown", { _ = try self.ledger.show(receipt.syncId) }),
            ("reverted", { try self.ledger.revert(receipt.syncId, items: nil, targets: self.targets) }),
            ("sealed", { try self.ledger.forgetVoices(of: ["amb-1"], stamp: "") }),
            ("written", { try self.ledger.record(peer: self.phone, items: items, protocolVersion: "1") { applied = true } }),
        ]
        for (name, use) in uses {
            XCTAssertThrowsError(try use(), name) { XCTAssertEqual($0 as? SyncLedgerError, .leftovers, name) }
        }
        XCTAssertFalse(ledger.removeExpiredContent())
        // Nor was anything done on the way.
        XCTAssertFalse(applied)
        XCTAssertEqual(targets.readConfig(), config)
        XCTAssertEqual(try onDisk(), before)
        let offer = VoiceprintSyncEngine.receive([card("Sam", 1)], from: mac, accepted: true, root: root, ledger: ledger)
        XCTAssertEqual(offer.skipped, ["Sam"])
        XCTAssertTrue(people.isEmpty)

        setStuck(false)
        XCTAssertTrue(ledger.removeExpiredContent())
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try ledger.history().map(\.syncId), [receipt.syncId])
    }

    func testReceiptsThatCannotBeDeletedYetAreNotShownAndGoLater() throws {
        let receipt = try syncConfig(from: phone) { $0.vocabulary = ["Yap"] }
        clock.now += 31 * 86_400
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ledger.directory.path)
        XCTAssertThrowsError(try ledger.history()) { XCTAssertEqual($0 as? SyncLedgerError, .leftovers) }
        XCTAssertNotNil(try onDisk()["\(receipt.syncId).json"])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ledger.directory.path)
        XCTAssertEqual(try ledger.history(), [])
        XCTAssertNil(try onDisk()["\(receipt.syncId).json"])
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
        try run("keep", receipt.syncId, "--items", receipt.items[0].id, "--by", "user", "--apply-profiles")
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

    // MARK: No receipt, no change

    /// Something else sits where the ledger should be, so nothing can be written to it.
    private func blockLedger(at folder: URL) throws {
        try? FileManager.default.removeItem(at: folder)
        try Data("not a folder".utf8).write(to: folder)
    }

    func testVoicesFromAMacAreNotTakenWithoutAReceipt() throws {
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: axis(0), root: root)
        let before = people
        try blockLedger(at: ledger.directory)
        let result = VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: true, root: root, ledger: ledger)
        XCTAssertEqual(result, VoiceprintSyncApplyResult(skipped: ["Priya"]))
        XCTAssertEqual(people, before)
    }

    func testVoicesFromAPhoneAreNotTakenWithoutAReceipt() async throws {
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: axis(0), root: root)
        let before = people
        let hooks = HookEngine(
            store: HookStore(url: tmp.appendingPathComponent("hooks.json"), keyProvider: InMemoryHookKeyProvider()),
            history: HookRunHistory(url: tmp.appendingPathComponent("runs")), watchFilesystem: false)
        let host = PhoneSyncParityHost.live(
            gate: { PhoneSyncParityGate() }, compute: PhoneSyncComputeHost(), hookEngine: hooks,
            allowedHookEvents: { [] }, meetingsRoot: root)
        var voice = [Float](repeating: 0, count: 256)
        voice[3] = 1
        let record = YapVoiceprintSyncRecord(
            id: "p1", displayName: "Priya", embedding: voice, sampleCount: 1, updatedAt: 1, syncVersion: 1, isDeleted: false)
        let folder = SyncProvenanceLedger.forMeetings(root).directory
        try blockLedger(at: folder)
        do {
            _ = try await host.updateVoiceprints("iPhone") { $0 + [record] }
            XCTFail("should have failed")
        } catch {}
        XCTAssertEqual(people, before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(PhoneSyncVoiceprintLedger.fileName).path))

        try FileManager.default.removeItem(at: folder)
        _ = try await host.updateVoiceprints("iPhone") { $0 + [record] }
        XCTAssertEqual(Set(people.map(\.name)), ["Sam", "Priya"])
        XCTAssertEqual(try SyncProvenanceLedger.forMeetings(root).history().first?.items.map(\.kind), [.person])
    }

    func testADecisionThatCannotBeWrittenIsNotCarriedOut() throws {
        let receipt = try syncConfig(from: phone) { $0.vocabulary = ["Alpha"]; $0.replacements = ["btw": "by the way"] }
        let before = targets.readConfig()
        let file = ledger.directory.appendingPathComponent(SyncProvenanceLedger.fileName)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        XCTAssertThrowsError(try ledger.revert(receipt.syncId, items: nil, targets: targets))
        XCTAssertEqual(targets.readConfig(), before)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try ledger.revert(receipt.syncId, items: nil, targets: targets).applied.count, 2)
    }

    private var ledgerFile: URL { ledger.directory.appendingPathComponent(SyncProvenanceLedger.fileName) }

    private func setMode(_ mode: Int, _ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// The same files, with something done before each write to the config.
    private func targets(beforeWriting: @escaping (_ call: Int) throws -> Void) -> SyncLedgerTargets {
        var calls = 0
        var out = targets!
        let write = out.writeConfig
        out.writeConfig = {
            calls += 1
            try beforeWriting(calls)
            try write($0)
        }
        return out
    }

    func testADecisionIsInTheLedgerBeforeAnythingChanges() throws {
        let receipt = try syncConfig(from: phone) { $0.vocabulary = ["Alpha"] }
        let file = ledgerFile, length = try Data(contentsOf: file).count
        var seen = 0
        try ledger.revert(receipt.syncId, items: nil, targets: targets { _ in seen = try Data(contentsOf: file).count })
        XCTAssertGreaterThan(seen, length)
        XCTAssertEqual(try ledger.show(receipt.syncId).status, .reverted)
    }

    func testADecisionThatCannotBeFinishedInTheLedgerIsPutBack() throws {
        let receipt = try syncConfig(from: phone) { $0.vocabulary = ["Alpha", "Beta"] }
        try { var c = targets.readConfig(); c.vocabulary.append("Mine"); try targets.writeConfig(c) }()
        let before = targets.readConfig(), file = ledgerFile
        // The first line gets in, the last one does not.
        XCTAssertThrowsError(try ledger.revert(receipt.syncId, items: nil, targets: targets { _ in self.setMode(0o400, file) }))
        XCTAssertEqual(targets.readConfig(), before, "order of the words included")
        setMode(0o600, file)
        XCTAssertEqual(try ledger.show(receipt.syncId).items.map(\.status), [.added, .added])
        XCTAssertEqual(try ledger.revert(receipt.syncId, items: nil, targets: targets).applied.count, 2)
        XCTAssertEqual(targets.readConfig().vocabulary, ["Mine"])
        XCTAssertEqual(try ledger.show(receipt.syncId).status, .reverted)
    }

    func testADecisionThatCannotBeCarriedOutLeavesNothingDecided() throws {
        struct Full: Error {}
        let receipt = try syncConfig(from: phone) { $0.vocabulary = ["Alpha", "Beta"]; $0.snippets = ["sig": "Raj"] }
        let before = targets.readConfig()
        XCTAssertThrowsError(try ledger.revert(receipt.syncId, items: nil, targets: targets { if $0 == 2 { throw Full() } })) {
            XCTAssertTrue($0 is Full)
        }
        XCTAssertEqual(targets.readConfig(), before)
        XCTAssertEqual(try ledger.show(receipt.syncId), receipt, "no decision, and nothing left open")

        // A file that does not say it was not written.
        var deaf = targets!
        deaf.writeConfig = { _ in }
        XCTAssertThrowsError(try ledger.revert(receipt.syncId, items: nil, targets: deaf)) {
            guard case .notApplied = $0 as? SyncLedgerError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try ledger.show(receipt.syncId), receipt)
    }

    func testAfterACrashTheLedgerTellsOfTheChangeAndItCanStillBeDecided() throws {
        let items = SyncLedgerDiff.config(from: Config(), to: { var c = Config(); c.vocabulary = ["Kubernetes"]; return c }())
        let receipt = try XCTUnwrap(try ledger.record(peer: mac, items: items, protocolVersion: "2", deviceId: "me", deviceName: "Mac"))
        try ledger.keep(receipt.syncId, items: nil, targets: targets)
        // As if it had stopped after the change, halfway through the last line.
        let data = try Data(contentsOf: ledgerFile)
        let last = try XCTUnwrap(data.dropLast().lastIndex(of: 0x0A))
        try data[...(last + 5)].write(to: ledgerFile)

        let open = try ledger.show(receipt.syncId)
        XCTAssertEqual(open.items[0].status, .needsReview)
        XCTAssertNotNil(open.items[0].interruptedBy)
        XCTAssertEqual(targets.readConfig().vocabulary, ["Kubernetes"])
        // Turning down a held word changes nothing, unless it got in after all.
        try ledger.revert(receipt.syncId, items: nil, targets: targets)
        XCTAssertEqual(targets.readConfig().vocabulary, [])
        XCTAssertEqual(try ledger.show(receipt.syncId).status, .reverted)
        XCTAssertNil(try ledger.show(receipt.syncId).items[0].interruptedBy)
    }

    func testARetryThatFailsDoesNotHideAnEarlierDecisionThatWasCutShort() throws {
        struct Full: Error {}
        let items = SyncLedgerDiff.config(from: Config(), to: { var c = Config(); c.vocabulary = ["Kubernetes"]; return c }())
        let receipt = try XCTUnwrap(try ledger.record(peer: mac, items: items, protocolVersion: "2", deviceId: "me", deviceName: "Mac"))
        let cut = try ledger.keep(receipt.syncId, items: nil, targets: targets).operationId
        let data = try Data(contentsOf: ledgerFile)
        let last = try XCTUnwrap(data.dropLast().lastIndex(of: 0x0A))
        try data[...last].write(to: ledgerFile)
        XCTAssertEqual(try ledger.show(receipt.syncId).items[0].interruptedBy, cut)

        for _ in 0..<2 {
            XCTAssertThrowsError(try ledger.revert(receipt.syncId, items: nil, targets: targets { _ in throw Full() }))
            let open = try ledger.show(receipt.syncId)
            XCTAssertEqual(open.items[0].interruptedBy, cut)
            XCTAssertEqual(open.status, .needsReview)
            XCTAssertEqual(targets.readConfig().vocabulary, ["Kubernetes"])
        }
        // Were it hidden, this would be taken for a word that never got in, and leave it there.
        try ledger.revert(receipt.syncId, items: nil, targets: targets)
        XCTAssertEqual(targets.readConfig().vocabulary, [])
        XCTAssertEqual(try ledger.show(receipt.syncId).status, .reverted)
        XCTAssertNil(try ledger.show(receipt.syncId).items[0].interruptedBy)
    }

    func testVoiceIDsThatCannotBeReadAreNotTakenForReverted() throws {
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: true, root: root, ledger: ledger)
        let receipt = try XCTUnwrap(try ledger.history().first)
        let file = SpeakerVoiceprintStore.fileURL(root: root)
        let (good, lines) = (try Data(contentsOf: file), try Data(contentsOf: ledgerFile))
        func refuses(_ why: String) throws {
            for base in [nil, "none"] {
                XCTAssertThrowsError(try ledger.revert(receipt.syncId, items: nil, expectedBase: base, targets: targets), why) {
                    XCTAssertEqual($0 as? SyncLedgerError, .unreadableVoices, why)
                }
            }
            XCTAssertThrowsError(try run("revert", receipt.syncId, "--by", "user"), why)
            XCTAssertEqual(try Data(contentsOf: ledgerFile), lines, why)
            let shown = try XCTUnwrap(try run("show", receipt.syncId)["items"] as? [[String: Any]])
            XCTAssertNil(shown[0]["currentHash"], why)
        }
        try Data("not json".utf8).write(to: file)
        try refuses("damaged")
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8))
        try good.write(to: file)
        setMode(0, file)
        try refuses("no permission")
        setMode(0o600, file)
        setMode(0, root)
        defer { setMode(0o700, root) }
        try refuses("no permission for the folder")
        setMode(0o700, root)

        XCTAssertEqual(try ledger.revert(receipt.syncId, items: nil, targets: targets).applied.count, 1)
        XCTAssertEqual(people, [])
    }

    /// Neither of these changes a voice, so neither would have to read them to go through.
    private func assertNothingIsDecidedWithoutReadableVoices(
        _ arguments: [String], line: UInt = #line, then check: (SyncLedgerItem) -> Void
    ) throws {
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        let receipt = try XCTUnwrap(try ledger.history().first)
        let item = receipt.items[0].id
        let lines = try Data(contentsOf: ledgerFile)
        let file = SpeakerVoiceprintStore.fileURL(root: root)
        let caller = CLICaller(environment: [:], isInteractiveTTY: { true })
        func decide() throws {
            _ = try SyncCLI.execute(
                [arguments[0], receipt.syncId, "--item", item] + arguments.dropFirst(), ledger: ledger, targets: targets, caller: caller)
        }
        func refuses(_ why: String) throws {
            XCTAssertThrowsError(try decide(), why, line: line) {
                XCTAssertTrue("\($0) \($0.localizedDescription)".contains("Voice IDs on this Mac cannot be read"), "\($0)", line: line)
            }
            XCTAssertEqual(try Data(contentsOf: ledgerFile), lines, why, line: line)
            XCTAssertEqual(try ledger.history(), [receipt], why, line: line)
        }
        try Data("not json".utf8).write(to: file)
        try refuses("damaged")
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8), line: line)
        try Data("[]".utf8).write(to: file)
        setMode(0, file)
        try refuses("no permission")
        setMode(0o600, file)

        try decide()
        check(try ledger.show(receipt.syncId).items[0])
    }

    func testAnAgentsViewOfAPersonIsNotNotedWhileVoiceIDsCannotBeRead() throws {
        try assertNothingIsDecidedWithoutReadableVoices(["accept", "--by", "codex"]) {
            XCTAssertEqual($0.recommendation?.keep, true)
            XCTAssertEqual($0.status, .needsReview)
        }
    }

    func testAnAgentsViewAgainstAPersonIsNotNotedWhileVoiceIDsCannotBeRead() throws {
        try assertNothingIsDecidedWithoutReadableVoices(["reject", "--by", "codex", "--reason", "not her"]) {
            XCTAssertEqual($0.recommendation?.keep, false)
            XCTAssertEqual($0.status, .needsReview)
        }
    }

    func testAHeldPersonIsNotTurnedDownWhileVoiceIDsCannotBeRead() throws {
        try assertNothingIsDecidedWithoutReadableVoices(["reject", "--by", "user"]) {
            XCTAssertEqual($0.status, .reverted)
        }
    }

    func testVoiceIDsThatBecomeUnreadableHalfwayAreNotTakenForPutBack() throws {
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        let held = try XCTUnwrap(try ledger.history().first)
        var word = SyncLedgerDiff.config(from: Config(), to: { var c = Config(); c.vocabulary = ["Alpha"]; return c }())
        word[0].status = .needsReview
        let receipt = try XCTUnwrap(try ledger.record(
            peer: phone, items: held.items + word, protocolVersion: "1", deviceId: "me", deviceName: "Mac"))
        let file = SpeakerVoiceprintStore.fileURL(root: root)
        // The person is in, then the word fails, and by then nobody can tell who is in there.
        XCTAssertThrowsError(try ledger.keep(receipt.syncId, items: nil, targets: targets { _ in
            try Data("not json".utf8).write(to: file)
            throw SyncLedgerError.unsaved
        })) { XCTAssertEqual($0 as? SyncLedgerError, .notPutBack([held.items[0].id])) }
        XCTAssertNotNil(try ledger.show(receipt.syncId).items[0].interruptedBy)
    }

    func testAVoiceThatCannotBeSavedIsNotDecidedNorReceived() throws {
        SpeakerVoiceprintStore.enroll(name: "Sam", embedding: axis(0), root: root)
        let before = people
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: false, root: root, ledger: ledger)
        let receipt = try XCTUnwrap(try ledger.history().first)
        setMode(0o500, root)
        defer { setMode(0o700, root) }
        XCTAssertThrowsError(try ledger.keep(receipt.syncId, items: nil, targets: targets))
        let taken = VoiceprintSyncEngine.receive([card("Ben", 2)], from: mac, accepted: true, root: root, ledger: ledger)
        XCTAssertEqual(taken, VoiceprintSyncApplyResult(skipped: ["Ben"]))
        XCTAssertEqual(people, before)
        XCTAssertEqual(try ledger.history(), [receipt], "no decision, and no receipt for what was not taken")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ledger.directory.path).filter { $0.hasPrefix("sync-") }.count, 1)
        setMode(0o700, root)
        XCTAssertEqual(try ledger.keep(receipt.syncId, items: nil, targets: targets).applied.count, 1)
        XCTAssertEqual(Set(people.map(\.name)), ["Sam", "Priya"])
    }

    func testAPersonWhoTurnedOutToBeTheUserIsNotReverted() throws {
        VoiceprintSyncEngine.receive([card("Priya", 1)], from: mac, accepted: true, root: root, ledger: ledger)
        let receipt = try XCTUnwrap(try ledger.history().first)
        SpeakerVoiceprintStore.markSelfProfile(name: "Priya", root: root)
        let mine = people
        XCTAssertEqual(try ledger.revert(receipt.syncId, items: nil, targets: targets).applied, [])
        XCTAssertEqual(people, mine)
        XCTAssertEqual(try ledger.show(receipt.syncId).status, .added)
    }

    func testAPhoneSyncWithoutAReceiptChangesNothing() async throws {
        final class App: @unchecked Sendable { var config = Config(); var learned = LearnedStore(); var writes = 0 }
        let app = App()
        app.config.vocabulary = ["Alpha"]
        let clock = clock
        let history = tmp.appendingPathComponent("history.jsonl"), state = tmp.appendingPathComponent("state.json")
        let host = PhoneSyncEngine.Host(
            readConfig: { app.config }, applyConfig: { app.config = $0; app.writes += 1 }, historyURL: history,
            macName: { "Mac" }, macId: { "mac-id" }, fallbackHost: { nil }, now: { clock.now },
            readLearned: { app.learned }, applyLearned: { app.learned = $0; app.writes += 1 })
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("devices.json")), stateURL: state,
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("iphone.log")))
        func post(_ path: String, _ body: [String: Any], token: String? = nil) async throws -> PhoneSyncHTTPResponse {
            await engine.respond(to: PhoneSyncHTTPRequest(
                method: "POST", path: path, headers: token.map { ["authorization": "Bearer \($0)"] } ?? [:],
                body: try JSONSerialization.data(withJSONObject: body)),
                connection: PhoneSyncConnectionInfo(localHost: "192.168.1.2", port: 1))
        }
        let paired = try await post("/v1/pair", [
            "pin": engine.pairing.begin().pin, "deviceName": "iPhone", "deviceId": "IPHONE-1"])
        let answer = try XCTUnwrap(try JSONSerialization.jsonObject(with: paired.body) as? [String: Any])
        let token = try XCTUnwrap(answer["token"] as? String)
        let stamp = clock.now.timeIntervalSince1970
        let dictation: [String: Any] = [
            "id": "d1", "text": "hello", "rawText": "hello", "createdAt": stamp, "source": "app", "wordCount": 1]
        let full: [String: Any] = [
            "deviceId": "IPHONE-1", "deviceName": "iPhone", "since": 0,
            "vocabulary": [["id": "v1", "spoken": "Yap", "replacement": "Yap", "updatedAt": stamp, "deleted": false]],
            "snippets": [["id": "s1", "trigger": "sig", "expansion": "Raj", "updatedAt": stamp, "deleted": false]],
            "learnedCorrections": [["id": "c1", "heard": "Ania", "intended": "Anya", "count": 3, "updatedAt": stamp, "deleted": false]],
            "dictations": [dictation],
        ]
        let onlyWords: [String: Any] = [
            "deviceId": "IPHONE-1", "deviceName": "iPhone", "since": 0, "vocabulary": [], "snippets": [], "dictations": [dictation]]
        let (config, learned) = (app.config, app.learned)
        let nothing: [String: Any] = [
            "deviceId": "IPHONE-1", "deviceName": "iPhone", "since": 0, "vocabulary": [], "snippets": [], "dictations": []]
        func assertRefused(_ payload: [String: Any]) async throws {
            let refused = try await post("/v1/sync", payload, token: token)
            XCTAssertEqual(refused.status, 500)
            XCTAssertEqual(app.config, config)
            XCTAssertEqual(app.learned, learned)
            XCTAssertEqual(app.writes, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
        }
        try blockLedger(at: engine.ledger.directory)
        for payload in [full, onlyWords, nothing] { try await assertRefused(payload) }

        // Nor while a copy that no receipt speaks of cannot be deleted, though one could be written.
        let folder = engine.ledger.directory, orphan = folder.appendingPathComponent("sync-orphan.json")
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Priya".utf8).write(to: orphan)
        XCTAssertEqual(chflags(orphan.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(orphan.path, 0) }
        for payload in [full, onlyWords, nothing] {
            try await assertRefused(payload)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(SyncProvenanceLedger.fileName).path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("sync-") }, ["sync-orphan.json"])
        }
        XCTAssertEqual(chflags(orphan.path, 0), 0)

        // The iPhone sends the same again once the copy can go, and nothing was lost.
        let accepted = try await post("/v1/sync", full, token: token)
        XCTAssertEqual(accepted.status, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(app.config.vocabulary, ["Alpha", "Yap"])
        XCTAssertEqual(app.learned.entries.count, 1)
        XCTAssertEqual(History.entries(limit: 10, from: history).map(\.text), ["hello"])
        XCTAssertEqual(try engine.ledger.history().first?.items.count, 4)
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
