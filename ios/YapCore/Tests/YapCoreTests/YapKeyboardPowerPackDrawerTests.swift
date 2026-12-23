import XCTest
@testable import YapCore

/// The drawers over the keys: which there are, what they read and when, and that Privacy
/// Lock takes the private ones away at once.
@MainActor
final class YapKeyboardPowerPackDrawerTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!

    /// Holds work back until the test lets it go, as a busy disk would.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [@Sendable () -> Void] = []
        var count: Int { lock.withLock { waiting.count } }
        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { waiting.append(job) } }
        func open() {
            let jobs = lock.withLock { defer { waiting = [] }; return waiting }
            jobs.forEach { $0() }
        }
    }

    /// Whether the pasteboard was read.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    override func setUp() async throws {
        suite = "yap-k3-drawers-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        setLock(false)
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

    private func settle(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// One turn of the main queue: whatever was handed back is taken.
    private func turn() async { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }

    func testOpeningReadsAndClosingLetsGo() async throws {
        let history = YapClipboardHistoryStore(store: store)
        try history.capture("see you at noon")
        let model = YapKeyboardDrawerModel(store: store)
        XCTAssertNil(model.open)
        XCTAssertTrue(model.clipboard.isEmpty, "nothing is read before a drawer opens")
        model.show(.clipboard)
        await settle { model.clipboard.count == 1 }
        let item = try XCTUnwrap(model.clipboard.first)
        XCTAssertEqual(model.textToInsert(item), "see you at noon")
        model.setPinned(true, item)
        await settle { model.clipboard.first?.isPinned == true }
        model.show(.kaomoji)
        XCTAssertTrue(model.clipboard.isEmpty, "held only while it is on screen")
        XCTAssertNil(model.textToInsert(item))
        model.close()
        XCTAssertNil(model.open)
        model.toggle()
        XCTAssertEqual(model.open, .kaomoji, "the one used last")
        model.show(.clipboard)
        await settle { model.clipboard.count == 1 }
        model.delete(try XCTUnwrap(model.clipboard.first))
        await settle { model.clipboard.isEmpty }
        XCTAssertTrue(history.items().isEmpty)
    }

    func testPrivacyLockClosesAndClearsAPrivateDrawerAtOnce() async throws {
        try YapClipboardHistoryStore(store: store).capture("dinner at eight")
        try YapCustomStickerStore(store: store).addText("on my way!")
        let model = YapKeyboardDrawerModel(store: store)
        for drawer in [YapKeyboardDrawer.clipboard, .stickers] {
            model.show(drawer)
            await settle { !model.clipboard.isEmpty || !model.stickers.isEmpty }
            model.setPrivacyLocked(true)
            XCTAssertNil(model.open, "\(drawer)")
            XCTAssertTrue(model.clipboard.isEmpty && model.stickers.isEmpty, "\(drawer)")
            XCTAssertEqual(model.available, [.emoji, .kaomoji])
            model.show(drawer)
            XCTAssertNil(model.open, "cannot be opened under the lock")
            model.toggle()
            XCTAssertEqual(model.open, .emoji, "never back to a private one")
            model.close()
            model.setPrivacyLocked(false)
            XCTAssertNil(model.open)
        }
    }

    func testAReadThatIsLateIsDroppedOnceTheLockIsOn() async throws {
        try YapClipboardHistoryStore(store: store).capture("dinner at eight")
        let gate = Gate()
        let model = YapKeyboardDrawerModel(store: store, worker: { gate.add($0) })
        model.show(.clipboard)
        XCTAssertEqual(gate.count, 1)
        // Read while it was still allowed, handed over after.
        gate.open()
        model.setPrivacyLocked(true)
        await turn()
        XCTAssertTrue(model.clipboard.isEmpty)
        XCTAssertNil(model.open)
    }

    func testALockTheKeyboardHasNotHeardOfStillCounts() async throws {
        try YapClipboardHistoryStore(store: store).capture("dinner at eight")
        let model = YapKeyboardDrawerModel(store: store)
        model.show(.clipboard)
        await settle { !model.clipboard.isEmpty }
        let item = try XCTUnwrap(model.clipboard.first)
        setLock(true)
        XCTAssertNil(model.textToInsert(item), "asked of the saved settings at the tap")
        XCTAssertNil(model.open)
        XCTAssertTrue(model.isPrivacyLocked)
        let wasRead = Flag()
        model.saveCopied(types: ["public.utf8-plain-text"]) { wasRead.set(); return "a new secret plan" }
        await turn()
        XCTAssertFalse(wasRead.isSet)
        setLock(false)
        XCTAssertEqual(YapClipboardHistoryStore(store: store).items().map(\.text), ["dinner at eight"])
    }

    func testTheDrawersHaveNoPlaceInASensitiveField() {
        for type in ["one-time-code", "cc-number", "cc-csc", "cc-exp", "password", "new-password", "username"] {
            let field = YapTextFieldTraits(isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType(type))
            XCTAssertEqual(field.keyboardKind, .default)
            XCTAssertFalse(YapKeyboardDrawer.isOffered(in: field), type)
        }
        XCTAssertFalse(YapKeyboardDrawer.isOffered(in: YapTextFieldTraits(isSecureTextEntry: true)))
        for kind in [YapKeyboardKind.numberPad, .phonePad, .namePhonePad, .decimalPad, .asciiCapableNumberPad] {
            XCTAssertFalse(YapKeyboardDrawer.isOffered(in: YapTextFieldTraits(keyboardKind: kind)), "\(kind)")
        }
        for kind in [YapKeyboardKind.default, .asciiCapable, .emailAddress, .url, .webSearch, .twitter] {
            XCTAssertTrue(YapKeyboardDrawer.isOffered(in: YapTextFieldTraits(keyboardKind: kind)), "\(kind)")
        }
    }

    private enum LockChange: CaseIterable {
        /// Yap saved it, and this keyboard has not heard.
        case savedOnly
        /// This keyboard was told, and the file is still to be written.
        case heardOnly
        case both
        /// On and off again: what was asked for before it stays dropped.
        case onAndOff
    }

    /// The save waits behind other work, and Privacy Lock goes on before its turn comes. The
    /// pasteboard is not read then, not even to be turned away by the store.
    func testACopyThatWaitsIsNeverReadOnceTheLockIsOn() async throws {
        for change in LockChange.allCases {
            for drawer in [YapKeyboardDrawer.clipboard, .stickers] {
                let gate = Gate()
                let model = YapKeyboardDrawerModel(store: store, worker: { gate.add($0) })
                model.show(drawer)
                gate.open()
                await turn()
                let wasRead = Flag()
                if drawer == .clipboard {
                    model.saveCopied(types: []) { wasRead.set(); return "see you at noon" }
                } else {
                    model.addSticker(types: []) { wasRead.set(); return .text("see you at noon") }
                }
                XCTAssertEqual(gate.count, 1)
                if change != .heardOnly { setLock(true) }
                if change != .savedOnly { model.setPrivacyLocked(true) }
                if change == .onAndOff {
                    setLock(false)
                    model.setPrivacyLocked(false)
                }
                gate.open()
                await turn()
                XCTAssertFalse(wasRead.isSet, "\(change) \(drawer)")
                XCTAssertNil(model.open, "\(change) \(drawer)")
                XCTAssertNil(model.note, "\(change) \(drawer)")
                XCTAssertEqual(model.isPrivacyLocked, change != .onAndOff, "\(change) \(drawer)")
                setLock(false)
                XCTAssertTrue(YapClipboardHistoryStore(store: store).items().isEmpty, "\(change)")
                XCTAssertTrue(YapCustomStickerStore(store: store).stickers().isEmpty, "\(change)")
            }
        }
    }

    /// The lock goes on and off again in Yap while the save waits, and this keyboard hears of
    /// neither: by the time anyone asks, it is off as it was.
    func testACopyThatWaitsIsNotReadAfterALockThatCameAndWent() async throws {
        for drawer in [YapKeyboardDrawer.clipboard, .stickers] {
            let gate = Gate()
            let model = YapKeyboardDrawerModel(store: store, worker: { gate.add($0) })
            model.show(drawer)
            gate.open()
            await turn()
            let wasRead = Flag()
            func ask() {
                if drawer == .clipboard {
                    model.saveCopied(types: []) { wasRead.set(); return "see you at noon" }
                } else {
                    model.addSticker(types: []) { wasRead.set(); return .text("see you at noon") }
                }
            }
            ask()
            setLock(true)
            setLock(false)
            gate.open()
            await turn()
            XCTAssertFalse(wasRead.isSet, "\(drawer)")
            XCTAssertNil(model.open, "\(drawer)")
            XCTAssertNil(model.note, "\(drawer)")
            XCTAssertFalse(model.isPrivacyLocked, "it is off again: \(drawer)")
            XCTAssertTrue(YapClipboardHistoryStore(store: store).items().isEmpty)
            XCTAssertTrue(YapCustomStickerStore(store: store).stickers().isEmpty)
            // What is asked for from now on is kept, and other settings being saved is no lock.
            model.show(drawer)
            ask()
            setLock(false)
            gate.open()
            await turn()
            XCTAssertTrue(wasRead.isSet, "\(drawer)")
            XCTAssertEqual(model.note, drawer == .clipboard ? "Saved" : "Added")
            try YapClipboardHistoryStore(store: store).clearAll()
        }
    }

    /// The same while iOS asks the user about the copy: it was read, and is not kept.
    func testACopyThatWasBeingReadIsDroppedAfterALockThatCameAndWent() async throws {
        let store = try XCTUnwrap(store)
        let onAndOff: @Sendable () -> Void = {
            store.saveSettings(YapSettings(privacyLockEnabled: true))
            store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        }
        for drawer in [YapKeyboardDrawer.clipboard, .stickers] {
            let model = YapKeyboardDrawerModel(store: store)
            model.show(drawer)
            if drawer == .clipboard {
                model.saveCopied(types: []) { onAndOff(); return "see you at noon" }
            } else {
                model.addSticker(types: []) { onAndOff(); return .text("see you at noon") }
            }
            await settle { model.open == nil }
            XCTAssertFalse(model.isPrivacyLocked)
            XCTAssertTrue(YapClipboardHistoryStore(store: store).items().isEmpty)
            XCTAssertTrue(YapCustomStickerStore(store: store).stickers().isEmpty)
        }
    }

    func testACopyThatWaitsIsNotReadOnceTheSettingsAreDamaged() async throws {
        let gate = Gate()
        let model = YapKeyboardDrawerModel(store: store, worker: { gate.add($0) })
        model.show(.clipboard)
        let wasRead = Flag()
        model.saveCopied(types: []) { wasRead.set(); return "see you at noon" }
        try Data("{".utf8).write(to: folder.appendingPathComponent(YapDrawerSharedFiles.settingsName))
        gate.open()
        await turn()
        XCTAssertFalse(wasRead.isSet)
        XCTAssertTrue(model.isPrivacyLocked)
    }

    // MARK: The Count Of Privacy Locks

    private var generation: UInt64 { store.loadSettings().privacyLockGeneration }

    func testTheKeyboardLockGenerationOnlyGoesUp() throws {
        XCTAssertEqual(generation, 0)
        let stale = store.loadSettings()
        setLock(true)
        XCTAssertEqual(generation, 1)
        store.saveSettings(stale, explicitUnlock: true)
        XCTAssertEqual(generation, 1, "an older copy does not take it back")
        var ahead = stale
        ahead.privacyLockGeneration = 7
        store.saveSettings(ahead)
        XCTAssertEqual(generation, 7)
        setLock(true)
        setLock(false)
        XCTAssertEqual(generation, 8)
        XCTAssertEqual(store.savedPrivacyLock(), .off(generation: 8))
        ahead.privacyLockGeneration = .max
        ahead.privacyLockEnabled = true
        store.saveSettings(ahead)
        XCTAssertEqual(generation, .max, "and does not run over")
    }

    func testTheKeyboardLockGenerationOutlivesDamagedSettings() throws {
        for _ in 0..<5 { setLock(true) }
        setLock(false)
        XCTAssertEqual(generation, 5)
        let file = folder.appendingPathComponent(YapDrawerSharedFiles.settingsName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        // The copy in the defaults still has it, and what the file had cannot be told.
        for damagesBoth in [false, true] {
            let before = generation
            try Data("{".utf8).write(to: file)
            if damagesBoth { defaults.set(Data("x".utf8), forKey: "yap.shared.settings.v1") }
            XCTAssertNil(YapDrawerSharedFiles(store: store).unlockedGeneration())
            setLock(true)
            setLock(false)
            XCTAssertGreaterThan(generation, before, "both: \(damagesBoth)")
        }
    }

    /// One damaged copy does not hide what the other one says, however far ahead that is.
    func testADamagedCopyNeverTakesTheKeyboardLockGenerationBack() throws {
        let key = "yap.shared.settings.v1"
        let file = folder.appendingPathComponent(YapDrawerSharedFiles.settingsName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ahead: UInt64 = 2_000_000_000_000_000
        var settings = YapSettings()
        settings.privacyLockGeneration = ahead
        XCTAssertTrue(store.saveSettings(settings))
        XCTAssertEqual(generation, ahead)
        let damages: [(String, () throws -> Void)] = [
            ("the defaults", { defaults.set("not data", forKey: key) }),
            ("the file", { try Data("{".utf8).write(to: file) }),
            ("both", { try Data("{".utf8).write(to: file); defaults.set(7, forKey: key) }),
            ("the lock file", { try Data("no number, and a good deal longer than one".utf8).write(to: self.store.settingsLockURL) }),
        ]
        var before = ahead
        for (what, damage) in damages {
            for isOn in [false, true] {
                try damage()
                XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: isOn), explicitUnlock: !isOn))
                XCTAssertGreaterThan(generation, before, "\(what), lock on: \(isOn)")
                before = generation
            }
        }
        // Gone altogether, as if Yap were new: what waited from before is still told apart.
        try FileManager.default.removeItem(at: file)
        defaults.removeObject(forKey: key)
        setLock(false)
        XCTAssertEqual(generation, before)
        // Nor does it run over.
        settings.privacyLockGeneration = .max
        store.saveSettings(settings)
        defaults.set("not data", forKey: key)
        store.saveSettings(YapSettings())
        XCTAssertEqual(generation, .max)
    }

    /// The other process is in the middle of saving and does not get done.
    func testNothingIsSavedWithoutTheLockOnTheKeyboardSettings() throws {
        setLock(true)
        let file = folder.appendingPathComponent(YapDrawerSharedFiles.settingsName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let saved = try Data(contentsOf: file)
        let other = open(store.settingsLockURL.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(other, 0)
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0)
        store.settingsLockWait = 0.05
        for isOn in [false, true] {
            XCTAssertFalse(store.saveSettings(YapSettings(privacyLockEnabled: isOn)))
            XCTAssertEqual(try Data(contentsOf: file), saved)
            XCTAssertEqual(defaults.data(forKey: "yap.shared.settings.v1"), saved)
        }
        XCTAssertEqual(generation, 1)
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        close(other)
        // The lock that could not be saved was on all the same: it counts, once.
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertEqual(generation, 2)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false)))
        XCTAssertEqual(generation, 2)
        // Nor when there can be no lock file at all.
        try FileManager.default.removeItem(at: store.settingsLockURL)
        try FileManager.default.createDirectory(at: store.settingsLockURL, withIntermediateDirectories: false)
        XCTAssertFalse(store.saveSettings(YapSettings()))
        XCTAssertEqual(generation, 2)
    }

    /// It waits for a save that does get done.
    func testSavingWaitsForTheOtherProcessToFinishWithTheKeyboardSettings() throws {
        let other = open(store.settingsLockURL.path, O_RDWR)
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0)
        store.settingsLockWait = 60
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { close(other) }
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertEqual(generation, 1)
    }

    /// Yap and the keyboard both start for the first time: no folder, no lock file, and every
    /// save has to go through.
    func testTheFirstKeyboardSettingsOfANewInstallAreSaved() throws {
        let suite = try XCTUnwrap(suite)
        for round in 0..<20 {
            let fresh = folder.appendingPathComponent("new-\(round)/YapShared")
            let stores = try (0..<4).map { _ in
                let store = YapSharedStore(
                    customContainerURL: fresh, customDefaults: try XCTUnwrap(UserDefaults(suiteName: "\(suite)-new")),
                    enableDarwinNotifications: false
                )
                store.settingsLockWait = 60
                return store
            }
            try FileManager.default.removeItem(at: fresh.deletingLastPathComponent())
            let failed = Flag()
            DispatchQueue.concurrentPerform(iterations: 4) { index in
                if !stores[index].saveSettings(YapSettings(privacyLockEnabled: true)) { failed.set() }
            }
            XCTAssertFalse(failed.isSet, "round \(round)")
            XCTAssertEqual(stores[0].loadSettings().privacyLockGeneration, 4, "round \(round)")
            UserDefaults.standard.removePersistentDomain(forName: "\(suite)-new")
        }
    }

    func testSettingsFromBeforeTheKeyboardLockGenerationReadAsZero() throws {
        let old = try JSONDecoder().decode(YapSettings.self, from: Data(#"{"privacyLockEnabled":true}"#.utf8))
        XCTAssertTrue(old.privacyLockEnabled)
        XCTAssertEqual(old.privacyLockGeneration, 0)
        let odd = try JSONDecoder().decode(YapSettings.self, from: Data(#"{"privacyLockGeneration":"x","macCompanionPort":9}"#.utf8))
        XCTAssertEqual(odd.privacyLockGeneration, 0)
        XCTAssertEqual(odd.macCompanionPort, 9)
    }

    /// Two stores share no lock in memory, as Yap and the keyboard do not. Every lock counts.
    func testNoKeyboardLockGenerationIsLostWhenTwoStoresSaveAtOnce() throws {
        let stores = try (0..<2).map { _ in
            let store = YapSharedStore(
                customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                enableDarwinNotifications: false
            )
            // However busy this Mac is.
            store.settingsLockWait = 60
            return store
        }
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            stores[index % 2].saveSettings(YapSettings(privacyLockEnabled: index % 4 < 2), explicitUnlock: index % 4 >= 2)
        }
        XCTAssertEqual(generation, 20)
    }

    /// iOS asks the user before it hands over what was copied, and the lock goes on meanwhile.
    func testACopyThatWasBeingReadIsDroppedWhenTheLockGoesOn() async throws {
        let store = try XCTUnwrap(store)
        let lockNow: @Sendable () -> Void = {
            var settings = YapSettings()
            settings.privacyLockEnabled = true
            store.saveSettings(settings)
        }
        for drawer in [YapKeyboardDrawer.clipboard, .stickers] {
            let model = YapKeyboardDrawerModel(store: store)
            model.show(drawer)
            if drawer == .clipboard {
                model.saveCopied(types: []) { lockNow(); return "see you at noon" }
            } else {
                model.addSticker(types: []) { lockNow(); return .text("see you at noon") }
            }
            await settle { model.isPrivacyLocked }
            XCTAssertNil(model.open)
            setLock(false)
            XCTAssertTrue(YapClipboardHistoryStore(store: store).items().isEmpty)
            XCTAssertTrue(YapCustomStickerStore(store: store).stickers().isEmpty)
        }
    }

    /// Closing the drawer is not Privacy Lock: what the user asked to keep is kept.
    func testACopyIsStillKeptWhenTheDrawerClosesFirst() async throws {
        let gate = Gate()
        let model = YapKeyboardDrawerModel(store: store, worker: { gate.add($0) })
        model.show(.clipboard)
        model.saveCopied(types: []) { "see you at noon" }
        model.close()
        gate.open()
        await turn()
        XCTAssertEqual(YapClipboardHistoryStore(store: store).items().map(\.text), ["see you at noon"])
        XCTAssertTrue(model.clipboard.isEmpty)
    }

    func testNothingIsRecordedUnderTheLock() async throws {
        let model = YapKeyboardDrawerModel(store: store)
        setLock(true)
        model.setPrivacyLocked(true)
        model.show(.emoji)
        model.picked("😀")
        model.addSticker(types: []) { .text("hello") }
        model.saveCopied(types: []) { "hello" }
        try await Task.sleep(for: .milliseconds(80))
        setLock(false)
        XCTAssertTrue(YapEmojiRecentsStore(store: store).load().entries.isEmpty)
        XCTAssertTrue(YapCustomStickerStore(store: store).stickers().isEmpty)
        XCTAssertTrue(YapClipboardHistoryStore(store: store).items().isEmpty)
    }

    func testRecentEmojiGoWithTheLockAndTheEmojiStay() async throws {
        try YapEmojiRecentsStore(store: store).record("👍")
        let model = YapKeyboardDrawerModel(store: store)
        model.show(.emoji)
        await settle { !model.recents.entries.isEmpty }
        model.select(YapEmojiCategory.recents)
        XCTAssertEqual(model.shownEmoji.map(\.character), ["👍"])
        model.setPrivacyLocked(true)
        XCTAssertEqual(model.open, .emoji, "nobody's own words are in it")
        XCTAssertEqual(model.emojiCategory, .smileys)
        XCTAssertEqual(model.emojiCategories.first, .recents, "the tab stays, with what everyone gets in it")
        XCTAssertEqual(model.emojiShelf.emoji.map(\.character), YapEmojiFavourites.starters)
        XCTAssertFalse(model.shownEmoji.isEmpty)
        model.setPrivacyLocked(false)
        await settle { !model.recents.entries.isEmpty }
    }

    func testASkinToneIsKeptForTheNextOnes() async throws {
        let model = YapKeyboardDrawerModel(store: store)
        model.show(.emoji)
        let wave = try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: "👋"))
        model.picked(wave.applying(.dark), tone: .dark)
        XCTAssertEqual(model.text(for: wave), "👋🏿")
        await settle { YapEmojiRecentsStore(store: self.store).load().recent == ["👋🏿"] }
        XCTAssertEqual(YapEmojiRecentsStore(store: store).load().preferredSkinTone, .dark)
    }

    func testCopiedTextIsCheckedBeforeItIsReadAndBeforeItIsKept() async throws {
        let model = YapKeyboardDrawerModel(store: store)
        model.show(.clipboard)
        await turn()
        let wasRead = Flag()
        model.saveCopied(types: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]) { wasRead.set(); return "x" }
        XCTAssertFalse(wasRead.isSet, "marked as a password: never read")
        XCTAssertEqual(model.note, YapKeyboardDrawerModel.explain(YapClipboardSkipReason.concealed))
        model.saveCopied(types: []) { "482910" }
        await settle { model.note == YapKeyboardDrawerModel.explain(YapClipboardSkipReason.oneTimeCode) }
        model.saveCopied(types: []) { "see you at noon" }
        await settle { model.clipboard.map(\.text) == ["see you at noon"] }
        XCTAssertEqual(model.note, "Saved")
        model.show(.stickers)
        XCTAssertNil(model.note)
        model.addSticker(types: []) { .text("482910") }
        await settle { model.note == YapKeyboardDrawerModel.explain(YapClipboardSkipReason.oneTimeCode) }
        model.addSticker(types: []) { .text("on my way!") }
        await settle { model.stickers.first?.text == "on my way!" }
        XCTAssertEqual(model.textToInsert(try XCTUnwrap(model.stickers.first)), "on my way!")
    }

    func testWithoutStorageThereAreOnlyTheCatalogs() async {
        for model in [YapKeyboardDrawerModel(store: nil), YapKeyboardDrawerModel(store: store)] {
            model.hasStorage = false
            model.show(.clipboard)
            let wasRead = Flag()
            model.saveCopied(types: []) { wasRead.set(); return "hello" }
            model.show(.emoji)
            model.picked("😀")
            await turn()
            XCTAssertFalse(wasRead.isSet)
            XCTAssertFalse(model.shownEmoji.isEmpty)
        }
        XCTAssertTrue(YapEmojiRecentsStore(store: store).load().entries.isEmpty)
    }
}
