import XCTest
@testable import YapCore

/// Whole typing sessions through `YapTypingSessionCoordinator`: the shadow buffer, Shift,
/// punctuation, correction, undo, Backspace and the trackpad working together, against
/// well-behaved hosts and against the ones that are not.
final class YapTypingSessionCoordinatorTests: XCTestCase {
    // MARK: - Typing and automatic capitals

    func testASentenceIsCapitalizedAsItIsTyped() {
        let h = TypingHarness()
        XCTAssertEqual(h.coordinator.shiftState, .autoOnce)
        h.type("hello world. how are you")
        XCTAssertEqual(h.text, "Hello world. How are you")
        XCTAssertEqual(h.coordinator.shiftState, .off)
    }

    func testANewlineStartsASentence() {
        let h = TypingHarness()
        let result = h.type("hello\n")
        XCTAssertEqual(result.shiftState, .autoOnce)
        h.type("there")
        XCTAssertEqual(h.text, "Hello\nThere")
    }

    func testAbbreviationsAndDecimalsDoNotCapitalizeTheNextWord() {
        let h = TypingHarness()
        h.type("ask dr. no about 3.14 today")
        XCTAssertEqual(h.text, "Ask dr. no about 3.14 today")
    }

    func testBackspacingToASentenceStartReArmsShift() {
        let h = TypingHarness()
        h.type("hi. h")
        XCTAssertEqual(h.text, "Hi. H")
        let result = h.backspace()
        XCTAssertEqual(h.text, "Hi. ")
        XCTAssertEqual(result.shiftState, .autoOnce)
        h.type("ok")
        XCTAssertEqual(h.text, "Hi. Ok")
    }

    func testBackspacingToAnEmptyFieldReArmsShift() {
        let h = TypingHarness()
        h.type("hi")
        h.backspace()
        let result = h.backspace()
        XCTAssertEqual(h.text, "")
        XCTAssertEqual(result.shiftState, .autoOnce)
        h.type("yo")
        XCTAssertEqual(h.text, "Yo")
    }

    func testWordsAllCharactersAndNoneModes() {
        let words = TypingHarness(traits: YapTextFieldTraits(autocapitalizationKind: .words))
        words.type("john smith")
        XCTAssertEqual(words.text, "John Smith")

        let all = TypingHarness(traits: YapTextFieldTraits(autocapitalizationKind: .allCharacters))
        all.type("abc def")
        XCTAssertEqual(all.text, "ABC DEF")

        let none = TypingHarness(traits: YapTextFieldTraits(autocapitalizationKind: YapAutocapitalizationKind.none))
        none.type("hello. there")
        XCTAssertEqual(none.text, "hello. there")
    }

    func testAnExistingDocumentIsContinuedNotRestarted() {
        let h = TypingHarness(text: "First part. ")
        XCTAssertEqual(h.coordinator.shiftState, .autoOnce)
        h.type("second")
        XCTAssertEqual(h.text, "First part. Second")

        let mid = TypingHarness(text: "First part")
        XCTAssertEqual(mid.coordinator.shiftState, .off)
        mid.type(" two")
        XCTAssertEqual(mid.text, "First part two")
    }

    // MARK: - Shift

    func testTappingTheAutomaticShiftOffKeepsItOffUntilASeparator() {
        let h = TypingHarness()
        XCTAssertEqual(h.shiftTap().shiftState, .manualSuppressed)
        // The host's callback right after the tap must not bring the capital back.
        XCTAssertEqual(h.hostCallback().shiftState, .manualSuppressed)
        h.type("hi")
        XCTAssertEqual(h.text, "hi")
        XCTAssertEqual(h.coordinator.shiftState, .manualSuppressed)
        h.type(". ok")
        XCTAssertEqual(h.text, "hi. Ok")
    }

    func testADoubleTapLocksCapitalsUntilTappedAgain() {
        let h = TypingHarness(text: "x ")
        h.shiftTap()
        XCTAssertEqual(h.shiftTap().shiftState, .capsLock)
        h.type("abc")
        XCTAssertEqual(h.text, "x ABC")
        XCTAssertEqual(h.coordinator.shiftState, .capsLock)
        XCTAssertEqual(h.shiftTap().shiftState, .off)
        h.type("d")
        XCTAssertEqual(h.text, "x ABCd")
    }

    func testAManualShiftCapitalizesOneLetter() {
        let h = TypingHarness(text: "x ")
        h.advance(1)
        XCTAssertEqual(h.shiftTap().shiftState, .manualOnce)
        h.type("ab")
        XCTAssertEqual(h.text, "x Ab")
    }

    func testAHeldShiftCapitalizesEveryLetterAndThenReleases() {
        let h = TypingHarness(text: "x ")
        h.coordinator.handleShiftHoldBegan(now: 200)
        XCTAssertTrue(h.coordinator.isUppercaseActive)
        h.type("ab")
        let released = h.coordinator.handleShiftHoldEnded(now: 201)
        XCTAssertEqual(released.shiftState, .off)
        h.type("c")
        XCTAssertEqual(h.text, "x ABc")
    }

    func testAShiftChordDoesNotCancelCapsLock() {
        let h = TypingHarness(text: "x ")
        h.shiftTap()
        h.shiftTap()
        h.coordinator.handleShiftHoldBegan(now: 200)
        h.type("a")
        XCTAssertEqual(h.coordinator.handleShiftHoldEnded(now: 201).shiftState, .capsLock)
        h.key("b", isShiftChord: true)
        XCTAssertEqual(h.coordinator.shiftState, .capsLock)
        XCTAssertEqual(h.text, "x AB")
    }

    /// Review finding: the surface had no way to forward a cancelled Shift touch, so Shift
    /// stayed held and every later letter came out as a capital.
    func testACancelledShiftHoldLeavesTheNextLetterLowercase() {
        let h = TypingHarness(text: "x ")
        XCTAssertTrue(h.coordinator.handleShiftHoldBegan(now: 200).isUppercaseActive)
        let cancelled = h.coordinator.handleShiftHoldCancelled(now: 200.1)
        XCTAssertEqual(cancelled.events, [.shiftChanged])
        XCTAssertEqual(cancelled.shiftState, .off)
        XCTAssertFalse(cancelled.isUppercaseActive)
        XCTAssertFalse(h.coordinator.shift.isHeld)
        h.coordinator.handleCharacter("a", now: 200.2)
        XCTAssertEqual(h.text, "x a", "not \"x A\"")
        // A cancelled touch is not a tap either: the next tap is a first tap, not Caps Lock.
        XCTAssertEqual(h.coordinator.handleShiftTap(now: 200.3).shiftState, .manualOnce)
    }

    func testACancelledShiftHoldAfterAChordSpendsTheOneShot() {
        let h = TypingHarness(text: "x ")
        h.advance(1)
        XCTAssertEqual(h.shiftTap().shiftState, .manualOnce)
        h.coordinator.handleShiftHoldBegan(now: 200)
        h.coordinator.handleCharacter("a", now: 200.1)
        XCTAssertEqual(h.coordinator.handleShiftHoldCancelled(now: 200.2).shiftState, .off)
        h.coordinator.handleCharacter("b", now: 200.3)
        XCTAssertEqual(h.text, "x Ab")
    }

    func testACancelledShiftHoldKeepsCapsLockAndTheAutomaticCapital() {
        let caps = TypingHarness(text: "x ")
        caps.shiftTap()
        caps.shiftTap()
        caps.coordinator.handleShiftHoldBegan(now: 200)
        caps.coordinator.handleCharacter("a", now: 200.1)
        XCTAssertEqual(caps.coordinator.handleShiftHoldCancelled(now: 200.2).shiftState, .capsLock)

        // At a sentence start the automatic capital is still owed after the cancel.
        let start = TypingHarness()
        start.coordinator.handleShiftHoldBegan(now: 200)
        let cancelled = start.coordinator.handleShiftHoldCancelled(now: 200.1)
        XCTAssertEqual(cancelled.shiftState, .autoOnce)
        start.type("hi")
        XCTAssertEqual(start.text, "Hi")
    }

    func testASlideFromShiftTypesOneCapital() {
        let h = TypingHarness(text: "x ")
        h.key("a", isShiftChord: true)
        h.type("b")
        XCTAssertEqual(h.text, "x Ab")
    }

    // MARK: - Autocorrect and undo

    func testAMisspelledWordIsCorrectedOnSpace() {
        let h = TypingHarness()
        let result = h.type("see teh ")
        XCTAssertEqual(h.text, "See the ")
        XCTAssertTrue(result.contains(.autocorrected))
        XCTAssertTrue(result.returnsToLettersLayer)
    }

    func testCorrectionKeepsTheCapitalOfASentenceStart() {
        let h = TypingHarness()
        h.type("teh cat. teh end")
        XCTAssertEqual(h.text, "The cat. The end")
    }

    func testContractionsAndThePronounAreFixedWithACurlyApostrophe() {
        let h = TypingHarness()
        h.type("so i dont know ")
        XCTAssertEqual(h.text, "So I don’t know ")

        let straight = TypingHarness(traits: YapTextFieldTraits(smartQuotesEnabled: false))
        straight.type("im here ")
        XCTAssertEqual(straight.text, "I'm here ")
    }

    func testAmbiguousWordsAreLeftAsTyped() {
        let h = TypingHarness()
        h.type("its well and we were ill ")
        XCTAssertEqual(h.text, "Its well and we were ill ")
    }

    func testTheFirstBackspaceRestoresTheOriginalWithoutTheSpace() {
        let h = TypingHarness()
        h.type("see teh ")
        let undo = h.backspace()
        XCTAssertEqual(h.text, "See teh")
        XCTAssertTrue(undo.contains(.undidReplacement))
        XCTAssertEqual(undo.nextBackspaceDelay ?? 0, 0.400, accuracy: 1e-9)
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
    }

    func testTheNextSpaceDoesNotCorrectTheRestoredWordAgain() {
        let h = TypingHarness()
        h.type("see teh ")
        h.backspace()
        let space = h.space()
        XCTAssertEqual(h.text, "See teh ")
        XCTAssertFalse(space.contains(.autocorrected))
        XCTAssertTrue(h.coordinator.corrector.isSuppressed("teh"))
        // And not later in the same session either.
        h.type("and teh cat ")
        XCTAssertEqual(h.text, "See teh and teh cat ")
    }

    func testTheUndoIsExactAndHappensOnlyOnce() {
        let h = TypingHarness()
        h.type("see teh ")
        let deletesBefore = h.memory.deleteCallCount
        h.backspace()
        XCTAssertEqual(h.memory.deleteCallCount - deletesBefore, 4, "\"the \" is four grapheme clusters")
        let second = h.backspace()
        XCTAssertEqual(h.text, "See te")
        XCTAssertEqual(second.events, [.deleted(graphemes: 1)])
    }

    func testAnotherKeyAfterTheCorrectionForfeitsTheUndo() {
        let h = TypingHarness()
        h.type("see teh x")
        h.backspace()
        let result = h.backspace()
        XCTAssertEqual(h.text, "See the")
        XCTAssertFalse(result.contains(.undidReplacement))
    }

    func testPunctuationFinishesAndCorrectsAWord() {
        let h = TypingHarness()
        let result = h.type("see teh.")
        XCTAssertEqual(h.text, "See the.")
        XCTAssertTrue(result.contains(.autocorrected))
        XCTAssertTrue(h.backspace().contains(.undidReplacement))
        XCTAssertEqual(h.text, "See teh")
        h.type(".")
        XCTAssertEqual(h.text, "See teh.", "restored words are not corrected again")
    }

    func testReturnFinishesAndCorrectsAWord() {
        let h = TypingHarness()
        h.type("see teh\n")
        XCTAssertEqual(h.text, "See the\n")
        h.backspace()
        XCTAssertEqual(h.text, "See teh")
    }

    func testAmbiguousGuessesAreNotApplied() {
        let h = TypingHarness()
        h.type("the bst one ")
        XCTAssertEqual(h.text, "The bst one ")
    }

    func testTextReplacementsExpandAndUndo() {
        let lexicon = [YapSupplementaryLexiconEntry(userInput: "omw", documentText: "On my way!")]
        let h = TypingHarness(lexicon: lexicon)
        let result = h.type("ok omw ")
        XCTAssertEqual(h.text, "Ok On my way! ")
        XCTAssertTrue(result.contains(.textReplacementExpanded))
        XCTAssertEqual(h.coordinator.shadowEngine.lastAutoReplacement?.kind, .textReplacement)
        h.backspace()
        XCTAssertEqual(h.text, "Ok omw")
        h.space()
        XCTAssertEqual(h.text, "Ok omw ")
    }

