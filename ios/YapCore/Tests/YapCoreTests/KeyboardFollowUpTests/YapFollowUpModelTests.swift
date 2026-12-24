import XCTest
@testable import YapCore

/// The whole way from the keys to the chips, on the keyboard's real typing engine and a field held
/// in memory.
@MainActor
final class YapFollowUpModelTests: XCTestCase {
    private final class World: @unchecked Sendable {
        var isUnlocked = true
    }

    private var world: World!
    private var now: TimeInterval = 1_000
    private var bridge: YapInMemoryTextBridge!
    private var coordinator: YapTypingSessionCoordinator!
    private var store: YapFollowUpStore!
    private var model: YapFollowUpModel!

    override func setUp() async throws {
        world = World()
        now = 1_000
        bridge = YapInMemoryTextBridge(documentIdentifier: "chat")
        store = YapFollowUpStore(storageURL: nil) { [world] in world!.isUnlocked }
        model = YapFollowUpModel(store: store, worker: { $0() }, clock: { [unowned self] in self.now })
        model.isOpen = true
        model.setPrivacyLocked(false)
        look()
    }

    private func turn() async { for _ in 0..<3 { await Task.yield() }; await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }

    private func look() {
        let before = bridge.documentContextBeforeInput ?? ""
        model.looked(YapHostLook(
            before: before, hasText: bridge.hasText, selection: bridge.selectedText?.isEmpty == false ? .some : .none,
            documentID: bridge.documentIdentifier
        ))
    }

    private func type(_ text: String) {
        for letter in text {
            now += 0.08
            model.inserted(String(letter))
            bridge.insertText(String(letter))
            look()
        }
    }

    private func dictate(_ text: String) {
        now += 1
        model.inserted(text + " ")
        bridge.insertText(text + " ")
        look()
    }

    /// The app's Send button, and the look the model asks for once the field has settled.
    private func send() async {
        now += 0.5
        bridge.setText("")
        look()
        now += 0.36
        look()
        await turn()
    }

    private var shown: [String] { model.chips.map(\.text) }

    func testChipsAfterASendAndNoneOnceTheUserTypes() async {
        type("On my way")
        XCTAssertEqual(shown, [])
        await send()
        XCTAssertEqual(shown, ["See you soon!", "Need anything?", "Text me if anything changes"])
        model.inserted("H")
        XCTAssertEqual(shown, [], "in the same update")
    }

    func testNoChipsForWhatWasDeletedOrAnotherChat() async {
        type("On my way")
        for _ in 0..<9 {
            now += 0.05
            model.deleted()
            bridge.deleteBackward()
            look()
        }
        now += 3
        look()
        await turn()
        XCTAssertEqual(shown, [])

        type("On my way")
        bridge.documentIdentifier = "another"
        await send()
        XCTAssertEqual(shown, [])

        bridge.documentIdentifier = nil
        look()
        type("On my way")
        await send()
        XCTAssertEqual(shown, [], "no identifier")
    }

    func testTypedAndDictatedMessagesTeachTheSameThing() async {
        for _ in 0..<2 {
            type("The blue one")
            await send()
            dictate("In a medium please")
            await send()
            model.forget()
            look()
        }
        dictate("The blue one")
        await send()
        XCTAssertEqual(shown, ["In a medium please"])
        XCTAssertEqual(model.chips.first?.source, .personal)
    }

    func testTwoMessagesFarApartAreNoPair() async {
        type("The blue one")
        await send()
        now += YapFollowUpModel.pairInterval
        type("In a medium")
        await send()
        XCTAssertEqual(store.learnedCount, 0)
        type("Also a hat")
        await send()
        XCTAssertEqual(store.learnedCount, 1)
    }

    func testAnotherChatIsNoPairEither() async {
        type("The blue one")
        await send()
        bridge.documentIdentifier = "another"
        look()
        type("In a medium")
        await send()
        XCTAssertEqual(store.learnedCount, 0)
    }

