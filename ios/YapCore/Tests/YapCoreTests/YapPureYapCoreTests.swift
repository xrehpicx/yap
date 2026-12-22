import Foundation
import XCTest

@testable import YapCore

private let open = YapTapeLocks(privacyLocked: false, vaultLocked: false)
/// Every way a lock can be on, or not known to be off.
private let closed = [
    YapTapeLocks(privacyLocked: true, vaultLocked: false), YapTapeLocks(privacyLocked: false, vaultLocked: true),
    YapTapeLocks(privacyLocked: nil, vaultLocked: false), YapTapeLocks(privacyLocked: false, vaultLocked: nil),
]
private let noon = Date(timeIntervalSince1970: 1_797_854_400)

private func span(_ start: Double, _ end: Double) -> YapTapeSpan {
    YapTapeSpan(startSeconds: start, endSeconds: end)!
}

// MARK: - Spans

final class YapTapeSpanTests: XCTestCase {
    func testBrokenTimesMakeNoSpan() {
        for (start, end) in [
            (Double.nan, 1), (0, .nan), (-.infinity, 1), (0, .infinity), (-0.1, 1), (2, 1), (1, 1), (0, 90_000),
        ] as [(Double, Double)] {
            XCTAssertNil(YapTapeSpan(startSeconds: start, endSeconds: end), "\(start)...\(end)")
        }
        XCTAssertNil(YapTapeSpan(startSeconds: 0, endSeconds: 31, maxLength: 30))
        XCTAssertThrowsError(try JSONDecoder().decode(YapTapeSpan.self, from: Data(#"{"startSeconds":5,"endSeconds":1}"#.utf8)))
    }

    func testWordTimesAreUsedOnlyWhenSound() {
        let timings = [YapTapeWord(text: "a", startSeconds: 10, endSeconds: 10.2), YapTapeWord(text: "b", startSeconds: 18, endSeconds: 19)]
        XCTAssertEqual(YapTapeWords.timed(text: "a b", span: span(10, 20), timings: timings).map(\.startSeconds), [10, 18])
        XCTAssertEqual(YapTapeWords.timed(text: "a b", span: span(10, 20), timings: timings.reversed()).map(\.startSeconds), [10, 15])
        XCTAssertEqual(YapTapeWords.timed(text: "a b", span: span(10, 20), timings: []).map(\.startSeconds), [10, 15])
    }
}

// MARK: - The Tape Keeps the Sound

final class YapTapeEditLedgerTests: XCTestCase {
    private final class Switch: @unchecked Sendable {
        var locks = open
    }

    private var directory: URL!
    private var lock: Switch!
    private var store: YapTapeEditLedgerStore!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-tape-\(UUID().uuidString)")
        lock = Switch()
        store = makeStore()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() -> YapTapeEditLedgerStore {
        YapTapeEditLedgerStore(directory: directory) { [lock] in lock!.locks }
    }

    private func edit(
        clip: String = "clip-1", _ start: Double = 2, _ end: Double = 3.5, raw: String = "by twelve", final: String = "Build 12",
        at date: Date = noon
    ) -> YapTapeEdit {
        YapTapeEdit(
            sourceClipID: clip, startSeconds: start, endSeconds: end, rawHeardText: raw, finalText: final, createdAt: date)!
    }

    private func recorded(_ edit: YapTapeEdit) throws -> YapTapeEdit {
        try store.record(edit, ticket: store.ticket(now: noon), now: noon)
        return edit
    }

    private func take(_ text: String = "Build 13", clip: String = "take-1", _ start: Double = 0, _ end: Double = 1.2) -> YapTapeTake {
        YapTapeTake(clipID: clip, startSeconds: start, endSeconds: end, text: text)
    }

    private func assertThrows<T>(
        _ expected: YapTapeLedgerError, line: UInt = #line, _ body: () throws -> T
    ) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? YapTapeLedgerError, expected, line: line) }
    }

    func testTapShowsWhatWasHeard() throws {
        let edit = try recorded(edit())
        let shown = try store.tap(edit.id)
        XCTAssertEqual(shown.rawHeardText, "by twelve")
        XCTAssertEqual(shown.finalText, "Build 12")
        XCTAssertEqual(try store.edits(inClip: "clip-1").map(\.id), [edit.id])
        assertThrows(.notFound) { try self.store.tap(UUID()) }
    }

    func testHoldPlaysExactlyTheSpanCutToTheClip() throws {
        let edit = try recorded(edit())
        XCTAssertEqual(try store.hold(edit.id, clipDuration: 60), YapTapeSlice(clipID: "clip-1", span: span(2, 3.5)))
        XCTAssertEqual(try store.hold(edit.id, clipDuration: 3).span, span(2, 3))
        for duration in [2, 0, -1, Double.nan, .infinity, 1e12] {
            assertThrows(.invalid) { try self.store.hold(edit.id, clipDuration: duration) }
        }
    }

    func testAnEditWithBrokenTimesOrTextCannotBeMade() {
        func make(_ start: Double = 0, _ end: Double = 1, clip: String = "c", raw: String = "a", final: String = "b") -> YapTapeEdit? {
            YapTapeEdit(sourceClipID: clip, startSeconds: start, endSeconds: end, rawHeardText: raw, finalText: final)
        }
        XCTAssertNotNil(make())
        XCTAssertNotNil(make(final: ""), "an \"um\" may be edited away")
        for (start, end) in [(Double.nan, 1), (0, .infinity), (-1, 1), (3, 2), (0, 30.5)] as [(Double, Double)] {
            XCTAssertNil(make(start, end))
        }
        for clip in ["", "../secret", "a/b", ".hidden", "a b", String(repeating: "a", count: 129)] {
            XCTAssertNil(make(clip: clip), clip)
        }
        let long = String(repeating: "a", count: 2_001)
        XCTAssertNil(make(raw: long))
        XCTAssertNil(make(final: long))
    }

    func testPunchInReplacesTheTextAndMovesNothing() throws {
        let edit = try recorded(edit())
        let next = try recorded(self.edit(10, 11))
        let changed = try store.punchIn(take(), on: edit.id, now: noon)
        XCTAssertEqual(changed.finalText, "Build 13")
        XCTAssertEqual(changed.rawHeardText, "by twelve")
        XCTAssertEqual(changed.span, edit.span, "the edit stays where it is on the tape")
        XCTAssertEqual(changed.revisionHistory.map(\.text), ["Build 12", "Build 13"])
        XCTAssertEqual(try store.tap(next.id), next)
        // Hold still plays the original. The new take has its own sound.
        XCTAssertEqual(try store.hold(edit.id, clipDuration: 60).clipID, "clip-1")
        XCTAssertEqual(try store.currentTake(edit.id, clipDuration: 60), YapTapeSlice(clipID: "take-1", span: span(0, 1.2)))
    }

    func testUndoAndRedoWalkTheTakes() throws {
        let edit = try recorded(edit())
        _ = try store.punchIn(take("one"), on: edit.id, now: noon)
        _ = try store.punchIn(take("two", clip: "take-2"), on: edit.id, now: noon)
        XCTAssertEqual(try store.undo(edit.id, now: noon).finalText, "one")
        XCTAssertEqual(try store.undo(edit.id, now: noon).finalText, "Build 12")
        XCTAssertEqual(try store.undo(edit.id, now: noon).finalText, "Build 12", "nothing before Yap's own edit")
        XCTAssertEqual(try makeStore().redo(edit.id, now: noon).finalText, "one", "survives a restart")
        // A new take ends what could be redone.
        _ = try store.punchIn(take("three", clip: "take-3"), on: edit.id, now: noon)
        XCTAssertEqual(try store.redo(edit.id, now: noon).revisionHistory.map(\.text), ["Build 12", "one", "three"])
    }

    func testABrokenTakeChangesNothing() throws {
        let edit = try recorded(edit())
        for bad in [take("  "), take(clip: "../x"), take("a", .nan, 1), take("a", 2, 1), take("a", 0, 31), take("a", -1, 1)] {
            assertThrows(.invalid) { try self.store.punchIn(bad, on: edit.id, now: noon) }
        }
        assertThrows(.notFound) { try self.store.punchIn(self.take(), on: UUID(), now: noon) }
        XCTAssertEqual(try store.tap(edit.id), edit)
    }

    func testTakesAreBoundedAndYapsOwnEditIsKept() throws {
        let edit = try recorded(edit())
        for index in 0..<30 { _ = try store.punchIn(take("t\(index)", clip: "take-\(index)"), on: edit.id, now: noon) }
        let history = try store.tap(edit.id).revisionHistory
        XCTAssertEqual(history.count, YapTapeEditLedger.maxRevisions)
        XCTAssertEqual(history.first?.text, "Build 12")
        XCTAssertEqual(history.last?.text, "t29")
    }