    func testContactNamesAndLearnedTermsAreProtectedAndCapitalized() {
        let lexicon = [YapSupplementaryLexiconEntry(userInput: "Priya", documentText: "Priya")]
        let learned = [YapLearnedCorrection(heard: "clawd", intended: "Claude")]
        let checker = MockSpellChecker(guesses: ["priya": ["prior"], "claude": ["cloud"], "clawd": ["claw"]])
        let h = TypingHarness(checker: checker, lexicon: lexicon, learned: learned)
        h.type("ask priya and claude or clawd ")
        XCTAssertEqual(h.text, "Ask Priya and Claude or clawd ")
    }

    func testUpdatingTheLexiconTakesEffectMidSession() {
        let h = TypingHarness()
        h.type("ok omw ")
        XCTAssertEqual(h.text, "Ok omw ")
        h.coordinator.updateSupplementaryLexicon([
            YapSupplementaryLexiconEntry(userInput: "omw", documentText: "On my way!")
        ])
        h.coordinator.updateLearnedCorrections([YapLearnedCorrection(heard: "clawd", intended: "Claude")])
        h.type("omw claude ")
        XCTAssertEqual(h.text, "Ok omw On my way! Claude ")
    }

    // MARK: - Smart punctuation

    func testQuotesCurlAndApostrophesFollow() {
        let h = TypingHarness()
        h.type("she said \"it's fine\" ok")
        XCTAssertEqual(h.text, "She said “it’s fine” ok")
    }

    /// Review finding: a bare domain or a half-typed email address is not prose either.
    func testDomainsAndEmailAddressesAreTypedWithStraightPunctuation() {
        let h = TypingHarness()
        h.type("see apple")
        h.key(".com")
        h.type("'s docs--")
        XCTAssertEqual(h.text, "See apple.com's docs—", "the domain keeps a straight apostrophe; prose after it does not")

        let dashed = TypingHarness()
        dashed.type("open foo.io--now")
        XCTAssertEqual(dashed.text, "Open foo.io--now")

        let email = TypingHarness()
        email.type("mail name@'x' or user@host\"")
        XCTAssertEqual(email.text, "Mail name@'x' or user@host\"")
    }

    func testFeetAndInchesStayStraight() {
        let h = TypingHarness()
        h.type("he is 5'10\" tall")
        XCTAssertEqual(h.text, "He is 5'10\" tall")
    }

    func testTwoHyphensBecomeADashAndBackspaceRestoresThem() {
        let h = TypingHarness()
        let dash = h.type("well--")
        XCTAssertEqual(h.text, "Well—")
        XCTAssertTrue(dash.contains(.smartDash))
        let undo = h.backspace()
        XCTAssertEqual(h.text, "Well--")
        XCTAssertTrue(undo.contains(.undidSmartDash))
        h.key("-")
        XCTAssertEqual(h.text, "Well---", "the next hyphen is not converted again")
        h.backspace()
        XCTAssertEqual(h.text, "Well--")
    }

    func testAnApostropheReturnsToLettersButDigitsAndSymbolsDoNot() {
        let h = TypingHarness(text: "x")
        XCTAssertTrue(h.key("'").returnsToLettersLayer)
        XCTAssertFalse(h.key("1").returnsToLettersLayer)
        XCTAssertFalse(h.key("?").returnsToLettersLayer)
        XCTAssertFalse(h.key("\"").returnsToLettersLayer)
        XCTAssertFalse(h.key("a").returnsToLettersLayer)
        XCTAssertTrue(h.space().returnsToLettersLayer)
        XCTAssertTrue(h.returnKey().returnsToLettersLayer)
    }

    // MARK: - Double-space full stop

    func testTwoQuickSpacesMakeAFullStopAndArmShift() {
        let h = TypingHarness()
        h.type("hello ")
        let result = h.space()
        XCTAssertEqual(h.text, "Hello. ")
        XCTAssertTrue(result.contains(.doubleSpacePeriod))
        XCTAssertEqual(result.shiftState, .autoOnce)
        h.type("ok")
        XCTAssertEqual(h.text, "Hello. Ok")
    }

    func testTheFirstBackspaceTurnsTheFullStopBackIntoOneSpace() {
        let h = TypingHarness()
        h.type("hello  ")
        XCTAssertEqual(h.text, "Hello. ")
        let undo = h.backspace()
        XCTAssertEqual(h.text, "Hello ")
        XCTAssertTrue(undo.contains(.undidAutoPeriod))
        XCTAssertEqual(h.backspace().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "Hello")
    }

    func testASlowSecondSpaceIsJustASpace() {
        let h = TypingHarness()
        h.type("hello ")
        h.advance(0.6)
        h.space()
        XCTAssertEqual(h.text, "Hello  ")
    }

    func testAThirdSpaceDoesNotMakeAnotherFullStop() {
        let h = TypingHarness()
        h.type("hello   ")
        XCTAssertEqual(h.text, "Hello.  ")
    }

    func testNoFullStopAfterPunctuation() {
        let h = TypingHarness()
        h.type("really?  yes,  ok")
        XCTAssertEqual(h.text, "Really?  Yes,  ok")
    }

    func testNoFullStopWhereTheFieldOrTheUserTurnsItOff() {
        for kind in [YapKeyboardKind.webSearch, .twitter, .url, .emailAddress] {
            let h = TypingHarness(traits: YapTextFieldTraits(keyboardKind: kind))
            h.type("hello  ")
            XCTAssertEqual(h.text.lowercased(), "hello  ", kind.rawValue)
        }
        let off = TypingHarness()
        off.coordinator.isDoubleSpacePeriodEnabled = false
        off.type("hello  ")
        XCTAssertEqual(off.text, "Hello  ")
    }

    func testACorrectionOnTheFirstSpaceStillAllowsTheFullStop() {
        let h = TypingHarness()
        h.type("see teh  ")
        XCTAssertEqual(h.text, "See the. ")
    }

    // MARK: - Suggestions and space-eating

    func testTheBarOffersACorrectionAndTappingItReplacesTheWord() {
        let h = TypingHarness()
        let typed = h.type("say hel")
        XCTAssertEqual(typed.quickType?.verbatim?.text, "hel")
        XCTAssertEqual(typed.quickType?.primary?.text, "hello")
        XCTAssertEqual(typed.quickType?.secondary?.text, "help")
        let tapped = h.suggestion(slot: 2)
        XCTAssertEqual(h.text, "Say help ")
        XCTAssertTrue(tapped.contains(.suggestionAccepted))
        XCTAssertTrue(h.coordinator.shadowEngine.autoSpace.active)
    }

    func testPunctuationAfterASuggestionTakesTheSpaceAway() {
        for mark in [".", ",", "!", "?", ";", ":", ")", "]", "}", "%"] {
            let h = TypingHarness()
            h.type("say hel")
            h.suggestion(slot: 1)
            let result = h.key(mark)
            XCTAssertEqual(h.text, "Say hello\(mark)", mark)
            XCTAssertTrue(result.contains(.autoSpaceEaten), mark)
            XCTAssertFalse(h.coordinator.shadowEngine.autoSpace.active)
        }
    }

    func testAQuoteAfterASuggestionClosesAgainstTheWord() {
        let h = TypingHarness()
        h.type("say \"hel")
        h.suggestion(slot: 1)
        h.key("\"")
        XCTAssertEqual(h.text, "Say “hello”")

        let apostrophe = TypingHarness()
        apostrophe.type("say hel")
        apostrophe.suggestion(slot: 1)
        apostrophe.key("'")
        XCTAssertEqual(apostrophe.text, "Say hello’")
    }

    func testAManuallyTypedSpaceIsNeverEaten() {
        let h = TypingHarness()
        let result = h.type("say hello .")
        XCTAssertEqual(h.text, "Say hello .")
        XCTAssertFalse(result.contains(.autoSpaceEaten))
        XCTAssertFalse(h.coordinator.shadowEngine.autoSpace.active)

        let bare = TypingHarness()
        bare.type("hello ")
        XCTAssertFalse(bare.coordinator.shadowEngine.autoSpace.active, "no word of Yap's came with it")
        bare.advance(1)
        bare.key(".")
        XCTAssertEqual(bare.text, "Hello .")
    }

    /// Review finding (spec 3.4.4): the space that goes in with a correction is an automatic
    /// space, so the next punctuation mark takes its place.
    func testPunctuationAfterACorrectionTakesItsSpaceAway() {
        let h = TypingHarness()
        h.type("teh ")
        XCTAssertEqual(h.text, "The ")
        let autoSpace = h.coordinator.shadowEngine.autoSpace
        XCTAssertTrue(autoSpace.active)
        XCTAssertEqual(autoSpace.expectedTail, "The ")
        XCTAssertTrue(autoSpace.typedByHand)
        let result = h.key(".")
        XCTAssertEqual(h.text, "The.", "not \"The .\"")
        XCTAssertTrue(result.contains(.autoSpaceEaten))
        XCTAssertFalse(h.coordinator.shadowEngine.autoSpace.active)

        for mark in [",", "!", "?", ";", ":", ")", "]", "}", "%"] {
            let other = TypingHarness()
            other.type("see teh ")
            XCTAssertTrue(other.key(mark).contains(.autoSpaceEaten), mark)
            XCTAssertEqual(other.text, "See the\(mark)", mark)
        }
    }

    func testPunctuationAfterATextReplacementTakesItsSpaceAway() {
        let lexicon = [YapSupplementaryLexiconEntry(userInput: "omw", documentText: "On my way")]
        let h = TypingHarness(lexicon: lexicon)
        h.type("ok omw ")
        XCTAssertEqual(h.text, "Ok On my way ")
        XCTAssertEqual(h.coordinator.shadowEngine.autoSpace.expectedTail, "On my way ")
        XCTAssertTrue(h.key("!").contains(.autoSpaceEaten))
        XCTAssertEqual(h.text, "Ok On my way!")
    }

    /// The Space that finished the corrected word was pressed by hand, so a second one within
    /// 500 ms still makes a full stop, as it does on the system keyboard.
    func testASecondSpaceAfterACorrectionStillMakesAFullStop() {
        let h = TypingHarness()
        h.type("teh ")
        XCTAssertNotNil(h.coordinator.punctuation.firstManualSpace)
        let second = h.space()
        XCTAssertEqual(h.text, "The. ")
        XCTAssertTrue(second.contains(.doubleSpacePeriod))
        XCTAssertFalse(h.coordinator.shadowEngine.autoSpace.active)
    }

    /// A tapped suggestion's space was not typed by hand: punctuation eats it, and a Space
    /// after it is just a second space.
    func testASuggestionsSpaceIsEatenButNeverCountsTowardAFullStop() {
        let eaten = TypingHarness()
        eaten.type("hel")
        eaten.suggestion(slot: 1)
        XCTAssertEqual(eaten.text, "Hello ")
        XCTAssertFalse(eaten.coordinator.shadowEngine.autoSpace.typedByHand)
        XCTAssertNil(eaten.coordinator.punctuation.firstManualSpace)
        XCTAssertTrue(eaten.key(".").contains(.autoSpaceEaten))
        XCTAssertEqual(eaten.text, "Hello.")

        let spaced = TypingHarness()
        spaced.type("hel")
        spaced.suggestion(slot: 1)
        let space = spaced.space()
        XCTAssertEqual(spaced.text, "Hello  ")
        XCTAssertFalse(space.contains(.doubleSpacePeriod))
    }

    func testALetterABackspaceOrACursorMoveClearsACorrectionsAutoSpace() {
        let letter = TypingHarness()
        letter.type("see teh x.")
        XCTAssertEqual(letter.text, "See the x.")

        let moved = TypingHarness()
        moved.type("see teh ")
        moved.coordinator.handleCursorMoved(now: 500)
        XCTAssertFalse(moved.coordinator.shadowEngine.autoSpace.active)
        moved.key(".")
        XCTAssertEqual(moved.text, "See the .")

        let undone = TypingHarness()
        undone.type("see teh ")
        XCTAssertTrue(undone.backspace().contains(.undidReplacement))
        XCTAssertFalse(undone.coordinator.shadowEngine.autoSpace.active)
        undone.type(" .")
        XCTAssertEqual(undone.text, "See teh .")
    }

    /// After a space the user typed themselves a straight quote opens a quotation. Eating
    /// the space there would glue the quote to the corrected word as a closing one.
    func testAQuoteAfterACorrectedWordStillOpensAQuotation() {
        let h = TypingHarness()
        let result = h.type("see teh \"")
        XCTAssertEqual(h.text, "See the “")
        XCTAssertFalse(result.contains(.autoSpaceEaten))
        h.type("cat\" ok")
        XCTAssertEqual(h.text, "See the “cat” ok")

        let apostrophe = TypingHarness()
        apostrophe.type("see teh 'cat'")
        XCTAssertEqual(apostrophe.text, "See the ‘cat’")
    }

