import Foundation
import XCTest
@testable import YapCore

/// What a typing session teaches the personal model, through the coordinator the keyboard uses.
final class YapTypingLearningTests: XCTestCase {
    private let model = YapPersonalKeyboardModel(storageURL: nil)

    private func harness(
        _ text: String = "", traits: YapTextFieldTraits = YapTextFieldTraits(), checker: MockSpellChecker = MockSpellChecker()
    ) -> TypingHarness {
        let harness = TypingHarness(text: text, traits: traits, checker: checker)
        harness.coordinator.personalModel = model
        return harness
    }

    private func swipe(_ candidates: [String], in harness: TypingHarness) {
        harness.advance(0.3)
        harness.coordinator.handleGlide(candidates: candidates, now: harness.now)
    }

    func testTypedWordsAreLearnedWithWhatCameBefore() {
        let harness = harness()
        for _ in 0..<2 { harness.type("lunch with Oluwaseun today. ") }
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.nextWords(after: "with"), ["Oluwaseun"])
        XCTAssertEqual(model.nextWords(after: "Oluwaseun", beforePrevious: "with"), ["today"])
        XCTAssertEqual(model.nextWords(after: "today"), [], "a new sentence follows nothing")
        XCTAssertEqual(model.completions(for: "lun"), ["lunch"], "the capital was the sentence's")
        XCTAssertEqual(harness.coordinator.rememberedText, [])
    }

    func testLearnedWordsReachTheBar() {
        let harness = harness()
        for _ in 0..<2 { harness.type("ping Oluwaseun now. ") }
        XCTAssertEqual(harness.type("ping ").quickType?.primary?.text, "Oluwaseun")
        XCTAssertEqual(harness.type("Olu").quickType?.primary?.text, "Oluwaseun")
        model.isPrivacyLocked = true
        XCTAssertNotEqual(harness.key("w").quickType?.primary?.text, "Oluwaseun")
    }

    /// What the keyboard does when Privacy Lock goes on: the model forgets, and so does
    /// everything the session was holding to offer.
    func testPrivacyLockTakesASwipesAlternatesOffTheBar() throws {
        for mode in [YapTypingSessionCoordinator.QuickTypeMode.inline, .deferred] {
            let harness = harness()
            let coordinator = harness.coordinator
            coordinator.quickTypeMode = mode
            for _ in 0..<3 { harness.type("xylotest xylotext ") }
            swipe(["xylotest", "xylotext"], in: harness)
            harness.backspace()
            let alternate = try XCTUnwrap(coordinator.pinnedQuickType?.primary)
            XCTAssertEqual(alternate.text, "xylotext")
            let text = harness.text
            let generation = coordinator.editGeneration
            let staleBar = coordinator.quickType

            model.isPrivacyLocked = true
            coordinator.forgetSuggestions()
            XCTAssertNil(coordinator.pinnedQuickType)
            XCTAssertTrue(coordinator.quickType.isEmpty)
            XCTAssertEqual(coordinator.rememberedText, [])
            XCTAssertFalse(coordinator.publishQuickType(staleBar, forGeneration: generation), "worked out before the lock")
            XCTAssertFalse(coordinator.refreshQuickType().slots.contains { $0?.kind == .glide })

            // The very candidate that was on it, tapped by a finger already on its way.
            XCTAssertEqual(coordinator.handleSuggestionTap(alternate, now: harness.now).events, [.ignored])
            XCTAssertEqual(harness.text, text)
            model.isPrivacyLocked = false
            XCTAssertNil(coordinator.pinnedQuickType, "came back after the lock")
            XCTAssertEqual(coordinator.handleSuggestionTap(alternate, now: harness.now).events, [.ignored])

            // Swiping goes on as before, and its alternates can still be swapped in.
            swipe(["there", "three"], in: harness)
            harness.backspace()
            XCTAssertEqual(coordinator.handleSuggestionTap(slot: 1, now: harness.now).events, [.glideReplaced])
            XCTAssertTrue(harness.text.hasSuffix(" three"))
        }
    }

    func testForgettingSuggestionsDropsWhatTheCorrectorAndTheUndoPillRemember() {
        let harness = harness(checker: MockSpellChecker(guesses: ["teh": ["the"]]))
        harness.type("teh ")
        XCTAssertNotNil(harness.coordinator.shadowEngine.lastAutoReplacement)
        harness.coordinator.forgetSuggestions()
        XCTAssertNil(harness.coordinator.shadowEngine.lastAutoReplacement)
        XCTAssertFalse(harness.coordinator.refreshQuickType().slots.contains { $0?.kind == .undo })
        XCTAssertEqual(harness.text, "The ")
    }

    func testNothingTypedInASensitiveFieldIsLearnedOrHeld() {
        for traits in [
            YapTextFieldTraits(isSecureTextEntry: true), YapTextFieldTraits(isCodeOrIdentifierField: true),
            YapTextFieldTraits(keyboardKind: .url), YapTextFieldTraits(keyboardKind: .emailAddress),
            YapTextFieldTraits(keyboardKind: .numberPad), YapTextFieldTraits(keyboardKind: .phonePad)
        ] {
            let harness = harness(traits: traits)
            harness.type("correct horse battery staple ")
            XCTAssertEqual(harness.coordinator.rememberedText.filter { !"correct horse battery staple ".hasSuffix($0) }, [])
            harness.coordinator.handleDisappear()
        }
        // An email or web address field that does not say so in its keyboard.
        let email = harness()
        email.coordinator.isSensitiveContent = true
        email.type("correct horse ")
        email.coordinator.handleDisappear()
        // Privacy Lock and the user's own switch.
        for hide in [\YapPersonalKeyboardModel.isPrivacyLocked, \.isLearningEnabled] {
            model[keyPath: hide].toggle()
            let harness = harness()
            harness.type("correct horse ")
            harness.coordinator.handleDisappear()
            model[keyPath: hide].toggle()
        }
        XCTAssertEqual(model.counts.unigrams, 0)
    }

    func testAWordHeldWhenTheFieldBecomesSensitiveIsDropped() {
        let harness = harness()
        harness.type("one two ")
        harness.coordinator.handleTraitsChanged(YapTextFieldTraits(isSecureTextEntry: true), now: harness.now)
        XCTAssertEqual(harness.coordinator.rememberedText, [])
        XCTAssertEqual(model.weight(of: "one"), 1, accuracy: 0.01)
        XCTAssertEqual(model.weight(of: "two"), 0)
    }

    func testTheLastWordOfAFieldIsLearnedWhenAPasswordFieldFollows() {
        let harness = harness()
        harness.type("hello ")
        harness.coordinator.handleDocumentChanged(traits: YapTextFieldTraits(isSecureTextEntry: true), now: harness.now)
        XCTAssertEqual(model.weight(of: "hello"), 1, accuracy: 0.01)
        harness.type("hunter ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.weight(of: "hunter"), 0)
    }

    func testAWordFinishedBeforeAResetIsNotLearnedAfterIt() {
        let harness = harness()
        harness.type("hello ")
        XCTAssertTrue(model.resetAllLearnedData())
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.counts.unigrams, 0)
    }

    // MARK: Privacy Lock

    /// Everything the model could have kept a word in.
    private func assertKnowsNothing(of words: [String], _ message: String = "", line: UInt = #line) {
        for word in words {
            XCTAssertEqual(model.weight(of: word), 0, "\(word) \(message)", line: line)
            XCTAssertEqual(model.emoji(after: word), [], "\(word) \(message)", line: line)
            XCTAssertFalse(model.isAllowlisted(word), "\(word) \(message)", line: line)
        }
    }

    func testAWordTypedUnderPrivacyLockIsNotLearnedByUnlockingBeforeTheSpace() {
        let harness = harness()
        model.isPrivacyLocked = true
        harness.type("secret")
        XCTAssertFalse(harness.coordinator.rememberedText.contains { $0.contains("secret") })
        model.isPrivacyLocked = false
        harness.type(" ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.counts.unigrams, 0)
        assertKnowsNothing(of: ["secret"])
    }

    func testAWordPartlyTypedUnderPrivacyLockIsNotLearned() {
        for hide in [\YapPersonalKeyboardModel.isPrivacyLocked, \.isLearningEnabled] {
            for (before, during, after) in [("sec", "ret", ""), ("", "sec", "ret"), ("se", "cr", "et"), ("secret", "", ""),
                                            ("", "well-", "known"), ("", "s3", "cret")] {
                let harness = harness()
                harness.type(before)
                model[keyPath: hide].toggle()
                harness.type(during)
                model[keyPath: hide].toggle()
                harness.type(after + " ")
                harness.coordinator.handleDisappear()
                XCTAssertEqual(model.counts.unigrams, 0, "\(before)|\(during)|\(after)")
            }
        }
    }

    /// As many letters go in under the lock as were counted before it.
    func testAWordSwappedUnderPrivacyLockForOneOfTheSameLengthIsNotLearned() {
        let harness = harness()
        harness.type("public")
        model.isPrivacyLocked = true
        for _ in 0..<6 { harness.backspace() }
        harness.type("secret")
        model.isPrivacyLocked = false
        harness.type(" ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.counts.unigrams, 0)
    }

    func testPrivacyLockAndAResetClearWhatIsHeldAtOnce() {
        let isWord: (String) -> Bool = { ["one", "two", "thr"].contains($0) }
        for end in [{ self.model.isPrivacyLocked = true }, { self.model.isLearningEnabled = false },
                    { _ = self.model.resetAllLearnedData() }] {
            let harness = harness()
            harness.type("one two ")
            harness.key("t")
            harness.coordinator.noteTouch(YapThumbDrift(dx: 0.1, dy: 0), for: "t")
            XCTAssertTrue(harness.coordinator.rememberedText.contains(where: isWord))
            end()
            // No key was pressed in between.
            XCTAssertFalse(harness.coordinator.rememberedText.contains(where: isWord))
            model.isPrivacyLocked = false
            model.isLearningEnabled = true
            harness.coordinator.handleDisappear()
            XCTAssertEqual(model.weight(of: "two"), 0)
            XCTAssertTrue(model.resetAllLearnedData())
        }
    }

    func testHiddenTextIsNotLearnedThroughWhatIsDoneToItLater() {
        // An emoji after it.
        var session = harness()
        model.isPrivacyLocked = true
        session.type("secret ")
        model.isPrivacyLocked = false
        for _ in 0..<3 { session.key("🔥") }
        session.coordinator.handleDisappear()
        assertKnowsNothing(of: ["secret"], "after an emoji")

        for _ in 0..<2 {
            // A correction made under the lock and taken back after it. The word is open again.
            session = harness("see ")
            model.isPrivacyLocked = true
            session.type("teh ")
            XCTAssertEqual(session.text, "see the ")
            model.isPrivacyLocked = false
            session.backspace()
            XCTAssertEqual(session.text, "see teh")
            session.space()
            session.coordinator.handleDisappear()
            assertKnowsNothing(of: ["teh", "the"], "after an undo")

            // The spelling kept in the bar.
            session = harness("see ")
            model.isPrivacyLocked = true
            session.type("teh")
            model.isPrivacyLocked = false
            session.suggestion(slot: 0)
            session.coordinator.handleDisappear()
            assertKnowsNothing(of: ["teh", "the"], "after a tap on the bar")
        }

        // Another reading of a word that was swiped under the lock.
        session = harness("we ")
        model.isPrivacyLocked = true
        swipe(["pit", "put", "pot"], in: session)
        model.isPrivacyLocked = false
        session.backspace()
        session.suggestion(slot: 1)
        XCTAssertEqual(session.text, "we put")
        session.type(" it ")
        session.coordinator.handleDisappear()
        assertKnowsNothing(of: ["pit", "put"], "after another reading")
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]), [])
    }

    func testASuggestionTakenForAHiddenWordIsNotLearned() {
        let harness = harness("ping ")
        model.isPrivacyLocked = true
        harness.type("Oluwaseu")
        model.isPrivacyLocked = false
        // Known from elsewhere: the lock wiped whatever was known before it.
        for _ in 0..<2 { model.recordWord("Oluwaseun", isSensitiveField: false) }
        let known = model.weight(of: "Oluwaseun")
        harness.type("n")
        harness.backspace()
        harness.suggestion(slot: 1)
        XCTAssertEqual(harness.text, "ping Oluwaseun ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.weight(of: "Oluwaseun"), known, accuracy: 0.01)
    }

    func testAHiddenWordIsNotKeptAsTheWordBeforeAnother() {
        let harness = harness()
        model.isPrivacyLocked = true
        harness.type("my secret ")
        model.isPrivacyLocked = false
        // Known words, so that a pair with one of them could be kept.
        for word in ["secret", "plans", "now"] { model.recordWord(word, isSensitiveField: false) }
        harness.type("plans now ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.counts.bigrams, 1, "plans, now")
        XCTAssertEqual(model.counts.trigrams, 0)
    }

    func testLearningGoesOnWithTheFirstWordAfterPrivacyLock() {
        let harness = harness()
        model.isPrivacyLocked = true
        harness.type("my secret ")
        model.isPrivacyLocked = false
        for _ in 0..<2 { harness.type("lunch with Oluwaseun today. ") }
        harness.coordinator.handleDisappear()
        assertKnowsNothing(of: ["my", "secret"])
        XCTAssertEqual(model.weight(of: "lunch"), 2, accuracy: 0.01)
        XCTAssertEqual(model.nextWords(after: "with"), ["Oluwaseun"])
        XCTAssertEqual(model.nextWords(after: "Oluwaseun", beforePrevious: "with"), ["today"])
    }

    func testAWordTypedWhileTheFieldWasSensitiveIsNotLearnedOnceItIsNot() {
        let harness = harness()
        harness.coordinator.isSensitiveContent = true
        harness.type("secret")
        harness.coordinator.isSensitiveContent = false
        harness.type(" ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.counts.unigrams, 0)
    }

    // MARK: Resets

    func testASwipeTakenBackBeforeAResetTeachesNothingAfterIt() {
        // Taken back whole, and rubbed out letter by letter.
        for typesSpaceFirst in [false, true] {
            let harness = harness("we ")
            swipe(["pit", "pot"], in: harness)
            if typesSpaceFirst { harness.space() }
            for _ in 0..<(typesSpaceFirst ? 4 : 1) { harness.backspace() }
            XCTAssertEqual(harness.text, "we ")
            XCTAssertTrue(harness.coordinator.rememberedText.contains("pit"))
            XCTAssertTrue(model.resetAllLearnedData())
            harness.type("put ")
            harness.coordinator.handleDisappear()
            XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]), [])
            XCTAssertEqual(model.glideBoosts(for: ["pit"], after: nil), [0])
            XCTAssertEqual(model.weight(of: "put"), 1, accuracy: 0.01, "typed after the reset")
            XCTAssertTrue(model.resetAllLearnedData())
        }
    }

    func testNothingElseBegunBeforeAResetIsLearnedAfterIt() {
        // A swipe whose other reading is picked, a word half typed, and a correction undone.
        var session = harness("we ")
        swipe(["pit", "put", "pot"], in: session)
        XCTAssertTrue(model.resetAllLearnedData())
        session.suggestion(slot: 1)
        session.coordinator.handleDisappear()
        assertKnowsNothing(of: ["pit", "put"])

        session = harness()
        session.type("sec")
        XCTAssertTrue(model.resetAllLearnedData())
        session.type("ret ")
        session.coordinator.handleDisappear()
        XCTAssertEqual(model.counts.unigrams, 0)

        for _ in 0..<2 {
            session = harness("see ")
            session.type("teh ")
            XCTAssertTrue(model.resetAllLearnedData())
            session.backspace()
            session.space()
            session.coordinator.handleDisappear()
            XCTAssertEqual(model.counts.unigrams, 0)
        }
        XCTAssertFalse(model.isAllowlisted("teh"))
    }

    func testTextThatWasAlreadyThereIsNotLearned() {
        let harness = harness("Confidential")
        harness.type(" and ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.weight(of: "confidential"), 0)
        XCTAssertEqual(model.weight(of: "and"), 1, accuracy: 0.01)
    }

    func testCodesAddressesAndHandlesAreNotLearned() {
        let harness = harness()
        harness.type("abc123 raj@example.com #launch path/to `code` snake_case ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.counts.unigrams, 0, "\(model.completions(for: "a"))")
    }

    func testAWordGoneBackIntoIsLearnedAsItEndsUp() {
        let harness = harness()
        harness.type("cat ")
        harness.backspace()
        harness.type("s ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.weight(of: "cats"), 1, accuracy: 0.01)
        XCTAssertEqual(model.weight(of: "cat"), 0)
    }

    // MARK: Swipes

    func testPickingAnAlternateTeachesTheNextSwipe() {
        let harness = harness("we ")
        swipe(["pit", "put", "pot"], in: harness)
        harness.backspace()
        harness.suggestion(slot: 1)
        XCTAssertEqual(harness.text, "we put")
        harness.type(" it ")
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]).map(\.intended), ["put"])
        XCTAssertEqual(model.weight(of: "put"), 1, accuracy: 0.01)
        XCTAssertEqual(model.weight(of: "pit"), 0, "never meant, never learned")
    }

    func testOnlyTheLastPickCounts() {
        let harness = harness("we ")
        swipe(["pit", "put", "pot"], in: harness)
        harness.backspace()
        harness.suggestion(slot: 1)
        harness.backspace()
        XCTAssertEqual(harness.coordinator.quickType.slots.compactMap { $0?.text }, ["pot"])
        harness.suggestion(slot: 1)
        XCTAssertEqual(harness.text, "we pot")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit", "put"]).map(\.intended), ["pot"])
    }

    func testRubbingOutASwipeAndTypingTheWordTeachesIt() {
        // Once straight after the swipe, and once after a space.
        for typesSpaceFirst in [false, true] {
            XCTAssertTrue(model.resetAllLearnedData())
            let harness = harness("we ")
            swipe(["pit", "pot"], in: harness)
            if typesSpaceFirst {
                harness.space()
                for _ in 0..<4 { harness.backspace() }
            } else {
                harness.backspace()
            }
            XCTAssertEqual(harness.text, "we ")
            harness.type("put ")
            harness.coordinator.handleDisappear()
            XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]).map(\.intended), ["put"])
            XCTAssertEqual(model.weight(of: "pit"), 0)
        }
    }

    func testAChangeOfMindIsNotACorrection() {
        let harness = harness("we ")
        swipe(["pit", "put"], in: harness)
        harness.backspace()
        harness.type("walked ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.glideCorrections(forPredicted: ["pit"]), [])
        XCTAssertEqual(model.weight(of: "walked"), 1, accuracy: 0.01)
    }

    func testAnAcceptedSwipeIsJustAWord() {
        let harness = harness("we ")
        swipe(["put", "pit"], in: harness)
        harness.type(" it ")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(model.weight(of: "put"), 1, accuracy: 0.01)
        XCTAssertEqual(model.glideCorrections(forPredicted: ["put", "pit"]), [])
    }

    // MARK: Autocorrection

    func testACorrectionRefusedTwiceIsNotMadeAgain() {
        for session in 1...2 {
            let harness = harness("see ")
            harness.type("teh ")
            XCTAssertEqual(harness.text, "see the ", "session \(session)")
            harness.backspace()
            XCTAssertEqual(harness.text, "see teh")
            harness.space()
            harness.coordinator.handleDisappear()
            XCTAssertEqual(model.isAllowlisted("teh"), session == 2)
        }
        XCTAssertEqual(model.weight(of: "the"), 0, "taken back, never learned")
        let harness = harness("see ")
        XCTAssertNotEqual(harness.type("teh").quickType?.primary?.willAutoApply, true)
        harness.space()
        XCTAssertEqual(harness.text, "see teh ")
        XCTAssertTrue(harness.coordinator.corrector.isKnownWord("teh"))
    }

    func testKeepingTheTypedSpellingInTheBarIsARefusal() {
        for _ in 0..<2 {
            let harness = harness("see ")
            harness.type("teh")
            harness.suggestion(slot: 0)
            XCTAssertEqual(harness.text, "see teh ")
            harness.coordinator.handleDisappear()
        }
        XCTAssertTrue(model.isAllowlisted("teh"))
    }

    func testRefusalsAreNotCountedInAFieldThatIsNotLearnedFrom() {
        for _ in 0..<3 {
            let harness = harness("see ")
            harness.coordinator.isSensitiveContent = true
            harness.type("teh ")
            harness.backspace()
            harness.coordinator.handleDisappear()
        }
        XCTAssertFalse(model.isAllowlisted("teh"))
    }

    // MARK: Touches and emoji

    private func type(_ word: String, drifting drift: YapThumbDrift, in harness: TypingHarness) {
        for letter in word {
            harness.key(String(letter))
            harness.coordinator.noteTouch(drift, for: letter)
        }
    }

    func testTouchesCountOnceTheWordStands() {
        let drift = YapThumbDrift(dx: 0.2, dy: 0)
        let harness = harness("see ")
        type("cat", drifting: drift, in: harness)
        XCTAssertTrue(model.thumbDrift.isNeutral)
        harness.space()
        harness.type("a ")
        XCTAssertEqual(model.thumbDrift.drift(for: "c").dx, 0.01, accuracy: 1e-6)

        XCTAssertTrue(model.resetAllLearnedData())
        type("teh", drifting: drift, in: harness)
        harness.space()
        harness.type("a ")
        XCTAssertTrue(model.thumbDrift.isNeutral, "corrected: these were not the keys that were meant")

        type("cax", drifting: drift, in: harness)
        harness.backspace()
        type("t", drifting: drift, in: harness)
        harness.space()
        harness.type("a ")
        XCTAssertEqual(model.thumbDrift.drift(for: "x"), .zero, "rubbed out")
        XCTAssertGreaterThan(model.thumbDrift.drift(for: "t").dx, 0)
    }

    func testAnEmojiAfterAWordIsRemembered() {
        let harness = harness()
        for _ in 0..<2 {
            harness.type("friday ")
            harness.key("🛹")
            harness.type(" ")
        }
        XCTAssertEqual(model.emoji(after: "friday"), ["🛹"])
        harness.coordinator.superpowers = .predictsEmoji
        XCTAssertEqual(harness.type("friday ").quickType?.secondary?.text, "🛹")
    }

    func testASessionWithoutAModelHoldsNothing() {
        let harness = TypingHarness()
        harness.type("hello there ")
        XCTAssertEqual(harness.coordinator.rememberedText, [])
        XCTAssertNil(harness.coordinator.corrector.personalModel)
        XCTAssertTrue(harness.coordinator.superpowers.isEmpty)
    }

    func testTheNewSourcesImportFoundationAndCoreGraphicsOnly() throws {
        let keyboard = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Keyboard", isDirectory: true)
        for folder in ["Learning", "TextSuperpowers"] {
            let files = try FileManager.default.contentsOfDirectory(
                at: keyboard.appendingPathComponent(folder), includingPropertiesForKeys: nil
            )
            XCTAssertGreaterThanOrEqual(files.count, 4)
            for file in files {
                let source = try String(contentsOf: file, encoding: .utf8)
                XCTAssertFalse(source.contains("NSExpression"), file.lastPathComponent)
                for line in source.split(separator: "\n") where line.hasPrefix("import ") {
                    XCTAssertTrue(["import Foundation", "import CoreGraphics"].contains(line), "\(file.lastPathComponent): \(line)")
                }
            }
        }
    }
}