    func testNothingIsReadOrWrittenWhileLocked() throws {
        let edit = try recorded(edit())
        let ticket = try store.ticket(now: noon)
        let before = try Data(contentsOf: store.fileURL)
        for locks in closed {
            lock.locks = locks
            assertThrows(.locked) { try self.store.tap(edit.id) }
            assertThrows(.locked) { try self.store.hold(edit.id, clipDuration: 60) }
            assertThrows(.locked) { try self.store.currentTake(edit.id, clipDuration: 60) }
            assertThrows(.locked) { try self.store.edits(inClip: "clip-1") }
            assertThrows(.locked) { try self.store.punchIn(self.take(), on: edit.id, now: noon) }
            assertThrows(.locked) { try self.store.undo(edit.id, now: noon) }
            assertThrows(.locked) { try self.store.ticket(now: noon) }
            assertThrows(.locked) { try self.store.record(self.edit(), ticket: ticket, now: noon) }
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
        // Deleting is not reading.
        try store.delete(edit.id, now: noon)
        lock.locks = open
        assertThrows(.notFound) { try self.store.tap(edit.id) }
    }

    func testALockThatComesOnWhileTheFileIsReadStillHides() throws {
        let edit = try recorded(edit())
        let asked = Counter()
        let racing = YapTapeEditLedgerStore(directory: directory) { asked.next() == 1 ? open : closed[0] }
        assertThrows(.locked) { try racing.tap(edit.id) }
        asked.reset()
        assertThrows(.locked) { try racing.punchIn(self.take(), on: edit.id, now: noon) }
        XCTAssertEqual(try store.tap(edit.id), edit)
    }

    private final class Counter: @unchecked Sendable {
        private var count = 0
        func next() -> Int { count += 1; return count }
        func reset() { count = 0 }
    }

    func testWorkFromBeforeAResetCannotBringAnythingBack() throws {
        let ticket = try store.ticket(now: noon)
        let edit = edit()
        try store.record(edit, ticket: ticket, now: noon)
        try makeStore().reset()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        assertThrows(.superseded) { try self.store.record(edit, ticket: ticket, now: noon) }
        assertThrows(.notFound) { try self.store.punchIn(self.take(), on: edit.id, now: noon) }
        XCTAssertEqual(try store.edits(inClip: "clip-1"), [])
        try store.reset()
        try store.record(edit, ticket: store.ticket(now: noon), now: noon)
        XCTAssertEqual(try store.tap(edit.id), edit, "work that starts after it is welcome")
    }

    func testADeletedEditOrClipStaysDeleted() throws {
        let ticket = try store.ticket(now: noon)
        let first = edit(), second = edit(5, 6), other = edit(clip: "clip-2")
        for edit in [first, second, other] { try store.record(edit, ticket: ticket, now: noon) }
        try store.delete(first.id, now: noon)
        assertThrows(.superseded) { try self.store.record(first, ticket: ticket, now: noon) }
        assertThrows(.superseded) { try self.store.punchIn(self.take(), on: first.id, now: noon) }
        XCTAssertEqual(try store.edits(inClip: "clip-1").map(\.id), [second.id])
        try store.deleteClip("clip-1", now: noon)
        // A dictation still being worked on when its recording was deleted.
        assertThrows(.superseded) { try self.store.record(self.edit(7, 8), ticket: ticket, now: noon) }
        XCTAssertEqual(try store.edits(inClip: "clip-1"), [])
        XCTAssertEqual(try store.tap(other.id), other)
    }

    func testDeletingATakesClipGoesBackToTheWordingBeforeIt() throws {
        let edit = try recorded(edit())
        _ = try store.punchIn(take("one"), on: edit.id, now: noon)
        _ = try store.punchIn(take("two", clip: "take-2"), on: edit.id, now: noon)
        try store.deleteClip("take-2", now: noon)
        XCTAssertEqual(try store.tap(edit.id).finalText, "one")
        assertThrows(.superseded) { try self.store.punchIn(self.take("two", clip: "take-2"), on: edit.id, now: noon) }
        XCTAssertFalse(try String(contentsOf: store.fileURL, encoding: .utf8).contains("two"))
    }

    func testForgettingOldTombstonesVoidsOldTickets() throws {
        var ledger = YapTapeEditLedger()
        let ticket = YapTapeTicket(stamp: ledger.stamp)
        for index in 0...YapTapeEditLedger.maxTombstones { ledger.deleteClip("clip-\(index)") }
        XCTAssertEqual(ledger.deletedClips.count, YapTapeEditLedger.maxTombstones)
        assertThrows(.superseded) { try ledger.record(self.edit(clip: "clip-0"), ticket: ticket) }
    }

    func testTheLedgerStaysSmall() throws {
        var ledger = YapTapeEditLedger()
        let ticket = YapTapeTicket(stamp: ledger.stamp)
        try ledger.record(edit(at: noon.addingTimeInterval(-31 * 86_400)), ticket: ticket)
        for index in 0..<450 { try ledger.record(edit(raw: "r\(index)"), ticket: ticket) }
        ledger.trim(now: noon)
        XCTAssertEqual(ledger.edits.count, YapTapeEditLedger.maxEdits)
        XCTAssertEqual(ledger.edits.last?.rawHeardText, "r449")
        // Recorded twice is recorded once.
        let last = try XCTUnwrap(ledger.edits.last)
        try ledger.record(last, ticket: ticket)
        XCTAssertEqual(ledger.edits.count, YapTapeEditLedger.maxEdits)
    }

    func testTheFileIsProtected() throws {
        _ = try recorded(edit())
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        // The Mac the tests run on does not have to support protection classes.
        if let kind = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(kind, .completeUnlessOpen)
        }
    }

    func testADamagedFileIsAnEmptyLedgerAndADamagedEditIsOneEdit() throws {
        let good = try recorded(edit()), bad = try recorded(edit(5, 6))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        var edits = try XCTUnwrap(json["edits"] as? [[String: Any]])
        edits[1]["span"] = ["startSeconds": 6, "endSeconds": 5]
        json["edits"] = edits
        try JSONSerialization.data(withJSONObject: json).write(to: store.fileURL)
        XCTAssertEqual(try store.tap(good.id), good)
        assertThrows(.notFound) { try self.store.tap(bad.id) }

        try Data("not json".utf8).write(to: store.fileURL)
        XCTAssertEqual(try store.edits(inClip: "clip-1"), [])
        // The ticket has to hold until the edit is recorded.
        try store.record(good, ticket: store.ticket(now: noon), now: noon)
        XCTAssertEqual(try store.tap(good.id), good)
    }

    func testAFileWithTooManyTombstonesIsCutAndVoidsItsTickets() throws {
        let ticket = try store.ticket(now: noon)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        json["deletedClips"] = (0..<2_000).map { "clip-\($0)" }
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertEqual(
            try JSONDecoder().decode(YapTapeEditLedger.self, from: data).deletedClips.count, YapTapeEditLedger.maxTombstones)
        try data.write(to: store.fileURL)
        assertThrows(.superseded) { try self.store.record(self.edit(clip: "clip-0"), ticket: ticket, now: noon) }
    }

    func testAFileThatCannotBeReadIsLeftAlone() throws {
        let edit = try recorded(edit())
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: store.fileURL.path)
        assertThrows(.unavailable) { try self.store.tap(edit.id) }
        assertThrows(.unavailable) { try self.store.punchIn(self.take(), on: edit.id, now: noon) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
        XCTAssertEqual(try store.tap(edit.id), edit)
        // A reset has to work on it all the same.
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: store.fileURL.path)
        try store.reset()
        XCTAssertEqual(try store.edits(inClip: "clip-1"), [])
    }

    func testTwoStoresNeverWriteOverEachOther() throws {
        let ticket = try store.ticket(now: noon)
        let stores = [store!, makeStore(), makeStore()]
        DispatchQueue.concurrentPerform(iterations: 30) { index in
            try? stores[index % 3].record(self.edit(raw: "r\(index)"), ticket: ticket, now: noon)
        }
        XCTAssertEqual(try store.edits(inClip: "clip-1").count, 30)
    }
}

// MARK: - No Link Is Followed

