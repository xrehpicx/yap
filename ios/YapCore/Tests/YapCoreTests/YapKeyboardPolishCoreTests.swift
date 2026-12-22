import CoreGraphics
import Foundation
import XCTest
@testable import YapCore

/// Seams, capitals, the steady suggestion bar, the held Delete, the Send guard, the ghosts and
/// the haptics: `Keyboard/PolishCore`.
final class YapKeyboardPolishCoreTests: XCTestCase {
    /// Times no clock that counts from startup can show.
    private let impossibleTimes: [TimeInterval] = [-1, -0.001, .nan, .infinity, -.infinity]

    // MARK: - Seams

    private func seam(
        _ before: String?, _ inserted: String, _ after: String? = nil,
        _ kind: YapSeamInsertKind = .dictation, names: Set<String> = []
    ) -> String {
        YapSeamRepairEngine.repair(
            before: before, after: after, inserted: inserted, kind: kind, properNouns: names
        ).text
    }

    func testALeadingSpaceFollowsLettersNumbersAndClosingPunctuation() {
        for before in ["hello", "room 5", "well,", "done.", "why?", "wow!", "note:", "(aside)", "“quote”", "50%", "ok 👍"] {
            XCTAssertTrue(seam(before, "there").hasPrefix(" "), before)
        }
    }

    func testNoLeadingSpaceAfterAnOpenerWhitespaceOrTheStart() {
        for before in ["see (", "see [", "say \"", "say '", "say “", "hi @", "and/", "a #", "hello ", "hello\n", "hello\t", ""] {
            XCTAssertFalse(seam(before, "there").hasPrefix(" "), before.debugDescription)
        }
    }

    func testEveryKindGetsTheLeadingSpaceAndOnlyAPasteGetsNoTrailingOne() {
        for kind in YapSeamInsertKind.allCases {
            XCTAssertEqual(seam("hello", "there", nil, kind), kind == .paste ? " there" : " there ", kind.rawValue)
        }
    }

    func testPunctuationAndContractionEndingsStayFlush() {
        XCTAssertEqual(seam("hello", ", there"), ", there ")
        XCTAssertEqual(seam("Sam", "'s", nil, .suggestion), "'s ")
        XCTAssertEqual(seam("said", "'hello'"), " 'hello' ")
        XCTAssertEqual(seam("at 10:", "30", nil, .paste), "30")
        XCTAssertEqual(seam("3.", "5", nil, .paste), "5")
    }

    func testScriptsWithoutSpacesGetNone() {
        XCTAssertEqual(seam("你好", "世界"), "世界")
        XCTAssertEqual(seam("नमस्ते", "दुनिया"), " दुनिया ")
    }

    func testTheFirstWordIsLoweredInTheMiddleOfASentence() {
        XCTAssertEqual(seam("I think", "We should go."), " we should go. ")
        XCTAssertEqual(seam("well, ", "A dog"), "a dog ")
        XCTAssertEqual(seam("see (", "The note"), "the note ")
        XCTAssertEqual(seam("so 😂", "That happened"), " that happened ")
        XCTAssertEqual(seam("he said \"", "Never"), "never ")
    }

    func testTheFirstWordKeepsItsCapitalWhereASentenceStarts() {
        for before in ["", "Done. ", "Done.", "Really?", "Hi\n", "Hi\n- ", "1. ", "Hi\n2) ", "Great! 👍 ", "He left. (", "“"] {
            XCTAssertTrue(seam(before, "The note").contains("The note"), before.debugDescription)
        }
        XCTAssertEqual(seam("call Dr.", "Rao"), " Rao ")
        XCTAssertEqual(seam("at 5 p.m.", "Then home"), " then home ")
        XCTAssertEqual(seam("hi @", "Sam"), "Sam ")
    }

    func testWordsThatOwnTheirCapitalKeepIt() {
        for word in ["I", "I'm", "I’m", "I'll", "I've", "I'd", "API", "iOS", "USA", "McDonalds", "PhD", "X-ray",
                     "Monday", "India", "Google's", "New York", "Notes.txt", "COVID-19"] {
            XCTAssertEqual(seam("so ", word, nil, .glide), word + " ")
        }
        XCTAssertEqual(seam("ask ", "Will", nil, .glide), "will ")
        XCTAssertEqual(seam("ask ", "Will", nil, .glide, names: ["Will"]), "Will ")
        XCTAssertEqual(seam("ask ", "Will Smith", names: ["Will Smith"]), "Will Smith ")
        XCTAssertEqual(seam("ask ", "New ideas"), "new ideas ")
    }

    func testAnUnknownLeadingContextChangesNothingThere() {
        XCTAssertEqual(seam(nil, "The note"), "The note ")
    }

    func testTheFullStopGoesWhenTextFollows() {
        XCTAssertEqual(seam("we ", "went home.", "and slept"), "went home ")
        XCTAssertEqual(seam("we ", "went home.", " and slept"), "went home")
        XCTAssertEqual(seam("we ", "went home.", " Then we slept"), "went home.")
        XCTAssertEqual(seam("we ", "went home.", ""), "went home. ")
        XCTAssertEqual(seam("we ", "went home.", "\nand"), "went home. ")
        XCTAssertEqual(seam("we ", "waited...", "and"), "waited... ")
        XCTAssertEqual(seam("we ", "left at 5 p.m.", "and"), "left at 5 p.m. ")
        XCTAssertEqual(seam("we ", "took bags etc.", "and"), "took bags etc. ")
        XCTAssertEqual(seam("we ", "went home?", "and"), "went home? ")
    }

    func testThereIsNoSecondTrailingSpace() {
        XCTAssertEqual(seam("we ", "went", " home"), "went")
        XCTAssertEqual(seam("we ", "went", ", then"), "went")
        XCTAssertEqual(seam("we ", " went  ", nil), "went ")
    }

    func testAPasteKeepsItsOwnSpacesAndWhitespaceIsLeftAlone() {
        XCTAssertEqual(seam("a ", "  b  ", nil, .paste), "  b  ")
        XCTAssertEqual(seam("a", "\nb", nil, .paste), "\nb")
        for text in ["", " ", "\n"] { XCTAssertEqual(seam("a", text), text) }
    }

    func testAPastedPasswordIsNotRespelled() {
        XCTAssertEqual(seam("the password is", "Hunter", nil, .paste), " Hunter")
        XCTAssertEqual(seam("the password is ", "Hunter.", "and", .paste), "Hunter. ")
        XCTAssertEqual(seam("we ", "Went home.", "and", .paste), "went home ")
    }

    func testARepairSaysWhatItDid() {
        let repair = YapSeamRepairEngine.repair(before: "so", after: nil, inserted: "We went.", kind: .dictation)
        XCTAssertEqual(repair, YapSeamRepair(
            text: " we went. ", addedLeadingSpace: true, addedTrailingSpace: true, lowercasedFirstWord: true,
            provisionalTail: YapProvisionalTail(hasSpace: true, hasPeriod: true)
        ))
        XCTAssertFalse("\(repair)".contains("went"), "typed text must not be printed")
    }

    // MARK: - The provisional tail

    /// The text after `mark` is typed behind an insert.
    private func typing(
        _ marks: String, after inserted: String, _ kind: YapSeamInsertKind = .dictation, before: String = ""
    ) -> String {
        let repair = YapSeamRepairEngine.repair(before: before, after: nil, inserted: inserted, kind: kind)
        var tracker = YapProvisionalTailTracker()
        tracker.landed(repair)
        var text = before + repair.text
        for mark in marks {
            if let edit = tracker.punctuationTyped(mark, before: text) {
                text = String(text.dropLast(edit.deleteCount)) + edit.insert
            } else {
                text.append(mark)
            }
        }
        return text
    }

    func testPunctuationTakesThePlaceOfTheProvisionalSpace() {
        for kind in [YapSeamInsertKind.glide, .suggestion, .dictation] {
            for mark in YapProvisionalTailTracker.marks {
                XCTAssertEqual(typing(String(mark), after: "home", kind), "home\(mark) ")
            }
        }
    }

    func testAMarkReplacesTheRecognizersFullStop() {
        XCTAssertEqual(typing("?", after: "Are you home."), "Are you home? ")
        XCTAssertEqual(typing("!", after: "Go home."), "Go home! ")
        XCTAssertEqual(typing(",", after: "Go home."), "Go home, ")
        XCTAssertEqual(typing(".", after: "Go home."), "Go home. ", "the full stop is there already")
        XCTAssertEqual(typing("?!", after: "Go home."), "Go home?! ")
        XCTAssertEqual(typing("...", after: "Go home."), "Go home... ")
    }

