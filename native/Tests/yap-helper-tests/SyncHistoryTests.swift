import Foundation
import XCTest

@testable import yap_helper

/// Sync History on the Mac: how it reads, reverting what was edited since, and what a lock leaves.
final class SyncHistoryTests: XCTestCase {
    private var root: URL!
    private var config = Config()
    private var now = Date(timeIntervalSince1970: 1_798_000_000)
    private var ledger: SyncProvenanceLedger { SyncProvenanceLedger(directory: root.appendingPathComponent("ledger"), now: { self.now }) }
    private var targets: SyncLedgerTargets {
        SyncLedgerTargets(
            readConfig: { self.config }, writeConfig: { self.config = $0 }, readLearned: { LearnedStore() }, writeLearned: { _ in },
            meetingsRoot: root)
    }
    private let phone = SyncPeer(id: "phone", name: "Raj’s iPhone", kind: .iPhone)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sync-history-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        config.vocabulary = []
        config.replacements = [:]
        config.snippets = [:]
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// The iPhone turns `sig` into something else.
    @discardableResult
    private func receive(_ value: String, extra: [SyncLedgerItem] = []) throws -> SyncReceipt {
        var next = config
        next.snippets["sig"] = value
        let receipt = try XCTUnwrap(ledger.record(
            peer: phone, items: SyncLedgerDiff.config(from: config, to: next) + extra, protocolVersion: "1", deviceId: "mac", deviceName: "Mac"))
        config = next
        return receipt
    }

    func testARevertAsksBeforeItUndoesALaterEdit() throws {
        config.snippets["sig"] = "Best, Raj"
        let receipt = try receive("Cheers, Raj")
        XCTAssertTrue(ledger.editedSince(receipt, targets: targets).isEmpty)
        config.snippets["sig"] = "Thanks, Raj"
        let id = receipt.items[0].id
        XCTAssertEqual(ledger.editedSince(receipt, targets: targets), [id])
        XCTAssertNotNil(try ledger.revert(receipt.syncId, items: [id], targets: targets).skipped[id])
        // An agent cannot say yes for the user.
        XCTAssertNotNil(try ledger.revert(receipt.syncId, items: [id], by: "codex", overwritingEdits: true, targets: targets).skipped[id])
        XCTAssertEqual(config.snippets["sig"], "Thanks, Raj")
        XCTAssertEqual(try ledger.revert(receipt.syncId, items: [id], overwritingEdits: true, targets: targets).applied, [id])
        XCTAssertEqual(config.snippets["sig"], "Best, Raj")
        XCTAssertEqual(try ledger.show(receipt.syncId).status, .reverted)
    }

    func testAfterThirtyDaysNothingCanBeReverted() throws {
        let receipt = try receive("Cheers, Raj")
        XCTAssertTrue(ledger.canRevert(receipt))
        now.addTimeInterval(30 * 86_400 + 1)
        XCTAssertFalse(ledger.canRevert(receipt))
        XCTAssertThrowsError(try ledger.revert(receipt.syncId, items: receipt.items.map(\.id), overwritingEdits: true, targets: targets).applied.first ?? {
            throw SyncLedgerError.expired("")
        }())
        XCTAssertEqual(config.snippets["sig"], "Cheers, Raj")
    }

    func testItReadsAsCountsAndPhotosAreNamedByIdOnly() throws {
        let photo = SyncLedgerDiff.moment(id: "0F2A6C1E-7B3D-4C5E-9A6F-1D2E3B4C5A6F")
        XCTAssertNil(photo.key)
        XCTAssertFalse(photo.kind.isRevertible)
        let receipt = try receive("Cheers, Raj", extra: [photo])
        XCTAssertEqual(SyncHistoryFormat.counts(receipt), "1 word · 1 moment")
        XCTAssertEqual(SyncHistoryFormat.groups(receipt).map(\.title), ["Words", "Moments"])
        XCTAssertEqual(SyncHistoryFormat.change(receipt.items[0]), "Becomes “Cheers, Raj”")
        XCTAssertNotNil(try ledger.revert(receipt.syncId, items: [photo.id], targets: targets).skipped[photo.id])
        XCTAssertEqual(ledger.editedSince(receipt, targets: targets), [])
    }