    /// The second message may have been sent or deleted, so the third is not known to follow the first.
    func testNothingIsPairedAcrossAMessageThatIsInDoubt() async {
        type("The blue one")
        await send()
        type("Never mindd")
        model.deleted()
        bridge.deleteBackward()
        look()
        bridge.setText("")
        look()
        type("In a medium")
        await send()
        XCTAssertEqual(store.learnedCount, 0)
    }

    func testTheSendKey() async {
        model.returnSends = true
        type("On my way")
        now += 0.1
        model.inserted("\n")
        await send()
        XCTAssertFalse(shown.isEmpty)
    }

    // MARK: Out of date

    func testChipsExpireAndACertainOneIsNotTakenAfter() async {
        type("On my way")
        await send()
        now += YapFollowUpModel.lifetime - 1
        model.dropIfExpired()
        XCTAssertFalse(shown.isEmpty)
        now += 1
        XCTAssertNil(model.take(slot: 0), "even before the timer has come round")
        model.dropIfExpired()
        XCTAssertEqual(shown, [])
    }

    func testNoneGoesFromUnderAFinger() async {
        type("On my way")
        await send()
        now += YapFollowUpModel.lifetime - 0.5
        model.pressed(true)
        now += 0.3
        model.dropIfExpired()
        XCTAssertFalse(shown.isEmpty)
        model.pressed(false)
        XCTAssertEqual(model.take(slot: 0)?.text, "See you soon!", "it was there when the finger came down")
    }

    func testTheLateAnswerToAnEarlierSendIsDropped() async {
        var jobs: [@Sendable () -> Void] = []
        model = YapFollowUpModel(store: store, worker: { jobs.append($0) }, clock: { [unowned self] in self.now })
        model.isOpen = true
        model.setPrivacyLocked(false)
        look()
        type("On my way")
        await send()
        model.inserted("H")
        jobs.forEach { $0() }
        await turn()
        XCTAssertEqual(shown, [])
    }

    // MARK: The thumb

    func testATapMeantForWhatWasThereBeforeTakesNoChip() async {
        type("On my way")
        await send()
        let shownAt = now
        XCTAssertNil(model.take(slot: 0, touchDownAt: shownAt + 0.05), "it set out for a word")
        XCTAssertFalse(shown.isEmpty, "and the chips stay for the next tap")
        now += 0.5
        XCTAssertEqual(model.take(slot: 1, touchDownAt: shownAt + 0.2)?.text, "Need anything?")
        XCTAssertEqual(shown, [])
        XCTAssertNil(model.take(slot: 1), "once")
    }

    /// A finger that slid off a chip, and then a tap that no finger made: VoiceOver's.
    func testAPressThatWasCalledOffSaysNothingOfTheNextTap() async {
        type("On my way")
        await send()
        // Too soon: it set out for a word.
        now += 0.05
        model.pressed(true)
        now += 0.1
        model.pressed(false)
        now += YapFollowUpModel.tapDelay + 0.05
        XCTAssertEqual(model.take(slot: 0)?.text, "See you soon!")
    }

    func testAPressIsUsedUpByTheTapThatWasRefused() async {
        type("On my way")
        await send()
        now += 0.05
        model.pressed(true)
        now += 0.1
        model.pressed(false)
        XCTAssertNil(model.take(slot: 0), "told of right after the finger was gone")
        XCTAssertFalse(shown.isEmpty)
        XCTAssertEqual(model.take(slot: 0)?.text, "See you soon!", "the next has no finger to go by")
    }

    /// Kept, it would have had the chips not out of date for as long as they are up.
    func testAnOldPressDoesNotKeepAChipThatIsOutOfDate() async {
        type("On my way")
        await send()
        now += 1
        model.pressed(true)
        model.pressed(false)
        now += YapFollowUpModel.lifetime
        XCTAssertNil(model.take(slot: 0))
    }