    func testAFullStopTheUserChoseIsNotReplaced() {
        XCTAssertEqual(typing("?", after: "etc.", .suggestion), "etc.? ")
        XCTAssertEqual(typing("?", after: "Go home.", .paste), "Go home.?")
        XCTAssertEqual(typing("?", after: "at 5 p.m."), "at 5 p.m.? ")
    }

    func testTheTailIsForgottenOnceAnythingElseHappens() {
        let repair = YapSeamRepairEngine.repair(before: "", after: nil, inserted: "Go home.", kind: .dictation)
        var tracker = YapProvisionalTailTracker()
        tracker.landed(repair)
        tracker.invalidate()
        XCTAssertNil(tracker.punctuationTyped("?", before: "Go home. "))

        tracker.landed(repair)
        XCTAssertNil(tracker.punctuationTyped("?", before: "Something else"), "the app changed the text")
        XCTAssertNil(tracker.tail)

        tracker.landed(repair)
        XCTAssertNil(tracker.punctuationTyped("-", before: "Go home. "))
        XCTAssertNil(tracker.tail)

        tracker.landed(repair)
        XCTAssertEqual(tracker.punctuationTyped("?", before: nil), YapProvisionalEdit(deleteCount: 2, insert: "? "))
    }

    func testAFullStopWithNoSpaceAfterItIsReplacedToo() {
        let repair = YapSeamRepairEngine.repair(before: "", after: " Then", inserted: "Go home.", kind: .dictation)
        XCTAssertEqual(repair.provisionalTail, YapProvisionalTail(hasSpace: false, hasPeriod: true))
        var tracker = YapProvisionalTailTracker()
        tracker.landed(repair)
        XCTAssertEqual(
            tracker.punctuationTyped("?", before: "Go home."), YapProvisionalEdit(deleteCount: 1, insert: "?")
        )
        XCTAssertNil(tracker.tail)
    }

    // MARK: - Capitals

    func testTwoLeadingCapitalsBecomeOne() {
        for (typed, fixed) in ["THe": "The", "HEllo": "Hello", "WHat": "What", "HIs": "His", "DOn't": "Don't", "ÉTait": "Était"] {
            let fix = YapCapsRecoveryEngine.fix(for: typed)
            XCTAssertEqual(fix?.replacement, fixed)
            XCTAssertEqual(fix?.kind, .doubleCapital)
            XCTAssertEqual(fix?.confidence, .apply)
            XCTAssertEqual(fix?.releasesCapsLock, false)
        }
    }

    func testDeliberateCapitalsAreLeftAlone() {
        for word in ["iOS", "PhD", "McDonalds", "HTML", "The", "the", "I", "IT", "OK", "TVs", "PCs", "URLs", "iPhone",
                     "eSIM", "GHz", "pH", "MacBook", "WiFi", "YouTube", "OAuth", "BTech", "VMware", "A1c", "", "THe1", "नमस्ते"] {
            XCTAssertNil(YapCapsRecoveryEngine.fix(for: word), word)
            XCTAssertNil(YapCapsRecoveryEngine.fix(for: word, isCapsLockOn: true), word)
        }
        XCTAssertNil(YapCapsRecoveryEngine.fix(for: "THe", protectedWords: ["THe"]))
    }

    func testAnInvertedWordIsTurnedRoundAndCapsLockLetGo() {
        for (typed, fixed) in ["tHE": "The", "hELLO": "Hello", "dON'T": "Don't"] {
            let certain = YapCapsRecoveryEngine.fix(for: typed, isCapsLockOn: true)
            XCTAssertEqual(certain, YapCapsFix(
                replacement: fixed, kind: .invertedCapsLock, confidence: .apply, releasesCapsLock: true
            ))
            XCTAssertEqual(YapCapsRecoveryEngine.fix(for: typed)?.confidence, .offer)
        }
        XCTAssertEqual(YapCapsRecoveryEngine.fix(for: "iT", isCapsLockOn: true)?.replacement, "It")
        XCTAssertNil(YapCapsRecoveryEngine.fix(for: "iT"))
    }

    func testARefusedCapitalStaysRefusedAtThatPlaceOnly() {
        var engine = YapCapsRecoveryEngine()
        engine.letterTyped("H", contextBefore: "Done. ", wasAutoCapitalized: true)
        engine.characterDeleted(contextAfterDelete: "Done. ")
        XCTAssertFalse(engine.suppressesAutoCap(contextBefore: "Done. "), "nothing is refused until a small letter")
        engine.letterTyped("h", contextBefore: "Done. ", wasAutoCapitalized: false)
        XCTAssertTrue(engine.suppressesAutoCap(contextBefore: "Done. "))
        XCTAssertFalse(engine.suppressesAutoCap(contextBefore: "Done. hello. "))
        XCTAssertFalse(engine.suppressesAutoCap(contextBefore: ""))

        engine.interrupted()
        XCTAssertTrue(engine.suppressesAutoCap(contextBefore: "Done. "))
        engine.letterTyped("H", contextBefore: "Done. ", wasAutoCapitalized: false)
        XCTAssertFalse(engine.suppressesAutoCap(contextBefore: "Done. "), "the user typed a capital after all")
    }

    func testOnlyDeleteAndRetypeInARowRefusesACapital() {
        // A capital by hand, a cursor move in between, and more than the letter deleted.
        var byHand = YapCapsRecoveryEngine()
        byHand.letterTyped("H", contextBefore: "", wasAutoCapitalized: false)
        byHand.characterDeleted(contextAfterDelete: "")
        byHand.letterTyped("h", contextBefore: "", wasAutoCapitalized: false)
        XCTAssertFalse(byHand.suppressesAutoCap(contextBefore: ""))

        var moved = YapCapsRecoveryEngine()
        moved.letterTyped("H", contextBefore: "", wasAutoCapitalized: true)
        moved.characterDeleted(contextAfterDelete: "")
        moved.interrupted()
        moved.letterTyped("h", contextBefore: "", wasAutoCapitalized: false)
        XCTAssertFalse(moved.suppressesAutoCap(contextBefore: ""))

        var further = YapCapsRecoveryEngine()
        further.letterTyped("H", contextBefore: "Hi. ", wasAutoCapitalized: true)
        further.characterDeleted(contextAfterDelete: "Hi. ")
        further.characterDeleted(contextAfterDelete: "Hi.")
        further.letterTyped("h", contextBefore: "Hi. ", wasAutoCapitalized: false)
        XCTAssertFalse(further.suppressesAutoCap(contextBefore: "Hi. "))
    }

    func testRefusedCapitalsAreBoundedAndForgottenOnReset() {
        var engine = YapCapsRecoveryEngine()
        let places = (0...YapCapsRecoveryEngine.overrideLimit).map { "Line \($0). " }
        for place in places {
            engine.letterTyped("H", contextBefore: place, wasAutoCapitalized: true)
            engine.characterDeleted(contextAfterDelete: place)
            engine.letterTyped("h", contextBefore: place, wasAutoCapitalized: false)
        }
        XCTAssertFalse(engine.suppressesAutoCap(contextBefore: places[0]))
        XCTAssertTrue(places.dropFirst().allSatisfy(engine.suppressesAutoCap(contextBefore:)))
        engine.reset()
        XCTAssertFalse(places.contains(where: engine.suppressesAutoCap(contextBefore:)))
    }

    // MARK: - The steady suggestion bar

