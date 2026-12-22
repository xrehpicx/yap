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
        store.saveSettings(settings)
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