    func testTheChipsDoNotChangeWhileTheyAreUp() async {
        type("On my way")
        await send()
        let before = model.chips
        for _ in 0..<5 {
            now += 1
            look()
            await turn()
            XCTAssertEqual(model.chips, before)
        }
        XCTAssertNil(model.take(slot: 7))
    }

    func testAChipTakenBackOutCountsAgainstIt() async throws {
        type("On my way")
        await send()
        now += 1
        let chip = try XCTUnwrap(model.take(slot: 0))
        model.inserted(chip.text + " ")
        bridge.insertText(chip.text + " ")
        model.pickWentIn()
        for _ in 0..<(chip.text.count + 1) {
            model.deleted()
            bridge.deleteBackward()
        }
        model.pickWasUndone()
        look()
        now += 5
        type("On my way")
        await send()
        XCTAssertFalse(shown.contains(chip.text))
    }

    // MARK: Privacy

    func testPrivacyLockTakesEverythingAwayAtOnce() async {
        type("On my way")
        await send()
        type("Half a mess")
        model.setPrivacyLocked(true)
        XCTAssertEqual(store.learnedCount, 0)
        type("age")
        await send()
        XCTAssertEqual(shown, [])
        model.setPrivacyLocked(false)
        type("Something")
        await send()
        XCTAssertEqual(store.learnedCount, 0, "what came before the lock is not paired with what comes after")

        type("On my way")
        await send()
        XCTAssertFalse(shown.isEmpty)
        model.setPrivacyLocked(true)
        XCTAssertEqual(shown, [])
        XCTAssertNil(model.take(slot: 0))
    }

    func testItCountsAsLockedUntilSomebodySaysNot() async {
        model = YapFollowUpModel(store: store, worker: { $0() }, clock: { [unowned self] in self.now })
        model.isOpen = true
        look()
        type("On my way")
        await send()
        XCTAssertEqual(shown, [])
    }

    func testALockTheKeyboardHasNotHeardOf() async {
        type("On my way")
        world.isUnlocked = false
        await send()
        XCTAssertEqual(shown, [])
        world.isUnlocked = true
        type("On my way")
        await send()
        XCTAssertFalse(shown.isEmpty)
        now += 1
        world.isUnlocked = false
        XCTAssertNil(model.take(slot: 0), "read again right before anything goes in")
        XCTAssertEqual(shown, [])
    }

    /// The settings the keyboard has read say that it is off, and another saved copy that it is on.
    func testChipsGoOnceWhatIsSavedIsNoLongerSaidToBeUnlocked() async {
        for _ in 0..<2 {
            type("The blue one")
            await send()
            type("In a medium")
            await send()
            model.forget()
            look()
        }
        type("On my way")
        await send()
        model.storeWasUpdated()
        XCTAssertFalse(shown.isEmpty, "something else was saved")

        world.isUnlocked = false
        model.storeWasUpdated()
        XCTAssertEqual(shown, [], "with no tap, and no word from the keyboard")
        XCTAssertEqual(store.learnedCount, 0)
        type("On my way")
        world.isUnlocked = true
        await send()
        XCTAssertEqual(shown, [], "nothing was watched meanwhile")

        model.storeWasUpdated()
        look()
        type("On my way")
        await send()
        XCTAssertFalse(shown.isEmpty, "off again")
    }

    // MARK: Going away