    func testALetterASpaceABackspaceOrACursorMoveClearsTheAutoSpace() {
        let letter = TypingHarness()
        letter.type("say hel")
        letter.suggestion(slot: 1)
        letter.type("x.")
        XCTAssertEqual(letter.text, "Say hello x.")

        let space = TypingHarness()
        space.type("say hel")
        space.suggestion(slot: 1)
        space.space()
        space.key(".")
        XCTAssertEqual(space.text, "Say hello  .")

        let moved = TypingHarness()
        moved.type("say hel")
        moved.suggestion(slot: 1)
        moved.coordinator.handleCursorMoved(now: 500)
        moved.key(".")
        XCTAssertEqual(moved.text, "Say hello .")

        let deleted = TypingHarness()
        deleted.type("say hel")
        deleted.suggestion(slot: 1)
        deleted.backspace()
        XCTAssertEqual(deleted.text, "Say hel", "Backspace takes the suggestion back")
        deleted.space()
        deleted.key(".")
        XCTAssertEqual(deleted.text, "Say hel .")
    }

    func testBackspaceAfterASuggestionRestoresWhatWasTyped() {
        let h = TypingHarness()
        h.type("say hel")
        h.suggestion(slot: 1)
        XCTAssertEqual(h.coordinator.shadowEngine.lastAutoReplacement?.kind, .suggestion)
        XCTAssertTrue(h.backspace().contains(.undidReplacement))
        XCTAssertEqual(h.text, "Say hel")
    }

    func testTappingTheVerbatimSlotKeepsTheWordForTheSession() {
        let h = TypingHarness()
        let typed = h.type("see teh")
        XCTAssertEqual(typed.quickType?.primary?.willAutoApply, true)
        h.suggestion(slot: 0)
        XCTAssertEqual(h.text, "See teh ")
        h.type("teh ")
        XCTAssertEqual(h.text, "See teh teh ")
    }

    func testTheUndoCandidateRestoresTheOriginalAndKeepsTheSpace() {
        let h = TypingHarness()
        let corrected = h.type("see teh ")
        XCTAssertEqual(corrected.quickType?.verbatim?.kind, .undo)
        XCTAssertEqual(corrected.quickType?.verbatim?.text, "teh")
        let result = h.suggestion(slot: 0)
        XCTAssertEqual(h.text, "See teh ")
        XCTAssertTrue(result.contains(.undidReplacement))
        XCTAssertTrue(h.coordinator.corrector.isSuppressed("teh"))
    }

    func testNextWordPredictionsCanBeTappedAfterASpace() {
        let h = TypingHarness()
        let afterSpace = h.type("i am ")
        XCTAssertEqual(afterSpace.quickType?.primary?.kind, .nextWord)
        XCTAssertEqual(afterSpace.quickType?.secondary?.text, "not")
        h.suggestion(slot: 2)
        XCTAssertEqual(h.text, "I am not ")
        h.key(".")
        XCTAssertEqual(h.text, "I am not.")
    }

    func testAnEmptySlotOrAStaleCandidateDoesNothing() {
        let h = TypingHarness()
        h.type("say hello ")
        let before = h.text
        XCTAssertEqual(h.suggestion(slot: 7).events, [.ignored])
        let stale = YapQuickTypeCandidate(text: "help", kind: .completion)
        XCTAssertEqual(h.coordinator.handleSuggestionTap(stale, now: 900).events, [.ignored])
        XCTAssertEqual(h.text, before)
    }

    func testDeferredModeLeavesTheBarToTheCaller() {
        let h = TypingHarness()
        h.coordinator.quickTypeMode = .deferred
        let guessesBefore = h.checker.guessCalls
        let completionsBefore = h.checker.completionCalls
        let misspelledBefore = h.checker.misspelledCalls
        let result = h.type("hel")
        XCTAssertNil(result.quickType)
        XCTAssertEqual(h.checker.guessCalls, guessesBefore, "no checker work on a letter key")
        XCTAssertEqual(h.checker.completionCalls, completionsBefore)
        XCTAssertEqual(h.checker.misspelledCalls, misspelledBefore)
        XCTAssertEqual(h.coordinator.refreshQuickType().primary?.text, "Hello")
        XCTAssertEqual(h.coordinator.quickType.primary?.text, "Hello")

        // Space runs the one bounded check of the finished word, and still builds no bar.
        let space = h.space()
        XCTAssertNil(space.quickType)
        XCTAssertEqual(h.checker.completionCalls, completionsBefore + 1, "only the refresh asked for completions")
        XCTAssertGreaterThan(h.checker.misspelledCalls, misspelledBefore)
    }

    func testABarComputedOffTheMainThreadIsDroppedOnceTheTextHasChanged() {
        let h = TypingHarness()
        h.coordinator.quickTypeMode = .deferred
        h.type("say hel")
        let generation = h.coordinator.editGeneration
        let request = h.coordinator.quickTypeRequest
        XCTAssertEqual(request?.contextBefore, "Say hel")
        // The serial queue works on a copy of the engine and the request.
        let engine = h.coordinator.corrector
        let bar = engine.barState(in: request!)
        XCTAssertEqual(bar.primary?.text, "hello")

        XCTAssertTrue(h.coordinator.publishQuickType(bar, forGeneration: generation))
        XCTAssertEqual(h.coordinator.quickType.primary?.text, "hello")

        // Another key lands before a second result comes back.
        h.type("p")
        XCTAssertNotEqual(h.coordinator.editGeneration, generation)
        XCTAssertTrue(h.coordinator.quickType.isEmpty, "the old bar is not left tappable")
        XCTAssertFalse(h.coordinator.publishQuickType(bar, forGeneration: generation))
        XCTAssertEqual(h.suggestion(slot: 1).events, [.ignored])
        XCTAssertEqual(h.text, "Say help")
    }

    /// Review finding: a bar asked for in a prose field must never land in the web address,
    /// email or restricted field the same document turned into meanwhile.
    func testADeferredBarIsRefusedOnceTheFieldTurnsIntoAnAddressField() {
        let fields = [
            YapTextFieldTraits(keyboardKind: .url),
            YapTextFieldTraits(keyboardKind: .emailAddress),
            YapTextFieldTraits(isSecureTextEntry: true),
            YapTextFieldTraits(isCodeOrIdentifierField: true),
            YapTextFieldTraits(keyboardKind: .numberPad)
        ]
        for traits in fields {
            let h = TypingHarness()
            h.coordinator.quickTypeMode = .deferred
            h.type("say hel")
            let generation = h.coordinator.editGeneration
            let request = h.coordinator.quickTypeRequest
            XCTAssertNotNil(request)
            let bar = h.coordinator.corrector.barState(in: request!)
            XCTAssertEqual(bar.primary?.text, "hello")

            // The field changes while the serial queue is still working.
            let changed = h.coordinator.handleTraitsChanged(traits, now: h.now)
            XCTAssertNotEqual(h.coordinator.editGeneration, generation, "\(traits.keyboardKind)")
            XCTAssertNil(changed.quickType)
            XCTAssertNil(h.coordinator.quickTypeRequest)

            XCTAssertFalse(h.coordinator.publishQuickType(bar, forGeneration: generation), "\(traits.keyboardKind)")
            XCTAssertTrue(h.coordinator.quickType.isEmpty, "\(traits.keyboardKind)")
            XCTAssertEqual(h.coordinator.quickType, .suppressed)
            // Even a caller that read the generation after the change gets nothing shown.
            XCTAssertFalse(h.coordinator.publishQuickType(bar, forGeneration: h.coordinator.editGeneration))
            XCTAssertEqual(h.coordinator.quickType, .suppressed)
            XCTAssertEqual(h.suggestion(slot: 1).events, [.ignored])
            XCTAssertTrue(h.text.hasSuffix("hel"), "nothing was replaced")
        }
    }

    func testABarAlreadyShownIsDroppedWhenTheTraitsChange() {
        let h = TypingHarness()
        h.coordinator.quickTypeMode = .deferred
        h.type("say hel")
        let generation = h.coordinator.editGeneration
        let bar = h.coordinator.corrector.barState(in: h.coordinator.quickTypeRequest!)
        XCTAssertTrue(h.coordinator.publishQuickType(bar, forGeneration: generation))
        XCTAssertEqual(h.coordinator.quickType.primary?.text, "hello")

        h.coordinator.handleTraitsChanged(YapTextFieldTraits(keyboardKind: .url), now: h.now)
        XCTAssertEqual(h.coordinator.quickType, .suppressed, "the prose bar is not left tappable in a URL field")
        XCTAssertEqual(h.suggestion(slot: 1).events, [.ignored])
        XCTAssertEqual(h.text, "Say hel")
    }

    func testAnyTraitChangeIsANewGeneration() {
        let h = TypingHarness()
        h.coordinator.quickTypeMode = .deferred
        h.type("say hel")
        let generation = h.coordinator.editGeneration
        let bar = h.coordinator.corrector.barState(in: h.coordinator.quickTypeRequest!)

        // Still a prose field, but one that no longer corrects: the old bar marked "hello"
        // as about to be applied.
        h.coordinator.handleTraitsChanged(YapTextFieldTraits(autocorrectionEnabled: false), now: h.now)
        XCTAssertNotEqual(h.coordinator.editGeneration, generation)
        XCTAssertFalse(h.coordinator.publishQuickType(bar, forGeneration: generation))
        XCTAssertTrue(h.coordinator.quickType.isEmpty)
        XCTAssertFalse(h.coordinator.quickType.isSuppressed, "predictions are still allowed here")

        // The same traits again change nothing.
        let unchanged = h.coordinator.editGeneration
        h.coordinator.handleTraitsChanged(YapTextFieldTraits(autocorrectionEnabled: false), now: h.now)
        XCTAssertEqual(h.coordinator.editGeneration, unchanged)

        // In inline mode the bar is recomputed for the new field at once.
        let inline = TypingHarness()
        XCTAssertEqual(inline.type("say hel").quickType?.primary?.text, "hello")
        let url = inline.coordinator.handleTraitsChanged(YapTextFieldTraits(keyboardKind: .url), now: inline.now)
        XCTAssertEqual(url.quickType, .suppressed)
    }

    func testNoQuickTypeRequestInARestrictedField() {
        let h = TypingHarness(traits: YapTextFieldTraits(isSecureTextEntry: true))
        h.type("abc")
        XCTAssertNil(h.coordinator.quickTypeRequest)
    }

    func testTheGenerationMovesWithTheCursorAndTheDocument() {
        let h = TypingHarness(text: "hello")
        var seen: Set<UInt64> = [h.coordinator.editGeneration]
        h.memory.moveCursor(toGraphemeOffset: 2)
        h.coordinator.handleCursorMoved(now: 200)
        XCTAssertTrue(seen.insert(h.coordinator.editGeneration).inserted)
        h.coordinator.handleShiftTap(now: 201)
        XCTAssertFalse(seen.insert(h.coordinator.editGeneration).inserted, "Shift changes no text")
        h.coordinator.handleDocumentChanged(traits: YapTextFieldTraits(), now: 202)
        XCTAssertTrue(seen.insert(h.coordinator.editGeneration).inserted)
        h.coordinator.handleDisappear()
        XCTAssertTrue(seen.insert(h.coordinator.editGeneration).inserted)
    }

    // MARK: - Selections

    func testTypingOverASelectionReplacesItAndTouchesNothingElse() {
        let h = TypingHarness(text: "say teh world")
        h.memory.moveCursor(toGraphemeOffset: 7)
        h.coordinator.handleCursorMoved(now: 150)
        h.memory.selectForward(graphemes: 6)
        let deletes = h.memory.deleteCallCount
        let result = h.space()
        XCTAssertEqual(h.text, "say teh ", "the selection became a space; \"teh\" was not corrected")
        XCTAssertFalse(result.contains(.autocorrected))
        XCTAssertEqual(h.memory.deleteCallCount, deletes)
    }

    func testPunctuationOverASelectionNeverEatsOrCorrects() {
        let h = TypingHarness(text: "say hel there")
        h.memory.moveCursor(toGraphemeOffset: 7)
        h.coordinator.handleCursorMoved(now: 150)
        h.suggestion(slot: 1)
        XCTAssertEqual(h.text, "say hello  there")
        h.memory.selectForward(graphemes: 6)
        let deletes = h.memory.deleteCallCount
        let result = h.key(".")
        XCTAssertEqual(h.text, "say hello .")
        XCTAssertFalse(result.contains(.autoSpaceEaten))
        XCTAssertEqual(h.memory.deleteCallCount, deletes)
    }

