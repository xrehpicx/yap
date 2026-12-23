import XCTest
import YapCore

/// Yap's own notes model, with a store of its own: what is said on Yap Keyboard's note card is
/// not saved when Privacy Lock was on in between. Run by `run-on-simulator.sh`.
@MainActor
final class YapNotesModelHostedTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!

    override func setUp() async throws {
        suite = "yap-notes-model-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func setLock(_ isOn: Bool, _ model: YapNotesModel) {
        var settings = YapSettings()
        settings.privacyLockEnabled = isOn
        XCTAssertTrue(store.saveSettings(settings, explicitUnlock: !isOn))
        model.setPrivacyLocked(isOn)
    }

    func testTwoDictationsFromBeforeTheLockAreGoneAfterIt() throws {
        for isOpen in [false, true] {
            let id = UUID()
            let model = YapNotesModel(store: store, isPrivacyLocked: true)
            XCTAssertNil(model.listen(for: id), "it is locked")
            setLock(false, model)
            XCTAssertNil(model.add("kept", for: try XCTUnwrap(model.listen(for: id))))
            if isOpen { model.open() }

            let first = try XCTUnwrap(model.listen(for: id)), second = try XCTUnwrap(model.listen(for: id))
            setLock(true, model)
            XCTAssertNil(model.listen(for: id))
            setLock(false, model)
            XCTAssertEqual(model.add("secret", for: first), .privacyLocked)
            XCTAssertEqual(model.add("secret", for: second), .privacyLocked)
            XCTAssertNil(model.add("after", for: try XCTUnwrap(model.listen(for: id))))
            model.flush()

            let note = try XCTUnwrap(YapNotesStore(store: store).load().first { $0.id == id })
            XCTAssertTrue(note.text.contains("kept") && note.text.contains("after"), note.text)
            XCTAssertFalse(note.text.contains("secret"))
            XCTAssertEqual(model.unsaved, [])
        }
    }
}