    /// What was sent last is still being counted when the keyboard goes: it is saved after that, by
    /// one job that was handed over before `end` returned.
    func testGoingAwaySavesWhatIsStillBeingCounted() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("followups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = YapFollowUpStore.storageURL(inContainer: folder)
        store = YapFollowUpStore(storageURL: file) { [world] in world!.isUnlocked }
        var jobs: [@Sendable () -> Void] = []
        model = YapFollowUpModel(store: store, worker: { jobs.append($0) }, clock: { [unowned self] in self.now })
        model.isOpen = true
        model.setPrivacyLocked(false)
        look()
        type("The blue one")
        await send()
        type("In a medium")
        await send()
        let before = jobs.count
        model.end()
        XCTAssertEqual(jobs.count, before + 1)
        jobs.forEach { $0() }
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("In a medium"))
    }

    func testAResetThatWaitsIsWrittenAsTheLockedKeyboardGoes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("followups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = YapFollowUpStore.storageURL(inContainer: folder)
        store = YapFollowUpStore(storageURL: file) { [world] in world!.isUnlocked }
        store.fileLockTimeout = 0.05
        let first = try XCTUnwrap(YapFollowUpMessage("ok")), next = try XCTUnwrap(YapFollowUpMessage("In a medium"))
        store.record(next, after: first)
        try store.flush()
        model = YapFollowUpModel(store: store, worker: { $0() }, clock: { [unowned self] in self.now })
        try YapLearningFileLock.withLock(for: file, and: [], timeout: 2, setUpFolder: { _ in }) { model.forgetLearned() }
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("medium"))
        world.isUnlocked = false
        model.setPrivacyLocked(true)
        model.end()
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("medium"))
    }

    /// iOS gave the keyboard no time for the reset itself.
    func testAResetThatNeverRanIsMadeUpFor() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("followups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = YapFollowUpStore.storageURL(inContainer: folder)
        store = YapFollowUpStore(storageURL: file) { [world] in world!.isUnlocked }
        store.record(try XCTUnwrap(YapFollowUpMessage("In a medium")), after: try XCTUnwrap(YapFollowUpMessage("ok")))
        try store.flush()
        var refuses = true
        model = YapFollowUpModel(store: store, worker: { if !refuses { $0() } }, clock: { [unowned self] in self.now })
        model.forgetLearned()
        XCTAssertEqual(store.learnedCount, 0, "in memory at once")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("medium"))
        refuses = false
        model.end()
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("medium"))
    }

    /// In the extension: the disk is only used in an activity, and chips go with a lock in any copy.
    func testTheKeyboardIsConnected() throws {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { ios.deleteLastPathComponent() }
        func text(_ path: String) throws -> String { try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8) }
        let keyboard = try text("YapKeyboard/KeyboardViewController.swift")
        XCTAssertTrue(keyboard.contains(#"followUpWorker: Self.keptRunningFromTheCall(on: "app.yap.keyboard.followups")"#))
        let update = try XCTUnwrap(keyboard.components(separatedBy: "viewModel.onStoreUpdated = {").last?.components(separatedBy: "\n        }").first)
        XCTAssertTrue(update.contains("typing?.followUps.storeWasUpdated()"))
        XCTAssertTrue(try text("Shared/Keyboard/YapKeyboardTypingSession.swift").contains("worker: followUpWorker, clock: Self.now"))
        // One activity for each job, and none in it.
        for name in ["YapFollowUpModel", "YapFollowUpStore"] {
            XCTAssertFalse(try text("YapCore/Sources/YapCore/Keyboard/FollowUp/\(name).swift").contains("performExpiringActivity"))
        }
    }

    func testLearningOffHasOnlyYapsOwn() async {
        for _ in 0..<2 {
            type("On my way")
            await send()
            type("Bring the dog")
            await send()
            model.forget()
            look()
        }
        type("On my way")
        await send()
        XCTAssertEqual(shown.first, "Bring the dog")
        model.isLearningEnabled = false
        XCTAssertEqual(shown, [])
        let count = store.learnedCount
        type("On my way")
        await send()
        XCTAssertFalse(shown.isEmpty)
        XCTAssertTrue(model.chips.allSatisfy { $0.source == .starter })
        type("And the cat")
        await send()
        XCTAssertEqual(store.learnedCount, count)
    }

    func testAFieldThatIsNoneForMessages() async {
        type("On my way")
        await send()
        model.isOpen = false
        XCTAssertEqual(shown, [])
        type("On my way")
        await send()
        XCTAssertEqual(shown, [])
    }

    func testWhichFieldsAreForMessages() {
        func may(_ traits: YapTextFieldTraits = .init(), _ key: YapReturnKeyType = .default, _ type: String? = nil, all: Bool = true) -> Bool {
            YapFollowUpModel.mayFollow(traits: traits, returnKeyType: key, contentType: type, saysAll: all)
        }
        XCTAssertTrue(may())
        XCTAssertTrue(may(.init(), .send))
        XCTAssertFalse(may(all: false), "it may be a password's")
        XCTAssertFalse(may(.init(isSecureTextEntry: true)))
        XCTAssertFalse(may(.init(isCodeOrIdentifierField: true)))
        XCTAssertFalse(may(.init(autocorrectionEnabled: false, spellCheckingEnabled: false)), "a terminal")
        for type in ["password", "one-time-code", "cc-number", "email", "name", "street-address", "URL"] {
            XCTAssertFalse(may(.init(), .default, type), type)
        }
        for key in YapReturnKeyType.allCases where key != .default && key != .send { XCTAssertFalse(may(.init(), key), "\(key)") }
        let allowed: Set<YapKeyboardKind> = [.default, .asciiCapable, .twitter]
        for raw in 0...12 {
            let kind = YapKeyboardKind(uiKeyboardTypeRawValue: raw)
            XCTAssertEqual(may(.init(keyboardKind: kind)), allowed.contains(kind), "\(kind)")
        }
    }

    // MARK: On the typing engine

    /// The chip goes in by the way a sentence does, and one Backspace takes all of it out.
    func testAChipGoesInAndOneBackspaceTakesItOut() {
        let field = YapInMemoryTextBridge(documentIdentifier: "chat")
        let engine = YapTypingSessionCoordinator(bridge: field, spellChecker: NoSpellChecker(), now: now)
        XCTAssertTrue(engine.hostLook.isBlank)
        let candidate = YapSentenceCandidate(text: engine.shapedOpening("can't wait!"), source: .starter, score: 1)
        XCTAssertEqual(candidate.text, "Can’t wait!")
        XCTAssertTrue(engine.handleSentenceSuggestionTap(candidate, now: now).contains(.suggestionAccepted))
        XCTAssertEqual(field.documentContextBeforeInput, "Can’t wait! ")
        engine.handleHostCallback(now: now + 0.1)
        XCTAssertEqual(engine.hostLook.before, "Can’t wait! ")
        XCTAssertTrue(engine.handleBackspaceDown(now: now + 1).contains(.undidReplacement))
        XCTAssertFalse(field.hasText)
    }

    private struct NoSpellChecker: YapSpellChecking {
        func isMisspelled(_ word: String, language: String) -> Bool { false }
        func guesses(forWord word: String, language: String) -> [String] { [] }
        func completions(forPartialWord partial: String, language: String) -> [String] { [] }
    }

    // MARK: Sources

    func testItIsFoundationOnlyAndLogsNothing() throws {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { ios.deleteLastPathComponent() }
        let folder = ios.appendingPathComponent("YapCore/Sources/YapCore/Keyboard/FollowUp")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 6)
        for file in files + [ios.appendingPathComponent("Shared/Keyboard/YapFollowUpBar.swift")] {
            let text = try String(contentsOf: file, encoding: .utf8)
            let imports = Set(text.components(separatedBy: "\n").filter { $0.hasPrefix("import ") })
            XCTAssertTrue(imports.isSubset(of: ["import Foundation", "import Combine", "import SwiftUI", "import YapCore"]), "\(imports)")
            for call in ["print(", "NSLog(", "os_log(", "Logger(", "yapLog", "UserDefaults", "URLSession", "FoundationModels", "LanguageModelSession", "ScrollView"] {
                XCTAssertFalse(text.contains(call), "\(file.lastPathComponent): \(call)")
            }
        }
    }
}