final class YapTapeEditLedgerLinkTests: XCTestCase {
    private let manager = FileManager.default
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("tape") }
    private var outside: URL { root.appendingPathComponent("outside") }

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent("yap-links-\(UUID().uuidString)")
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? manager.removeItem(at: root)
    }

    private func store(in directory: URL) -> YapTapeEditLedgerStore {
        YapTapeEditLedgerStore(directory: directory) { open }
    }

    private func link(_ url: URL, to target: URL) throws {
        try manager.createSymbolicLink(at: url, withDestinationURL: target)
    }

    /// Every call that touches the file.
    private func assertRefused(_ store: YapTapeEditLedgerStore, line: UInt = #line) {
        let calls: [(String, () throws -> Void)] = [
            ("read", { _ = try store.edits(inClip: "clip-1") }),
            ("ticket", { _ = try store.ticket(now: noon) }),
            ("delete", { try store.delete(UUID(), now: noon) }),
            ("deleteClip", { try store.deleteClip("clip-1", now: noon) }),
            ("reset", { try store.reset() }),
        ]
        for (name, call) in calls {
            XCTAssertThrowsError(try call(), name, line: line) {
                XCTAssertEqual($0 as? YapTapeLedgerError, .unavailable, name, line: line)
            }
        }
    }

    /// A ledger outside that would be read, changed or deleted if a link to it were followed.
    private func makeOutsideLedger() throws -> Data {
        let victim = store(in: outside)
        let edit = try XCTUnwrap(YapTapeEdit(
            sourceClipID: "clip-1", startSeconds: 0, endSeconds: 1, rawHeardText: "a", finalText: "b", createdAt: noon))
        try victim.record(edit, ticket: victim.ticket(now: noon), now: noon)
        return try Data(contentsOf: victim.fileURL)
    }

    func testALedgerThatIsALinkIsRefused() throws {
        let before = try makeOutsideLedger()
        let target = outside.appendingPathComponent("tape-edits.json")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let linked = store(in: folder)
        try link(linked.fileURL, to: target)
        assertRefused(linked)
        XCTAssertEqual(try Data(contentsOf: target), before)
    }

    func testALedgerThatIsADanglingLinkIsRefused() throws {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let linked = store(in: folder), target = outside.appendingPathComponent("new.json")
        try link(linked.fileURL, to: target)
        assertRefused(linked)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
    }

    func testALockThatIsALinkIsRefused() throws {
        for exists in [true, false] {
            let directory = root.appendingPathComponent("lock-\(exists)"), target = outside.appendingPathComponent("lock-\(exists)")
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            if exists { try Data("mine".utf8).write(to: target) }
            try link(directory.appendingPathComponent("tape-edits.lock"), to: target)
            assertRefused(store(in: directory))
            XCTAssertEqual(try? Data(contentsOf: target), exists ? Data("mine".utf8) : nil)
        }
    }

    func testAPreparedFileThatIsALinkIsNotWrittenInto() throws {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = outside.appendingPathComponent("prepared")
        try link(folder.appendingPathComponent("tape-edits.json.tmp"), to: target)
        XCTAssertThrowsError(try store(in: folder).ticket(now: noon))
        XCTAssertFalse(manager.fileExists(atPath: target.path))
    }

    func testALinkAnywhereAboveTheLedgerIsRefused() throws {
        let before = try makeOutsideLedger()
        try link(folder, to: outside)
        assertRefused(store(in: folder))
        // One further up, with the folder itself real, and one with it still to be made.
        try manager.createDirectory(at: outside.appendingPathComponent("deep"), withIntermediateDirectories: true)
        assertRefused(store(in: folder.appendingPathComponent("deep")))
        assertRefused(store(in: folder.appendingPathComponent("new")))
        let dangling = root.appendingPathComponent("dangling")
        try link(dangling, to: root.appendingPathComponent("nowhere"))
        assertRefused(store(in: dangling))
        assertRefused(store(in: dangling.appendingPathComponent("new")))

        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("tape-edits.json")), before)
        XCTAssertFalse(manager.fileExists(atPath: outside.appendingPathComponent("new").path))
        XCTAssertFalse(manager.fileExists(atPath: root.appendingPathComponent("nowhere").path))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: outside.appendingPathComponent("deep").path), [])
    }

    func testOnlyAPlainFileOfASaneSizeIsRead() throws {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = store(in: folder)
        XCTAssertEqual(mkfifo(store.fileURL.path, 0o600), 0)
        assertRefused(store)
        try manager.removeItem(at: store.fileURL)
        try manager.createDirectory(at: store.fileURL, withIntermediateDirectories: false)
        assertRefused(store)
        try manager.removeItem(at: store.fileURL)

        let large = Data(repeating: 0x20, count: YapTapeEditLedgerStore.maxFileBytes + 1)
        try large.write(to: store.fileURL)
        XCTAssertThrowsError(try store.ticket(now: noon))
        XCTAssertEqual(try Data(contentsOf: store.fileURL).count, large.count, "not written over")
        try store.reset()
        XCTAssertNoThrow(try store.ticket(now: noon))
    }

    func testOnlyTheSystemsOwnLinksAreRewritten() {
        func path(_ path: String) -> String? { YapNoFollowFolder.checkedPath(URL(fileURLWithPath: path, isDirectory: true)) }
        XCTAssertEqual(path("/var/a/b"), "/private/var/a/b")
        XCTAssertEqual(path("/tmp"), "/private/tmp")
        XCTAssertEqual(path("/varfoo/a"), "/varfoo/a")
        XCTAssertEqual(path("/tmpfoo"), "/tmpfoo")
        XCTAssertEqual(path("/Users/var/a"), "/Users/var/a")
        XCTAssertEqual(path("/private/var/a"), "/private/var/a")
        XCTAssertNil(YapNoFollowFolder.checkedPath(URL(string: "file:///var/a/../b")!))
        XCTAssertNil(YapNoFollowFolder.checkedPath(URL(string: "https://example.com/a")!))
    }

    /// They read as `.`, `..` or nothing.
    private let disguisedDots = [
        "%CC%81.", ".%CC%81", ".%E2%80%8D.", "%E2%80%8B..", "%E2%80%8B.", "..%E2%80%8F", ".%C2%AD.", "%EF%BB%BF..", ".%EF%B8%8F.",
        "%E2%80%AE..", ".%E2%81%A0", ".%E2%81%A5.", "%E1%A0%8E..", "%E3%85%A4..", ".%F3%A0%84%80.", "%F3%A0%80%81..", "..%01", ".%7F.",
        "%E2%80%A8..", "%E2%80%8B%CC%81.%E2%80%8D", "%E2%80%8B", "%CC%81", "%E2%80%8D%EF%B8%8F",
    ]

    func testAFileNameThatReadsAsDotsOrNothingIsRefused() throws {
        for path in ["file:///tmp/%CC%81.", "file:///tmp/.%E2%80%8D.", "file:///tmp/%E2%80%8B.."] {
            XCTAssertNil(YapNoFollowFolder.checkedPath(try XCTUnwrap(URL(string: path))), path)
        }
        let folder = try YapNoFollowFolder(root, creating: false)
        for name in try [".", "..", ""] + disguisedDots.map({ try XCTUnwrap($0.removingPercentEncoding) }) {
            let calls: [() throws -> Void] = [
                { _ = try folder.contents(of: name, maxBytes: 9) }, { try folder.remove(name) },
                { try folder.replace(name, with: Data("1".utf8), maxBytes: 9, temporaryName: "t") },
                { try folder.replace("x", with: Data("1".utf8), maxBytes: 9, temporaryName: name) },
                { try folder.holdingLock(name) { XCTFail("ran without a lock") } },
            ]
            for (index, call) in calls.enumerated() {
                XCTAssertThrowsError(try call(), "\(name.debugDescription) \(index)") {
                    XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused, "\(name.debugDescription) \(index)")
                }
            }
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), ["outside"], "nothing was made")
    }

    func testAPathThatHidesSomethingIsRefused() throws {
        func hostile(in folder: String) -> [(String, URL?)] {
            let base = URL(string: "file://\(folder)/a/")!
            return [
                ("a zero", URL(fileURLWithPath: folder + "/\0foo")), ("a coded zero", URL(string: "file://\(folder)/%00foo")),
                ("a zero added later", URL(fileURLWithPath: folder).appendingPathComponent("\0foo")),
                ("not text", URL(string: "file://\(folder)/%FFfoo")), ("coded slashes", URL(string: "file://\(folder)/a%2F..%2Fb")),
                ("one coded slash", URL(string: "file://\(folder)/a%2fb")), ("coded dots", URL(string: "file://\(folder)/%2e%2E/b")),
                ("up from the base", URL(string: "../b", relativeTo: base)),
                ("a path up from the base", URL(fileURLWithPath: "../b", relativeTo: base)),
                ("up inside the base", URL(string: "b", relativeTo: URL(string: "file://\(folder)/a/../c/"))),
                ("an accent after the slash", URL(fileURLWithPath: folder + "/a/../\u{0301}escape")),
                ("a coded accent", URL(string: "file://\(folder)/a/../%CC%81escape")),
                ("coded dots and an accent", URL(string: "file://\(folder)/a/%2E./%CC%81e")),
                ("an accent before the dots", URL(string: "file://\(folder)/%CC%81../x")),
                ("one between the dots", URL(string: "file://\(folder)/.%CC%81./x")),
                ("one after the dots", URL(string: "file://\(folder)/..%CC%81/x")),
                ("one before the last dots", URL(string: "file://\(folder)/x/%CC%81..")),
                ("a spacing and an enclosing mark", URL(string: "file://\(folder)/%E0%A4%83..%E2%83%9D/x")),
                ("one not coded", URL(fileURLWithPath: folder + "/\u{0301}../x")),
                ("one dot", URL(string: "file://\(folder)/./x")), ("one coded dot", URL(string: "file://\(folder)/%2E/x")),
            ] + disguisedDots.flatMap { name in
                [("\(name) last", URL(string: "file://\(folder)/\(name)")), ("\(name) inside", URL(string: "file://\(folder)/\(name)/x"))]
            }
        }
        XCTAssertNil(YapNoFollowFolder.checkedPath(try XCTUnwrap(URL(string: "file:///private/tmp/%CC%81../x"))))
        for (name, url) in hostile(in: "/tmp") {
            XCTAssertNil(YapNoFollowFolder.checkedPath(try XCTUnwrap(url, name)), name)
        }
        for (name, url) in hostile(in: root.path) {
            let url = try XCTUnwrap(url, name)
            XCTAssertThrowsError(try YapNoFollowFolder(url, creating: true), name) {
                XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused, name)
            }
            XCTAssertThrowsError(try YapNoFollowFolder.containing(url, creating: true), name) {
                XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused, name)
            }
        }
        assertRefused(store(in: root.appendingPathComponent("\0tape")))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), ["outside"], "nothing was made")
    }

    func testAnUnusualButHonestPathIsKept() throws {
        for path in ["/a b/caf\u{E9}/x?#;%41", "/a/..b/c..", "/a/\u{0301}x", "/a/\u{0301}...", "/a/\u{0301}.x", "/a%2F..%2Fb", "/a/.\u{200B}x", "/a/\u{1F469}\u{200D}\u{1F4BB}/\u{2764}\u{FE0F}"] {
            let checked = YapNoFollowFolder.checkedPath(URL(fileURLWithPath: path, isDirectory: true))
            XCTAssertEqual(checked, path)
        }
        XCTAssertEqual(YapNoFollowFolder.checkedPath(URL(string: "b/c", relativeTo: URL(string: "file:///tmp/a/"))!), "/private/tmp/a/b/c")
        let (folder, name) = try YapNoFollowFolder.containing(root.appendingPathComponent("new/\u{0301}x.json"), creating: true)
        try folder.replace(name, with: Data("1".utf8), maxBytes: 9, temporaryName: "t")
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.appendingPathComponent("new").path).count, 1)
        XCTAssertEqual(try folder.contents(of: name, maxBytes: 9), Data("1".utf8))
    }

    // MARK: What Is Not Just a Lock

    private func protectionClass(_ url: URL) -> Int32 {
        let file = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        defer { close(file) }
        return fcntl(file, F_GETPROTECTIONCLASS)
    }

    /// By a second name the lock could be the ledger itself, which would lose its protection.
    func testALockThatIsAnotherNameOfTheLedgerIsRefused() throws {
        let store = store(in: folder), lock = folder.appendingPathComponent("tape-edits.lock")
        _ = try store.ticket(now: noon)
        let ledger = Darwin.open(store.fileURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertEqual(fcntl(ledger, F_SETPROTECTIONCLASS, YapNoFollowFolder.completeUnlessOpen), 0)
        close(ledger)
        let before = try Data(contentsOf: store.fileURL), protection = protectionClass(store.fileURL)
        XCTAssertEqual(protection, YapNoFollowFolder.completeUnlessOpen, "or a change of it would not show")
        try manager.removeItem(at: lock)
        try manager.linkItem(at: store.fileURL, to: lock)

        XCTAssertThrowsError(try YapNoFollowFolder(folder, creating: false).holdingLock("tape-edits.lock") { XCTFail("ran without a lock") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused)
        }
        assertRefused(store)
        XCTAssertEqual(protectionClass(store.fileURL), protection)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)

        try manager.removeItem(at: lock)
        XCTAssertNoThrow(try store.ticket(now: noon))
    }

    func testOnlyAnEmptyFileWithOneNameIsALock() throws {
        let opened = try YapNoFollowFolder(root, creating: false)
        let full = root.appendingPathComponent("full"), linked = root.appendingPathComponent("linked")
        try Data("mine".utf8).write(to: full)
        try Data().write(to: linked)
        try manager.linkItem(at: linked, to: root.appendingPathComponent("other"))
        XCTAssertEqual(mkfifo(root.appendingPathComponent("pipe").path, 0o600), 0)
        for url in [full, linked] {
            let file = Darwin.open(url.path, O_RDWR | O_CLOEXEC)
            XCTAssertEqual(fcntl(file, F_SETPROTECTIONCLASS, YapNoFollowFolder.completeUnlessOpen), 0)
            close(file)
        }
        for name in ["full", "linked", "other", "pipe"] {
            XCTAssertThrowsError(try opened.holdingLock(name) { XCTFail("ran without a lock") }, name) {
                XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused, name)
            }
        }
        for url in [full, linked] { XCTAssertEqual(protectionClass(url), YapNoFollowFolder.completeUnlessOpen) }
        XCTAssertEqual(try Data(contentsOf: full), Data("mine".utf8))
    }

    /// It was a lock when it was opened, and is another file's second name once it is had.
    func testALockThatIsLinkedWhileWaitingIsRefused() throws {
        let opened = try YapNoFollowFolder(root, creating: false), time = TestClock()
        let url = root.appendingPathComponent("lock"), letGo = try holdLock(url)
        time.onSleep = { _ in
            guard time.sleeps.count == 1 else { return }
            Darwin.link(url.path, self.root.appendingPathComponent("other").path)
            letGo()
        }
        XCTAssertThrowsError(try opened.holdingLock("lock", timeout: 0.2, clock: time.clock) { XCTFail("ran without a lock") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused)
        }
    }

    // MARK: Waiting for the Lock

    /// Holds the lock the way another process would, by a descriptor of its own. Lets go after ten
    /// seconds, so that a wait without an end fails the test and does not hang it.
    private func holdLock(_ url: URL) throws -> () -> Void {
        let file = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(file, 0)
        XCTAssertEqual(flock(file, LOCK_EX | LOCK_NB), 0)
        let release = DispatchWorkItem { close(file) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: release)
        return {
            // Unless it was let go by itself.
            guard release.wait(timeout: .now()) == .timedOut else { return }
            release.cancel()
            close(file)
        }
    }

    func testALockThatIsNeverLetGoIsNotWaitedForWithoutEnd() throws {
        let folder = try YapNoFollowFolder(root, creating: false)
        let letGo = try holdLock(root.appendingPathComponent("lock"))
        for timeout in [0.2, 0, -1, .nan] {
            XCTAssertThrowsError(try folder.holdingLock("lock", timeout: timeout) { XCTFail("ran without the lock") }) {
                XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .lockTimeout)
            }
        }
        letGo()
        XCTAssertEqual(try folder.holdingLock("lock", timeout: 0) { 7 }, 7, "free, it is had at the first try")
        XCTAssertEqual(try folder.holdingLock("lock", timeout: 0) { 8 }, 8, "and let go again")
    }

    func testALockThatIsLetGoInTimeIsHad() throws {
        let folder = try YapNoFollowFolder(root, creating: false)
        let letGo = try holdLock(root.appendingPathComponent("lock"))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2, execute: letGo)
        XCTAssertEqual(try folder.holdingLock("lock", timeout: 30) { 7 }, 7)
    }

    /// Let go after 350 ms, it is not had by who would wait 200.
    func testALockThatIsLetGoTooLateIsNotHad() throws {
        let folder = try YapNoFollowFolder(root, creating: false)
        let letGo = try holdLock(root.appendingPathComponent("lock"))
        let released = expectation(description: "released")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
            letGo()
            released.fulfill()
        }
        XCTAssertThrowsError(try folder.holdingLock("lock", timeout: 0.2) { XCTFail("ran too late") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .lockTimeout)
        }
        wait(for: [released], timeout: 30)
    }

    /// A clock that only moves when it is told to, or slept by.
    private final class TestClock {
        var now: UInt64 = 1_000_000_000
        var sleeps: [useconds_t] = []
        var onSleep: (useconds_t) -> Void = { _ in }
        var clock: YapNoFollowFolder.Clock {
            YapNoFollowFolder.Clock(now: { self.now }, sleep: {
                self.sleeps.append($0)
                self.now += UInt64($0) * 1000
                self.onSleep($0)
            })
        }
    }

    /// A busy Mac can wake the one who waits long after it asked to be. By then the lock is free.
    func testALockThatComesFreeWhileOversleepingIsNotHad() throws {
        let folder = try YapNoFollowFolder(root, creating: false), time = TestClock()
        let letGo = try holdLock(root.appendingPathComponent("lock"))
        time.onSleep = { _ in
            guard time.sleeps.count == 3 else { return }
            letGo()
            time.now += 350_000_000
        }
        XCTAssertThrowsError(try folder.holdingLock("lock", timeout: 0.2, clock: time.clock) { XCTFail("ran too late") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .lockTimeout)
        }
        XCTAssertEqual(time.sleeps.count, 3)
        XCTAssertEqual(try folder.holdingLock("lock", timeout: 0) { 7 }, 7, "nothing was left locked")
    }

    /// The time can also pass between the last look at the clock and having the lock.
    func testALockThatIsHadAfterTheDeadlineIsLetGo() throws {
        let folder = try YapNoFollowFolder(root, creating: false)
        var looks: UInt64 = 0
        let clock = YapNoFollowFolder.Clock(now: { looks += 1; return looks * 300_000_000 }, sleep: { _ in XCTFail("it was free") })
        XCTAssertThrowsError(try folder.holdingLock("lock", timeout: 0.2, clock: clock) { XCTFail("ran too late") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .lockTimeout)
        }
        XCTAssertEqual(try folder.holdingLock("lock", timeout: 0) { 7 }, 7, "nothing was left locked")
    }

    func testNoWaitGoesPastTheDeadline() throws {
        let folder = try YapNoFollowFolder(root, creating: false), time = TestClock()
        let letGo = try holdLock(root.appendingPathComponent("lock"))
        defer { letGo() }
        XCTAssertThrowsError(try folder.holdingLock("lock", timeout: 0.2, clock: time.clock) { XCTFail("ran without the lock") })
        XCTAssertEqual(time.sleeps, [1000, 2000, 4000, 8000, 16000, 32000, 50000, 50000, 37000])
    }

    /// Whoever comes later locks the file that is there now, so a lock on the old one is worth nothing.
    func testALockFileThatWasReplacedIsNotTheLock() throws {
        let folder = try YapNoFollowFolder(root, creating: false), time = TestClock()
        let url = root.appendingPathComponent("lock"), letGoOld = try holdLock(url)
        var letGoNew: (() -> Void)?
        time.onSleep = { _ in
            guard letGoNew == nil else { return }
            unlink(url.path)
            letGoNew = try? self.holdLock(url)
            letGoOld()
        }
        XCTAssertThrowsError(try folder.holdingLock("lock", timeout: 0.2, clock: time.clock) { XCTFail("ran while the new one was held") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .lockTimeout)
        }
        try XCTUnwrap(letGoNew)()
        XCTAssertEqual(try folder.holdingLock("lock", timeout: 0) { 7 }, 7)
    }

    func testALockFileThatWasDeletedIsMadeAgain() throws {
        let folder = try YapNoFollowFolder(root, creating: false), time = TestClock()
        let url = root.appendingPathComponent("lock"), letGo = try holdLock(url)
        time.onSleep = { _ in
            guard time.sleeps.count == 1 else { return }
            unlink(url.path)
            letGo()
        }
        try folder.holdingLock("lock", timeout: 0.2, clock: time.clock) {
            let other = Darwin.open(url.path, O_RDWR | O_CLOEXEC)
            defer { close(other) }
            XCTAssertGreaterThanOrEqual(other, 0)
            XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), -1, "the one that is there now is held")
        }
    }

    func testALedgerThatIsHeldSaysSoAndIsLeftAlone() throws {
        let store = store(in: folder)
        store.lockTimeout = 0.1
        let edit = try XCTUnwrap(YapTapeEdit(
            sourceClipID: "clip-1", startSeconds: 0, endSeconds: 1, rawHeardText: "a", finalText: "b", createdAt: noon))
        let ticket = try store.ticket(now: noon)
        try store.record(edit, ticket: ticket, now: noon)
        let before = try Data(contentsOf: store.fileURL)
        let letGo = try holdLock(folder.appendingPathComponent("tape-edits.lock"))
        for call in [
            { _ = try store.tap(edit.id) }, { _ = try store.ticket(now: noon) }, { try store.delete(edit.id, now: noon) },
            { try store.reset() },
        ] as [() throws -> Void] {
            XCTAssertThrowsError(try call()) { XCTAssertEqual($0 as? YapTapeLedgerError, .busy) }
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
        letGo()
        XCTAssertEqual(try store.tap(edit.id), edit)
    }

    func testManyMakingTheLockAtOnceAllGetIt() throws {
        for round in 0..<20 {
            let directory = root.appendingPathComponent("race-\(round)")
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let failures = Failures()
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let store = self.store(in: directory)
                // Eight wait in line, on a Mac that may be busy.
                store.lockTimeout = 30
                do { _ = try store.ticket(now: noon) } catch { failures.add(error) }
            }
            XCTAssertEqual(failures.count, 0)
        }
    }

    private final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var errors: [Error] = []
        func add(_ error: Error) { lock.withLock { errors.append(error) } }
        var count: Int { lock.withLock { errors.count } }
    }
}

