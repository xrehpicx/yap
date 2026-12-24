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

    // MARK: - A link in place of Yap's folder

    /// Puts a link where Yap's folder is, and returns what puts the folder back as it was.
    private func linkFolder() throws -> () throws -> Void {
        let files = FileManager.default
        let elsewhere = folder.appendingPathExtension("elsewhere")
        try files.moveItem(at: folder, to: elsewhere)
        try files.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        addTeardownBlock { try? FileManager.default.removeItem(at: elsewhere) }
        return { [folder] in
            try files.removeItem(at: folder!)
            try files.moveItem(at: elsewhere, to: folder!)
        }
    }

    /// The settings file alone, changed by someone whose copy in the defaults never got here.
    private func changeFile(_ change: (inout YapSettings) -> Void) throws {
        let file = folder.appendingPathComponent("yap.shared.settings.v1.json")
        var settings = try decodeSaved(Data(contentsOf: file))
        change(&settings)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(settings).write(to: file)
    }

    private func decodeSaved(_ data: Data) throws -> YapSettings {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(YapSettings.self, from: data)
    }

    /// Privacy Lock and a host are chosen while the folder is a link. The retry, and a
    /// `storeUpdated`, come while it still is, and again once the older settings are back.
    func testTheLockAndAHostChosenBehindALinkAreSavedOnceItIsGone() throws {
        for notices in 0...2 {
            let base = YapSettings(macCompanionHost: "old.example.ts.net", macCompanionPort: 48_391)
            XCTAssertTrue(store.saveSettings(base, explicitUnlock: true))
            let generation = store.loadSettings().privacyLockGeneration
            var baseline = YapSettingsBaseline(store.loadSettings())
            var mine = baseline.settings
            let putBack = try linkFolder()

            mine.macCompanionHost = "new.example.ts.net"
            mine.macCompanionPort = 50_000
            mine.privacyLockEnabled = true
            XCTAssertFalse(store.saveSettings(mine))
            baseline.lockWaitsToBeSaved(true)
            for _ in 0..<3 {
                for _ in 0..<notices { mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true) }
                mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
                XCTAssertFalse(store.saveSettings(mine))
                XCTAssertTrue(store.loadSettings().privacyLockEnabled)
                XCTAssertFalse(store.isPrivacyLockConfirmedOff())
                XCTAssertEqual(baseline.settings.macCompanionHost, "old.example.ts.net")
                XCTAssertFalse(baseline.settings.privacyLockEnabled)
            }

            try putBack()
            try changeFile { $0.defaultCatchUpWindow = .fifteenMinutes }
            XCTAssertFalse(store.loadSettings().privacyLockEnabled, "the file is older than the lock")
            XCTAssertFalse(store.isPrivacyLockConfirmedOff())
            for _ in 0...notices { mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true) }
            XCTAssertTrue(store.saveSettings(mine))

            let saved = try makeStore().loadSettingsWithSource()
            XCTAssertEqual(saved.source, .file)
            XCTAssertTrue(saved.settings.privacyLockEnabled)
            XCTAssertFalse(store.isPrivacyLockConfirmedOff())
            XCTAssertGreaterThan(saved.settings.privacyLockGeneration, generation)
            XCTAssertEqual(saved.settings.macCompanionHost, "new.example.ts.net")
            XCTAssertEqual(saved.settings.macCompanionPort, 50_000)
            XCTAssertEqual(saved.settings.defaultCatchUpWindow, .fifteenMinutes)
        }
    }

    /// The link goes first and the folder comes back later: there is no file in between.
    func testNothingIsLostWhileThereIsNoFolder() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(macCompanionHost: "old.example.ts.net")))
        var baseline = YapSettingsBaseline(store.loadSettings())
        var mine = baseline.settings
        let putBack = try linkFolder()
        mine.macCompanionHost = "new.example.ts.net"
        mine.privacyLockEnabled = true
        XCTAssertFalse(store.saveSettings(mine))
        baseline.lockWaitsToBeSaved(true)
        let aside = folder.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: folder, to: aside)
        XCTAssertEqual(store.loadSettingsWithSource().source, .noFile)
        XCTAssertFalse(store.isPrivacyLockConfirmedOff())
        mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
        try FileManager.default.moveItem(at: aside, to: folder)
        try putBack()
        mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
        XCTAssertTrue(mine.privacyLockEnabled)
        XCTAssertEqual(mine.macCompanionHost, "new.example.ts.net")
    }

    /// Only a host waits: the lock is on for as long as the settings cannot be read, and what
    /// the file says after that, unless it was switched here meanwhile. The guess was left in the
    /// defaults, where it cannot be told from a lock somebody chose: it stays until the user turns
    /// it off.
    func testALockThatIsOnlyAGuessIsNotTakenForChosenAndStaysUntilItIsTurnedOff() throws {
        for isChosen in [false, true] {
            XCTAssertTrue(store.saveSettings(YapSettings(macCompanionHost: "old.example.ts.net"), explicitUnlock: true))
            var baseline = YapSettingsBaseline(store.loadSettings())
            var mine = baseline.settings
            let putBack = try linkFolder()
            mine.macCompanionHost = "new.example.ts.net"
            XCTAssertFalse(store.saveSettings(mine))
            mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
            XCTAssertTrue(mine.privacyLockEnabled)
            XCTAssertFalse(store.saveSettings(mine))
            if isChosen {
                for isOn in [false, true] {
                    mine.privacyLockEnabled = isOn
                    XCTAssertFalse(store.saveSettings(mine))
                    baseline.lockWaitsToBeSaved(isOn)
                    mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
                    XCTAssertEqual(mine.privacyLockEnabled, isOn)
                }
            }
            try putBack()
            mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
            XCTAssertEqual(mine.privacyLockEnabled, isChosen)
            XCTAssertTrue(store.saveSettings(mine))
            XCTAssertTrue(store.loadSettings().privacyLockEnabled)
            XCTAssertFalse(store.isPrivacyLockConfirmedOff())
            XCTAssertEqual(store.loadSettings().macCompanionHost, "new.example.ts.net")
            mine.privacyLockEnabled = false
            XCTAssertTrue(store.saveSettings(mine, explicitUnlock: true))
            XCTAssertTrue(store.isPrivacyLockConfirmedOff())
        }
    }

    /// Nothing waits: what is stored is taken over as it is, and a change made after that is
    /// the only one there is once the file can be read.
    func testAChangeMadeAfterAGuessWasTakenOverIsTheOnlyOneSaved() throws {
        let base = YapSettings(macCompanionHost: "old.example.ts.net")
        XCTAssertTrue(store.saveSettings(base))
        var baseline = YapSettingsBaseline(store.loadSettings())
        let putBack = try linkFolder()
        UserDefaults(suiteName: suite)?.removeObject(forKey: "yap.shared.settings.v1")
        var mine = baseline.adopt(store.loadSettingsWithSource(), over: baseline.settings, isWaiting: false)
        XCTAssertTrue(mine.privacyLockEnabled)
        mine.autoCopyDictations.toggle()
        XCTAssertFalse(store.saveSettings(mine))
        mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
        try putBack()
        mine = baseline.adopt(store.loadSettingsWithSource(), over: mine, isWaiting: true)
        var expected = base
        expected.autoCopyDictations.toggle()
        expected.privacyLockGeneration = mine.privacyLockGeneration
        XCTAssertEqual(mine, expected)
    }

    /// Whoever compares with the stored settings must not find there what was refused.
    func testWhatWasRefusedBehindALinkDoesNotReadAsSaved() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true, macCompanionHost: "studio.example.ts.net")))
        var state = pairedState()
        let putBack = try linkFolder()
        XCTAssertFalse(store.saveAwayHost(YapSyncEndpoint(host: "new.example.ts.net", port: 50_000), in: &state))
        XCTAssertEqual(store.loadSettings().macCompanionHost, "studio.example.ts.net")
        for _ in 0..<2 {
            XCTAssertFalse(store.saveOwedAwayHost(in: &state))
            XCTAssertEqual(state.owesAwayHostToSettings, true)
        }
        // Nor when there is no copy, and the host is what a new install has.
        UserDefaults(suiteName: suite)?.removeObject(forKey: "yap.shared.settings.v1")
        XCTAssertFalse(store.saveAwayHost(nil, in: &state))
        XCTAssertEqual(state.owesAwayHostToSettings, true)
        try putBack()
        XCTAssertTrue(store.saveOwedAwayHost(in: &state))
        XCTAssertNil(state.owesAwayHostToSettings)
        XCTAssertEqual(store.loadSettings().macCompanionHost, "")
    }

    /// The folder becomes a link while the save waits for the lock it opened in there.
    func testAFolderReplacedDuringTheSaveKeepsNothingButTheLock() async throws {
        for isOn in [false, true] {
            XCTAssertTrue(store.saveSettings(YapSettings(macCompanionHost: "old.example.ts.net")))
            let lock = holdSettings()
            store.settingsLockWait = 30
            let store = try XCTUnwrap(self.store)
            let save = Task.detached {
                store.saveSettings(YapSettings(privacyLockEnabled: isOn, macCompanionHost: "new.example.ts.net"))
            }
            try await Task.sleep(for: .milliseconds(200))
            let putBack = try linkFolder()
            close(lock)
            let isSaved = await save.value
            XCTAssertFalse(isSaved)
            let kept = try XCTUnwrap(UserDefaults(suiteName: suite)?.data(forKey: "yap.shared.settings.v1"))
            let settings = try decodeSaved(kept)
            XCTAssertEqual(settings.privacyLockEnabled, isOn)
            XCTAssertEqual(settings.macCompanionHost, "old.example.ts.net")
            try putBack()
            XCTAssertEqual(store.isPrivacyLockConfirmedOff(), !isOn)
        }
    }

    /// The app does all of this through `YapSettingsBaseline`, which the tests above drive.
    func testTheAppMeasuresFromTheBaseline() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../Yap/Services/YapDictationBridge.swift").standardizedFileURL
        let source = try String(contentsOf: app, encoding: .utf8)
        for line in [
            "let loaded = storedSettings.adopt(stored, over: settings, isWaiting: settingsSaveRetry != nil)",
            "if !isSaved { storedSettings.lockWaitsToBeSaved(enabled) }"
        ] { XCTAssertTrue(source.contains(line), line) }
        XCTAssertFalse(source.contains("storedSettings = stored"))
        // Every way settings are saved while others wait takes over what was saved meanwhile first.
        for (start, save) in [
            ("    func saveSettings() {", "store.saveSettings(settings, explicitUnlock: unlockWaitsToBeSaved)"),
            ("    func setAmbientAlerts(", "store.saveSettings(settings, explicitUnlock: unlockWaitsToBeSaved)"),
            ("    func setPrivacyLockEnabled(", "store.saveSettings(next, explicitUnlock: !enabled)")
        ] {
            let body = try XCTUnwrap(source.components(separatedBy: start).last?.components(separatedBy: "\n    }\n").first)
            let adopts = try XCTUnwrap(body.range(of: "adoptStoredSettingsIfWaiting()"), start)
            XCTAssertLessThan(adopts.lowerBound, try XCTUnwrap(body.range(of: save), start).lowerBound)
        }
    }

    // MARK: - What is kept and what is taken over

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
            "cameraTheme": try XCTUnwrap(YapCameraThemeID.allCases.first { $0 != base.cameraTheme }).rawValue,
            "airPodsStemPinchMode": YapAirPodsStemPinchMode.markMoment.rawValue,
            "defaultUPIApp": YapUPIApp.phonePe.rawValue,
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
