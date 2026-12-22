import XCTest
@testable import YapCore

/// What becomes of settings while Yap Keyboard, or whoever else is saving, keeps them from
/// being saved: nothing chosen in Yap is lost, and nothing saved meanwhile is undone.
@MainActor
final class YapKeyboardSettingsRetryTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!

    override func setUp() async throws {
        suite = "yap-k3-retry-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        store = try makeStore()
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeStore() throws -> YapSharedStore {
        YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
    }

    private func holdSettings() -> Int32 {
        let lock = open(store.settingsLockURL.path, O_RDWR)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        store.settingsLockWait = 0.02
        return lock
    }

    // MARK: - Settings changed here

    /// The save is refused, another process saves, `storeUpdated` arrives, and the retry saves.
    func testAHostTypedWhileSettingsCannotBeSavedOutlivesWhatAnotherProcessSaves() throws {
        let base = YapSettings(macCompanionHost: "old.example.ts.net", macCompanionPort: 48_391)
        XCTAssertTrue(store.saveSettings(base))
        for change in [
            { (settings: inout YapSettings) in settings.macCompanionHost = "new.example.ts.net" },
            { (settings: inout YapSettings) in settings.macCompanionPort = 50_000 }
        ] {
            XCTAssertTrue(store.saveSettings(base))
            var mine = base
            change(&mine)
            let lock = holdSettings()
            XCTAssertFalse(store.saveSettings(mine))
            close(lock)

            var theirs = base
            theirs.defaultCatchUpWindow = .fifteenMinutes
            theirs.macCompanionHost = "theirs.example.ts.net"
            theirs.macCompanionPort = 1_234
            XCTAssertTrue(try makeStore().saveSettings(theirs))

            let merged = mine.keepingChanges(since: base, over: store.loadSettings())
            // Both or neither: a host with another one's port leads nowhere.
            XCTAssertEqual(merged.macCompanionHost, mine.macCompanionHost)
            XCTAssertEqual(merged.macCompanionPort, mine.macCompanionPort)
            XCTAssertEqual(merged.defaultCatchUpWindow, .fifteenMinutes)
            // A second notice, now measured from what was stored then, changes nothing.
            XCTAssertEqual(merged.keepingChanges(since: theirs, over: store.loadSettings()), merged)
            XCTAssertTrue(store.saveSettings(merged))
            XCTAssertEqual(store.loadSettings().macCompanionHost, mine.macCompanionHost)
            XCTAssertEqual(store.loadSettings().defaultCatchUpWindow, .fifteenMinutes)
        }
    }

    /// Something else is waiting to be saved: the host a sync saved is not held up by it.
    func testAHostNobodyChangedHereIsTakenOver() {
        let base = YapSettings(macCompanionHost: "old.example.ts.net")
        var mine = base
        mine.privacyLockEnabled = true
        var stored = base
        stored.macCompanionHost = "book.example.ts.net"
        stored.macCompanionPort = 50_000
        stored.privacyLockGeneration = 7
        let merged = mine.keepingChanges(since: base, over: stored)
        XCTAssertTrue(merged.privacyLockEnabled)
        XCTAssertEqual(merged.macCompanionHost, "book.example.ts.net")
        XCTAssertEqual(merged.macCompanionPort, 50_000)
        XCTAssertEqual(merged.privacyLockGeneration, 7)
        // And a lock that went on elsewhere is not switched off by a change to something else.
        mine = base
        mine.autoCopyDictations.toggle()
        stored.privacyLockEnabled = true
        XCTAssertTrue(mine.keepingChanges(since: base, over: stored).privacyLockEnabled)
    }

    /// One at a time, every setting there is: changed here it stays, changed there it is taken.
    func testEverySettingIsKeptOrTakenOver() throws {
        let base = YapSettings()
        let coder = JSONEncoder()
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: coder.encode(base)) as? [String: Any])
        let others: [String: Any] = [
            "speechEngine": YapSpeechEngine.appleOnDevice.rawValue,
            "defaultCatchUpWindow": YapCatchUpWindow.fifteenMinutes.rawValue,
            "macCompanionHost": "new.example.ts.net", "macCompanionPort": 50_000, "bridgeKeepWarmMinutes": 15,
            "modelTier": try XCTUnwrap(YapModelTier.allCases.first { $0 != base.modelTier }).rawValue,
            "hardwareDeckStyle": try XCTUnwrap(YapHardwareDeckStyle.allCases.first { $0 != base.hardwareDeckStyle }).rawValue,
            "soundPack": try XCTUnwrap(YapSoundPack.allCases.first { $0 != base.soundPack }).rawValue,
            "formatting": try JSONSerialization.jsonObject(with: coder.encode(YapFormattingConfig(autoCapitalize: false))),
            "ambientAlerts": try JSONSerialization.jsonObject(with: coder.encode(YapAmbientAlertSettings(watchWords: "tea")))
        ]
        for (name, value) in fields where !["vocabulary", "snippets", "privacyLockGeneration"].contains(name) {
            var changed = fields
            if let other = others[name] {
                changed[name] = other
            } else {
                changed[name] = !(try XCTUnwrap(value as? Bool, "\(name) needs another value here"))
            }
            let other = try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: changed))
            XCTAssertNotEqual(other, base, name)
            XCTAssertEqual(other.keepingChanges(since: base, over: base), other, name)
            XCTAssertEqual(base.keepingChanges(since: base, over: other), other, name)
        }
    }

    /// The sounds to listen for are a set, which has no order to compare.
    func testAlertsNobodyChangedHereAreTakenOver() {
        for _ in 0..<50 {
            let base = YapSettings(ambientAlerts: YapAmbientAlertSettings(soundCategories: Set(YapSoundAlertCategory.allCases)))
            var mine = YapSettings(
                ambientAlerts: YapAmbientAlertSettings(soundCategories: Set(YapSoundAlertCategory.allCases.reversed()))
            )
            mine.autoCopyDictations.toggle()
            var stored = base
            stored.ambientAlerts.soundCategories = []
            XCTAssertEqual(mine.keepingChanges(since: base, over: stored).ambientAlerts, stored.ambientAlerts)
        }
    }

    func testWordsAddedOnEitherSideAreKept() {
        let base = YapSettings()
        var mine = base
        mine.vocabulary.insert(YapVocabularyEntry(spokenForm: "yap", replacement: "Yap"), at: 0)
        var stored = base
        stored.vocabulary.append(YapVocabularyEntry(spokenForm: "ghosty", replacement: "Ghostty"))
        let merged = mine.keepingChanges(since: base, over: stored)
        XCTAssertEqual(Set(merged.vocabulary.map(\.replacement)), Set(base.vocabulary.map(\.replacement) + ["Yap", "Ghostty"]))
    }

    // MARK: - The away host

    private func pairedState() -> YapSyncState {
        var state = YapSyncState()
        var first = YapPairedMac(macName: "Mac Studio")
        first.manualHost = "studio.example.ts.net"
        first.manualPort = 48_391
        state.upsertPairedMac(first, makePrimary: true)
        return state
    }

    func testAnAwayHostThatCannotBeSavedIsOwedUntilItIs() throws {
        var state = pairedState()
        XCTAssertTrue(store.saveAwayHost(state.primaryMac?.awayEndpoint, in: &state))
        XCTAssertNil(state.owesAwayHostToSettings)
        let lock = holdSettings()
        XCTAssertFalse(store.saveAwayHost(YapSyncEndpoint(host: "new.example.ts.net", port: 50_000), in: &state))
        XCTAssertFalse(store.saveOwedAwayHost(in: &state))
        XCTAssertEqual(state.owesAwayHostToSettings, true)
        XCTAssertEqual(store.loadSettings().macCompanionHost, "studio.example.ts.net")
        XCTAssertEqual(state.correctingAwayHost(in: store.loadSettings()).macCompanionHost, "new.example.ts.net")
        close(lock)
        // It is in what is saved, so it does not matter whether Yap was closed.
        store.saveSyncState(state)
        var loaded = store.loadSyncState()
        XCTAssertTrue(store.saveOwedAwayHost(in: &loaded))
        XCTAssertNil(loaded.owesAwayHostToSettings)
        XCTAssertEqual(store.loadSettings().macCompanionHost, "new.example.ts.net")
        XCTAssertEqual(store.loadSettings().macCompanionPort, 50_000)
        XCTAssertFalse(store.saveOwedAwayHost(in: &loaded))
    }

    /// A host that was cleared is owed as well, and a Mac's own report does not replace one
    /// that was typed.
    func testAReportedAddressDoesNotReplaceATypedOneThatIsOwed() throws {
        var state = pairedState()
        XCTAssertTrue(store.saveSettings(YapSettings()))
        let lock = holdSettings()
        store.saveAwayHost(YapSyncEndpoint(host: "typed.example.ts.net", port: 50_000), in: &state)
        XCTAssertFalse(store.autoFillAwayHost(from: "100.64.0.9", port: 48_391, in: &state))
        close(lock)
        XCTAssertFalse(store.autoFillAwayHost(from: "100.64.0.9", port: 48_391, in: &state))
        XCTAssertEqual(state.owesAwayHostToSettings, true)
        XCTAssertTrue(store.saveOwedAwayHost(in: &state))
        XCTAssertEqual(store.loadSettings().macCompanionHost, "typed.example.ts.net")

        let again = holdSettings()
        XCTAssertFalse(store.saveAwayHost(nil, in: &state))
        close(again)
        XCTAssertEqual(state.correctingAwayHost(in: store.loadSettings()).macCompanionHost, "")
        XCTAssertTrue(store.autoFillAwayHost(from: "100.64.0.9", port: 48_391, in: &state))
        XCTAssertNil(state.owesAwayHostToSettings)
        XCTAssertEqual(store.loadSettings().macCompanionHost, "100.64.0.9")
    }

    func testNothingIsOwedOnceTheLastMacIsGone() throws {
        var state = pairedState()
        state.owesAwayHostToSettings = true
        state.removePairedMac(id: try XCTUnwrap(state.primaryMac?.id))
        XCTAssertNil(state.owesAwayHostToSettings)
        state = pairedState()
        state.owesAwayHostToSettings = true
        state.isPaired = false
        state.reconcilePairedMacs()
        XCTAssertNil(state.owesAwayHostToSettings)
        // A state from before there was such a thing.
        XCTAssertNil(try JSONDecoder().decode(YapSyncState.self, from: JSONEncoder().encode(YapSyncState())).owesAwayHostToSettings)
    }

    // MARK: - Trying again

    func testSavingIsTriedAgainUntilItWorksOrIsCalledOff() async {
        var tries = 0
        await YapSaveRetry.run(firstWait: 0.001, longestWait: 0.002) {
            tries += 1
            return tries == 5
        }
        XCTAssertEqual(tries, 5)
        let task = Task { @MainActor in
            await YapSaveRetry.run(firstWait: 60) { XCTFail("called off"); return true }
        }
        task.cancel()
        await task.value
    }
}