// MARK: - One Line That Closes Itself

final class YapPromiseFilterTests: XCTestCase {
    private func only(_ text: String, knownNames: [String] = []) -> YapPromiseFilter.Match? {
        let found = YapPromiseFilter.promises(in: text, knownNames: knownNames)
        XCTAssertEqual(found.count, 1, text)
        return found.first
    }

    func testKeepsARealPromiseAndReadsWhoWhatAndWhen() {
        let deck = only("Yeah, I'll send the pricing deck to Alex by Friday.")
        XCTAssertEqual(deck?.text, "I'll send the pricing deck to Alex by Friday")
        XCTAssertEqual(deck?.verb, "send")
        XCTAssertEqual(deck?.recipient, "Alex")
        XCTAssertEqual(deck?.deliverable, "the pricing deck")
        XCTAssertEqual(deck?.deliverableWords, ["pricing", "deck"])
        XCTAssertEqual(deck?.due, "by Friday")
        XCTAssertEqual(only("I'll send Alex the deck")?.recipient, "Alex")
        XCTAssertEqual(only("I'll call my manager")?.recipient, "my manager")
        XCTAssertEqual(only("I will follow up with Priya about the invoices")?.deliverableWords, ["invoice"])
        XCTAssertEqual(only("i'll text sam", knownNames: ["Sam Lee"])?.recipient, "sam")
        XCTAssertEqual(only("I’m going to fix the build tonight")?.due, "tonight")
    }

    func testEveryLeadThatCounts() {
        for spoken in [
            "I'll send the deck to Alex", "I’ll send the deck to Alex", "I will send the deck to Alex",
            "I'm going to send the deck to Alex", "I am going to send the deck to Alex", "I'm gonna send the deck to Alex",
            "Let me send the deck to Alex", "I can send the deck to Alex", "I'll get back to Alex", "I'll just quickly email Alex",
        ] {
            _ = only(spoken)
        }
    }

    func testWhenIsAnyConcreteTime() {
        for due in [
            "today", "tonight", "tomorrow", "tomorrow morning", "by Monday", "on Friday", "next week", "this afternoon",
            "after lunch", "at 5", "by 5:30", "at 5 pm", "by EOD", "by the end of the week", "in two hours", "on March 3rd",
            "in ten minutes", "before the call", "by noon",
        ] {
            XCTAssertEqual(only("I'll check the numbers \(due)")?.due, due)
        }
        for vague in ["later", "soon", "at some point", "in a minute", "in a sec", "when I can", "eventually"] {
            XCTAssertEqual(YapPromiseFilter.promises(in: "I'll check the numbers \(vague)"), [], vague)
        }
    }

    func testLeavesOutWhatIsNotAPromise() {
        for spoken in [
            // Nothing to hold anyone to.
            "I'll check it later", "I'll do it", "Let me see", "Let me think about it", "I'll check the weather",
            "I'll send it to you", "I'll get back to you", "I'll send the link", "I'll grab a coffee", "I'll order lunch",
            "Let me know tomorrow", "I'll be there tomorrow", "I can see that tomorrow", "I can check that tomorrow",
            // Questions, whether or not they are phrased as one.
            "Should I send the deck to Alex?", "I'll send the deck to Alex tomorrow?", "Can I send the deck to Alex",
            // Hypotheticals and hedges.
            "If I finish early, I'll send the deck to Alex", "I'll send the deck to Alex if they want it",
            "Maybe I'll send the deck to Alex", "I'll probably send the deck to Alex", "Perhaps I'll call Alex tomorrow",
            "I might send the deck to Alex", "I would send the deck to Alex", "I'll send the deck to Alex unless it rains",
            "I don't think I'll finish the report today", "I doubt I'll finish the report today",
            "I'll send the deck to Alex tomorrow, never mind",
            // Other people, and other people's words.
            "He'll send it", "He'll send the deck to Alex tomorrow", "She will send the deck to Alex", "They'll fix the build today",
            "We'll fix the build today", "Alex will send the invoice tomorrow", "She said I'll send the deck to Alex",
            "he's like I'll fix the build tonight", "I told them I'll send the deck tomorrow",
            // Duties, not promises.
            "I need to send the deck to Alex", "I should send the deck to Alex", "Remind me to call Alex", "I have to pay rent today",
        ] {
            XCTAssertEqual(YapPromiseFilter.promises(in: spoken), [], spoken)
        }
    }

    func testAHedgeAnywhereMakesItNoPromise() {
        for spoken in [
            "Maybe, I'll send the deck to Alex.", "Maybe I'll send the deck to Alex.", "I'll send the deck to Alex, maybe.",
            "I'll send the deck to Alex maybe tomorrow.", "I'll send the deck, probably, to Alex.",
            "I'll send the deck to Alex tomorrow, probably.", "Perhaps, tomorrow, I'll send the deck to Alex.",
            "I'll send the deck to Alex, I think.", "I guess I'll send the deck to Alex.", "I'm not sure, but I'll send the deck to Alex.",
            "I'll send the deck to Alex, hopefully.", "I'll send the deck to Alex. Maybe.", "Maybe. I'll send the deck to Alex.",
        ] {
            XCTAssertEqual(YapPromiseFilter.promises(in: spoken), [], spoken)
        }
    }

