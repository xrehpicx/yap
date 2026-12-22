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
        harness.suggestion(slot: 1)
        harness.suggestion(slot: 2)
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
