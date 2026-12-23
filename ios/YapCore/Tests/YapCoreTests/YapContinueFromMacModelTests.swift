import XCTest
@testable import YapCore

/// The chip as the keyboard has it: from the dictations Yap Sync brought over, gone under
/// Privacy Lock, and offered once.
@MainActor
final class YapContinueFromMacModelTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!
    private let text = "Can you look at the build before lunch and tell me what broke"

    override func setUp() async throws {
        suite = "yap-k3-mac-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        setLock(false)
        store.saveSyncState(YapSyncState(macName: "Studio", isPaired: true))
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func setLock(_ isOn: Bool) {
        var settings = YapSettings()
        settings.privacyLockEnabled = isOn
        store.saveSettings(settings, explicitUnlock: !isOn)
    }

    private func dictate(_ text: String, secondsAgo: Double = 20, source: YapDictationSource = .mac) {
        store.appendDictation(YapDictationItem(
            rawText: text, formattedText: text, createdAt: Date().addingTimeInterval(-secondsAgo), source: source
        ))
    }

    private func settle(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func model(in field: YapTextFieldTraits? = YapTextFieldTraits()) -> YapContinueFromMacModel {
        let model = YapContinueFromMacModel(store: store)
        model.setField(field)
        model.refresh()
        return model
    }

    /// Long enough for a read to have come back, where the point is that nothing shows.
    private func assertNoChip(_ model: YapContinueFromMacModel, _ why: String, line: UInt = #line) async {
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(model.chip, why, line: line)
    }

    func testAFreshMacDictationIsOfferedAndTypedOnce() async throws {
        dictate("said on this phone a moment ago", secondsAgo: 5, source: .keyboard)
        dictate(text)
        let first = model()
        await settle { first.chip != nil }
        let chip = try XCTUnwrap(first.chip)
        XCTAssertEqual(chip.snippet, "Can you look at the build…")
        XCTAssertEqual(first.insert(chip), text)
        XCTAssertNil(first.chip)
        XCTAssertNil(first.insert(chip), "a second tap")
        // The next keyboard process knows as well.
        let file = YapMacHandoff.handledFile(in: store)
        await settle { ((try? file.load()) ?? nil)?.contains(chip.id) == true }
        await assertNoChip(model(), "typed already")
    }

    func testNothingOldNothingUnpairedNothingInAPrivateField() async {
        dictate(text, secondsAgo: 400)
        await assertNoChip(model(), "older than five minutes")
        dictate(text)
        await assertNoChip(model(in: nil), "a field that did not say what it is")
        await assertNoChip(model(in: YapTextFieldTraits(isSecureTextEntry: true)), "a password field")
        store.saveSyncState(YapSyncState(isPaired: false))
        await assertNoChip(model(), "no Mac")
    }

    func testPrivacyLockTakesItAwayAtOnceAndForGood() async throws {
        dictate(text)
        let model = model()
        await settle { model.chip != nil }
        let chip = try XCTUnwrap(model.chip)
        setLock(true)
        model.setPrivacyLocked(true)
        XCTAssertNil(model.chip)
        XCTAssertNil(model.insert(chip))
        model.refresh()
        await assertNoChip(model, "read again under the lock")
        setLock(false)
        model.setPrivacyLocked(false)
        await settle { model.chip != nil }
    }

    /// The keyboard is back, and has not read yet how the lock stands. The store may say that it is
    /// off: it is asked when the keyboard says so.
    func testNothingIsReadAsLongAsTheKeyboardHoldsIt() async throws {
        dictate(text)
        let model = model()
        await settle { model.chip != nil }
        model.end()
        model.setPrivacyLocked(true)
        model.setField(YapTextFieldTraits())
        model.refresh()
        await assertNoChip(model, "nobody knows of the lock yet")
        model.setPrivacyLocked(false)
        await settle { model.chip != nil }
    }

    func testALockTheKeyboardHasNotHeardOfStillCounts() async throws {
        dictate(text)
        let model = model()
        await settle { model.chip != nil }
        let chip = try XCTUnwrap(model.chip)
        setLock(true)
        XCTAssertNil(model.insert(chip))
        XCTAssertNil(model.chip)
    }

    func testTypingPastItAndDismissingIt() async throws {
        dictate(text)
        let model = model()
        await settle { model.chip != nil }
        model.passOver()
        XCTAssertNil(model.chip)
        model.refresh()
        await assertNoChip(model, "the user typed instead")
        dictate("A newer thought about the build", secondsAgo: 2)
        model.refresh()
        await settle { model.chip != nil }
        model.dismiss(try XCTUnwrap(model.chip))
        XCTAssertNil(model.chip)
        let file = YapMacHandoff.handledFile(in: store)
        await settle { ((try? file.load()) ?? nil) != nil }
        model.end()
        model.refresh()
        await assertNoChip(model, "dismissed, and that is remembered")
    }

    func testItGoesWhenTheCursorMovesToACodeOrCardField() async throws {
        dictate(text)
        let model = model()
        await settle { model.chip != nil }
        let chip = try XCTUnwrap(model.chip)
        for type in ["one-time-code", "cc-number"] {
            model.setField(YapTextFieldTraits(isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType(type)))
            XCTAssertNil(model.chip, type)
            XCTAssertNil(model.insert(chip), type)
        }
        model.setField(YapTextFieldTraits())
        XCTAssertEqual(model.insert(try XCTUnwrap(model.chip)), text, "and was not used up there")
    }

    /// Two keyboards show the same chip, and nothing runs between the two taps: the first one
    /// has saved its claim by the time it gives out the text.
    func testOnlyOneOfTwoKeyboardsTypesIt() async throws {
        dictate(text)
        let (first, second) = (model(), model())
        await settle { first.chip != nil && second.chip != nil }
        let (one, two) = (try XCTUnwrap(first.chip), try XCTUnwrap(second.chip))
        XCTAssertEqual(first.insert(one), text)
        XCTAssertNil(second.insert(two))
        XCTAssertNil(second.chip)
        await assertNoChip(model(), "and no third one")
    }

    func testOneDismissedOnOneKeyboardIsNotTypedByAnother() async throws {
        dictate(text)
        let (first, second) = (model(), model())
        await settle { first.chip != nil && second.chip != nil }
        let (one, two) = (try XCTUnwrap(first.chip), try XCTUnwrap(second.chip))
        first.dismiss(one)
        XCTAssertNil(second.insert(two))
        XCTAssertNil(second.chip)
    }

    func testADismissalThatCouldNotBeSavedIsSavedLater() async throws {
        dictate(text)
        let later = Later()
        let model = YapContinueFromMacModel(store: store, worker: { later.jobs.append($0) })
        model.setField(YapTextFieldTraits())
        model.refresh()
        later.run()
        await settle { model.chip != nil }
        let chip = try XCTUnwrap(model.chip)
        let folder = YapMacHandoff.handledFile(in: store).folder.url
        try? FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        model.dismiss(chip)
        XCTAssertNil(model.chip)
        try FileManager.default.removeItem(at: folder)
        later.run()
        XCTAssertEqual(try YapMacHandoff.handledFile(in: store).load()?.ids, [chip.id])
    }

    /// Only used on the main thread.
    private final class Later: @unchecked Sendable {
        var jobs: [@Sendable () -> Void] = []
        func run() {
            defer { jobs = [] }
            jobs.forEach { $0() }
        }
    }

    func testOfManyClaimsAtOnceOneWins() throws {
        let store = try XCTUnwrap(store)
        for _ in 0..<10 {
            let id = UUID()
            let (lock, wins) = (NSLock(), Counter())
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let claim = try? YapMacHandoff.claim(id, known: YapHandledMacDrafts(), in: store)
                if claim == .won { lock.withLock { wins.count += 1 } }
            }
            XCTAssertEqual(wins.count, 1)
        }
        XCTAssertEqual(try YapMacHandoff.handledFile(in: store).load()?.ids.count, 10)
    }

    private final class Counter: @unchecked Sendable { var count = 0 }

    /// What cannot be written down could be typed twice, so it is not typed. It is not lost
    /// either: the chip stays.
    func testWithoutAClaimNothingIsTyped() async throws {
        dictate(text)
        let model = model()
        await settle { model.chip != nil }
        let chip = try XCTUnwrap(model.chip)
        let folder = YapMacHandoff.handledFile(in: store).folder.url
        try? FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        XCTAssertNil(model.insert(chip))
        XCTAssertEqual(model.chip, chip)
        try FileManager.default.removeItem(at: folder)
        XCTAssertEqual(model.insert(chip), text)
    }

    func testAListThatMakesNoSenseIsBegunAnew() throws {
        let file = YapMacHandoff.handledFile(in: store)
        let (a, b) = (UUID(), UUID())
        XCTAssertEqual(try YapMacHandoff.claim(a, known: YapHandledMacDrafts(), in: store), .won)
        try Data("not a list".utf8).write(to: file.url)
        XCTAssertEqual(try YapMacHandoff.claim(b, known: YapHandledMacDrafts(), in: store), .won)
        XCTAssertEqual(try YapMacHandoff.claim(b, known: YapHandledMacDrafts(), in: store), .lost)
        XCTAssertEqual(try file.load()?.ids, [b])
    }

    func testHandledDraftsOfTwoProcessesAreBothKept() {
        let (a, b, c) = (UUID(), UUID(), UUID())
        var mine = YapHandledMacDrafts(), theirs = YapHandledMacDrafts()
        mine.insert(a)
        mine.insert(b)
        theirs.insert(c)
        theirs.insert(a)
        mine.merge(theirs)
        XCTAssertEqual(mine.ids, [c, a, b])
        for _ in 0..<100 { theirs.insert(UUID()) }
        mine.merge(theirs)
        XCTAssertEqual(mine.ids.count, YapHandledMacDrafts.maximumCount)
        XCTAssertEqual(mine.ids.last, b, "its own are the newest")
    }
}