    func testAPromiseThatIsCalledOffIsNone() {
        for tail in [
            ", but I won't.", " but I won't.", ", but I will not.", ", but I can't.", ", but I'm not going to.", ", actually never mind.",
            ", actually no.", ", actually, no.", ", actually I won't.", ", never mind.", ", cancel that.", ", scratch that.",
            ", forget it.", ", no wait, cancel that.", ", or not.", ", actually not.", ", not really.", ", just kidding.",
            ", on second thought no.", ", then again I won't.", ", I won't.", ", but I changed my mind.",
            ", but I'm not going to.", ", but don't count on it.", ", but I don't think I will.", ". Wait, no.",
            ", but we won't.", ", but I'm not.", ", I can't.", ", I won't do it.", ", I can't today.",
            ". Actually, no.", ". Never mind.", "... no, cancel that.", ". But I won't.", ". Scratch that.",
        ] {
            XCTAssertEqual(YapPromiseFilter.promises(in: "I'll send the deck to Alex" + tail), [], tail)
        }
        // What is called off is what came before it.
        XCTAssertEqual(
            YapPromiseFilter.promises(in: "I'll call Sam, actually never mind, I'll send the deck to Alex.").map(\.recipient), ["Alex"])
    }

    func testWhatOnlyLooksLikeAHedgeKeepsThePromise() {
        for spoken in [
            "I'll send the deck to Alex, but not the invoice.", "I'll send the deck to Alex, no problem.",
            "No, I'll send the deck to Alex.", "I'll send the deck to Alex. No worries.",
            "I'll send the deck to Alex. I didn't call Sam.",
            "I'll send the deck to Alex, but I don't have the numbers yet.", "I'll send the deck to Alex. Wait, what time is it?",
            "I'll send the deck to Alex, no matter what.", "I'll review the draft tonight, I think it's close.",
        ] {
            _ = only(spoken)
        }
    }

    func testSentencesEndWhereTheyDid() {
        func texts(_ text: String) -> [String] { YapPromiseFilter.sentences(in: text).map(\.text) }
        XCTAssertEqual(texts("One.  Two!? (Three.) v1.2 at yap.app\nFour"), ["One.", "Two!?", "(Three.)", "v1.2 at yap.app", "Four"])
        XCTAssertEqual(texts("He said \u{201C}go.\u{201D} We went"), ["He said \u{201C}go.\u{201D}", "We went"])
        XCTAssertEqual(texts(" \n . ?! \n"), [])
        let text = "Nice 👍🏽 deck.  Next one."
        let second = YapPromiseFilter.sentences(in: text)[1]
        XCTAssertEqual((text as NSString).substring(from: second.utf16Offset), "Next one.")
    }

    /// The CPU time of this thread, so that a busy Mac does not count. The best of a few runs.
    private func milliseconds(runs: Int = 5, _ body: () -> Void) -> Double {
        (0..<runs).map { _ in
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            body()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        }.min()!
    }

    func testRepeatedPunctuationTakesNoTime() {
        for unit in [".", "!", "?", ".\"", "\u{201D}", ")", ".)", "...x", "\n", " ", ". "] {
            for count in [2_000, 20_000] {
                let run = String(repeating: unit, count: count / unit.utf16.count - 1)
                // With a letter right behind it the run ends no sentence. That is the slow one.
                for text in [run, run + "x"] {
                    let spent = milliseconds { _ = YapPromiseFilter.promises(in: text) }
                    XCTAssertLessThan(spent, 5, "\(count) units of \(unit.debugDescription), then \(text.suffix(1))")
                }
            }
        }
    }

    /// Inside one sentence, where the patterns run. Each fills the longest turn there is.
    func testNothingInsideASentenceTakesLong() {
        for (opening, unit) in [
            ("I'll send", " "), ("I'll send ", " ,"), ("I sent", " "), ("I'll send the deck to Alex", " and"), ("", "the "), ("", "i "),
            ("", "I'll send "), ("", "sent "), ("", "i just "), ("", "but "), ("", "oh "), ("the ", "a"), ("I'll send to ", "Aa "),
        ] {
            let sentence = opening + String(repeating: unit, count: 560 / unit.utf16.count) + " x. "
            let text = String(repeating: sentence, count: 20_000 / sentence.utf16.count)
            let spent = milliseconds(runs: 1) {
                for sentence in YapPromiseFilter.sentences(in: text) {
                    _ = YapPromiseFilter.promises(inSentence: sentence.text)
                    _ = YapPromiseCompletion.completions(inSentence: sentence.text, knownNames: [])
                }
            }
            XCTAssertLessThan(spent, 2_000, (opening + unit).debugDescription)
        }
    }

    func testCheckingIfIsNotAnIf() {
        XCTAssertEqual(only("I'll check if the build is ready tomorrow")?.verb, "check")
        XCTAssertEqual(only("I'll ask Alex if the deck is ready")?.recipient, "Alex")
    }

    func testAPromiseEndsWhereTheReasonStarts() {
        XCTAssertEqual(only("I'll fix the build tonight because it keeps failing")?.text, "I'll fix the build tonight")
        XCTAssertEqual(only("She said the build is broken, I'll fix the build tonight")?.text, "I'll fix the build tonight")
        XCTAssertEqual(
            YapPromiseFilter.promises(in: "I'll send the deck to Alex and I'll book the flight tomorrow.").map(\.text),
            ["I'll send the deck to Alex", "I'll book the flight tomorrow"])
    }

    func testOffsetsPointAtTheWords() {
        let text = "Nice 👍🏽 deck.  See yap.app v1.2 now. Okay, I'll send the invoice to Alex."
        let match = only(text)
        let found = match.map { (text as NSString).substring(from: $0.utf16Offset) }
        XCTAssertEqual(found?.hasPrefix("I'll send the invoice"), true)
    }

    func testRunawayTextIsBounded() {
        let long = String(repeating: "I'll send the deck to Alex and ", count: 20_000)
        let start = Date()
        XCTAssertEqual(YapPromiseFilter.promises(in: long), [])
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }
}

final class YapSelfClosingPromiseEngineTests: XCTestCase {
    private var engine = YapSelfClosingPromiseEngine()

    override func setUp() {
        engine = YapSelfClosingPromiseEngine()
    }

    private func turn(
        _ text: String, by speaker: String = "You", in recording: String = "rec-1", at start: Double = 100, seconds: Double = 4,
        minutesLater: Double = 0, isOverlapped: Bool = false
    ) -> YapPromiseTurn {
        YapPromiseTurn(
            recordingID: recording, speaker: speaker, isUser: speaker == "You", text: text,
            spokenAt: noon.addingTimeInterval(start + minutesLater * 60), span: span(start, start + seconds), isOverlapped: isOverlapped)
    }

    private func isClosed(by text: String, after promise: String) -> Bool {
        engine = YapSelfClosingPromiseEngine()
        XCTAssertEqual(engine.ingest([turn(promise)], locks: open).opened.count, 1, promise)
        return !engine.ingest([turn(text, in: "rec-2", minutesLater: 60)], locks: open).closed.isEmpty
    }

    func testAPromiseIsOneLineWithTheFiveSecondsItWasMadeIn() throws {
        // Twelve words over twelve seconds. The promise starts with the fifth.
        engine.ingest([turn("That sounds good. Okay, I'll send the deck to Alex by Friday.", seconds: 12)], locks: open)
        let promise = try XCTUnwrap(engine.promises(locks: open).first)
        XCTAssertEqual(promise.text, "Send the deck to Alex by Friday")
        XCTAssertEqual(promise.recipient, "Alex")
        XCTAssertEqual(promise.source.recordingID, "rec-1")
        XCTAssertEqual(promise.source.offsetSeconds, 104, accuracy: 1e-6)
        XCTAssertEqual(promise.source.span, span(104, 109))
        XCTAssertEqual(promise.spokenAt, noon.addingTimeInterval(104))
        XCTAssertFalse(promise.id.lowercased().contains("alex"))
    }

    func testTheClipFitsTheRecording() {
        engine.ingest([turn("I'll send the deck to Alex.")], durations: ["rec-1": 102], locks: open)
        XCTAssertEqual(engine.promises(locks: open).first?.source.span, span(97, 102))
    }

    func testHearingItAgainChangesNothing() {
        XCTAssertEqual(engine.ingest([turn("I'll send the deck to Alex.")], locks: open).opened.count, 1)
        let once = engine
        XCTAssertTrue(engine.ingest([turn("I'll send the deck to Alex.")], locks: open).isEmpty)
        XCTAssertEqual(engine, once)
    }

    func testOnlyTheUsersOwnPromisesCount() {
        XCTAssertTrue(engine.ingest([turn("I'll send the deck to Sam.", by: "Alex")], locks: open).isEmpty)
    }

    func testCrossTalkIsNotAPromise() {
        let promise = "I'll send the deck to Alex."
        XCTAssertTrue(engine.ingest([turn(promise, isOverlapped: true)], locks: open).isEmpty)
        XCTAssertTrue(engine.ingest([turn(promise), turn("no the other one", by: "Alex", at: 101, seconds: 2)], locks: open).isEmpty)
        // The same seconds of another recording are not the same room.
        XCTAssertEqual(
            engine.ingest([turn(promise), turn("hello there", by: "Alex", in: "rec-9", at: 101, seconds: 2)], locks: open).opened.count, 1)
        // Turns that only touch are how people talk.
        XCTAssertEqual(
            engine.ingest([turn("I'll fix the build tonight."), turn("great", by: "Alex", at: 103.8, seconds: 1)], locks: open).opened.count, 1)
    }

    func testClosesWhenItIsDone() {
        for (promise, done) in [
            ("I'll send the deck to Alex.", "Just sent the deck to Alex."),
            ("I'll send the deck to Alex.", "Okay, I shared the deck."),
            ("I'll send the deck to Alex.", "I've already sent it to Alex."),
            ("I'll send the deck to Alex.", "The deck has been sent to Alex."),
            ("I'll pay the invoice tomorrow.", "Done with the invoice."),
            ("I'll pay the invoice tomorrow.", "The invoice is done."),
            ("I'm going to merge Build 12 tonight.", "Merged Build 12."),
            ("I'll call Alex tomorrow.", "I talked to Alex."),
            ("I'll get back to Alex tomorrow.", "Emailed Alex."),
            ("I'll send my manager the report.", "Sent the report to my manager."),
        ] {
            XCTAssertTrue(isClosed(by: done, after: promise), "\(promise) / \(done)")
        }
    }