    func testAnAfternoonOfDictationsIsOneLine() throws {
        for n in 0..<3 {
            now.addTimeInterval(600)
            try ledger.record(peer: phone, items: [SyncLedgerDiff.moment(id: "\(n)")], protocolVersion: "1", deviceId: "mac", deviceName: "Mac")
        }
        now.addTimeInterval(60)
        let word = try receive("Cheers, Raj")
        now.addTimeInterval(7_200)
        try ledger.record(peer: phone, items: [SyncLedgerDiff.moment(id: "late")], protocolVersion: "1", deviceId: "mac", deviceName: "Mac")
        let lines = SyncHistoryFormat.joined(try ledger.history())
        XCTAssertEqual(lines.map(SyncHistoryFormat.counts), ["1 moment", "1 word", "3 moments"])
        XCTAssertEqual(lines[1], try ledger.show(word.syncId))
    }

    @MainActor
    func testItSaysThatAnOldCopyCannotBeDeletedAndOpensOnceItCan() async throws {
        let receipt = try receive("Cheers, Raj")
        let model = SyncHistoryModel(ledger: ledger, targets: targets, gate: PeoplePrivacyGate(isScreenLocked: false, observing: false))
        await model.reloadNow()
        XCTAssertEqual(model.syncs.map(\.syncId), [receipt.syncId])
        let orphan = ledger.directory.appendingPathComponent("sync-orphan.json")
        try Data("Priya".utf8).write(to: orphan)
        XCTAssertEqual(chflags(orphan.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(orphan.path, 0) }
        await model.reloadNow()
        XCTAssertTrue(model.isUnreadable && model.syncs.isEmpty)
        XCTAssertEqual(model.problem, SyncLedgerError.leftovers.localizedDescription)
        XCTAssertEqual(chflags(orphan.path, 0), 0)
        await model.reloadNow()
        XCTAssertFalse(model.isUnreadable)
        XCTAssertNil(model.problem)
        XCTAssertEqual(model.syncs.map(\.syncId), [receipt.syncId])
    }

    @MainActor
    func testTheModelAsksAndALockEmptiesIt() async throws {
        config.snippets["sig"] = "Best, Raj"
        let receipt = try receive("Cheers, Raj")
        config.snippets["sig"] = "Thanks, Raj"
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        let model = SyncHistoryModel(ledger: ledger, targets: targets, gate: gate)
        func settle(_ isDone: () -> Bool) async { for _ in 0..<300 where !isDone() { try? await Task.sleep(for: .milliseconds(20)) } }
        model.open()
        await settle { !model.syncs.isEmpty }
        let prompt = try XCTUnwrap(model.agentPrompt(for: receipt))
        for leak in ["Raj", "Thanks", "Cheers", "Best", "sig "] { XCTAssertFalse(prompt.contains(leak), leak) }
        XCTAssertTrue(prompt.contains(receipt.items[0].id))

        model.revert(receipt, items: receipt.items.map(\.id))
        await settle { model.asking != nil }
        XCTAssertEqual(model.asking?.edited, 1)
        XCTAssertEqual(config.snippets["sig"], "Thanks, Raj")
        gate.setScreenLocked(true)
        XCTAssertTrue(model.syncs.isEmpty)
        XCTAssertNil(model.asking)
        XCTAssertNil(model.agentPrompt(for: receipt))
        model.revert(receipt, items: receipt.items.map(\.id))
        model.keep(receipt, items: receipt.items.map(\.id))
        await model.reloadNow()
        XCTAssertTrue(model.syncs.isEmpty)
        XCTAssertEqual(config.snippets["sig"], "Thanks, Raj")

        gate.setScreenLocked(false)
        await settle { !model.syncs.isEmpty }
        model.revert(receipt, items: receipt.items.map(\.id))
        await settle { model.asking != nil }
        model.answer(overwritingEdits: true)
        await settle { model.syncs.first?.status == .reverted }
        XCTAssertEqual(config.snippets["sig"], "Best, Raj")
    }
}