    func testATapMeansWhatWasThereATenthOfASecondBefore() {
        var gate = YapSuggestionStabilityGate<String>()
        gate.record(["the", "then", "they"], wordRevision: 1, at: 10.00)
        gate.record(["then", "the", "them"], wordRevision: 2, at: 10.45)

        XCTAssertEqual(
            gate.resolveTap(slot: 0, touchDownTimestamp: 10.50),
            YapSuggestionTap(suggestion: "the", wordRevision: 1, wasHeldBack: true)
        )
        // Exactly a window later the new bar has been seen.
        XCTAssertEqual(
            gate.resolveTap(slot: 0, touchDownTimestamp: 10.55),
            YapSuggestionTap(suggestion: "then", wordRevision: 2, wasHeldBack: false)
        )
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 10.549)?.suggestion, "the")
    }

    func testABarThatChangesAfterTheThumbLandsDoesNotCount() {
        var gate = YapSuggestionStabilityGate<String>()
        gate.record(["a"], at: 1)
        gate.record(["b"], at: 2.01)
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 2)?.suggestion, "a")
        XCTAssertNil(gate.resolveTap(slot: 0, touchDownTimestamp: 0.5), "there was no bar yet")
    }

    func testAnEmptySlotTakesWhatFilledItBeforeTheThumbLanded() {
        var gate = YapSuggestionStabilityGate<String>()
        gate.record([nil, "b", nil], at: 1)
        gate.record(["a", "c", nil], at: 1.96)
        gate.record(["z", "c", "late"], at: 2.02)
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 2)?.suggestion, "a")
        XCTAssertEqual(gate.resolveTap(slot: 1, touchDownTimestamp: 2)?.suggestion, "b")
        XCTAssertNil(gate.resolveTap(slot: 2, touchDownTimestamp: 2))
        XCTAssertNil(gate.resolveTap(slot: 3, touchDownTimestamp: 2))
        XCTAssertNil(gate.resolveTap(slot: -1, touchDownTimestamp: 2))
    }

    func testTheLastEightStatesAreKeptAndRepeatsAreNotStates() {
        var gate = YapSuggestionStabilityGate<Int>()
        XCTAssertNil(gate.resolveTap(slot: 0, touchDownTimestamp: 1))
        for index in 0..<20 { gate.record([index], at: Double(index)) }
        XCTAssertEqual(gate.count, 8)
        for step in 0..<20 { gate.record([19], at: 20 + Double(step)) }
        XCTAssertEqual(gate.count, 8)
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 12.1)?.suggestion, 12)
        gate.record([99], at: .nan)
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 50)?.suggestion, 19)
        gate.reset()
        XCTAssertEqual(gate.count, 0)
    }

    func testABarStateNeedsATimeThatCanBe() {
        var gate = YapSuggestionStabilityGate<String>()
        for time in impossibleTimes { gate.record(["bad"], at: time) }
        XCTAssertEqual(gate.count, 0)
        gate.record(["a"], at: 1)
        for time in impossibleTimes {
            gate.record(["bad"], at: time)
            XCTAssertNil(gate.resolveTap(slot: 0, touchDownTimestamp: time), "\(time)")
        }
        XCTAssertEqual(gate.count, 1)
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 2)?.suggestion, "a")
    }

    func testABarStateBehindTheLastCountsAsTheSameMoment() {
        var gate = YapSuggestionStabilityGate<String>()
        gate.record(["a"], at: 1)
        gate.record(["b"], at: 5)
        gate.record(["c"], at: 3)
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 4)?.suggestion, "a", "not from the past")
        XCTAssertEqual(gate.resolveTap(slot: 0, touchDownTimestamp: 6)?.suggestion, "c", "and not lost")
    }

    func testAStateKeepsEightSlotsAtMost() {
        var gate = YapSuggestionStabilityGate<Int>()
        gate.record(Array(0..<10_000), at: 1)
        XCTAssertEqual(gate.resolveTap(slot: 7, touchDownTimestamp: 2)?.suggestion, 7)
        XCTAssertNil(gate.resolveTap(slot: 8, touchDownTimestamp: 2))
        XCTAssertNil(gate.resolveTap(slot: 9_999, touchDownTimestamp: 2))
        gate.record(Array(0..<9), at: 3)
        XCTAssertEqual(gate.count, 1, "the slots that are kept did not change")
    }

    func testWhatHoldsTypedTextDoesNotPrintIt() {
        var gate = YapSuggestionStabilityGate<String>()
        gate.record(["secret"], at: 1)
        var pacer = YapDeleteSeamPacer()
        pacer.dictationLanded("my secret", at: 1)
        pacer.pasteLanded("secret", before: "my ")
        pacer.dictationLanded("my secret", at: 2)
        let values: [Any] = [
            gate, gate.resolveTap(slot: 0, touchDownTimestamp: 2)!, pacer,
            pacer.deleteTapped(contextBefore: nil, at: 2)!,
            YapCapsFix(replacement: "secret", kind: .doubleCapital, confidence: .apply, releasesCapsLock: false)
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                XCTAssertFalse(text.contains("secret"), text)
            }
        }
    }

    // MARK: - A held Delete

    /// Runs a held Delete to the end, and returns the text at each pause with its seam.
    private func hold(
        _ start: String, pacer: YapDeleteSeamPacer = YapDeleteSeamPacer(), file: StaticString = #filePath, line: UInt = #line
    ) -> [String] {
        var pacer = pacer
        var text = start
        var now = 100.0
        var log: [String] = []
        pacer.beginHold(contextBefore: text)
        for _ in 0..<200 {
            let step = pacer.nextWordDelete(contextBefore: text, at: now)
            if let pause = step.pause {
                XCTAssertEqual(step.deleteCount, 0, file: file, line: line)
                XCTAssertEqual(pause, 0.25, accuracy: 1e-9, file: file, line: line)
                XCTAssertEqual(step.hapticEvent, .sentenceSeam, file: file, line: line)
                log.append("\(step.seam!.rawValue)|\(text)")
                now += pause
            } else if step.deleteCount == 0 {
                XCTAssertEqual(text, "", file: file, line: line)
                return log
            } else {
                text.removeLast(step.deleteCount)
                now += 0.185
            }
        }
        XCTFail("the hold never ended", file: file, line: line)
        return log
    }

    func testAHeldDeleteWaitsOnceAtEachSentenceEnd() {
        XCTAssertEqual(hold("One two. Three four? Five! Six seven"), [
            "sentenceEnd|One two. Three four? Five! ", "sentenceEnd|One two. Three four? ", "sentenceEnd|One two. "
        ])
    }

    func testAHeldDeleteWaitsOnceAtALineBreak() {
        XCTAssertEqual(hold("One\nTwo"), ["newline|One\n"])
        XCTAssertEqual(hold("One.\n\n\nTwo"), ["newline|One.\n\n\n"])
        XCTAssertEqual(hold("Really?\nTwo"), ["newline|Really?\n"], "the line break and the mark are one place")
    }

    func testDotsInsideWordsAndAbbreviationsAreNotSeams() {
        XCTAssertEqual(hold("see yap.app now"), [])
        XCTAssertEqual(hold("about 3.5 kg"), [])
        XCTAssertEqual(hold("ask Dr. Rao"), [])
    }

    func testTheSeamAHoldStartsAtIsNotWaitedAt() {
        XCTAssertEqual(hold("One. Two. "), ["sentenceEnd|One. "])
        XCTAssertEqual(hold("One.\n"), [])
        XCTAssertEqual(hold(""), [])
    }

    func testBothEdgesOfAPasteAreSeams() {
        var pacer = YapDeleteSeamPacer()
        pacer.pasteLanded("bar baz", before: "one foo")
        XCTAssertEqual(hold("one foobar bazqux", pacer: pacer), ["pasteBoundary|one foobar baz", "pasteBoundary|one foo"])
        pacer.reset()
        XCTAssertEqual(hold("one foobar bazqux", pacer: pacer), [])
    }

    func testAPauseIsFeltOnceAndLastsAQuarterOfASecond() {
        var pacer = YapDeleteSeamPacer()
        pacer.beginHold(contextBefore: "One. Two")
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One. Two", at: 1), YapDeletePacerStep(deleteCount: 3))
        XCTAssertEqual(
            pacer.nextWordDelete(contextBefore: "One. ", at: 1.2),
            YapDeletePacerStep(deleteCount: 0, pause: 0.25, seam: .sentenceEnd, hapticEvent: .sentenceSeam)
        )
        let early = pacer.nextWordDelete(contextBefore: "One. ", at: 1.3)
        XCTAssertEqual(early.deleteCount, 0)
        XCTAssertEqual(early.pause ?? 0, 0.15, accuracy: 1e-9)
        XCTAssertNil(early.hapticEvent)
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One. ", at: 1.45), YapDeletePacerStep(deleteCount: 2))

        // A new hold does not inherit the pause.
        _ = pacer.nextWordDelete(contextBefore: "One", at: 1.6)
        pacer.endHold()
        pacer.beginHold(contextBefore: "One. ")
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One. ", at: 1.61).deleteCount, 2)
    }

    func testAHeldDeleteTakesNothingAtATimeThatCannotBe() {
        var pacer = YapDeleteSeamPacer()
        pacer.beginHold(contextBefore: "One. Two")
        for time in impossibleTimes {
            XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One. Two", at: time), YapDeletePacerStep(deleteCount: 0))
        }
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One. Two", at: 10).deleteCount, 3)
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One. ", at: 10.2).pause ?? 0, 0.25, accuracy: 1e-9)

        // Neither nonsense nor a clock that went back ends the pause early, or is felt again.
        for time in impossibleTimes + [10.1, 3] {
            let step = pacer.nextWordDelete(contextBefore: "One. ", at: time)
            XCTAssertEqual(step.deleteCount, 0, "\(time)")
            XCTAssertEqual(step.pause ?? 0, 0.25, accuracy: 1e-9, "\(time)")
            XCTAssertEqual(step.seam, .sentenceEnd)
            XCTAssertNil(step.hapticEvent)
        }
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One. ", at: 10.45).deleteCount, 2)
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One", at: 10.3).deleteCount, 0)

        pacer.beginHold(contextBefore: "One")
        XCTAssertEqual(pacer.nextWordDelete(contextBefore: "One", at: 4).deleteCount, 3, "a new hold is not stuck")
    }

    // MARK: - The first Delete after dictation

    private func warm(_ dictated: String, before: String = "", after elapsed: TimeInterval = 1) -> YapWarmDictationDelete? {
        var pacer = YapDeleteSeamPacer()
        pacer.dictationLanded(dictated, at: 50)
        return pacer.deleteTapped(contextBefore: before + dictated, at: 50 + elapsed)
    }

    func testTheFirstDeleteTakesTheLastSpokenWordAndItsSpace() {
        XCTAssertEqual(warm("turn left here. "), YapWarmDictationDelete(deleteCount: 7, undoText: " here. "))
        XCTAssertEqual(warm(" hello ", before: "oh")?.undoText, " hello ")
        XCTAssertEqual(warm("hello", before: "oh ")?.undoText, "hello", "the space before is not dictation's")
        XCTAssertEqual(warm("it's 👨‍👩‍👧")?.deleteCount, 2)
        XCTAssertEqual(warm("one\ntwo")?.undoText, "two")
        XCTAssertNil(warm("你好世界"))
        XCTAssertNil(warm("  "))
        XCTAssertFalse("\(warm("secret word")!)".contains("word"))
    }

    func testTheWindowIsFourSeconds() {
        XCTAssertNotNil(warm("go home", after: 0))
        XCTAssertNotNil(warm("go home", after: 4))
        XCTAssertNil(warm("go home", after: 4.01))
        XCTAssertNil(warm("go home", after: -1))
    }

    func testOnlyTheFirstDeleteWithNothingInBetweenTakesAWord() {
        var pacer = YapDeleteSeamPacer()
        pacer.dictationLanded("go home", at: 1)
        XCTAssertNotNil(pacer.deleteTapped(contextBefore: "go home", at: 2))
        XCTAssertNil(pacer.deleteTapped(contextBefore: "go", at: 2.2))

        pacer.dictationLanded("go home", at: 3)
        pacer.edited()
        XCTAssertNil(pacer.deleteTapped(contextBefore: "go home", at: 3.5))

        pacer.dictationLanded("go home", at: 4)
        XCTAssertNil(pacer.deleteTapped(contextBefore: "go homes", at: 4.5), "the text is not what was dictated")

        pacer.dictationLanded("go home", at: 5)
        XCTAssertNotNil(pacer.deleteTapped(contextBefore: nil, at: 5.5))

        let long = String(repeating: "word ", count: 40)
        pacer.dictationLanded(long, at: 6)
        XCTAssertEqual(pacer.deleteTapped(contextBefore: String(long.suffix(60)), at: 6.5)?.undoText, " word ")
    }

    func testAWarmDeleteNeedsTimesThatCanBe() {
        for time in impossibleTimes {
            var pacer = YapDeleteSeamPacer()
            pacer.dictationLanded("go home", at: time)
            XCTAssertNil(pacer.deleteTapped(contextBefore: "go home", at: 1), "\(time)")
            XCTAssertNil(pacer.deleteTapped(contextBefore: "go home", at: time), "\(time)")

            pacer.dictationLanded("go home", at: 2)
            XCTAssertNil(pacer.deleteTapped(contextBefore: "go home", at: time), "\(time)")
            XCTAssertNil(pacer.deleteTapped(contextBefore: "go home", at: 3), "that was the first Delete")

            pacer.dictationLanded("go home", at: 4)
            pacer.dictationLanded("go away", at: time)
            XCTAssertNil(pacer.deleteTapped(contextBefore: nil, at: 5), "the older dictation is not at the cursor")
        }
        var pacer = YapDeleteSeamPacer()
        pacer.dictationLanded("go home", at: 10)
        pacer.dictationLanded("go away", at: 9)
        XCTAssertNil(pacer.deleteTapped(contextBefore: "go away", at: 11), "landed before what came before it")
        pacer.reset()
        pacer.dictationLanded("go home", at: 1)
        XCTAssertNotNil(pacer.deleteTapped(contextBefore: "go home", at: 1), "another field, another clock")
    }

    func testOnlyTheLastDictatedWordIsKept() {
        // One word that is too long, by characters or by bytes, is not kept either.
        let limit = YapDeleteSeamPacer.warmWordLimit
        XCTAssertEqual(warm(String(repeating: "a", count: limit))?.deleteCount, limit)
        XCTAssertEqual(warm("so " + String(repeating: "a", count: limit - 1))?.deleteCount, limit)
        XCTAssertNil(warm("so " + String(repeating: "a", count: limit)))
        XCTAssertNil(warm(String(repeating: "a", count: 100_000)))
        XCTAssertNil(warm("so a" + String(repeating: "\u{301}", count: 1_000)), "one character, two thousand bytes")

        // The size of the state does not follow the size of the transcript.
        let transcript = String(repeating: "private words ", count: 5_000) + "the end."
        XCTAssertEqual(warm(transcript)?.undoText, " end.")
        XCTAssertEqual(warm(transcript, before: "Hi. ")?.undoText, " end.")
        var pacer = YapDeleteSeamPacer()
        pacer.dictationLanded(transcript, at: 1)
        XCTAssertEqual(pacer.warmDictation?.lastWord, " end.", "the only text there is")
        XCTAssertEqual(pacer.warmDictation?.endLength, YapPolishTextPosition.length)
        XCTAssertNil(pacer.deleteTapped(contextBefore: "other words, and then the end.", at: 2), "another text")
        pacer.dictationLanded(transcript, at: 3)
        XCTAssertNil(pacer.deleteTapped(contextBefore: "the end.", at: 4), "the rest is gone")
    }

    // MARK: - Send guard

    func testSendGivesUpItsLeadingAndTopEdgesInTheMiddleOfAWord() {
        let frame = CGRect(x: 300, y: 160, width: 90, height: 54)
        let guarded = YapSendGuard.hitFrame(returnKeyType: .send, isMidWord: true, hitFrame: frame)
        XCTAssertEqual(guarded.minX, 312, accuracy: 1e-9)
        XCTAssertEqual(guarded.minY, 167, accuracy: 1e-9)
        XCTAssertEqual(guarded.maxX, frame.maxX, accuracy: 1e-9)
        XCTAssertEqual(guarded.maxY, frame.maxY, accuracy: 1e-9)
        XCTAssertTrue(guarded.contains(CGPoint(x: frame.midX, y: frame.midY)))
    }

    func testOtherKeysAndFinishedWordsAreNotGuarded() {
        let frame = CGRect(x: 300, y: 160, width: 90, height: 54)
        XCTAssertEqual(YapSendGuard.hitFrame(returnKeyType: .send, isMidWord: false, hitFrame: frame), frame)
        for type in YapReturnKeyType.allCases where type != .send {
            XCTAssertEqual(YapSendGuard.hitFrame(returnKeyType: type, isMidWord: true, hitFrame: frame), frame)
        }
        for odd in [CGRect.null, .infinite, .zero] {
            XCTAssertEqual(YapSendGuard.hitFrame(returnKeyType: .send, isMidWord: true, hitFrame: odd), odd)
        }
        let tiny = YapSendGuard.hitFrame(
            returnKeyType: .send, isMidWord: true, hitFrame: CGRect(x: 0, y: 0, width: 10, height: 10)
        )
        XCTAssertGreaterThan(tiny.width, 8)
        XCTAssertGreaterThan(tiny.height, 8)
    }

    func testAFrameWithAnyPartThatIsNotANumberIsLeftAlone() {
        func parts(_ rect: CGRect) -> [CGFloat] { [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height] }
        let good: [CGFloat] = [300, 160, 90, 54]
        for index in 0..<4 {
            for bad in [CGFloat.nan, .infinity, -.infinity] {
                var values = good
                values[index] = bad
                let frame = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
                let result = YapSendGuard.hitFrame(returnKeyType: .send, isMidWord: true, hitFrame: frame)
                for (before, after) in zip(parts(frame), parts(result)) {
                    XCTAssertTrue(before == after || (before.isNaN && after.isNaN), "\(frame) became \(result)")
                }
            }
        }
        for size in [CGSize(width: 0, height: 54), CGSize(width: 90, height: 0), CGSize(width: -90, height: 54)] {
            let frame = CGRect(origin: CGPoint(x: 300, y: 160), size: size)
            let result = YapSendGuard.hitFrame(returnKeyType: .send, isMidWord: true, hitFrame: frame)
            XCTAssertEqual(result.origin, frame.origin)
            XCTAssertEqual(result.size, frame.size)
        }
    }

    // MARK: - Slip or glide

    func testLessThanFourTenthsOfAKeyIsASlip() {
        XCTAssertEqual(YapTouchTravelPolicy.intent(drift: 0, keyPitch: 40), .tap)
        XCTAssertEqual(YapTouchTravelPolicy.intent(drift: 15.9, keyPitch: 40), .tap)
        XCTAssertEqual(YapTouchTravelPolicy.intent(drift: 16, keyPitch: 40), .glide)
        XCTAssertEqual(YapTouchTravelPolicy.intent(drift: 100, keyPitch: 0), .tap)
        XCTAssertEqual(YapTouchTravelPolicy.intent(drift: .nan, keyPitch: 40), .tap)
        let thereAndBack = [CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 50), CGPoint(x: 11, y: 10)]
        XCTAssertEqual(YapTouchTravelPolicy.drift(of: thereAndBack), 50, accuracy: 1e-9)
        XCTAssertEqual(YapTouchTravelPolicy.drift(of: []), 0)
    }

    func testDriftPassesOverPointsThatAreNotPlaces() {
        let bad = [CGPoint(x: CGFloat.nan, y: 0), CGPoint(x: 0, y: CGFloat.infinity), CGPoint(x: -CGFloat.infinity, y: 0)]
        for point in bad {
            XCTAssertEqual(YapTouchTravelPolicy.drift(of: [point]), 0)
            XCTAssertEqual(YapTouchTravelPolicy.drift(of: [point, .zero, CGPoint(x: 3, y: 4)]), 5, accuracy: 1e-9)
            XCTAssertEqual(YapTouchTravelPolicy.drift(of: [.zero, CGPoint(x: 3, y: 4), point]), 5, accuracy: 1e-9)
            XCTAssertEqual(YapTouchTravelPolicy.drift(of: [.zero, point, CGPoint(x: 3, y: 4)]), 5, accuracy: 1e-9)
        }
        let huge = CGFloat.greatestFiniteMagnitude
        XCTAssertTrue(YapTouchTravelPolicy.drift(of: [CGPoint(x: -huge, y: 0), CGPoint(x: huge, y: 0)]).isFinite)
    }

    func testASecondFingerTypesTheFirstKeyAtOnce() {
        XCTAssertTrue(YapTouchTravelPolicy.commitsFirstKeyOnSecondTouch(firstTouch: .tap))
        XCTAssertFalse(YapTouchTravelPolicy.commitsFirstKeyOnSecondTouch(firstTouch: .glide))
    }

    // MARK: - Ghosts

    private func typist(gap: TimeInterval, taps: Int = 17) -> (tracker: YapBlankThemeHesitationTracker, last: TimeInterval) {
        var tracker = YapBlankThemeHesitationTracker()
        for index in 0..<taps { tracker.keyTapped(at: Double(index) * gap) }
        return (tracker, Double(taps - 1) * gap)
    }

    func testNothingShowsBeforeOrDuringTyping() {
        let fresh = YapBlankThemeHesitationTracker()
        XCTAssertEqual(fresh.opacity(at: 1000), 0)
        XCTAssertNil(fresh.nextUpdate(after: 0))
        var tracker = YapBlankThemeHesitationTracker()
        for index in 0..<200 {
            let now = Double(index) * 0.2
            XCTAssertEqual(tracker.opacity(at: now), 0)
            tracker.keyTapped(at: now)
        }
    }

    func testTheGhostsFadeInOnAHesitationAndOutWithTheNextKey() {
        var (tracker, last) = typist(gap: 0.2)
        XCTAssertEqual(tracker.hesitationThreshold, 0.85)
        XCTAssertEqual(tracker.opacity(at: last + 0.85), 0, accuracy: 1e-9)
        XCTAssertEqual(tracker.nextUpdate(after: last + 0.1) ?? 0, last + 0.85, accuracy: 1e-9)
        let middle = tracker.opacity(at: last + 1.0)
        XCTAssertEqual(middle, 0.14, accuracy: 1e-6)
        XCTAssertEqual(tracker.nextUpdate(after: last + 1.0), last + 1.0)
        XCTAssertEqual(tracker.opacity(at: last + 5), 0.28, accuracy: 1e-9)
        XCTAssertNil(tracker.nextUpdate(after: last + 5), "nothing to redraw while idle")

        tracker.keyTapped(at: last + 5)
        XCTAssertEqual(tracker.opacity(at: last + 5), 0.28, accuracy: 1e-9, "no jump")
        XCTAssertEqual(tracker.opacity(at: last + 5.1), 0.14, accuracy: 1e-6)
        XCTAssertEqual(tracker.opacity(at: last + 5.2), 0, accuracy: 1e-9)
    }

    func testASlowTypistHasALongerHesitation() {
        let (tracker, last) = typist(gap: 0.6)
        XCTAssertEqual(tracker.medianGap ?? 0, 0.6, accuracy: 1e-9)
        XCTAssertEqual(tracker.hesitationThreshold, 1.8, accuracy: 1e-9)
        XCTAssertEqual(tracker.opacity(at: last + 1.79), 0)
        XCTAssertGreaterThan(tracker.opacity(at: last + 1.9), 0)
    }

    func testThePaceIsThatOfTheLastSixteenGaps() {
        var (tracker, last) = typist(gap: 0.6, taps: 50)
        for index in 1...16 { tracker.keyTapped(at: last + Double(index) * 0.1) }
        XCTAssertEqual(tracker.medianGap ?? 0, 0.1, accuracy: 1e-9)
        last += 1.6
        tracker.keyTapped(at: last + 600)
        XCTAssertEqual(tracker.medianGap ?? 0, 0.1, accuracy: 1e-9, "ten minutes away is not a typing speed")
    }

    func testDeleteThenRetypeShowsTheGhostsUntilTheNextKey() {
        var (tracker, last) = typist(gap: 0.2)
        tracker.backspaceTapped(at: last + 0.2)
        XCTAssertEqual(tracker.opacity(at: last + 0.35), 0, "Delete alone shows nothing")
        tracker.keyTapped(at: last + 0.4)
        XCTAssertEqual(tracker.opacity(at: last + 0.7), 0.28, accuracy: 1e-9)
        XCTAssertEqual(tracker.nextUpdate(after: last + 0.5), last + 0.5)
        XCTAssertNil(tracker.nextUpdate(after: last + 0.8))
        tracker.keyTapped(at: last + 0.8)
        XCTAssertEqual(tracker.opacity(at: last + 1.0), 0, accuracy: 1e-9)
    }

    func testDeleteDuringAHesitationKeepsTheGhosts() {
        var (tracker, last) = typist(gap: 0.2)
        tracker.backspaceTapped(at: last + 2)
        XCTAssertEqual(tracker.opacity(at: last + 2), 0.28, accuracy: 1e-9)
        XCTAssertEqual(tracker.opacity(at: last + 2.3), 0.28, accuracy: 1e-9)
        tracker.pause()
        XCTAssertEqual(tracker.opacity(at: last + 60), 0)
        XCTAssertEqual(tracker.medianGap ?? 0, 0.2, accuracy: 1e-9)
    }

    func testTheOpacityNeverLeavesItsRange() {
        var tracker = YapBlankThemeHesitationTracker()
        var now = 0.0
        for index in 0..<400 {
            now += [0.05, 0.3, 0.9, 1.1, 0.02][index % 5]
            index.isMultiple(of: 3) ? tracker.backspaceTapped(at: now) : tracker.keyTapped(at: now)
            for step in 0..<20 {
                let opacity = tracker.opacity(at: now + Double(step) * 0.07)
                XCTAssertTrue((0...0.28 + 1e-9).contains(opacity), "\(opacity)")
            }
        }
    }

    func testTheOpacityIsZeroAtATimeThatCannotBe() {
        var (fadingOut, last) = typist(gap: 0.2)
        var fadingIn = fadingOut
        fadingIn.backspaceTapped(at: last + 0.1)
        fadingIn.keyTapped(at: last + 0.2)
        fadingOut.keyTapped(at: last + 3)
        for tracker in [YapBlankThemeHesitationTracker(), fadingIn, fadingOut] {
            var copy = tracker
            for time in impossibleTimes {
                XCTAssertEqual(tracker.opacity(at: time), 0, "\(time)")
                XCTAssertNil(tracker.nextUpdate(after: time), "\(time)")
                copy.keyTapped(at: time)
                copy.backspaceTapped(at: time)
            }
            XCTAssertEqual(copy, tracker, "and nothing is remembered of it")
        }
    }

    func testAKeyBehindTheLastCountsAsTheSameMoment() {
        var (tracker, last) = typist(gap: 0.2)
        tracker.keyTapped(at: 0.5)
        XCTAssertEqual(tracker.medianGap ?? 0, 0.2, accuracy: 1e-9)
        XCTAssertEqual(tracker.opacity(at: last + 0.85), 0, accuracy: 1e-9, "the hesitation is still counted from the last")
        XCTAssertEqual(tracker.opacity(at: last + 5), 0.28, accuracy: 1e-9)
    }

    // MARK: - Haptics: the table

    private let everyEvent: [YapHapticEvent] = [
        .character("a"), .character("f"), .space, .spaceAutocorrected, .spaceNearMiss, .delete, .returnKey, .send,
        .shiftArm, .capsLock, .keyUp, .glideStart, .glideCrossing, .glideCommit(isLowConfidence: false),
        .glideCommit(isLowConfidence: true), .trackpadEngage, .cursorTick, .cursorWordBoundary, .cursorLineJump,
        .wall(.documentEnd), .wall(.tapeEnd), .wall(.tapeAbort), .deleteSwipeWordOut, .deleteSwipeWordRestored,
        .sentenceSeam, .tapeCheckpoint, .tapeInsertCheckpoint, .stretchLetter(step: 1), .stretchLetter(step: 99),
        .micPress, .micLatch, .micRelease
    ]

    private func first(
        _ event: YapHapticEvent, on surface: YapHapticSurface = .standard, soundPack: Bool = false
    ) -> YapHapticCommand? {
        var engine = YapHapticChoreographyEngine(surface: surface, isSoundPackActive: soundPack)
        return engine.command(for: event, at: 1)
    }

    private func assertFeel(
        _ event: YapHapticEvent, _ generator: YapHapticGeneratorKind, _ intensity: Double,
        on surface: YapHapticSurface = .standard, line: UInt = #line
    ) {
        let command = first(event, on: surface)
        XCTAssertEqual(command?.generator, generator, "\(event)", line: line)
        XCTAssertEqual(command?.intensity ?? -1, intensity, accuracy: 1e-9, "\(event)", line: line)
    }

    func testTheEventTable() {
        assertFeel(.character("a"), .light, 0.6)
        assertFeel(.character("a"), .soft, 0.6, on: .glass)
        assertFeel(.character("a"), .soft, 0.6, on: .phantom)
        assertFeel(.character("a"), .rigid, 0.45, on: .hardwareDeck)
        assertFeel(.space, .soft, 0.6)
        assertFeel(.delete, .rigid, 0.5)
        assertFeel(.returnKey, .medium, 0.7)
        assertFeel(.send, .medium, 0.85)
        assertFeel(.shiftArm, .light, 0.4)
        assertFeel(.capsLock, .rigid, 0.7)
        assertFeel(.glideCommit(isLowConfidence: false), .light, 0.7)
        assertFeel(.glideCommit(isLowConfidence: true), .soft, 0.4)
        assertFeel(.trackpadEngage, .medium, 0.8)
        assertFeel(.cursorWordBoundary, .light, 0.5)
        assertFeel(.cursorLineJump, .rigid, 0.8)
        for wall in YapHapticWall.allCases { assertFeel(.wall(wall), .soft, 1.0) }
        assertFeel(.deleteSwipeWordOut, .rigid, 0.45)
        assertFeel(.deleteSwipeWordRestored, .soft, 0.6)
        assertFeel(.sentenceSeam, .medium, 0.7)
        assertFeel(.tapeCheckpoint, .rigid, 0.6)
        assertFeel(.tapeInsertCheckpoint, .medium, 0.8)
        assertFeel(.micPress, .light, 0.5)
        assertFeel(.micLatch, .medium, 0.8)
        assertFeel(.micRelease, .soft, 0.6)
        XCTAssertEqual(first(.cursorTick)?.generator, .selection)
        for silent in [YapHapticEvent.glideStart, .glideCrossing, .keyUp] { XCTAssertNil(first(silent)) }
    }

    func testFAndJAreAnchorsOnlyWhereThereIsNothingToSee() {
        for surface in [YapHapticSurface.phantom, .glassBlank] {
            for letter in "fFjJ" { assertFeel(.character(letter), .rigid, 0.55, on: surface) }
            assertFeel(.character("g"), .soft, 0.6, on: surface)
        }
        assertFeel(.character("f"), .soft, 0.6, on: .glass)
        assertFeel(.character("j"), .light, 0.6)
        assertFeel(.character("f"), .rigid, 0.45, on: .hardwareDeck)
    }

    func testAThemeHasItsSurface() {
        func surface(_ theme: YapKeyboardThemeID) -> YapHapticSurface {
            YapHapticSurface(themeRawValue: theme.rawValue, keycap: YapKeyboardTheme.variant(theme, isDark: false).surface)
        }
        XCTAssertEqual(surface(.systemGlass), .glass)
        XCTAssertEqual(surface(.hhkbClassic), .hardwareDeck)
        XCTAssertEqual(surface(.atelierBraun), .hardwareDeck)
        XCTAssertEqual(surface(.swissGrid), .standard)
        XCTAssertEqual(YapHapticSurface(themeRawValue: "phantomGlass", keycap: .flatGlass), .phantom)
        XCTAssertEqual(YapHapticSurface(themeRawValue: "glassBlank", keycap: .flatGlass), .glassBlank)
    }

    func testStretchRampsUpWithThePull() {
        let ramp = (1...YapHapticChoreographyEngine.stretchFullStep).map { first(.stretchLetter(step: $0))!.intensity }
        XCTAssertEqual(ramp.first!, 0.3, accuracy: 1e-9)
        XCTAssertEqual(ramp.last!, 0.8, accuracy: 1e-9)
        XCTAssertTrue(zip(ramp, ramp.dropFirst()).allSatisfy { $0 < $1 })
        assertFeel(.stretchLetter(step: 0), .light, 0.3)
        assertFeel(.stretchLetter(step: .max), .light, 0.8)
        assertFeel(.stretchLetter(step: .min), .light, 0.3)
    }

    func testOneCursorMovementIsOneEvent() {
        XCTAssertEqual(YapHapticEvent.cursorMoved(crossedWord: false, crossedLine: false), .cursorTick)
        XCTAssertEqual(YapHapticEvent.cursorMoved(crossedWord: true, crossedLine: false), .cursorWordBoundary)
        XCTAssertEqual(YapHapticEvent.cursorMoved(crossedWord: true, crossedLine: true), .cursorLineJump)
    }

    func testOnlyAWallIsFullStrengthAndNothingElseRepeatsAboveTheCap() {
        for surface in YapHapticSurface.allCases {
            for event in everyEvent {
                guard let command = first(event, on: surface) else { continue }
                if case .wall = event {
                    XCTAssertEqual(command.intensity, 1)
                } else if event == .spaceNearMiss {
                    XCTAssertEqual(command.intensity, 0.9, accuracy: 1e-9)
                } else {
                    XCTAssertLessThanOrEqual(command.intensity, 0.85, "\(event)")
                }
            }
        }
        XCTAssertEqual(YapHapticCommand(generator: .soft, intensity: 7).intensity, 1)
        XCTAssertEqual(YapHapticCommand(generator: .soft, intensity: -1).intensity, 0)
        XCTAssertEqual(YapHapticCommand(generator: .soft, intensity: .nan).intensity, 0)
        XCTAssertEqual(Set(YapHapticGeneratorKind.allCases.map(\.rawValue)), ["light", "medium", "soft", "rigid", "selection"])
    }

    func testASoundPackTrimsEverythingAlike() {
        for event in everyEvent {
            guard let plain = first(event), let trimmed = first(event, soundPack: true) else { continue }
            XCTAssertEqual(trimmed.intensity, plain.intensity * 0.85, accuracy: 1e-9, "\(event)")
            XCTAssertEqual(trimmed.followUp?.intensity ?? 0, (plain.followUp?.intensity ?? 0) * 0.85, accuracy: 1e-9)
        }
    }

    func testNothingIsFeltWithoutATouch() {
        var engine = YapHapticChoreographyEngine()
        for event in everyEvent {
            XCTAssertNil(engine.command(for: event, at: 1, isTouch: false))
            XCTAssertNil(engine.command(for: event, at: .nan))
        }
        XCTAssertEqual(engine, YapHapticChoreographyEngine(), "and nothing is remembered of it")
    }

    // MARK: - Haptics: smear and fatigue

    func testNoTwoTicksAreCloserThan45Milliseconds() {
        for event in everyEvent where first(event) != nil {
            var engine = YapHapticChoreographyEngine()
            XCTAssertNotNil(engine.command(for: .character("a"), at: 1))
            XCTAssertNil(engine.command(for: event, at: 1.044), "\(event)")
            XCTAssertNotNil(engine.command(for: event, at: 1.045), "\(event)")
        }
    }

    func testTheFloorHoldsForAnyMixOfEvents() {
        var engine = YapHapticChoreographyEngine()
        var generator = SystemRandomNumberGenerator()
        var now = 0.0
        var played = -1.0
        var owed: (token: UUID, at: TimeInterval)?
        for _ in 0..<5000 {
            now += Double.random(in: 0.001...0.06, using: &generator)
            if let due = owed, due.at <= now {
                if engine.followUpDue(cancelToken: due.token, at: due.at) != nil {
                    XCTAssertGreaterThanOrEqual(due.at - played, 0.045 - 1e-5)
                    played = due.at
                }
                owed = nil
            }
            guard let command = engine.command(for: everyEvent.randomElement(using: &generator)!, at: now) else { continue }
            XCTAssertGreaterThanOrEqual(now - played, 0.045 - 1e-5)
            played = now
            if let followUp = command.followUp { owed = (followUp.cancelToken, now + 0.075) }
        }
    }

    func testFastTypingIsFeltLess() {
        XCTAssertEqual(YapHapticChoreographyEngine.velocityScale(interval: 1), 1)
        XCTAssertEqual(YapHapticChoreographyEngine.velocityScale(interval: 0.25), 1, accuracy: 1e-9)
        XCTAssertEqual(YapHapticChoreographyEngine.velocityScale(interval: 0.17), 0.8, accuracy: 1e-9)
        XCTAssertEqual(YapHapticChoreographyEngine.velocityScale(interval: 0.09), 0.6, accuracy: 1e-9)
        XCTAssertEqual(YapHapticChoreographyEngine.velocityScale(interval: 0.01), 0.6, accuracy: 1e-9)

        var engine = YapHapticChoreographyEngine()
        XCTAssertEqual(engine.command(for: .character("a"), at: 1)?.intensity ?? 0, 0.6, accuracy: 1e-9)
        XCTAssertEqual(engine.command(for: .character("b"), at: 1.09)?.intensity ?? 0, 0.36, accuracy: 1e-9)
        // A key that was not felt still counts toward the speed.
        XCTAssertNil(engine.command(for: .character("c"), at: 1.12))
        XCTAssertEqual(engine.command(for: .character("d"), at: 1.21)?.intensity ?? 0, 0.36, accuracy: 1e-9)
        // A gesture is not typing.
        XCTAssertEqual(engine.command(for: .trackpadEngage, at: 1.30)?.intensity ?? 0, 0.8, accuracy: 1e-9)
    }

    func testAWallIsFeltOnceUntilTheFingerMovesAway() {
        var engine = YapHapticChoreographyEngine()
        XCTAssertNotNil(engine.command(for: .wall(.documentEnd), at: 1))
        for step in 1...50 { XCTAssertNil(engine.command(for: .wall(.documentEnd), at: 1 + Double(step) * 0.1)) }
        XCTAssertNotNil(engine.command(for: .cursorTick, at: 7))
        XCTAssertNotNil(engine.command(for: .wall(.documentEnd), at: 8))
        XCTAssertNil(engine.command(for: .wall(.documentEnd), at: 9))
        engine.movedAwayFromWall()
        XCTAssertNotNil(engine.command(for: .wall(.documentEnd), at: 10))
        XCTAssertNotNil(engine.command(for: .wall(.tapeAbort), at: 11), "another wall")
    }

    func testAWallTooCloseToATickIsFeltAsSoonAsThereIsRoom() {
        var engine = YapHapticChoreographyEngine()
        XCTAssertNotNil(engine.command(for: .cursorTick, at: 1))
        XCTAssertNil(engine.command(for: .wall(.documentEnd), at: 1.02))
        XCTAssertNotNil(engine.command(for: .wall(.documentEnd), at: 1.05))
    }

    func testTicksStopAboveTwentyASecondAndWordsAndLinesDoNot() {
        var atLimit = YapHapticChoreographyEngine()
        for index in 0..<40 { XCTAssertNotNil(atLimit.command(for: .cursorTick, at: Double(index) * 0.05), "\(index)") }

        var fast = YapHapticChoreographyEngine()
        var ticks = 0
        for index in 0..<200 {
            let now = Double(index) * 0.01
            // Once up to speed, every word and line is felt: no tick is in the way.
            if index > 30, index % 10 == 0 {
                let event: YapHapticEvent = index % 20 == 0 ? .cursorLineJump : .cursorWordBoundary
                XCTAssertNotNil(fast.command(for: event, at: now), "\(index)")
            } else if fast.command(for: .cursorTick, at: now) != nil {
                ticks += 1
                XCTAssertLessThan(index, 10)
            }
        }
        XCTAssertLessThanOrEqual(ticks, 5)
        XCTAssertNotNil(fast.command(for: .cursorTick, at: 3), "slowing down brings them back")
    }

    func testNothingIsFeltAtATimeThatCannotBe() {
        var engine = YapHapticChoreographyEngine()
        XCTAssertNotNil(engine.command(for: .character("a"), at: 5))
        let before = engine
        for event in everyEvent {
            for time in impossibleTimes + [4.9, 0] {
                XCTAssertNil(engine.command(for: event, at: time), "\(event) at \(time)")
            }
        }
        XCTAssertEqual(engine, before, "and nothing is remembered of it")
        XCTAssertEqual(engine.command(for: .character("b"), at: 5.09)?.intensity ?? 0, 0.36, accuracy: 1e-9)
        engine.reset()
        XCTAssertNotNil(engine.command(for: .character("a"), at: 1), "another field, another clock")
        XCTAssertEqual(YapHapticChoreographyEngine.velocityScale(interval: .nan), 1)
    }

    func testASilentEventMovesTheClockToo() {
        var engine = YapHapticChoreographyEngine()
        XCTAssertNil(engine.command(for: .glideStart, at: 5))
        XCTAssertNil(engine.command(for: .character("a"), at: 4))
        XCTAssertNotNil(engine.command(for: .character("a"), at: 5))
    }

    // MARK: - Haptics: tells

    func testACorrectionIsTwoTicks() {
        var engine = YapHapticChoreographyEngine()
        let command = engine.command(for: .spaceAutocorrected, at: 1)
        XCTAssertEqual(command?.generator, .soft)
        XCTAssertEqual(command?.intensity ?? 0, 0.6, accuracy: 1e-9)
        guard let followUp = command?.followUp else { return XCTFail("no second tick") }
        XCTAssertEqual(followUp.delayMs, 75)
        XCTAssertNil(engine.followUpDue(cancelToken: followUp.cancelToken, at: 1.05), "too early")
        XCTAssertNil(engine.followUpDue(cancelToken: UUID(), at: 1.075))
        XCTAssertEqual(
            engine.followUpDue(cancelToken: followUp.cancelToken, at: 1.075), YapHapticCommand(generator: .rigid, intensity: 0.6)
        )
        XCTAssertNil(engine.followUpDue(cancelToken: followUp.cancelToken, at: 1.076), "once only")
        XCTAssertNil(engine.command(for: .character("a"), at: 1.1), "the second tick has a floor too")
    }

    func testAKeyBeforeTheSecondTickCancelsIt() {
        // Even a key too close to be felt itself, and one that is never felt.
        for (event, time) in [(YapHapticEvent.character("a"), 1.06), (.delete, 1.02), (.glideStart, 1.074), (.micPress, 1.07)] {
            var engine = YapHapticChoreographyEngine()
            let token = engine.command(for: .spaceAutocorrected, at: 1)!.followUp!.cancelToken
            _ = engine.command(for: event, at: time)
            XCTAssertNil(engine.followUpDue(cancelToken: token, at: 1.075), "\(event)")
        }
        var engine = YapHapticChoreographyEngine()
        let token = engine.command(for: .spaceAutocorrected, at: 1)!.followUp!.cancelToken
        XCTAssertNil(engine.command(for: .keyUp, at: 1.05), "lifting off Space is not a key going down")
        XCTAssertNotNil(engine.followUpDue(cancelToken: token, at: 1.075))

        let second = engine.command(for: .spaceAutocorrected, at: 2)!.followUp!.cancelToken
        engine.cancelFollowUp()
        XCTAssertNil(engine.followUpDue(cancelToken: second, at: 2.075))
        let third = engine.command(for: .spaceAutocorrected, at: 3)!.followUp!.cancelToken
        XCTAssertNil(engine.followUpDue(cancelToken: third, at: 3.2), "too late to be understood")
        let fourth = engine.command(for: .spaceAutocorrected, at: 4)!.followUp!.cancelToken
        engine.reset()
        XCTAssertNil(engine.followUpDue(cancelToken: fourth, at: 4.075))
        XCTAssertEqual(Set([token, second, third, fourth]).count, 4)
    }

    func testTheSecondTickNeedsATimeThatCanBe() {
        var engine = YapHapticChoreographyEngine()
        let token = engine.command(for: .spaceAutocorrected, at: 1)!.followUp!.cancelToken
        for time in impossibleTimes + [0.9] {
            XCTAssertNil(engine.followUpDue(cancelToken: token, at: time), "\(time)")
        }
        XCTAssertNotNil(engine.followUpDue(cancelToken: token, at: 1.075), "a bad reading does not use it up")

        // An event later than the timer says it is.
        let second = engine.command(for: .spaceAutocorrected, at: 2)!.followUp!.cancelToken
        XCTAssertNil(engine.command(for: .glideCrossing, at: 2.09))
        XCTAssertNil(engine.followUpDue(cancelToken: second, at: 2.08))

        // A key that says it went down at no time at all did go down.
        for time in impossibleTimes + [2.5] {
            engine.reset()
            let token = engine.command(for: .spaceAutocorrected, at: 3)!.followUp!.cancelToken
            XCTAssertNil(engine.command(for: .character("a"), at: time))
            XCTAssertNil(engine.followUpDue(cancelToken: token, at: 3.075), "\(time)")
        }
    }

    func testNoTwoSecondTicksShareAToken() {
        var tokens: Set<UUID> = []
        var stale: UUID?
        // A new engine for each theme, as the keyboard may make one.
        for _ in 0..<20 {
            var engine = YapHapticChoreographyEngine()
            for index in 1...50 {
                let token = engine.command(for: .spaceAutocorrected, at: Double(index))!.followUp!.cancelToken
                XCTAssertTrue(tokens.insert(token).inserted)
                if let stale { XCTAssertNil(engine.followUpDue(cancelToken: stale, at: Double(index) + 0.075)) }
                stale = token
            }
        }
        XCTAssertEqual(tokens.count, 1000)
    }

    func testANearMissTakesThePlaceOfTheSpaceTick() {
        var engine = YapHapticChoreographyEngine()
        _ = engine.command(for: .character("a"), at: 1)
        XCTAssertEqual(
            engine.command(for: .spaceNearMiss, at: 1.09), YapHapticCommand(generator: .medium, intensity: 0.9),
            "as strong in fast typing as in slow"
        )
    }

    /// What Space says about `typed`, with `guess` scored the way autocorrect scores it.
    private func tell(_ typed: String, guess: String?, margin: Double = 1, known: Bool = false) -> YapSpaceTell {
        let score = guess.map {
            YapKeyboardEditDistance.score(
                cost: YapKeyboardEditDistance.cost(typed: typed, candidate: $0), length: typed.count, rank: 0
            )
        }
        return YapSpaceTell.resolve(
            typed: typed, committed: typed, isKnownWord: known, declinedCorrection: guess,
            declinedScore: score ?? 0, declinedMargin: margin
        )
    }

    func testANearMissIsAnAlmostCertainTypoAndNothingElse() {
        // Two slips onto the next key.
        XCTAssertEqual(tell("wprlf", guess: "world"), .nearMiss)
        XCTAssertEqual(tell("wprlf", guess: "world", margin: 0.1), .none, "a rival is as likely")
        XCTAssertEqual(tell("wprlf", guess: "world", known: true), .none)
        XCTAssertEqual(tell("wprld", guess: "world"), .none, "held back for a better reason than doubt")
        XCTAssertEqual(tell("wprlf", guess: nil), .none)
        XCTAssertEqual(tell("zxqvk", guess: "world"), .none)
        XCTAssertEqual(tell("", guess: nil), .none)
    }

    func testHinglishAndUnknownWordsAreNeverRemarkedOn() {
        let words = ["nahi", "yaar", "accha", "kya", "hai", "matlab", "theek", "bahut", "kaise", "abhi", "chalo",
                     "jaldi", "Karke", "raha", "mujhe", "paisa", "zyada", "bilkul"]
        for word in words {
            XCTAssertEqual(tell(word, guess: nil), .none, word)
            // Not even with the worst guess there could be.
            XCTAssertEqual(
                YapSpaceTell.resolve(
                    typed: word, committed: word, isKnownWord: false, declinedCorrection: "other",
                    declinedScore: 0.89, declinedMargin: 1
                ), .none, word
            )
        }
        for (word, guess) in [("nahi", "navy"), ("yaar", "year"), ("Priyanshu", "Precious"), ("lodu", "loud"), ("skibidi", "skied")] {
            XCTAssertEqual(tell(word, guess: guess), .none, word)
        }
    }

    func testOnlyAnotherWordIsACorrection() {
        func tell(_ typed: String, _ committed: String) -> YapSpaceTell {
            YapSpaceTell.resolve(typed: typed, committed: committed, isKnownWord: false)
        }
        XCTAssertEqual(tell("teh", "the"), .autocorrected)
        XCTAssertEqual(tell("dont", "don't"), .autocorrected)
        XCTAssertEqual(tell("i", "I"), .none)
        XCTAssertEqual(tell("don't", "don’t"), .none)
        XCTAssertEqual(YapSpaceTell.allCases.map(\.event), [.space, .spaceAutocorrected, .spaceNearMiss])
    }

    // MARK: - Memory boundary

    /// The keyboard extension must stay far below its memory ceiling.
    func testPolishCoreImportsOnlyFoundationAndCoreGraphics() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Keyboard/PolishCore", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 6)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let imports = source.split(separator: "\n").filter { $0.contains("import ") && !$0.hasPrefix("//") }
            XCTAssertTrue(
                imports.allSatisfy { ["import Foundation", "import CoreGraphics"].contains($0) }, file.lastPathComponent
            )
            for token in ["UIKit", "AVFoundation", "CoreML", "SwiftUI", "NaturalLanguage", "UIImpactFeedback", ".heavy"] {
                XCTAssertFalse(source.contains(token), "\(file.lastPathComponent) mentions \(token)")
            }
        }
    }
}