    func testStaysOpenWhenItIsNotDoneOrSomethingElseIs() {
        let deck = "I'll send the pricing deck to Alex."
        for (promise, said) in [
            (deck, "I haven't sent the pricing deck to Alex."), (deck, "Did I send the pricing deck to Alex?"),
            (deck, "I sent the pricing deck to Alex?"), (deck, "I almost sent the pricing deck to Alex."),
            (deck, "Once I've sent the pricing deck to Alex we can go."), (deck, "I will have sent the pricing deck to Alex."),
            (deck, "I need to get the pricing deck finished."), (deck, "I think I sent the pricing deck."),
            (deck, "Sent the pricing deck to Sam."), (deck, "Just sent the sales deck to Alex."), (deck, "Sent the invoice to Alex."),
            (deck, "I reviewed the pricing deck."), (deck, "Sam sent the pricing deck to Alex."),
            (deck, "She came by and sent the pricing deck to Alex."), (deck, "Done with lunch."), (deck, "I talked to Alex."),
            ("I'm going to merge Build 12 tonight.", "Merged Build 11."), ("I'm going to merge Build 12 tonight.", "Merged the build."),
            ("I'll call Alex tomorrow.", "I called Sam."), ("I'll call Alex tomorrow.", "Sent the deck to Alex."),
        ] {
            XCTAssertFalse(isClosed(by: said, after: promise), "\(promise) / \(said)")
        }
    }

    func testAnythingInDoubtClosesNothing() {
        let deck = "I'll send the deck to Alex."
        XCTAssertTrue(isClosed(by: "I sent the deck to Alex.", after: deck))
        for said in [
            "I sent the deck to Alex, or maybe I didn't.", "I'm not sure, but I sent the deck to Alex.",
            "I sent the deck to Alex, I think.", "I sent the deck to Alex, actually no.", "I sent the deck to Alex, but it failed.",
            "I sent the deck to Alex, but it bounced.", "I sent the deck to Alex, not really.",
            // The same, said another way.
            "Maybe I sent the deck to Alex.", "I think I sent the deck to Alex.", "I sent the deck to Alex, probably.",
            "I sent the deck to Alex, but it didn't go through.", "I sent the deck to Alex, but he never got it.",
            "I sent the deck to Alex, wait, no.", "I sent the deck to Alex, just kidding.", "I sent the deck to Alex by mistake.",
            "I sent the wrong deck to Alex.", "I might have sent the deck to Alex.", "I sent the deck to Alex, if I remember right.",
            "The deck was sent to Alex, but it bounced.", "The deck was sent to Alex, I think.",
            // Nothing says which of the two the "didn't" is about, so nothing closes.
            "I didn't call him, but I sent the deck.",
            // In a sentence of its own.
            "I sent the deck to Alex. Actually, no.", "I sent the deck to Alex. Or maybe I didn't.", "I sent the deck to Alex... I think.",
            "I sent the deck to Alex. It bounced.", "I sent the deck to Alex. But it failed.", "I sent the deck to Alex. Not really.",
        ] {
            XCTAssertFalse(isClosed(by: said, after: deck), said)
        }
        for said in [
            "No, I sent the deck to Alex.", "I sent the deck to Alex, no problem.", "I sent the deck to Alex. I didn't call Sam.",
            "I sent the deck to Alex, but let me know if you want it too.",
        ] {
            XCTAssertTrue(isClosed(by: said, after: deck), said)
        }
    }

    func testAnActionThatFailedClosesNothing() {
        engine.ingest([turn("I'm going to merge Build 12 tonight.")], locks: open)
        for text in ["Merged Build 12, but it was reverted", "Merged Build 12. It failed."] {
            let action = YapResolvedAction(id: text, text: text, resolvedAt: noon.addingTimeInterval(7_200))
            XCTAssertTrue(engine.ingest(action, locks: open).isEmpty, text)
        }
    }

    // MARK: Reading It Back

