import XCTest
@testable import YapCore

/// Pocket Drafts: what a draft is called, how two letters find it, and that its file is closed to
/// everybody while nobody can tell that Privacy Lock is off.
final class SilentEyesFreePocketTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var store: YapSharedStore!
    private let settingsKey = "yap.shared.settings.v1"
    private var settingsFile: URL { folder.appendingPathComponent("yap.shared.settings.v1.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-\(UUID().uuidString)", isDirectory: true)
        suite = "pocket.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func draft(_ text: String, label: String? = nil, at date: Date = Date()) throws -> YapPocketDraft {
        try XCTUnwrap(YapPocketDraft(text: text, label: label, createdAt: date))
    }

    // MARK: - Labels

    func testALabelIsAWordAndNeverTheDraft() {
        XCTAssertEqual(YapPocketLabel.suggested(for: "Hi Sarah, I can't make it tonight."), "Sarah")
        XCTAssertEqual(YapPocketLabel.suggested(for: "Please tell Marcus's team we are late"), "Marcus")
        XCTAssertEqual(YapPocketLabel.suggested(for: "the landlord wants the deposit back"), "landlord")
        for bare in ["Yes", "Password1234", "on my way", "the code is 4821", "555 0100"] {
            XCTAssertFalse(YapPocketLabel.suggested(for: bare).contains(where: \.isNumber), bare)
        }
        XCTAssertEqual(YapPocketLabel.suggested(for: "Divorce"), YapPocketLabel.fallback, "one word is all of it")
        XCTAssertEqual(YapPocketLabel.cleaned("  two\nlines "), "two lines")
        XCTAssertNil(YapPocketLabel.cleaned(" \n"))
        XCTAssertLessThanOrEqual(YapPocketLabel.cleaned(String(repeating: "x", count: 90))!.count, YapPocketLabel.maximumCharacters)
        XCTAssertNil(YapPocketDraft(text: " \n "))
    }

    func testNothingADraftSaysIsInALog() throws {
        let secret = try draft("Hi Sarah, I am leaving him")
        let text = "\(secret) \(secret.entry) \(YapPocketMatcher(entries: [secret.entry])) \([secret])"
        XCTAssertFalse(text.contains("Sarah") || text.contains("leaving"))
    }

    // MARK: - Finding

    func testTwoLettersFindADraft() throws {
        let now = Date()
        let entries = [
            try draft("Hi José, the invoice is on its way.", at: now).entry,
            try draft("Hi Sarah, about the invoice: it is wrong.", at: now - 1).entry,
            try draft("Hi Sam, running late.", at: now - 2).entry
        ]
        let matcher = YapPocketMatcher(entries: entries)
        XCTAssertEqual(matcher.matches(for: "sa").map(\.label), ["Sarah", "Sam"])
        XCTAssertEqual(matcher.matches(for: "SAM").map(\.label), ["Sam"])
        XCTAssertEqual(matcher.matches(for: "jos").map(\.label), ["José"])
        XCTAssertEqual(matcher.matches(for: "inv").map(\.label), ["José", "Sarah"], "by what it is about, newest first")
        XCTAssertEqual(matcher.matches(for: "s"), [])
        XCTAssertEqual(matcher.matches(for: "wrongly"), [])
    }

    func testOnlyAWordUnderWayIsAPrefix() {
        XCTAssertEqual(YapPocketMatcher.typedPrefix(before: "ok sa"), "sa")
        XCTAssertEqual(YapPocketMatcher.typedPrefix(before: "(Sa"), "Sa")
        for none in ["", "s", "sa ", "ok. s", "a@sa", "x/sa", "don't"] {
            XCTAssertNil(YapPocketMatcher.typedPrefix(before: none), none)
        }
        XCTAssertNil(YapPocketMatcher.typedPrefix(before: String(repeating: "a", count: 60)))
    }

    // MARK: - The file

    func testTheFileIsProtectedAndItsOwn() throws {
        let pocket = YapPocketStore(store: store)
        try pocket.save(try draft("Hi Sarah, see you"), keep: .oneDay)
        let attributes = try FileManager.default.attributesOfItem(atPath: pocket.fileURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        // A disk that will not protect it does not get it.
        let refused = YapPocketStore(containerURL: folder.appendingPathComponent("other"), protector: .init { _ in false }) { 0 }
        XCTAssertThrowsError(try refused.save(try draft("Hi Sarah, see you"), keep: .oneDay))
        XCTAssertFalse(FileManager.default.fileExists(atPath: refused.fileURL.path))
    }

    func testALinkIsNeverFollowed() throws {
        let pocket = YapPocketStore(store: store)
        try pocket.save(try draft("Hi Sarah, see you"), keep: .oneDay)
        let elsewhere = folder.appendingPathComponent("elsewhere.json")
        try FileManager.default.moveItem(at: pocket.fileURL, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: pocket.fileURL, withDestinationURL: elsewhere)
        let before = try Data(contentsOf: elsewhere)
        XCTAssertEqual(pocket.entries(keep: .oneDay), [])
        XCTAssertThrowsError(try pocket.save(try draft("Hi Sam, hello there"), keep: .oneDay))
        try pocket.empty()
        XCTAssertEqual(try Data(contentsOf: elsewhere), before)
    }

    func testHowLongADraftIsKept() throws {
        let pocket = YapPocketStore(store: store), now = Date()
        let old = try draft("Hi Sarah, see you", at: now - 2 * 86_400)
        try pocket.save(old, keep: .untilUsed, now: now)
        XCTAssertEqual(try pocket.drafts(keep: .oneDay, now: now), [])
        XCTAssertEqual(try pocket.drafts(keep: .oneWeek, now: now).map(\.id), [old.id])
        XCTAssertEqual(try pocket.drafts(keep: .untilUsed, now: now + 900 * 86_400).map(\.id), [old.id])
        try pocket.removeExpired(keep: .oneDay, now: now)
        XCTAssertEqual(try pocket.drafts(keep: .untilUsed, now: now), [], "off the disk as well")
        XCTAssertTrue(try draft("x y", at: now + 3 * 86_400).isExpired(keep: .oneDay, now: now), "a clock that was set back")
    }

    /// It is looked for each time the keyboard comes up, most often by people who have no Pocket.
    func testLookingForOldDraftsMakesNothing() throws {
        let pocket = YapPocketStore(store: store)
        try pocket.removeExpired(keep: .oneDay)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pocket.fileURL.deletingLastPathComponent().path))
        try pocket.save(try draft("Hi Sarah, see you"), keep: .oneDay)
        let written = try FileManager.default.attributesOfItem(atPath: pocket.fileURL.path)[.systemFileNumber] as? Int
        try pocket.removeExpired(keep: .oneDay)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: pocket.fileURL.path)[.systemFileNumber] as? Int, written)
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        try pocket.removeExpired(keep: .oneDay, now: Date() + 2 * 86_400)
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        XCTAssertEqual(try pocket.drafts(keep: .untilUsed), [], "with the lock on as well")
    }

    func testAFullPocketThrowsNothingOut() throws {
        let pocket = YapPocketStore(store: store)
        for number in 0..<YapPocketStore.maximumDrafts { try pocket.save(try draft("Draft number \(number)"), keep: .oneDay) }
        XCTAssertThrowsError(try pocket.save(try draft("one too many"), keep: .oneDay)) {
            XCTAssertEqual($0 as? YapPocketError, .full)
        }
        XCTAssertEqual(try pocket.drafts(keep: .oneDay).count, YapPocketStore.maximumDrafts)
    }

    // MARK: - Privacy Lock

    func testEveryDoubtIsALock() throws {
        let pocket = YapPocketStore(store: store), kept = try draft("Hi Sarah, see you")
        try pocket.save(kept, keep: .oneDay)
        let off = try Data(contentsOf: settingsFile)
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        let on = try Data(contentsOf: settingsFile)

        func check(_ isOpen: Bool, _ name: String, file: Data?, copy: Data?) throws {
            if let file { try file.write(to: settingsFile) } else { try? FileManager.default.removeItem(at: settingsFile) }
            defaults.set(copy, forKey: settingsKey)
            XCTAssertEqual(YapEyesFreeLock(store: store).isConfirmedOff, isOpen, name)
            XCTAssertEqual(pocket.entries(keep: .oneDay).count, isOpen ? 1 : 0, name)
            XCTAssertEqual(pocket.draft(id: kept.id, keep: .oneDay) != nil, isOpen, name)
            if !isOpen {
                XCTAssertThrowsError(try pocket.save(kept, keep: .oneDay), name) {
                    XCTAssertEqual($0 as? YapPocketError, .privacyLocked, name)
                }
            }
        }
        try check(true, "both say off", file: off, copy: off)
        try check(false, "both say on", file: on, copy: on)
        try check(false, "the copy says on", file: off, copy: on)
        try check(false, "the file says on", file: on, copy: off)
        try check(false, "no file, and a copy that says off", file: nil, copy: off)
        XCTAssertFalse(YapEyesFreeLock(store: store).wasNeverSaved)
        try check(false, "neither", file: nil, copy: nil)
        XCTAssertTrue(YapEyesFreeLock(store: store).wasNeverSaved, "locked, and the user can be asked")
        try check(false, "a file that cannot be read", file: Data("{".utf8), copy: off)
        XCTAssertFalse(YapEyesFreeLock(store: store).wasNeverSaved)
        try check(true, "off again", file: off, copy: off)
    }

    func testALockThatWasOnForAMomentCounts() throws {
        let generations = Generations([1, 2])
        let pocket = YapPocketStore(containerURL: folder) { generations.next() }
        XCTAssertThrowsError(try pocket.drafts(keep: .oneDay)) { XCTAssertEqual($0 as? YapPocketError, .privacyLocked) }
    }

    private final class Generations: @unchecked Sendable {
        private var left: [UInt64]
        init(_ left: [UInt64]) { self.left = left }
        func next() -> UInt64? { left.isEmpty ? nil : left.removeFirst() }
    }

    func testThrowingAwayWorksWithTheLockOn() throws {
        let pocket = YapPocketStore(store: store)
        let one = try draft("Hi Sarah, see you"), two = try draft("Hi Sam, see you")
        try pocket.save(one, keep: .oneDay)
        try pocket.save(two, keep: .oneDay)
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        try pocket.remove(id: one.id)
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        XCTAssertEqual(try pocket.drafts(keep: .oneDay).map(\.id), [two.id])
        try Data("not json".utf8).write(to: pocket.fileURL)
        XCTAssertThrowsError(try pocket.drafts(keep: .oneDay))
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        try pocket.empty()
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        XCTAssertEqual(try pocket.drafts(keep: .oneDay), [])
    }

    /// It goes in as an edit that waits for nothing: one Delete takes it out, and it is never on the
    /// strip whose words are copied and offered again.
    func testADraftGoesInAndOneDeleteTakesItOut() throws {
        let h = TypingHarness()
        h.type("ok sa")
        let edit = YapSilentEdit(source: .pocket, replacing: "sa", with: "Hi Sarah, I can't make it tonight.")
        XCTAssertEqual(edit.commit, .atOnce)
        XCTAssertTrue(h.coordinator.handleSilentEdit(edit, now: 10).contains(.suggestionAccepted))
        XCTAssertEqual(h.text, "Ok Hi Sarah, I can't make it tonight.")
        XCTAssertTrue(h.coordinator.handleBackspaceDown(now: 10.5).contains(.undidReplacement))
        XCTAssertEqual(h.text, "Ok sa")
    }
}