    func testASuggestionTapWithASelectionDoesNotReplaceTheWordBeforeIt() {
        let h = TypingHarness(text: "say hel there")
        h.memory.moveCursor(toGraphemeOffset: 7)
        let moved = h.coordinator.handleCursorMoved(now: 150)
        XCTAssertEqual(moved.quickType?.primary?.text, "hello")
        h.memory.selectForward(graphemes: 6)
        XCTAssertEqual(h.suggestion(slot: 1).events, [.ignored])
        XCTAssertEqual(h.text, "say hel there")
    }

    // MARK: - Privacy and field types

    func testASecureFieldGetsNoCapitalsCorrectionsPunctuationOrShadow() {
        let h = TypingHarness(traits: YapTextFieldTraits(isSecureTextEntry: true))
        XCTAssertEqual(h.coordinator.shiftState, .off)
        let result = h.type("teh dont \"x\"--  ")
        XCTAssertEqual(h.text, "teh dont \"x\"--  ")
        XCTAssertEqual(result.quickType, .suppressed)
        XCTAssertFalse(h.coordinator.shadowEngine.isEnabled)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "")
        XCTAssertTrue(h.coordinator.shadowEngine.shadow.pendingOperations.isEmpty)
        XCTAssertEqual(h.backspace().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.suggestion(slot: 1).events, [.ignored])
    }

    func testAManualShiftStillWorksInASecureField() {
        let h = TypingHarness(traits: YapTextFieldTraits(isSecureTextEntry: true))
        h.shiftTap()
        h.type("ab")
        XCTAssertEqual(h.text, "Ab")
    }

    func testKeypadsAndIdentifierFieldsAreRestricted() {
        for traits in [
            YapTextFieldTraits(keyboardKind: .numberPad),
            YapTextFieldTraits(keyboardKind: .decimalPad),
            YapTextFieldTraits(keyboardKind: .phonePad),
            YapTextFieldTraits(isCodeOrIdentifierField: true)
        ] {
            let h = TypingHarness(traits: traits)
            let result = h.type("12 teh  ")
            XCTAssertEqual(h.text, "12 teh  ", "\(traits.keyboardKind)")
            XCTAssertEqual(result.quickType, .suppressed)
            XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "")
        }
    }

    func testAURLFieldIsTypedExactly() {
        let h = TypingHarness(traits: YapTextFieldTraits(keyboardKind: .url))
        h.type("teh")
        h.key(".com")
        h.type("/a--b'c\"")
        XCTAssertEqual(h.text, "teh.com/a--b'c\"")
        XCTAssertEqual(h.coordinator.quickType, .suppressed)
        XCTAssertEqual(h.coordinator.shiftState, .off)
    }

    func testAnEmailFieldIsTypedExactly() {
        let h = TypingHarness(traits: YapTextFieldTraits(keyboardKind: .emailAddress))
        h.type("teh@gmial.com teh ")
        XCTAssertEqual(h.text, "teh@gmial.com teh ")
    }

    func testAutocorrectionOffStillCapitalizesAndPredicts() {
        let h = TypingHarness(traits: YapTextFieldTraits(autocorrectionEnabled: false))
        let result = h.type("see teh")
        XCTAssertEqual(result.quickType?.primary?.text, "the")
        XCTAssertEqual(result.quickType?.primary?.willAutoApply, false)
        h.space()
        XCTAssertEqual(h.text, "See teh ")
    }

    func testHandlesAndHashtagsAreNotCorrected() {
        let h = TypingHarness(traits: YapTextFieldTraits(keyboardKind: .twitter))
        h.type("hi @thr and #thr but thr ")
        XCTAssertEqual(h.text, "Hi @thr and #thr but the ")
    }

    func testReturnIsIgnoredWhileTheFieldKeepsItDisabled() {
        let h = TypingHarness(traits: YapTextFieldTraits(enablesReturnKeyAutomatically: true))
        XCTAssertFalse(h.coordinator.isReturnEnabled)
        let ignored = h.returnKey()
        XCTAssertEqual(ignored.events, [.ignored])
        XCTAssertFalse(ignored.isReturnEnabled)
        XCTAssertEqual(h.text, "")
        XCTAssertTrue(h.type("a").isReturnEnabled)
        h.returnKey()
        XCTAssertEqual(h.text, "A\n")
        h.backspace()
        XCTAssertFalse(h.backspace().isReturnEnabled)
    }

    // MARK: - Backspace

    func testBackspaceDeletesOneWholeGraphemeCluster() {
        let h = TypingHarness(text: "hi 👨‍👩‍👧")
        let deletes = h.memory.deleteCallCount
        XCTAssertEqual(h.backspace().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "hi ")
        XCTAssertEqual(h.memory.deleteCallCount - deletes, 1)
    }

    func testBackspaceOnASelectionRemovesItAndLeavesTheShadowAlone() {
        let h = TypingHarness(text: "hello world")
        h.memory.moveCursor(toGraphemeOffset: 6)
        h.coordinator.handleCursorMoved(now: 150)
        h.memory.selectForward(graphemes: 5)
        h.backspace()
        XCTAssertEqual(h.text, "hello ")
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "hello ")
    }

    func testAHeldBackspaceDeletesCharactersThenWords() {
        let h = TypingHarness(text: "alpha beta gamma delta abcdefghijkl")
        var now: TimeInterval = 200
        let down = h.coordinator.handleBackspaceDown(now: now)
        XCTAssertEqual(down.nextBackspaceDelay ?? 0, 0.400, accuracy: 1e-9)
        var delays: [TimeInterval] = []
        var next = down.nextBackspaceDelay
        for _ in 1...11 {
            now += next ?? 0
            let result = h.coordinator.handleBackspaceRepeat(now: now)
            XCTAssertEqual(result.events, [.deleted(graphemes: 1)])
            next = result.nextBackspaceDelay
            delays.append(next ?? -1)
        }
        XCTAssertEqual(h.text, "alpha beta gamma delta ")
        XCTAssertEqual(delays[0], 0.090, accuracy: 1e-9)
        XCTAssertEqual(delays[9], 0.070, accuracy: 1e-9)
        XCTAssertEqual(delays[10], 0.185, accuracy: 1e-9)

        now += next ?? 0
        let firstWord = h.coordinator.handleBackspaceRepeat(now: now)
        XCTAssertEqual(h.text, "alpha beta gamma ")
        XCTAssertEqual(firstWord.backspaceStep?.unit, .word)
        XCTAssertEqual(firstWord.backspaceStep?.isWordTransition, true)
        XCTAssertEqual(firstWord.events, [.deleted(graphemes: 6)])

        now += firstWord.nextBackspaceDelay ?? 0
        let secondWord = h.coordinator.handleBackspaceRepeat(now: now)
        XCTAssertEqual(h.text, "alpha beta ")
        XCTAssertEqual(secondWord.backspaceStep?.isWordTransition, false)

        h.coordinator.handleBackspaceUp(now: now)
        XCTAssertEqual(h.coordinator.handleBackspaceRepeat(now: now + 0.2).events, [.ignored])
        XCTAssertEqual(h.text, "alpha beta ")
    }

    func testAHeldBackspaceStopsWhenTheFieldIsEmpty() {
        let h = TypingHarness(text: "ab")
        h.coordinator.handleBackspaceDown(now: 200)
        XCTAssertEqual(h.coordinator.handleBackspaceRepeat(now: 200.4).events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "")
        let stopped = h.coordinator.handleBackspaceRepeat(now: 200.5)
        XCTAssertEqual(stopped.events, [.backspaceStopped])
        XCTAssertEqual(stopped.backspaceStep?.stopReason, .emptyContext)
        XCTAssertNil(stopped.nextBackspaceDelay)
        XCTAssertEqual(stopped.shiftState, .autoOnce)
    }

    func testAHeldBackspaceStopsWhenTheHostStopsChanging() {
        let host = StaleHostBridge(text: "abcdefgh")
        let h = TypingHarness(staleHost: host)
        host.reporting = .frozen
        h.coordinator.handleBackspaceDown(now: 200)
        XCTAssertEqual(h.coordinator.handleBackspaceRepeat(now: 200.40).events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.coordinator.handleBackspaceRepeat(now: 200.49).events, [.deleted(graphemes: 1)])
        let stopped = h.coordinator.handleBackspaceRepeat(now: 200.58)
        XCTAssertEqual(stopped.backspaceStep?.stopReason, .staleProxy)
        XCTAssertEqual(h.text, "abcde", "one on the way down, two repeats, then it stops")
        XCTAssertEqual(h.coordinator.handleBackspaceRepeat(now: 200.67).events, [.ignored])
        XCTAssertEqual(h.text, "abcde")
    }

    func testAHeldBackspaceContinuesAfterAnUndo() {
        let h = TypingHarness()
        h.type("see teh ")
        let down = h.coordinator.handleBackspaceDown(now: 300)
        XCTAssertTrue(down.contains(.undidReplacement))
        XCTAssertEqual(h.text, "See teh")
        XCTAssertEqual(down.nextBackspaceDelay ?? 0, 0.400, accuracy: 1e-9)
        h.coordinator.handleBackspaceRepeat(now: 300.4)
        XCTAssertEqual(h.text, "See te")
    }

    func testTypingALetterEndsTheBackspaceRepeat() {
        let h = TypingHarness(text: "abcdef")
        h.coordinator.handleBackspaceDown(now: 200)
        h.coordinator.handleCharacter("x", now: 200.1)
        XCTAssertEqual(h.coordinator.handleBackspaceRepeat(now: 200.4).events, [.ignored])
        XCTAssertEqual(h.text, "abcdex")
    }

    // MARK: - Trackpad

    func testTheTrackpadMovesTheCursorByWholeGraphemesAndInsertsNoSpace() {
        let h = TypingHarness(text: "a👍b")
        var now: TimeInterval = 200
        h.coordinator.handleTrackpadBegan(now: now)
        var offsets: [Int] = []
        for _ in 0..<3 {
            now += 0.1
            let result = h.coordinator.handleTrackpadDelta(deltaX: -10, now: now)
            XCTAssertEqual(result.events, [.cursorMoved])
            XCTAssertEqual(result.trackpadStep?.firesSelectionHaptic, true)
            offsets.append(h.memory.cursorUTF16Offset)
        }
        XCTAssertEqual(offsets, [3, 1, 0], "the emoji is crossed in one step of two units")

        now += 0.1
        let clamped = h.coordinator.handleTrackpadDelta(deltaX: -10, now: now)
        XCTAssertEqual(clamped.trackpadStep?.clamped, true)
        XCTAssertEqual(clamped.events, [])
        XCTAssertEqual(h.memory.adjustCallCount, 3, "nothing is sent past the start")

        let ended = h.coordinator.handleTrackpadEnded(now: now + 0.1)
        XCTAssertEqual(h.text, "a👍b", "the trackpad never inserts a space")
        XCTAssertEqual(ended.shiftState, .autoOnce, "the cursor is now at the field start")
        h.type("x")
        XCTAssertEqual(h.text, "Xa👍b")
    }

    func testTheTrackpadMovesRightAcrossAnEmoji() {
        let h = TypingHarness(text: "ab👨‍👩‍👧c")
        h.memory.moveCursor(toGraphemeOffset: 0)
        h.coordinator.handleCursorMoved(now: 150)
        var now: TimeInterval = 200
        h.coordinator.handleTrackpadBegan(now: now)
        var offsets: [Int] = []
        for _ in 0..<5 {
            now += 0.1
            h.coordinator.handleTrackpadDelta(deltaX: 10, now: now)
            offsets.append(h.memory.cursorUTF16Offset)
        }
        XCTAssertEqual(offsets, [1, 2, 10, 11, 11])
        XCTAssertEqual(h.memory.cursorGraphemeOffset, 4)
        h.coordinator.handleTrackpadEnded(now: now)
    }

    func testFastTravelMovesFurtherThanSlowTravel() {
        let text = String(repeating: "word ", count: 20)
        let slow = TypingHarness(text: text)
        slow.coordinator.handleTrackpadBegan(now: 200)
        slow.coordinator.handleTrackpadDelta(deltaX: -42, now: 200.5)
        let fast = TypingHarness(text: text)
        fast.coordinator.handleTrackpadBegan(now: 200)
        fast.coordinator.handleTrackpadDelta(deltaX: -42, now: 200.05)
        XCTAssertEqual(text.count - slow.memory.cursorGraphemeOffset, 4)
        XCTAssertEqual(text.count - fast.memory.cursorGraphemeOffset, 12)
    }

    func testMovingTheCursorForfeitsTheUndoAndTheAutoSpace() {
        let h = TypingHarness()
        h.type("see teh ")
        h.coordinator.handleTrackpadBegan(now: 300)
        h.coordinator.handleTrackpadDelta(deltaX: -10, now: 300.1)
        h.coordinator.handleTrackpadDelta(deltaX: 10, now: 300.2)
        h.coordinator.handleTrackpadEnded(now: 300.3)
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
        XCTAssertEqual(h.backspace().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "See the")
    }

    /// Review finding: with no context on a side, the next grapheme cluster may be an emoji
    /// several UTF-16 units wide. One blind unit lands inside it.
    func testTheTrackpadDoesNotMoveIntoTextTheHostDoesNotShow() {
        let host = StaleHostBridge(text: "a👨‍👩‍👧b")
        host.real.moveCursor(toGraphemeOffset: 1)
        host.reporting = .nilContext
        let h = TypingHarness(staleHost: host)
        var now: TimeInterval = 200
        h.coordinator.handleTrackpadBegan(now: now)
        for delta in [10.0, 10, -10, -10] {
            now += 0.1
            let result = h.coordinator.handleTrackpadDelta(deltaX: delta, now: now)
            XCTAssertEqual(result.events, [])
            XCTAssertEqual(result.trackpadStep?.utf16Offset, 0)
            XCTAssertEqual(result.trackpadStep?.graphemeSteps, 0)
            XCTAssertEqual(result.trackpadStep?.stoppedForUnknownContext, true)
            XCTAssertEqual(result.trackpadStep?.firesSelectionHaptic, false)
        }
        XCTAssertEqual(h.memory.adjustCallCount, 0, "no offset is sent on a guess")
        XCTAssertEqual(h.memory.cursorUTF16Offset, 1)
        h.coordinator.handleTrackpadEnded(now: now)
    }

    func testTheTrackpadWalksTheSideItKnowsAndBackOverWhatItCrossed() {
        let h = TypingHarness(text: "a👍b")
        // The system proxy reports `nil` rather than "" at the very start of a document.
        h.memory.reportsNilForEmptyContext = true
        h.memory.moveCursor(toGraphemeOffset: 0)
        h.coordinator.handleCursorMoved(now: 150)
        var now: TimeInterval = 200
        h.coordinator.handleTrackpadBegan(now: now)
        var offsets: [Int] = []
        for delta in [10.0, 10, -10, -10] {
            now += 0.1
            h.coordinator.handleTrackpadDelta(deltaX: delta, now: now)
            offsets.append(h.memory.cursorUTF16Offset)
        }
        XCTAssertEqual(offsets, [1, 3, 1, 0], "the emoji is two units in both directions")

        // Back at the start the host shows nothing before the cursor again: nothing is sent.
        now += 0.1
        let stopped = h.coordinator.handleTrackpadDelta(deltaX: -10, now: now)
        XCTAssertEqual(stopped.trackpadStep?.utf16Offset, 0)
        XCTAssertEqual(stopped.trackpadStep?.stoppedForUnknownContext, true)
        XCTAssertEqual(h.memory.adjustCallCount, 4)
        h.coordinator.handleTrackpadEnded(now: now)
    }

    func testTheTrackpadDoesNotMoveLeftOverTextTheHostHasNotConfirmed() {
        let host = DroppingHostBridge(text: "ab")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        // The host swallows the emoji: the shadow believes in eight units that are not there.
        host.dropsEveryInsert = true
        h.key("👨‍👩‍👧")
        XCTAssertEqual(h.text, "ab")
        XCTAssertEqual(h.coordinator.effectiveContext.relation, .lagging)

        h.coordinator.handleTrackpadBegan(now: h.now)
        let result = h.coordinator.handleTrackpadDelta(deltaX: -10, now: h.now + 0.1)
        XCTAssertEqual(result.trackpadStep?.utf16Offset, 0, "not -8 across an emoji the host never took")
        XCTAssertEqual(result.trackpadStep?.stoppedForUnknownContext, true)
        XCTAssertEqual(h.memory.adjustCallCount, 0)
        XCTAssertEqual(h.memory.cursorUTF16Offset, 2)
    }

    /// Review finding R2-3, the exact repro: the host holds "ab👍", drops "x" without a word
    /// and takes "c", then shows a window of one grapheme. The shadow believes in "ab👍xc".
    /// Two steps left measured against it are two UTF-16 units, which end inside the emoji.
    func testTheTrackpadCrossesOnlyTheWindowTheHostShowsNotTheShadowBehindIt() {
        let host = DroppingHostBridge(text: "ab👍")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        host.insertsToDrop = 1
        h.key("x")
        h.key("c")
        XCTAssertEqual(host.droppedInserts, ["x"])
        XCTAssertEqual(h.text, "ab👍c")
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "ab👍xc", "the shadow still believes in the \"x\"")
        host.real.contextWindow = 1
        XCTAssertEqual(host.documentContextBeforeInput, "c")
        XCTAssertEqual(h.memory.cursorUTF16Offset, 5)

        var now = h.now + 1
        h.coordinator.handleTrackpadBegan(now: now)
        XCTAssertEqual(h.coordinator.effectiveContext.relation, .truncated)
        // Twenty slow points: two characters to the left.
        now += 0.5
        let step = h.coordinator.handleTrackpadDelta(deltaX: -20, now: now)
        XCTAssertEqual(step.events, [.cursorMoved])
        XCTAssertEqual(step.trackpadStep?.graphemeSteps, -1, "the \"c\" the host shows, and no further")
        XCTAssertEqual(step.trackpadStep?.utf16Offset, -1, "never -2, which lands inside the emoji")
        XCTAssertEqual(step.trackpadStep?.stoppedForUnknownContext, true)
        XCTAssertEqual(step.trackpadStep?.clamped, false, "this is not the start of the document")
        XCTAssertEqual(h.memory.adjustCallCount, 1)
        XCTAssertEqual(h.memory.cursorUTF16Offset, 4)
        XCTAssertEqual(h.memory.textBeforeCursor, "ab👍")
        XCTAssertEqual(h.memory.textAfterCursor, "c")

        // From the boundary the host is read again, and the emoji is crossed whole.
        now += 0.1
        let emoji = h.coordinator.handleTrackpadDelta(deltaX: -10, now: now)
        XCTAssertEqual(emoji.trackpadStep?.graphemeSteps, -1)
        XCTAssertEqual(emoji.trackpadStep?.utf16Offset, -2)
        XCTAssertEqual(h.memory.cursorUTF16Offset, 2)
        XCTAssertEqual(h.memory.textBeforeCursor, "ab")
        h.coordinator.handleTrackpadEnded(now: now)
        XCTAssertEqual(h.text, "ab👍c")
    }

    /// What the trackpad crossed on the way right is known on the way back. Past it and the
    /// host's window lies the shadow's unconfirmed belief again.
    func testTheTrackpadWalksBackOverWhatItCrossedAndStopsWhereTheWindowDid() {
        let host = DroppingHostBridge(text: "ab👍de")
        host.real.moveCursor(toGraphemeOffset: 3)
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        host.insertsToDrop = 1
        h.key("x")
        h.key("c")
        XCTAssertEqual(h.text, "ab👍cde")
        host.real.contextWindow = 1

        var now = h.now + 1
        h.coordinator.handleTrackpadBegan(now: now)
        now += 0.1
        XCTAssertEqual(h.coordinator.handleTrackpadDelta(deltaX: 10, now: now).trackpadStep?.utf16Offset, 1)
        XCTAssertEqual(h.memory.textBeforeCursor, "ab👍cd")
        // Four characters back: "d" was crossed, "c" was shown, and nothing more is known.
        now += 1
        let back = h.coordinator.handleTrackpadDelta(deltaX: -40, now: now)
        XCTAssertEqual(back.trackpadStep?.graphemeSteps, -2)
        XCTAssertEqual(back.trackpadStep?.utf16Offset, -2)
        XCTAssertEqual(back.trackpadStep?.stoppedForUnknownContext, true)
        XCTAssertEqual(h.memory.textBeforeCursor, "ab👍", "stopped before the emoji, not inside it")
        h.coordinator.handleTrackpadEnded(now: now)
    }

    func testTrackpadDeltasAreIgnoredUntilItBegins() {
        let h = TypingHarness(text: "abc")
        XCTAssertEqual(h.coordinator.handleTrackpadDelta(deltaX: -50, now: 200).events, [.ignored])
        XCTAssertEqual(h.memory.adjustCallCount, 0)
    }

    func testAnExternalCursorMoveReArmsShiftAtTheFieldStart() {
        let h = TypingHarness(text: "hello")
        h.memory.moveCursor(toGraphemeOffset: 0)
        let moved = h.coordinator.handleCursorMoved(now: 200)
        XCTAssertEqual(moved.events, [.cursorMoved])
        XCTAssertEqual(moved.shiftState, .autoOnce)
        h.type("oh ")
        XCTAssertEqual(h.text, "Oh hello")
    }

    // MARK: - Lagging host (WhatsApp)

    private func laggingHost(_ text: String = "") -> (StaleHostBridge, TypingHarness) {
        let host = StaleHostBridge(text: text)
        host.reporting = .lagging(actions: 1)
        return (host, TypingHarness(staleHost: host))
    }

    func testAHostOneCallbackBehindStillGetsExactTyping() {
        let (_, h) = laggingHost()
        h.type("hello world. how are you")
        XCTAssertEqual(h.text, "Hello world. How are you", "no doubled capitals, no lost ones")
    }

    /// Types on a lagging host whose callback arrives before each word is finished, as it
    /// does at any real typing speed.
    private func typeLettingTheHostCatchUp(_ string: String, host: StaleHostBridge, harness h: TypingHarness) {
        for character in string {
            if !character.isLetter {
                host.catchUp()
                h.hostCallback()
            }
            h.type(String(character))
        }
    }

    func testAHostThatHasCaughtUpGetsCorrectionsOnce() {
        let (host, h) = laggingHost()
        typeLettingTheHostCatchUp("see teh cat and i dont know ", host: host, harness: h)
        XCTAssertEqual(h.text, "See the cat and I don’t know ")
        host.catchUp()
        XCTAssertEqual(h.hostCallback().reconcile, .inSync)
        h.hostCallback()
        XCTAssertEqual(h.text, "See the cat and I don’t know ", "a late callback corrects nothing twice")
    }

    /// A host that is still a callback behind when Space lands has not shown the word, and a
    /// host that dropped the word looks exactly the same. Nothing is deleted on a guess.
    func testAHostStillBehindWhenTheWordEndsIsLeftAsTyped() {
        let (host, h) = laggingHost()
        let result = h.type("see teh ")
        XCTAssertEqual(h.text, "See teh ")
        XCTAssertFalse(result.contains(.autocorrected))
        XCTAssertEqual(h.memory.deleteCallCount, 0)
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
        // Catching up later does not correct the word behind the user's back.
        host.catchUp()
        XCTAssertEqual(h.hostCallback().reconcile, .inSync)
        XCTAssertEqual(h.text, "See teh ")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
    }

    func testAHostThatHasCaughtUpGetsTheDoubleSpaceFullStop() {
        let (host, h) = laggingHost()
        typeLettingTheHostCatchUp("hello  ok", host: host, harness: h)
        XCTAssertEqual(h.text, "Hello. Ok")
    }

    func testAHostStillBehindGetsTwoSpacesNotAFullStop() {
        let (_, h) = laggingHost()
        let result = h.type("hello  ")
        XCTAssertEqual(h.text, "Hello  ")
        XCTAssertFalse(result.contains(.doubleSpacePeriod))
        XCTAssertEqual(h.memory.deleteCallCount, 0)
    }

    func testAHostThatHasCaughtUpGetsSmartPunctuationAndSpaceEating() {
        let (host, h) = laggingHost()
        typeLettingTheHostCatchUp("say \"hi\" well--ok hel", host: host, harness: h)
        host.catchUp()
        h.hostCallback()
        h.suggestion(slot: 1)
        host.catchUp()
        h.hostCallback()
        h.key("!")
        XCTAssertEqual(h.text, "Say “hi” well—ok hello!")
    }

    func testAHostStillBehindKeepsItsHyphensItsSuggestionAndItsSpace() {
        let (host, h) = laggingHost()
        // Curly quotes delete nothing, so they need no confirmation. A dash does.
        let dash = h.type("say \"hi\" well--")
        XCTAssertEqual(h.text, "Say “hi” well--")
        XCTAssertFalse(dash.contains(.smartDash))

        h.type("ok hel")
        // The word under the cursor is not on the host yet: the tap replaces nothing.
        XCTAssertEqual(h.suggestion(slot: 1).events, [.ignored])
        XCTAssertEqual(h.text, "Say “hi” well--ok hel")

        host.catchUp()
        h.hostCallback()
        XCTAssertTrue(h.suggestion(slot: 1).contains(.suggestionAccepted))
        XCTAssertEqual(h.text, "Say “hi” well--ok hello ")
        // The host is behind again, so the space it has not shown is not eaten.
        let mark = h.key("!")
        XCTAssertFalse(mark.contains(.autoSpaceEaten))
        XCTAssertEqual(h.text, "Say “hi” well--ok hello !")
        XCTAssertEqual(h.memory.deleteCallCount, 3, "only the tapped word was ever deleted")
    }

    func testUndoWaitsForALaggingHostAndThenRestoresTheOriginal() {
        let (host, h) = laggingHost()
        typeLettingTheHostCatchUp("see teh ", host: host, harness: h)
        XCTAssertEqual(h.text, "See the ")
        // The host still reports "See teh": nothing is deleted on a guess.
        let down = h.backspace()
        XCTAssertEqual(down.events, [.deferredBackspace])
        XCTAssertTrue(down.needsReconcileRetry)
        XCTAssertEqual(h.text, "See the ")

        host.catchUp()
        let settled = h.hostCallback()
        XCTAssertTrue(settled.contains(.undidReplacement))
        XCTAssertFalse(settled.needsReconcileRetry)
        XCTAssertEqual(h.text, "See teh")

        // Further callbacks do not undo anything twice, and the word stays as restored.
        h.hostCallback()
        h.hostCallback()
        XCTAssertEqual(h.text, "See teh")
        h.space()
        XCTAssertEqual(h.text, "See teh ")
    }

    func testUndoFallsBackToOnePlainDeleteWhenTheHostNeverCatchesUp() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("see teh")
        host.reporting = .frozen
        h.space()
        XCTAssertEqual(h.text, "See the ")
        XCTAssertEqual(h.backspace().events, [.deferredBackspace])

        let first = h.hostCallback()
        XCTAssertEqual(first.events, [])
        XCTAssertTrue(first.needsReconcileRetry)
        XCTAssertEqual(h.text, "See the ")

        let second = h.hostCallback()
        XCTAssertEqual(second.events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "See the", "exactly one character, never the whole word")

        // The retries end, and nothing more is deleted while the host stays frozen.
        var result = second
        var callbacks = 0
        while result.needsReconcileRetry, callbacks < 10 {
            h.advance(0.2)
            result = h.hostCallback()
            callbacks += 1
        }
        XCTAssertFalse(result.needsReconcileRetry)
        XCTAssertLessThan(callbacks, 10)
        XCTAssertEqual(h.text, "See the")
    }

    func testAKeyPressSettlesAWaitingBackspaceFirst() {
        let (host, h) = laggingHost()
        typeLettingTheHostCatchUp("see teh ", host: host, harness: h)
        XCTAssertEqual(h.backspace().events, [.deferredBackspace])
        // The harness advanced the host by one action, so it now shows the correction.
        h.type("x")
        XCTAssertEqual(h.text, "See tehx")
    }

    func testAHostThatDropsInsertsIsNeverCorrectedIntoDataLoss() {
        let h = TypingHarness(text: "abc ")
        h.memory.maximumLength = 4
        h.type("teh ")
        XCTAssertEqual(h.text, "abc ", "the field is full; nothing typed, nothing deleted")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
    }

    // MARK: - Silently dropped inserts (review finding: unconfirmed tails)

    /// The exact repro: the host holds "abc ", swallows "teh" without a word, and Space
    /// lands inside the old 350 ms grace. Trusting the journal deleted "bc " and produced
    /// "athe ".
    func testAWordTheHostSilentlyDroppedIsNeverCorrectedIntoTheTextBeforeIt() {
        let host = DroppingHostBridge(text: "abc ")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        host.insertsToDrop = 3
        let started = h.now
        h.type("teh")
        XCTAssertEqual(host.droppedInserts, ["t", "e", "h"])
        XCTAssertEqual(h.text, "abc ")
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "abc teh", "the shadow still believes in the word")

        let space = h.space()
        XCTAssertLessThan(h.now - started, YapTextShadowEngine.laggingHostGrace)
        XCTAssertFalse(space.contains(.autocorrected))
        XCTAssertEqual(space.events, [.inserted])
        XCTAssertEqual(h.memory.deleteCallCount, 0, "nothing the host holds is deleted")
        XCTAssertNotEqual(h.text, "athe ")
        XCTAssertEqual(h.text, "abc  ", "the user's text is intact; only the space went in")
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
        XCTAssertFalse(h.coordinator.shadowEngine.autoSpace.active)
    }

    func testAFullFieldIsNeverCorrectedHoweverFastTheTyping() {
        let h = TypingHarness(text: "abc ")
        h.memory.maximumLength = 4
        h.keyInterval = 0.05
        h.type("teh ")
        XCTAssertEqual(h.text, "abc ")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
        // A sentence mark finishes a word just as Space does, and is held to the same rule.
        h.type("teh.")
        XCTAssertEqual(h.text, "abc ")
        h.type("teh\n")
        XCTAssertEqual(h.text, "abc ")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
    }

    func testATextReplacementIsNotExpandedOverAWordTheHostDropped() {
        let host = DroppingHostBridge(text: "abc ")
        let lexicon = [YapSupplementaryLexiconEntry(userInput: "omw", documentText: "On my way!")]
        let h = TypingHarness(lexicon: lexicon, droppingHost: host)
        h.keyInterval = 0.05
        host.insertsToDrop = 3
        let result = h.type("omw ")
        XCTAssertFalse(result.contains(.textReplacementExpanded))
        XCTAssertEqual(h.text, "abc  ")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
    }

    func testASpaceTheHostSilentlyDroppedNeverBecomesAFullStop() {
        let host = DroppingHostBridge(text: "hello")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        host.dropsEveryInsert = true
        h.space()
        XCTAssertNotNil(h.coordinator.punctuation.firstManualSpace, "the first Space was typed, as far as Yap knows")
        let second = h.space()
        XCTAssertFalse(second.contains(.doubleSpacePeriod))
        XCTAssertEqual(h.memory.deleteCallCount, 0, "the \"o\" is not deleted in place of a space that never arrived")
        XCTAssertEqual(h.text, "hello")
        XCTAssertNil(h.coordinator.shadowEngine.autoPeriodUndo)
    }

    func testAHyphenTheHostSilentlyDroppedNeverBecomesADash() {
        let host = DroppingHostBridge(text: "well")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        host.insertsToDrop = 1
        h.key("-")
        XCTAssertEqual(h.text, "well")
        let second = h.key("-")
        XCTAssertFalse(second.contains(.smartDash))
        XCTAssertEqual(h.memory.deleteCallCount, 0, "the \"l\" is not deleted in place of a hyphen that never arrived")
        XCTAssertEqual(h.text, "well-", "not \"wel—\"")
        XCTAssertNil(h.coordinator.shadowEngine.smartDashUndo)
    }

    func testASuggestionsSpaceTheHostDroppedIsNotEaten() {
        let host = DroppingHostBridge(text: "say hel")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        XCTAssertEqual(h.coordinator.quickType.primary?.text, "hello")
        // The word under the cursor is shown, so the tap deletes it. The host then swallows
        // the replacement.
        host.insertsToDrop = 1
        h.suggestion(slot: 1)
        XCTAssertEqual(h.text, "say ")
        XCTAssertEqual(h.memory.deleteCallCount, 3)
        let mark = h.key(".")
        XCTAssertFalse(mark.contains(.autoSpaceEaten))
        XCTAssertEqual(h.memory.deleteCallCount, 3, "the host's own space is not eaten for one it never got")
        XCTAssertEqual(h.text, "say .")
    }

    /// Backspace after a correction whose replacement the host swallowed: the record says
    /// "the " is there, the host shows "abc ". The undo never runs, and the key press deletes
    /// one character, as Backspace does.
    func testBackspaceNeverUndoesAReplacementTheHostDoesNotShow() {
        let host = DroppingHostBridge(text: "abc ")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        h.type("teh")
        XCTAssertEqual(h.text, "abc teh")
        host.insertsToDrop = 1
        XCTAssertTrue(h.space().contains(.autocorrected))
        XCTAssertEqual(h.text, "abc ", "the typed word went, and its replacement was swallowed")
        XCTAssertEqual(h.coordinator.shadowEngine.lastAutoReplacement?.expectedTail, "the ")
        let deletes = h.memory.deleteCallCount

        let down = h.backspace()
        XCTAssertEqual(down.events, [.deferredBackspace])
        XCTAssertEqual(h.memory.deleteCallCount, deletes, "nothing is deleted before the host shows the tail")

        var events: [YapTypingResult.Event] = []
        for _ in 0..<6 {
            events += h.hostCallback().events
        }
        XCTAssertEqual(events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.memory.deleteCallCount, deletes + 1, "one plain delete, never the four of the undo")
        XCTAssertEqual(h.text, "abc")
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
    }

    func testAKeyPressAfterAnUnconfirmedUndoSettlesItAsOnePlainDelete() {
        let host = DroppingHostBridge(text: "abc ")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        h.type("teh")
        host.insertsToDrop = 1
        h.space()
        let deletes = h.memory.deleteCallCount
        XCTAssertEqual(h.backspace().events, [.deferredBackspace])
        h.key("x")
        XCTAssertEqual(h.memory.deleteCallCount, deletes + 1)
        XCTAssertEqual(h.text, "abcx")
    }

    // MARK: - Coincidental suffixes (review finding R2-1)

    /// The exact repro: the field holds "xxteh" and is full. " teh " is typed and every key
    /// is dropped. The host still ends with "teh", the end of the user's own word, and that
    /// used to pass for the "teh" just typed: three characters were deleted, leaving "xx".
    func testAFullFieldThatEndsLikeTheDroppedWordIsNotCorrected() {
        for interval in [0.05, 0.12, 0.4] {
            let h = TypingHarness(text: "xxteh")
            h.memory.maximumLength = 5
            h.keyInterval = interval
            let result = h.type(" teh ")
            XCTAssertFalse(result.contains(.autocorrected), "\(interval)")
            XCTAssertEqual(h.memory.deleteCallCount, 0, "\(interval)")
            XCTAssertNotEqual(h.text, "xx")
            XCTAssertEqual(h.text, "xxteh", "\(interval)")
            XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
            // A sentence mark and Return finish a word as Space does.
            h.type(" teh.")
            h.type(" teh\n")
            XCTAssertEqual(h.text, "xxteh", "\(interval)")
            XCTAssertEqual(h.memory.deleteCallCount, 0, "\(interval)")
        }
    }

    /// The exact repro: "see the " is there, "teh" is typed and corrected on Space, and the
    /// host drops the inserted "the ". It ends with the earlier, legitimate "the ". Backspace
    /// used to take that for the replacement and undo it into "see teh".
    func testBackspaceNeverUndoesTheEarlierWordThatLooksLikeTheDroppedReplacement() {
        let host = DroppingHostBridge(text: "see the ")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        h.type("teh")
        XCTAssertEqual(h.text, "see the teh")
        host.insertsToDrop = 1
        XCTAssertTrue(h.space().contains(.autocorrected))
        XCTAssertEqual(host.droppedInserts, ["the "])
        XCTAssertEqual(h.text, "see the ", "the typed word went, and its replacement was swallowed")
        XCTAssertEqual(h.coordinator.shadowEngine.lastAutoReplacement?.expectedTail, "the ")
        let deletes = h.memory.deleteCallCount
        let inserts = h.memory.insertCallCount

        let down = h.backspace()
        XCTAssertEqual(down.events, [.deferredBackspace])
        XCTAssertEqual(h.text, "see the ")
        XCTAssertEqual(h.memory.deleteCallCount, deletes, "the earlier \"the \" is not the replacement")

        var events: [YapTypingResult.Event] = []
        for _ in 0..<6 {
            events += h.hostCallback().events
            XCTAssertNotEqual(h.text, "see teh")
        }
        XCTAssertEqual(events, [.deleted(graphemes: 1)], "one plain delete, as Backspace does")
        XCTAssertEqual(h.memory.deleteCallCount, deletes + 1)
        XCTAssertEqual(h.memory.insertCallCount, inserts, "\"teh\" is not typed back in")
        XCTAssertEqual(h.text, "see the")
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
    }

    /// The undo candidate in the bar is held to the same rule as Backspace.
    func testTheUndoCandidateNeverReplacesTheEarlierWordEither() {
        let host = DroppingHostBridge(text: "see the ")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        h.type("teh")
        host.insertsToDrop = 1
        h.space()
        let deletes = h.memory.deleteCallCount
        let undo = YapQuickTypeCandidate(text: "teh", kind: .undo)
        XCTAssertEqual(h.coordinator.handleSuggestionTap(undo, now: h.now + 0.05).events, [.ignored])
        XCTAssertEqual(h.text, "see the ")
        XCTAssertEqual(h.memory.deleteCallCount, deletes)
    }

    /// Both repros against a host that shows only its last few characters. The window is
    /// then all there is to compare, and it looks the same before and after the dropped edit.
    func testAWindowThatLooksTheSameWithoutTheDroppedEditVerifiesNothing() {
        let full = TypingHarness(text: "xxteh")
        full.memory.maximumLength = 5
        full.keyInterval = 0.05
        full.memory.contextWindow = 3
        XCTAssertFalse(full.type(" teh ").contains(.autocorrected))
        XCTAssertEqual(full.text, "xxteh")
        XCTAssertEqual(full.memory.deleteCallCount, 0)

        let host = DroppingHostBridge(text: "see the ")
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        h.type("teh")
        host.insertsToDrop = 1
        XCTAssertTrue(h.space().contains(.autocorrected))
        host.real.contextWindow = 4
        XCTAssertEqual(host.documentContextBeforeInput, "the ")
        let deletes = h.memory.deleteCallCount
        XCTAssertEqual(h.backspace().events, [.deferredBackspace])
        var events: [YapTypingResult.Event] = []
        for _ in 0..<6 {
            events += h.hostCallback().events
        }
        XCTAssertEqual(events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.memory.deleteCallCount, deletes + 1)
        XCTAssertEqual(h.text, "see the")
    }

    // MARK: - A waiting Backspace and the cursor (review finding R2-2)

    /// "see the abc" with the cursor before "abc", the correction just made, and a host that
    /// reports nothing: Backspace waits.
    private func waitingBackspaceBeforeABC() -> (StaleHostBridge, TypingHarness) {
        let host = StaleHostBridge(text: "see tehabc")
        host.real.moveCursor(toGraphemeOffset: 7)
        let h = TypingHarness(staleHost: host)
        XCTAssertTrue(h.space().contains(.autocorrected))
        XCTAssertEqual(h.text, "see the abc")
        XCTAssertEqual(h.memory.textAfterCursor, "abc")
        host.reporting = .nilContext
        let down = h.backspace()
        XCTAssertEqual(down.events, [.deferredBackspace])
        XCTAssertTrue(down.needsReconcileRetry)
        return (host, h)
    }

    /// The exact repro: while Backspace waits, "abc" is selected and the host reports again.
    /// The undo then ran its four deletes into the selection: the first removed "abc" and
    /// the other three ate "he ", leaving "see tteh".
    func testASelectionMadeWhileBackspaceWaitsCancelsTheUndo() {
        let (host, h) = waitingBackspaceBeforeABC()
        let deletes = h.memory.deleteCallCount
        let inserts = h.memory.insertCallCount

        host.real.selectForward(graphemes: 3)
        host.reporting = .live
        let callback = h.hostCallback()
        XCTAssertEqual(callback.events, [])
        XCTAssertFalse(callback.needsReconcileRetry, "nothing is waiting any more")
        XCTAssertNotEqual(h.text, "see tteh")
        XCTAssertEqual(h.text, "see the abc")
        XCTAssertEqual(h.memory.selectedText, "abc", "the selection is untouched")
        XCTAssertEqual(h.memory.textBeforeCursor, "see the ")
        XCTAssertEqual(h.memory.deleteCallCount, deletes)
        XCTAssertEqual(h.memory.insertCallCount, inserts)
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement, "the undo is forfeited")

        for _ in 0..<4 {
            h.advance(0.4)
            XCTAssertEqual(h.hostCallback().events, [])
        }
        XCTAssertEqual(h.text, "see the abc")
        XCTAssertEqual(h.memory.selectedText, "abc")
        XCTAssertEqual(h.memory.deleteCallCount, deletes)

        // The next Backspace is the user's own: it removes the selection and nothing else.
        XCTAssertEqual(h.backspace().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "see the ")
        XCTAssertEqual(h.memory.deleteCallCount, deletes + 1)
    }

    /// The fallback is held to the same rule: a host that never reports again would have
    /// turned the waiting Backspace into one plain delete, which deletes the selection.
    func testASelectionMadeWhileBackspaceWaitsCancelsTheFallbackDeleteToo() {
        let (host, h) = waitingBackspaceBeforeABC()
        let deletes = h.memory.deleteCallCount
        host.real.selectForward(graphemes: 3)
        for _ in 0..<6 {
            h.advance(0.4)
            let callback = h.hostCallback()
            XCTAssertEqual(callback.events, [])
            XCTAssertFalse(callback.needsReconcileRetry)
        }
        XCTAssertEqual(h.text, "see the abc")
        XCTAssertEqual(h.memory.selectedText, "abc")
        XCTAssertEqual(h.memory.deleteCallCount, deletes)
    }

    /// A key pressed over the selection settles the waiting Backspace first. It replaces the
    /// selection and nothing else.
    func testAKeyPressedOverASelectionDropsTheWaitingBackspace() {
        let (host, h) = waitingBackspaceBeforeABC()
        let deletes = h.memory.deleteCallCount
        host.real.selectForward(graphemes: 3)
        host.reporting = .live
        h.key("x")
        XCTAssertEqual(h.text, "see the x")
        XCTAssertEqual(h.memory.deleteCallCount, deletes)

        let (other, k) = waitingBackspaceBeforeABC()
        let before = k.memory.deleteCallCount
        other.real.selectForward(graphemes: 3)
        other.reporting = .live
        k.space()
        XCTAssertEqual(k.text, "see the  ")
        XCTAssertEqual(k.memory.deleteCallCount, before)
    }

    /// The cursor is put somewhere else while Backspace waits, and the surface only passes
    /// on the host's callback. The host then shows text the journal cannot place before the
    /// cursor, and neither the undo nor a plain delete lands there.
    func testACursorMovedWhileBackspaceWaitsCancelsItWithNothingDeleted() {
        let (host, h) = waitingBackspaceBeforeABC()
        let deletes = h.memory.deleteCallCount
        host.real.moveCursor(toGraphemeOffset: 3)
        host.reporting = .live
        // The shadow itself still takes its retries to give up on the old position.
        var outcomes: [YapShadowReconcileOutcome?] = []
        for _ in 0..<5 {
            let callback = h.hostCallback()
            XCTAssertEqual(callback.events, [])
            outcomes.append(callback.reconcile)
        }
        XCTAssertEqual(outcomes, [.lagging(retry: 1), .lagging(retry: 2), .rebuiltFromHost, .inSync, .inSync])
        XCTAssertFalse(h.hostCallback().needsReconcileRetry)
        XCTAssertEqual(h.text, "see the abc")
        XCTAssertEqual(h.memory.deleteCallCount, deletes)
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "see")

        // The same when the next thing to arrive is a key rather than a callback.
        let (other, k) = waitingBackspaceBeforeABC()
        let before = k.memory.deleteCallCount
        other.real.moveCursor(toGraphemeOffset: 3)
        other.reporting = .live
        k.key("x")
        XCTAssertEqual(k.text, "seex the abc")
        XCTAssertEqual(k.memory.deleteCallCount, before)
    }

    func testACursorMoveTheSurfaceReportsCancelsTheWaitingBackspace() {
        let (host, h) = waitingBackspaceBeforeABC()
        let deletes = h.memory.deleteCallCount
        host.real.moveCursor(toGraphemeOffset: 11)
        host.reporting = .live
        XCTAssertEqual(h.coordinator.handleCursorMoved(now: h.now + 0.1).events, [.cursorMoved])
        for _ in 0..<4 {
            let callback = h.hostCallback()
            XCTAssertEqual(callback.events, [])
            XCTAssertFalse(callback.needsReconcileRetry)
        }
        XCTAssertEqual(h.text, "see the abc")
        XCTAssertEqual(h.memory.deleteCallCount, deletes)
    }

    /// With the cursor where it was and no selection, the waiting undo still runs.
    func testAWaitingBackspaceStillUndoesOnceTheHostReportsAgain() {
        let (host, h) = waitingBackspaceBeforeABC()
        host.reporting = .live
        XCTAssertEqual(h.hostCallback().events, [.undidReplacement])
        XCTAssertEqual(h.text, "see tehabc")
    }

    /// The same host showing no context at all, which used to be trusted outright: the
    /// correction deleted three characters and the undo four more.
    func testAHostThatShowsNothingAndDropsInsertsLosesOnlyWhatBackspaceAsksFor() {
        let host = DroppingHostBridge(text: "abc ")
        host.reportsNoContext = true
        let h = TypingHarness(droppingHost: host)
        h.keyInterval = 0.05
        host.dropsEveryInsert = true
        let typed = h.type("teh ")
        XCTAssertFalse(typed.contains(.autocorrected))
        XCTAssertEqual(h.text, "abc ")
        XCTAssertEqual(h.memory.deleteCallCount, 0)

        let down = h.backspace()
        XCTAssertEqual(down.events, [.deleted(graphemes: 1)], "an ordinary Backspace, not an undo")
        XCTAssertEqual(h.memory.deleteCallCount, 1)
        XCTAssertEqual(h.text, "abc")
    }

    // MARK: - Nil context (Safari)

    func testAHostThatReportsNoContextIsTypedExactlyAndNeverEditedOnAGuess() {
        let host = StaleHostBridge()
        host.reporting = .nilContext
        let h = TypingHarness(staleHost: host)
        XCTAssertEqual(h.coordinator.shiftState, .autoOnce, "nil with no text is an empty field")
        h.type("hello teh world. ok  go")
        // Capitals come from the shadow buffer. Nothing that deletes text runs: the host
        // never shows the word, the space or the hyphen it would delete.
        XCTAssertEqual(h.text, "Hello teh world. Ok  go")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
    }

    func testBackspaceAgainstANilContextNeverRunsAnUndoItCannotSee() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("see teh ")
        XCTAssertEqual(h.text, "See the ")
        // The host stops reporting its text right after the correction.
        host.reporting = .nilContext
        let deletes = h.memory.deleteCallCount
        XCTAssertEqual(h.backspace().events, [.deferredBackspace])
        XCTAssertEqual(h.hostCallback().events, [])
        XCTAssertEqual(h.hostCallback().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "See the")
        XCTAssertEqual(h.memory.deleteCallCount, deletes + 1)

        // Once it reports again, an undo it can show works as ever.
        host.reporting = .live
        h.type(" teh ")
        XCTAssertEqual(h.text, "See the the ")
        XCTAssertTrue(h.backspace().contains(.undidReplacement))
        XCTAssertEqual(h.text, "See the teh")
    }

    func testANilContextInADocumentWithTextIsNotAFieldStart() {
        let host = StaleHostBridge(text: "Earlier text")
        host.reporting = .nilContext
        let h = TypingHarness(staleHost: host)
        XCTAssertEqual(h.coordinator.shiftState, .off)
        XCTAssertEqual(h.coordinator.effectiveContext.source, .unknown)
        h.type(" and more")
        XCTAssertEqual(h.text, "Earlier text and more")
    }

    func testAHostThatGoesNilMidSentenceKeepsItsPlace() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("hello there.")
        host.reporting = .nilContext
        h.type(" ok teh ")
        XCTAssertEqual(h.text, "Hello there. Ok teh ", "its place and its capital are kept; the unseen word is not corrected")
        host.reporting = .live
        h.type("teh ")
        XCTAssertEqual(h.text, "Hello there. Ok teh the ")
    }

    // MARK: - Truncated context (web views)

    func testAHostThatReportsAShortWindowStillGetsExactTyping() {
        let host = StaleHostBridge()
        host.reporting = .window(3)
        let h = TypingHarness(staleHost: host)
        h.type("hello world. see teh cat  ok")
        XCTAssertEqual(h.text, "Hello world. See the cat. Ok")
    }

    func testUndoWorksAgainstAWindowThatShowsTheWholeTail() {
        let host = StaleHostBridge()
        host.reporting = .window(4)
        let h = TypingHarness(staleHost: host)
        h.type("see teh ")
        XCTAssertEqual(h.text, "See the ")
        XCTAssertTrue(h.backspace().contains(.undidReplacement))
        XCTAssertEqual(h.text, "See teh")
    }

    func testAWindowTooShortToShowTheWordLeavesItAsTyped() {
        let host = StaleHostBridge()
        host.reporting = .window(2)
        let h = TypingHarness(staleHost: host)
        let result = h.type("see teh ")
        XCTAssertFalse(result.contains(.autocorrected))
        XCTAssertEqual(h.text, "See teh ")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
        // Edits whose whole tail fits in the window still run.
        h.type("ok  ")
        XCTAssertEqual(h.text, "See teh ok. ")
    }

    func testAnEmptyContextAfterALineBreakDoesNotLoseTheSession() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("hello\n")
        host.reporting = .fixed("")
        XCTAssertEqual(h.hostCallback().reconcile, .unobservable)
        XCTAssertEqual(h.coordinator.shiftState, .autoOnce)
        host.reporting = .live
        h.type("teh ")
        XCTAssertEqual(h.text, "Hello\nThe ")
    }

    /// Review finding (spec 3.5 #5): `""` with `hasText == true` is a window too short to
    /// show anything, as Safari, web views and Notes report at a sentence or line break. It
    /// used to be read as a rewrite: the shadow was thrown away and the capital was lost.
    func testAnEmptyContextWhileTheDocumentHasTextKeepsTheShadowAndTheCapital() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("hello there. ")
        XCTAssertEqual(h.coordinator.shiftState, .autoOnce)
        let token = h.coordinator.shadowEngine.shadow.cursorToken

        host.reporting = .fixed("")
        XCTAssertTrue(host.hasText)
        for _ in 0..<5 {
            h.advance(0.4)
            let callback = h.hostCallback()
            XCTAssertEqual(callback.reconcile, .unobservable)
            XCTAssertFalse(callback.needsReconcileRetry)
            XCTAssertEqual(callback.shiftState, .autoOnce, "the sentence start is still known")
        }
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "Hello there. ")
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.cursorToken, token, "nothing was invalidated")
        XCTAssertEqual(h.coordinator.effectiveContext.text, "Hello there. ")
        XCTAssertFalse(h.coordinator.effectiveContext.isFieldStart)

        h.type("ok then")
        XCTAssertEqual(h.text, "Hello there. Ok then", "not \"ok then\"")
        XCTAssertEqual(h.coordinator.shiftState, .off, "and not a field start in the middle of the sentence")
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "Hello there. Ok then")
    }

    func testAnEmptyContextWhileTheDocumentHasTextStillAllowsNoDestructiveEdit() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("hello. ")
        host.reporting = .fixed("")
        let result = h.type("teh  ")
        XCTAssertFalse(result.contains(.doubleSpacePeriod))
        XCTAssertEqual(h.text, "Hello. Teh  ", "kept as typed until the host shows it")
        XCTAssertEqual(h.memory.deleteCallCount, 0)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "Hello. Teh  ")

        // The field really being emptied (`hasText == false`) is still a reset, once the
        // edits the host never showed have had their retries.
        host.real.setText("")
        var outcome: YapShadowReconcileOutcome?
        var callbacks = 0
        while outcome != .rebuiltFromHost, callbacks < 5 {
            h.advance(0.4)
            let callback = h.hostCallback()
            outcome = callback.reconcile
            callbacks += 1
            if outcome == .rebuiltFromHost {
                XCTAssertEqual(callback.shiftState, .autoOnce)
            }
        }
        XCTAssertEqual(outcome, .rebuiltFromHost)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "")
        XCTAssertTrue(h.coordinator.effectiveContext.isFieldStart)
    }

    // MARK: - Contradictory host

    func testAContradictoryHostBlocksCorrectionAndThenRebuildsTheShadow() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("see teh")
        host.reporting = .fixed("something else entirely")
        let space = h.space()
        XCTAssertFalse(space.contains(.autocorrected))
        XCTAssertEqual(h.text, "See teh ", "no destructive edit against a host that disagrees")

        XCTAssertEqual(h.hostCallback().reconcile, .lagging(retry: 2))
        let rebuilt = h.hostCallback()
        XCTAssertEqual(rebuilt.reconcile, .rebuiltFromHost)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "something else entirely")
        XCTAssertTrue(h.coordinator.shadowEngine.shadow.pendingOperations.isEmpty)
    }

    func testAHostRewriteInvalidatesTheUndo() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("see teh ")
        XCTAssertNotNil(h.coordinator.shadowEngine.lastAutoReplacement)
        h.hostCallback()
        // The app replaces its own text, as a formatter or a paste does.
        host.real.setText("Completely different ")
        XCTAssertEqual(h.hostCallback().reconcile, .rebuiltFromHost)
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
        XCTAssertEqual(h.backspace().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "Completely different")
    }

    func testAClearedFieldStartsAFreshSentence() {
        let host = StaleHostBridge()
        let h = TypingHarness(staleHost: host)
        h.type("see teh ")
        h.hostCallback()
        // The message is sent and the app empties its field.
        host.real.setText("")
        let callback = h.hostCallback()
        XCTAssertEqual(callback.reconcile, .fieldReset)
        XCTAssertEqual(callback.shiftState, .autoOnce)
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
        h.type("next")
        XCTAssertEqual(h.text, "Next")
    }

    // MARK: - Lifecycle

    func testADocumentChangeWipesTheSession() {
        let h = TypingHarness()
        h.type("see teh ")
        h.backspace()
        h.type(" teh ")
        XCTAssertTrue(h.coordinator.corrector.isSuppressed("teh"))
        XCTAssertNotEqual(h.coordinator.shadowEngine.shadow.tail, "")

        h.memory.documentIdentifier = "another-document"
        h.memory.setText("")
        let changed = h.coordinator.handleDocumentChanged(traits: YapTextFieldTraits(), now: 400)
        XCTAssertEqual(changed.events, [.wiped])
        XCTAssertEqual(changed.shiftState, .autoOnce)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.documentID, "another-document")
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "")
        XCTAssertFalse(h.coordinator.corrector.isSuppressed("teh"))
        h.advance(300)
        h.type("teh ")
        XCTAssertEqual(h.text, "The ")
    }

    func testADocumentChangeTheSurfaceDidNotReportIsNoticedOnTheNextKey() {
        let h = TypingHarness()
        h.type("see teh ")
        h.memory.documentIdentifier = "another-document"
        let result = h.backspace()
        XCTAssertEqual(result.events, [.deleted(graphemes: 1)], "the undo belonged to the other document")
        XCTAssertEqual(h.text, "See the")
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.documentID, "another-document")
    }

    func testAHostCallbackNoticesADocumentChange() {
        let h = TypingHarness()
        h.type("see teh ")
        h.memory.documentIdentifier = "another-document"
        let callback = h.hostCallback()
        XCTAssertEqual(callback.events, [.wiped])
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
    }

    func testDisappearingClearsEverythingSensitive() {
        let h = TypingHarness()
        h.type("see teh ")
        h.backspace()
        h.type(" hel")
        h.suggestion(slot: 1)
        h.coordinator.handleShiftHoldBegan(now: 300)
        h.coordinator.handleBackspaceDown(now: 300)
        h.coordinator.handleTrackpadBegan(now: 300)

        let gone = h.coordinator.handleDisappear()
        XCTAssertEqual(gone.events, [.wiped])
        let engine = h.coordinator.shadowEngine
        XCTAssertEqual(engine.shadow.tail, "")
        XCTAssertNil(engine.shadow.documentID)
        XCTAssertTrue(engine.shadow.pendingOperations.isEmpty)
        XCTAssertNil(engine.lastAutoReplacement)
        XCTAssertFalse(engine.autoSpace.active)
        XCTAssertNil(engine.autoPeriodUndo)
        XCTAssertNil(engine.smartDashUndo)
        XCTAssertTrue(h.coordinator.corrector.sessionSuppressed.isEmpty)
        XCTAssertNil(h.coordinator.punctuation.firstManualSpace)
        XCTAssertFalse(h.coordinator.backspace.isActive)
        XCTAssertEqual(h.coordinator.trackpad.phase, .idle)
        XCTAssertEqual(h.coordinator.shiftState, .off)
        XCTAssertFalse(h.coordinator.shift.isHeld)
        XCTAssertTrue(h.coordinator.quickType.isEmpty)
        XCTAssertEqual(h.coordinator.handleBackspaceRepeat(now: 301).events, [.ignored])
    }

    func testTheSessionResumesCleanlyAfterDisappearing() {
        let h = TypingHarness()
        h.type("see teh ")
        h.coordinator.handleDisappear()
        h.advance(60)
        // No stale undo survives: Backspace is one plain delete.
        XCTAssertEqual(h.backspace().events, [.deleted(graphemes: 1)])
        XCTAssertEqual(h.text, "See the")
        h.type(" teh ")
        XCTAssertEqual(h.text, "See the the ")
    }

    func testAFieldThatTurnsSecureIsWipedAndStopsBeingShadowed() {
        let h = TypingHarness()
        h.type("see teh ")
        let secured = h.coordinator.handleTraitsChanged(YapTextFieldTraits(isSecureTextEntry: true), now: 400)
        XCTAssertEqual(secured.events, [.wiped])
        XCTAssertFalse(h.coordinator.shadowEngine.isEnabled)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "")
        XCTAssertNil(h.coordinator.shadowEngine.lastAutoReplacement)
        XCTAssertEqual(secured.quickType, .suppressed)
        h.type("teh ")
        XCTAssertEqual(h.text, "See the teh ")
    }

    func testATraitChangeThatKeepsTheFieldOpenKeepsTheSession() {
        let h = TypingHarness()
        h.type("see teh ")
        let same = h.coordinator.handleTraitsChanged(YapTextFieldTraits(), now: 400)
        XCTAssertEqual(same.events, [])
        let relaxed = h.coordinator.handleTraitsChanged(YapTextFieldTraits(autocorrectionEnabled: false), now: 400)
        XCTAssertEqual(relaxed.events, [])
        XCTAssertNotNil(h.coordinator.shadowEngine.lastAutoReplacement)
        XCTAssertFalse(h.coordinator.policy.allowsAutocorrection)
    }

    func testAnIdleReconcileConfirmsThePendingEdits() {
        let h = TypingHarness()
        h.type("hello")
        XCTAssertFalse(h.coordinator.shadowEngine.shadow.pendingOperations.isEmpty)
        h.advance(YapTextShadowEngine.idleReconcileInterval)
        let idle = h.coordinator.handleIdle(now: h.now)
        XCTAssertEqual(idle.reconcile, .inSync)
        XCTAssertTrue(h.coordinator.shadowEngine.shadow.pendingOperations.isEmpty)
        XCTAssertEqual(h.coordinator.shadowEngine.shadow.tail, "Hello")
    }

    func testALongSessionKeepsTheShadowBounded() {
        let h = TypingHarness()
        h.coordinator.quickTypeMode = .deferred
        for _ in 0..<40 {
            h.type("the cat was here and went home. ")
        }
        XCTAssertLessThanOrEqual(h.coordinator.shadowEngine.shadow.tail.count, YapTextShadow.maxTailGraphemes)
        XCTAssertLessThanOrEqual(
            h.coordinator.shadowEngine.shadow.pendingOperations.count, YapTextShadow.maxPendingOperations
        )
        XCTAssertTrue(h.text.hasSuffix("The cat was here and went home. "))
        XCTAssertEqual(h.text.count, 40 * 32)
    }

    // MARK: - Selection replacement suggestions

    func testSelectingAWordShowsReplacementSuggestionsAndReplacesInPlaceWithoutTrailingSpace() throws {
        let h = TypingHarness(text: "see teh dog")
        h.bridge.moveCursor(toGraphemeOffset: 4)
        h.bridge.selectForward(graphemes: 3)
        let selected = h.hostCallback()
        XCTAssertEqual(h.coordinator.selectedText, "teh")
        XCTAssertEqual(selected.quickType?.isSelectionSuggestions, true)
        let primary = try XCTUnwrap(selected.quickType?.primary)
        XCTAssertEqual(primary.kind, .selectionReplacement)
        XCTAssertEqual(primary.text, "the")

        let replaced = h.coordinator.handleSuggestionTap(primary, now: h.now + 0.2)
        XCTAssertEqual(h.text, "see the dog", "replaces selected word in place without adding an extra space")
        XCTAssertNil(h.coordinator.selectedText)
        XCTAssertTrue(replaced.events.contains(.suggestionAccepted))
    }

    func testRestrictedFieldNeverExposesSelectedTextOrSelectionSuggestions() {
        let h = TypingHarness(text: "see teh", traits: YapTextFieldTraits(isSecureTextEntry: true))
        h.bridge.moveCursor(toGraphemeOffset: 4)
        h.bridge.selectForward(graphemes: 3)
        let result = h.hostCallback()
        XCTAssertNil(h.coordinator.selectedText)
        XCTAssertEqual(result.quickType, .suppressed)
    }
}