    private func json(_ engine: YapSelfClosingPromiseEngine) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(engine)) as? [String: Any])
    }

    private func read(_ json: [String: Any]) throws -> YapSelfClosingPromiseEngine {
        try JSONDecoder().decode(YapSelfClosingPromiseEngine.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testAMadeUpFileCannotHoldMoreThanTheEngineDoes() throws {
        engine.ingest([turn("I'll send the deck to Alex.")], locks: open)
        var hostile = try json(engine)
        let promise = try XCTUnwrap((hostile["stored"] as? [[String: Any]])?.first)
        hostile["stored"] = (0..<201).map { index -> [String: Any] in
            var copy = promise
            copy["id"] = "promise-\(index)"
            copy["rejectedEvidence"] = (0..<25).map { "evidence-\($0)" }
            return copy
        }
        hostile["dismissed"] = (0..<700).map { "dismissed-\($0)" }
        hostile["forgottenRecordings"] = (0..<700).map { "gone-\($0)" }
        let held = try json(read(hostile))
        let stored = try XCTUnwrap(held["stored"] as? [[String: Any]])
        XCTAssertEqual(stored.count, YapSelfClosingPromiseEngine.maxPromises)
        XCTAssertEqual(stored.last?["id"] as? String, "promise-200", "the newest are the ones that stay")
        XCTAssertEqual((stored[0]["rejectedEvidence"] as? [String])?.count, YapPromise.maxRejectedEvidence)
        XCTAssertEqual((stored[0]["rejectedEvidence"] as? [String])?.last, "evidence-24")
        XCTAssertEqual((held["dismissed"] as? [String])?.count, YapSelfClosingPromiseEngine.maxRemembered)
        XCTAssertEqual((held["forgottenRecordings"] as? [String])?.last, "gone-699")
        XCTAssertEqual((held["forgottenRecordings"] as? [String])?.count, YapSelfClosingPromiseEngine.maxRemembered)
    }

    func testWhatWasLetGoStaysGoneWhenTheFileHasIt() throws {
        engine.ingest([turn("I'll send the deck to Alex."), turn("I'll fix the build tonight.", in: "rec-2", minutesLater: 1)], locks: open)
        var file = try json(engine)
        file["forgottenRecordings"] = ["rec-1"]
        XCTAssertEqual(try read(file).promises(locks: open).map(\.verb), ["fix"])
        file["dismissed"] = [engine.promises(locks: open)[1].id]
        XCTAssertEqual(try read(file).promises(locks: open), [])
    }

    func testADamagedPromiseCostsThatPromise() throws {
        engine.ingest([turn("I'll send the deck to Alex. I'll book the flight tomorrow.", seconds: 8)], locks: open)
        let good = try json(engine)
        let promises = try XCTUnwrap(good["stored"] as? [[String: Any]])
        let long = String(repeating: "a", count: 10_000)
        for (key, value) in [("text", long), ("id", long), ("verb", "explode"), ("recipient", long), ("rejectedEvidence", [long]), ("spokenAt", "x")] as [(String, Any)] {
            var damaged = good, first = promises[0]
            first[key] = value
            damaged["stored"] = [first, promises[1]]
            let kept = try read(damaged).promises(locks: open)
            if key == "rejectedEvidence" {
                XCTAssertLessThanOrEqual(kept.count, 2)
            } else {
                XCTAssertEqual(kept.map(\.verb), ["book"], key)
            }
        }
    }

    func testTooLargeAFileIsRefusedBeforeItIsRead() throws {
        engine.ingest([turn("I'll send the deck to Alex.")], locks: open)
        let data = try engine.serialized()
        XCTAssertEqual(try YapSelfClosingPromiseEngine(serialized: data), engine)
        // Good JSON all the same: only its size is wrong.
        let padded = data + Data(repeating: 0x20, count: YapSelfClosingPromiseEngine.maxSerializedBytes)
        XCTAssertThrowsError(try YapSelfClosingPromiseEngine(serialized: padded))
    }

    func testSomebodyElseOrAnEarlierTurnClosesNothing() {
        engine.ingest([turn("I'll send the deck to Alex.")], locks: open)
        XCTAssertTrue(engine.ingest([turn("Just sent the deck to Alex.", by: "Sam", minutesLater: 60)], locks: open).isEmpty)
        XCTAssertTrue(engine.ingest([turn("Just sent the deck to Alex.", in: "rec-0", minutesLater: -60)], locks: open).isEmpty)
    }

    func testClosingKeepsWhereItWasHeard() throws {
        let opened = engine.ingest([turn("I'll send the deck to Alex.")], locks: open).opened
        let change = engine.ingest([turn("Sent the deck to Alex.", in: "rec-2", at: 30, minutesLater: 60)], locks: open)
        XCTAssertEqual(change.closed, opened)
        guard case .closed(let date, let evidence) = try XCTUnwrap(engine.promises(locks: open).first).state else {
            return XCTFail("still open")
        }
        XCTAssertEqual(date, noon.addingTimeInterval(30 + 3_600))
        XCTAssertEqual(evidence.source?.recordingID, "rec-2")
        XCTAssertEqual(evidence.source?.span, span(30, 35))
    }

    func testAnActionYapKnowsOfClosesToo() {
        let opened = engine.ingest([turn("I'm going to merge Build 12 tonight.")], locks: open).opened
        let action = YapResolvedAction(id: "pr-88", text: "Merged Build 12", resolvedAt: noon.addingTimeInterval(7_200))
        XCTAssertEqual(engine.ingest(action, locks: open).closed, opened)
        XCTAssertTrue(engine.undoClose(id: opened[0]))
        XCTAssertTrue(engine.ingest(action, locks: open).isEmpty)
    }

    func testWhenItCouldBeEitherNeitherCloses() {
        engine.ingest([turn("I'll send the deck to Alex. I'll send the deck to Sam.", seconds: 8)], locks: open)
        XCTAssertTrue(engine.ingest([turn("Sent the deck.", minutesLater: 5)], locks: open).isEmpty)
        XCTAssertEqual(engine.ingest([turn("Sent the deck to Sam.", minutesLater: 6)], locks: open).closed.count, 1)
        XCTAssertEqual(engine.promises(locks: open).filter(\.isOpen).map(\.recipient), ["Alex"])
    }

    func testAnUndoneCloseIsNotMadeAgain() {
        let id = engine.ingest([turn("I'll send the deck to Alex.")], locks: open).opened[0]
        let done = turn("Sent the deck to Alex.", in: "rec-2", minutesLater: 60)
        engine.ingest([done], locks: open)
        XCTAssertTrue(engine.undoClose(id: id))
        XCTAssertFalse(engine.undoClose(id: id))
        XCTAssertTrue(engine.ingest([done], locks: open).isEmpty)
        XCTAssertEqual(engine.ingest([turn("Sent the deck to Alex.", in: "rec-3", minutesLater: 90)], locks: open).closed, [id])
    }

    func testLockedNothingGetsInOrOut() {
        engine.ingest([turn("I'll send the deck to Alex.")], locks: open)
        let before = engine
        for locks in closed {
            XCTAssertEqual(engine.promises(locks: locks), [])
            XCTAssertTrue(engine.ingest([turn("I'll fix the build tonight."), turn("Sent the deck to Alex.", minutesLater: 9)], locks: locks).isEmpty)
            XCTAssertTrue(engine.ingest(YapResolvedAction(id: "a", text: "Sent the deck to Alex", resolvedAt: .distantFuture), locks: locks).isEmpty)
        }
        XCTAssertEqual(engine, before)
    }

    func testDismissedAndForgottenStayGone() throws {
        let deck = turn("I'll send the deck to Alex."), done = turn("Sent the deck to Alex.", in: "rec-2", minutesLater: 60)
        let id = engine.ingest([deck], locks: open).opened[0]
        engine.dismiss(id: id)
        XCTAssertTrue(engine.ingest([deck], locks: open).isEmpty)

        engine = YapSelfClosingPromiseEngine()
        engine.ingest([deck, done], locks: open)
        engine.forget(recordingID: "rec-2")
        guard case .closed(_, let evidence) = try XCTUnwrap(engine.promises(locks: open).first).state else { return XCTFail("open") }
        XCTAssertNil(evidence.source, "the deleted recording is not pointed at")
        engine.forget(recordingID: "rec-1")
        XCTAssertEqual(engine.promises(locks: open), [])
        XCTAssertTrue(engine.ingest([deck], locks: open).isEmpty, "a late transcript of a deleted recording")
    }

    func testBoundedAndSavable() throws {
        for index in 0..<230 {
            engine.ingest([turn("I'll send report \(index) to Alex.", in: "rec-\(index)", minutesLater: Double(index))], locks: open)
        }
        XCTAssertEqual(engine.promises(locks: open).count, YapSelfClosingPromiseEngine.maxPromises)
        XCTAssertEqual(engine.promises(locks: open).last?.deliverable, "report 229")
        engine.ingest([turn("Sent report 229 to Alex.", in: "done", minutesLater: 999)], locks: open)
        let read = try JSONDecoder().decode(YapSelfClosingPromiseEngine.self, from: JSONEncoder().encode(engine))
        XCTAssertEqual(read, engine)
    }

    func testATurnWithoutARealDateIsNotHeard() {
        var broken = turn("I'll send the deck to Alex.")
        broken.spokenAt = Date(timeIntervalSinceReferenceDate: .nan)
        XCTAssertTrue(engine.ingest([broken], locks: open).isEmpty)
    }
}

// MARK: - What I Was Saying When I Saved It

final class YapSavedItemRationaleAttacherTests: XCTestCase {
    /// Said `offset` seconds from the save, `seconds` long, 500 seconds into the recording.
    private func said(
        _ text: String, _ offset: Double, for seconds: Double = 4, in recording: String = "amb-1", suppressed: Bool = false
    ) -> YapSpokenMoment {
        YapSpokenMoment(
            recordingID: recording, text: text, startedAt: noon.addingTimeInterval(offset),
            span: span(500 + offset, 500 + offset + seconds), isSuppressed: suppressed)
    }

    private func save(
        _ nearby: [YapSpokenMoment], locks: YapTapeLocks = open, sensitive: Bool? = false,
        urls: [URL] = [], at date: Date = noon
    ) -> YapSavedItem {
        YapSavedItemRationaleAttacher.item(savedAt: date, urls: urls, nearby: nearby, locks: locks, isSensitiveMoment: sensitive)
    }

    func testWhatWasSaidAroundTheSaveComesAlongWithItsAudio() {
        let item = save([said("because the font matches", 3), said("this one is for the onboarding page", -6)])
        XCTAssertEqual(item.spokenRationale, "this one is for the onboarding page because the font matches")
        XCTAssertEqual(item.rationale?.recordingID, "amb-1")
        XCTAssertEqual(item.rationale?.span, span(494, 507))
    }

    func testSilenceAroundTheSaveIsAnItemOnItsOwn() {
        XCTAssertNil(save([]).rationale)
        XCTAssertNil(save([said("lunch was good", -30), said("see you tomorrow", 21)]).rationale)
        XCTAssertNil(save([said("  ", 0), said("... —", 1)]).rationale)
    }

    func testTheEdgeOfTwentySeconds() {
        XCTAssertEqual(save([said("love this layout", -23, for: 3)]).spokenRationale, nil)
        XCTAssertEqual(save([said("love this layout", -20, for: 3)]).spokenRationale, "love this layout")
        XCTAssertEqual(save([said("love this layout", 17, for: 3)]).spokenRationale, "love this layout")
        XCTAssertNil(save([said("love this layout", 20.1, for: 3)]).rationale)
    }

    func testALongTurnGivesOnlyTheWordsNearTheSave() throws {
        // A word a second for two minutes, the save in the middle.
        let item = save([said((0..<120).map { "w\($0)" }.joined(separator: " "), -60, for: 120)])
        let rationale = try XCTUnwrap(item.rationale)
        let words = rationale.text.split(separator: " ")
        XCTAssertEqual(words.first, "w40")
        XCTAssertEqual(words.last, "w79")
        XCTAssertEqual(rationale.span.startSeconds, 480, accuracy: 1e-6)
        XCTAssertEqual(rationale.span.endSeconds, 520, accuracy: 1e-6)
    }

    func testTheExcerptIsBoundedAndStaysAtTheSave() throws {
        let item = save([said((0..<120).map { "longerword\($0)" }.joined(separator: " "), -20, for: 40)])
        let rationale = try XCTUnwrap(item.rationale)
        XCTAssertLessThanOrEqual(rationale.text.count, YapSavedItemRationaleAttacher.maxExcerptLength)
        XCTAssertGreaterThan(rationale.text.count, 250)
        XCTAssertTrue(rationale.text.contains("longerword60"))
        XCTAssertLessThan(rationale.span.durationSeconds, 10, "the audio is what is quoted, no more")
        XCTAssertTrue(rationale.span.startSeconds <= 500 && rationale.span.endSeconds >= 500)
    }

    func testLockedOrSensitiveNothingIsAttached() {
        let nearby = [said("this is for the pitch", -2)]
        for locks in closed { XCTAssertNil(save(nearby, locks: locks).rationale) }
        XCTAssertNil(save(nearby, sensitive: true).rationale)
        XCTAssertNil(save(nearby, sensitive: nil).rationale, "not known is not a no")
        XCTAssertNotNil(save(nearby).rationale)
    }

    func testSuppressedSpeechIsNeitherQuotedNorPlayed() {
        XCTAssertNil(save([said("the password is swordfish", -2, suppressed: true)]).rationale)
        // Between two turns that may be quoted: the audio must not run over it.
        let item = save([said("save this one", -1, for: 3), said("the password is swordfish", -6, suppressed: true), said("before it", -10, for: 3)])
        XCTAssertEqual(item.spokenRationale, "save this one")
        XCTAssertEqual(item.rationale?.span, span(499, 502))
        // Heard by another device at the same moment.
        XCTAssertNil(save([said("the password", -2), said("the password", -2, in: "mac", suppressed: true)]).rationale)
    }

    func testAQuoteHasOneRecording() {
        let item = save([said("from the other room", -12, in: "amb-2"), said("right here", -2)])
        XCTAssertEqual(item.spokenRationale, "right here")
        XCTAssertEqual(item.rationale?.recordingID, "amb-1")
    }

    func testBrokenDatesAttachNothing() {
        XCTAssertNil(save([said("hello there", 0)], at: Date(timeIntervalSinceReferenceDate: .nan)).rationale)
        var broken = said("hello there", 0)
        broken.startedAt = Date(timeIntervalSinceReferenceDate: .infinity)
        XCTAssertNil(save([broken]).rationale)
    }

    func testLinksAreKeptAsTheyAreAndNothingGoesToPhotos() throws {
        let links = [
            "https://example.com/a?utm_source=x&q=caf%C3%A9#part", "http://EXAMPLE.com:8080/../b/", "yap://open/1",
        ].map { URL(string: $0)! }
        for item in [save([said("for the blog", 0)], urls: links), save([], urls: links, at: noon)] {
            XCTAssertEqual(item.urls.map(\.absoluteString), links.map(\.absoluteString))
            XCTAssertFalse(item.savedToPhotos)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
            XCTAssertEqual(json["savedToPhotos"] as? Bool, false)
            json["savedToPhotos"] = true
            let read = try JSONDecoder().decode(YapSavedItem.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertFalse(read.savedToPhotos)
            XCTAssertEqual(read, item)
        }
    }
}

// MARK: - Chapters Follow the Room

final class YapRoomChapterEngineTests: XCTestCase {
    private func cue(_ kind: YapRoomCue.Kind, _ start: Double, _ end: Double) -> YapRoomCue {
        YapRoomCue(kind: kind, startSeconds: start, endSeconds: end)!
    }

    private func chapters(_ starts: [Double], total: Double) -> [YapRoomChapter] {
        zip(starts, starts.dropFirst() + [total]).enumerated().map {
            YapRoomChapter(title: "\($0)", startSeconds: $1.0, endSeconds: $1.1)!
        }
    }

    private func highlight(_ text: String, at offset: Double, total: Double = 300) -> YapChapterHighlight {
        YapChapterHighlight(text: text, source: YapSourceTapeClip(recordingID: "rec", offset: offset, totalDuration: total)!)!
    }

    // MARK: Source Tape

    func testAClipIsFiveSecondsInsideTheRecording() {
        func clip(_ offset: Double, _ anchoring: YapSourceTapeClip.Anchoring = .centered, total: Double? = 60) -> YapTapeSpan? {
            YapSourceTapeClip(recordingID: "rec", offset: offset, anchoring: anchoring, totalDuration: total)?.span
        }
        XCTAssertEqual(clip(30), span(27.5, 32.5))
        XCTAssertEqual(clip(30, .start), span(30, 35))
        XCTAssertEqual(clip(1), span(0, 5))
        XCTAssertEqual(clip(59), span(55, 60))
        XCTAssertEqual(clip(58, .start), span(55, 60))
        XCTAssertEqual(clip(60.4), span(55, 60), "a duration that was rounded down")
        XCTAssertEqual(clip(1, total: 3), span(0, 3), "the whole recording is shorter")
        XCTAssertEqual(clip(4_000, .start, total: nil), span(4_000, 4_005), "still being recorded")
        for offset in [Double.nan, .infinity, -1, 62, 1e9] { XCTAssertNil(clip(offset), "\(offset)") }
        for total in [Double.nan, .infinity, -1, 0] { XCTAssertNil(clip(0, total: total), "\(total)") }
        XCTAssertNil(YapSourceTapeClip(recordingID: "", offset: 1))
    }

    func testASavedClipIsCheckedWhenItIsRead() throws {
        let clip = try XCTUnwrap(YapSourceTapeClip(recordingID: "rec", offset: 30, totalDuration: 60))
        XCTAssertEqual(try JSONDecoder().decode(YapSourceTapeClip.self, from: JSONEncoder().encode(clip)), clip)
        let long = #"{"recordingID":"rec","offsetSeconds":30,"span":{"startSeconds":0,"endSeconds":60}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(YapSourceTapeClip.self, from: Data(long.utf8)))
    }

    // MARK: Cues

    func testSilencesAreThePausesBetweenSpeech() {
        let speech = [span(20, 40), span(4, 10), span(12, 19), span(41, 50)]
        let found = YapRoomChapterEngine.silences(betweenSpeech: speech, totalDuration: 60, locks: open)
        XCTAssertEqual(found.map(\.span), [span(0, 4), span(50, 60)])
        XCTAssertNil(YapRoomCue(kind: .silence, startSeconds: 0, endSeconds: 3.4))
        XCTAssertNotNil(YapRoomCue(kind: .silence, startSeconds: 0, endSeconds: 3.5))
        XCTAssertNil(YapRoomCue(kind: .knock, startSeconds: .nan, endSeconds: 1))
        XCTAssertEqual(YapRoomChapterEngine.silences(betweenSpeech: [], totalDuration: .nan, locks: open), [])
    }

    func testMusicComesOnOnceAndGoesOffOnce() {
        let cues = YapRoomChapterEngine.musicTransitions([span(60, 90), span(10, 30), span(31, 50)], locks: open)
        XCTAssertEqual(cues.map(\.kind), [.musicOn, .musicOff, .musicOn, .musicOff])
        XCTAssertEqual(cues.map(\.span.startSeconds), [10, 50, 60, 90])
    }

    // MARK: Snapping

    func testABoundarySnapsToTheNearestThingTheRoomDid() {
        let cues = [cue(.silence, 95, 99), cue(.knock, 106, 107), cue(.applause, 200, 206), cue(.musicOff, 300, 300.1)]
        XCTAssertEqual(YapRoomChapterEngine.snap(100, to: cues, locks: open)?.seconds, 99, "after the silence")
        XCTAssertEqual(YapRoomChapterEngine.snap(105, to: cues, locks: open)?.kind, .knock)
        XCTAssertEqual(YapRoomChapterEngine.snap(203, to: cues, locks: open)?.seconds, 206, "after the applause")
        XCTAssertEqual(YapRoomChapterEngine.snap(295, to: cues, locks: open)?.seconds, 300)
        XCTAssertNil(YapRoomChapterEngine.snap(150, to: cues, locks: open), "nothing near")
        XCTAssertNil(YapRoomChapterEngine.snap(.nan, to: cues, locks: open))
        XCTAssertNil(YapRoomChapterEngine.snap(100, to: cues, radius: .infinity, locks: open))
        // In a silence that ends out of reach, any cut is clean. It never moves past the radius.
        XCTAssertEqual(YapRoomChapterEngine.snap(100, to: [cue(.silence, 98, 200)], locks: open)?.seconds, 108)
    }

    func testLockedNothingSnaps() {
        let cues = [cue(.silence, 95, 99), cue(.knock, 106, 107)]
        XCTAssertNotNil(YapRoomChapterEngine.snap(100, to: cues, locks: open))
        for locks in closed + [YapTapeLocks(privacyLocked: nil, vaultLocked: nil), YapTapeLocks(privacyLocked: true, vaultLocked: true)] {
            XCTAssertNil(YapRoomChapterEngine.snap(100, to: cues, locks: locks), "\(locks)")
        }
    }

    func testChaptersCoverTheRecordingAndFollowTheRoom() {
        let shifts = [
            YapTopicShift(atSeconds: 200, title: "Budget"), YapTopicShift(atSeconds: 100, title: "Hiring"),
            YapTopicShift(atSeconds: 110, title: "Too close"), YapTopicShift(atSeconds: 290, title: "Too late"),
            YapTopicShift(atSeconds: .nan, title: "Broken"), YapTopicShift(atSeconds: 500, title: "Outside"),
        ]
        let made = YapRoomChapterEngine.chapters(
            shifts: shifts, cues: [cue(.silence, 96, 103)], totalDuration: 300, openingTitle: "Intro", locks: open)
        XCTAssertEqual(made.map(\.title), ["Intro", "Hiring", "Budget"])
        XCTAssertEqual(made.map(\.startSeconds), [0, 103, 200])
        XCTAssertEqual(made.map(\.endSeconds), [103, 200, 300])
        XCTAssertEqual(made.map(\.snappedTo), [nil, .silence, nil])
        XCTAssertEqual(YapRoomChapterEngine.chapters(shifts: [], cues: [], totalDuration: 12, locks: open).map(\.endSeconds), [12])
        for total in [0, -1, Double.nan, .infinity] {
            XCTAssertEqual(YapRoomChapterEngine.chapters(shifts: shifts, cues: [], totalDuration: total, locks: open), [])
        }
    }

    // MARK: Dragging

    func testDraggingStopsWhereAChapterWouldGetTooShort() {
        let before = chapters([0, 100, 200], total: 300)
        func drag(_ index: Int, to seconds: Double) -> [Double]? {
            before.movingBoundary(chapterIndex: index, to: seconds, minChapterDuration: 30, totalDuration: 300, locks: open)?.map(\.startSeconds)
        }
        XCTAssertEqual(drag(1, to: 120), [0, 120, 200])
        XCTAssertEqual(drag(1, to: -500), [0, 30, 200])
        XCTAssertEqual(drag(1, to: 5_000), [0, 170, 200])
        XCTAssertEqual(drag(2, to: 299), [0, 100, 270])
        for seconds in [Double.nan, .infinity, -.infinity] { XCTAssertNil(drag(1, to: seconds)) }
        for index in [-1, 0, 3] { XCTAssertNil(drag(index, to: 50)) }
    }

    func testDraggingIsRefusedWhenItCannotEndWell() {
        var tight = chapters([0, 20], total: 40)
        XCTAssertFalse(tight.moveBoundary(chapterIndex: 1, to: 25, minChapterDuration: 30, totalDuration: 40, locks: open))
        XCTAssertFalse(tight.moveBoundary(chapterIndex: 1, to: 25, minChapterDuration: .nan, totalDuration: 40, locks: open))
        XCTAssertFalse(tight.moveBoundary(chapterIndex: 1, to: 25, minChapterDuration: 5, totalDuration: 30, locks: open), "past the end")
        XCTAssertEqual(tight.map(\.startSeconds), [0, 20])
        XCTAssertTrue(tight.moveBoundary(chapterIndex: 1, to: 25, minChapterDuration: 5, totalDuration: 40, locks: open))
        XCTAssertEqual(tight.map(\.endSeconds), [25, 40])
        XCTAssertTrue(tight[1].isUserPlaced)
        var gap = chapters([0, 20], total: 40)
        gap[0].endSeconds = 15
        XCTAssertFalse(gap.moveBoundary(chapterIndex: 1, to: 18, minChapterDuration: 5, totalDuration: 40, locks: open))
    }

    func testHighlightsStayWithTheirMoment() {
        let lines = [highlight("late", at: 250), highlight("early", at: 10), highlight("middle", at: 90)]
        let filed = YapRoomChapterEngine.filing(lines, into: chapters([0, 100], total: 300), locks: open)
        XCTAssertEqual(filed.map { $0.highlights.map(\.text) }, [["early", "middle"], ["late"]])
        let moved = filed.movingBoundary(chapterIndex: 1, to: 80, minChapterDuration: 30, totalDuration: 300, locks: open)
        XCTAssertEqual(moved?.map { $0.highlights.map(\.text) }, [["early"], ["middle", "late"]])
        XCTAssertEqual(moved?[1].highlights.first?.source, lines[2].source, "the clip does not move")
        XCTAssertEqual(YapRoomChapterEngine.filing(lines, into: [], locks: open), [])
    }

    // MARK: Locks

    func testLockedThereAreNoChaptersTitlesOrHighlights() {
        let made = chapters([0, 100], total: 300), line = highlight("the budget is 4 million", at: 50)
        XCTAssertFalse(YapRoomChapterEngine.filing([line], into: made, locks: open).isEmpty)
        for locks in closed + [YapTapeLocks(privacyLocked: nil, vaultLocked: nil)] {
            XCTAssertEqual(
                YapRoomChapterEngine.chapters(
                    shifts: [YapTopicShift(atSeconds: 100, title: "Hiring")], cues: [cue(.knock, 99, 100)], totalDuration: 300,
                    openingTitle: "Intro", locks: locks), [])
            XCTAssertEqual(YapRoomChapterEngine.filing([line], into: made, locks: locks), [])
            XCTAssertEqual(YapRoomChapterEngine.silences(betweenSpeech: [], totalDuration: 60, locks: locks), [])
            XCTAssertEqual(YapRoomChapterEngine.musicTransitions([span(1, 9)], locks: locks), [])
            var dragged = made
            XCTAssertNil(made.movingBoundary(chapterIndex: 1, to: 80, minChapterDuration: 30, totalDuration: 300, locks: locks))
            XCTAssertFalse(dragged.moveBoundary(chapterIndex: 1, to: 80, minChapterDuration: 30, totalDuration: 300, locks: locks))
            XCTAssertEqual(dragged, made)
        }
    }

    // MARK: Broken Values

    func testAChapterWithBrokenTimesOrTooMuchInItCannotBeMade() {
        func make(_ start: Double, _ end: Double, title: String = "a", highlights: [YapChapterHighlight] = []) -> YapRoomChapter? {
            YapRoomChapter(title: title, startSeconds: start, endSeconds: end, highlights: highlights)
        }
        XCTAssertNotNil(make(0, 10))
        XCTAssertNotNil(make(10, 10))
        for (start, end) in [
            (Double.nan, 1), (0, .nan), (-.infinity, 1), (0, .infinity), (-1, 1), (2, 1), (0, 90_000), (90_000, 90_001),
        ] as [(Double, Double)] {
            XCTAssertNil(make(start, end), "\(start)...\(end)")
        }
        XCTAssertNil(make(0, 10, title: String(repeating: "a", count: YapRoomChapter.maxTitleBytes + 1)))
        let line = highlight("a", at: 5)
        XCTAssertNotNil(make(0, 10, highlights: Array(repeating: line, count: YapRoomChapter.maxHighlights)))
        XCTAssertNil(make(0, 10, highlights: Array(repeating: line, count: YapRoomChapter.maxHighlights + 1)))
        XCTAssertNil(YapChapterHighlight(text: String(repeating: "a", count: YapChapterHighlight.maxTextBytes + 1), source: line.source))
        XCTAssertNil(YapSourceTapeClip(recordingID: String(repeating: "a", count: 257), offset: 1))
    }

    func testASavedChapterIsCheckedWhenItIsRead() throws {
        let chapter = YapRoomChapterEngine.filing([highlight("a", at: 5)], into: chapters([0], total: 300), locks: open)[0]
        let good = try JSONEncoder().encode(chapter)
        XCTAssertEqual(try JSONDecoder().decode(YapRoomChapter.self, from: good), chapter)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        let line = try XCTUnwrap((json["highlights"] as? [[String: Any]])?.first)
        var longLine = line
        longLine["text"] = String(repeating: "a", count: YapChapterHighlight.maxTextBytes + 1)
        for (key, value) in [
            ("startSeconds", -1), ("startSeconds", 301), ("startSeconds", "nan"), ("endSeconds", 90_000), ("endSeconds", "inf"),
            ("title", String(repeating: "a", count: YapRoomChapter.maxTitleBytes + 1)),
            ("highlights", Array(repeating: line, count: YapRoomChapter.maxHighlights + 1)), ("highlights", [longLine]),
        ] as [(String, Any)] {
            var broken = json
            broken[key] = value
            let decoder = JSONDecoder()
            decoder.nonConformingFloatDecodingStrategy = .convertFromString(
                positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
            XCTAssertThrowsError(
                try decoder.decode(YapRoomChapter.self, from: JSONSerialization.data(withJSONObject: broken)), key)
        }
    }

    func testALongTitleIsCutToFit() {
        let made = YapRoomChapterEngine.chapters(
            shifts: [], cues: [], totalDuration: 60, openingTitle: String(repeating: "👍🏽", count: 1_000), locks: open)
        XCTAssertEqual(made.count, 1)
        XCTAssertLessThanOrEqual(made[0].title.utf8.count, YapRoomChapter.maxTitleBytes)
        XCTAssertTrue(made[0].title.allSatisfy { $0 == "👍🏽" })
    }
}
