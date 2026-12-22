import XCTest
@testable import YapCore

/// Tells, Tape, Stretch and Stride: what is felt, how the text is wound back and forward,
/// how a word is made longer, and how the phone is being held.
final class YapKeyboardTactileCraftTests: XCTestCase {

    // MARK: - Tells

    private func tells(
        _ profile: YapTellsHapticProfile = .crisp, enabled: Bool = false, blank: Bool = true, keyUp: Bool = true
    ) -> YapTellsHapticEngine {
        YapTellsHapticEngine(policy: YapTellsPolicy(
            hapticProfile: profile, tellsEnabled: enabled, isBlankTheme: blank, keyUpEnabled: keyUp
        ))
    }

    func testTellsAreOnForBlankThemesOrWhenAskedFor() {
        for theme in ["blank", "glassBlank", "phantomGlass"] {
            XCTAssertTrue(YapTellsPolicy.isBlankTheme(rawValue: theme), theme)
        }
        XCTAssertFalse(YapTellsPolicy.isBlankTheme(rawValue: "systemGlass"))

        var settings = YapKeyboardRuntimeSettings()
        XCTAssertFalse(YapTellsPolicy(settings: settings).feelsTyping)
        XCTAssertTrue(YapTellsPolicy(settings: settings, tellsEnabled: true).feelsTyping)
        settings.themeID = .blank
        XCTAssertTrue(YapTellsPolicy(settings: settings).feelsTyping)
        XCTAssertFalse(YapTellsPolicy(settings: settings, hapticProfile: .off, tellsEnabled: true).feelsTyping)
        settings.hapticFeedbackEnabled = false
        XCTAssertFalse(YapTellsPolicy(settings: settings, tellsEnabled: true).feelsTyping)
        XCTAssertFalse(YapTellsPolicy(settings: settings, tellsEnabled: true).feelsGestures)
    }

    func testAKeyIsSoftGoingDownAndCrispComingUp() {
        var engine = tells()
        XCTAssertEqual(engine.keyDown("a", at: 1), .keyDownSoft(intensity: 0.45))
        XCTAssertEqual(engine.keyUp("a", at: 1.05), .keyUpCrisp(intensity: 0.35))
        XCTAssertNil(engine.keyUp("a", at: 1.1), "It is already up")
        _ = engine.keyDown("b", at: 2)
        engine.keyCancelled("b")
        XCTAssertNil(engine.keyUp("b", at: 2.1))
    }

    func testFastTypingIsFeltGoingDownOnly() {
        var engine = tells()
        XCTAssertNotNil(engine.keyDown("a", at: 1))
        XCTAssertNotNil(engine.keyDown("b", at: 1.074))
        XCTAssertNil(engine.keyUp("a", at: 1.2))
        XCTAssertNil(engine.keyUp("b", at: 1.25))
        // Slow again, and felt again.
        _ = engine.keyDown("c", at: 2)
        XCTAssertNotNil(engine.keyUp("c", at: 2.06))
    }

    func testExactlySeventyFiveMillisecondsIsNotFast() {
        var engine = tells()
        _ = engine.keyDown("a", at: 1)
        _ = engine.keyUp("a", at: 1.03)
        _ = engine.keyDown("b", at: 1.075)
        XCTAssertNotNil(engine.keyUp("b", at: 1.2))
    }

    func testAnUpStrokeRightAfterAnotherKeyWentDownIsLeftOut() {
        var engine = tells()
        _ = engine.keyDown("a", at: 1)
        _ = engine.keyDown("b", at: 1.1)
        XCTAssertNil(engine.keyUp("a", at: 1.11))
        XCTAssertNotNil(engine.keyUp("b", at: 1.2))
    }

    func testTheProfileOrTheSwitchTurnsUpStrokesOff() {
        for var engine in [tells(.whisper), tells(keyUp: false)] {
            XCTAssertNotNil(engine.keyDown("a", at: 1))
            XCTAssertNil(engine.keyUp("a", at: 1.2))
        }
    }

    func testACorrectionIsTwoTicksAndNeverThree() {
        for trigger in YapTellWordTrigger.allCases {
            var engine = tells()
            _ = engine.keyDown("space", at: 1)
            let signal = engine.wordFinished(typed: "teh", committed: "the", isKnown: false, trigger: trigger, at: 1.09)
            XCTAssertEqual(signal, .autocorrectDoubleTick(firstIntensity: 0.7, secondDelayMs: 70, secondIntensity: 0.9))
            XCTAssertNil(engine.keyUp("space", at: 1.09))
            _ = engine.keyDown("a", at: 1.5)
            XCTAssertNotNil(engine.keyUp("a", at: 1.6))
        }
    }

    func testAnUnknownWordIsAThudOnSpaceOnly() {
        var engine = tells()
        XCTAssertEqual(
            engine.wordFinished(typed: "yapp", committed: "yapp", isKnown: false, trigger: .space, at: 1),
            .unknownWordThud(intensity: 0.5)
        )
        XCTAssertNil(engine.wordFinished(typed: "yapp", committed: "yapp", isKnown: false, trigger: .punctuation, at: 2))
        XCTAssertNil(engine.wordFinished(typed: "yes", committed: "yes", isKnown: true, trigger: .space, at: 3))
        XCTAssertNil(engine.wordFinished(typed: "", committed: "", isKnown: false, trigger: .space, at: 4))
        XCTAssertNil(
            engine.wordFinished(typed: "don't", committed: "don’t", isKnown: true, trigger: .space, at: 5),
            "A curly apostrophe is not a correction"
        )
    }

    func testOffIsSilent() {
        var engine = tells(.off, enabled: true)
        XCTAssertNil(engine.keyDown("a", at: 1))
        XCTAssertNil(engine.keyUp("a", at: 1.2))
        XCTAssertNil(engine.wordFinished(typed: "teh", committed: "the", isKnown: false, trigger: .space, at: 2))
        XCTAssertNil(engine.wordFinished(typed: "yapp", committed: "yapp", isKnown: false, trigger: .space, at: 3))
        XCTAssertNil(engine.tapeDetent())
        XCTAssertNil(engine.stretchTick())
        XCTAssertNil(engine.hostDiverged())
    }

    func testGesturesAreFeltOnEveryTheme() {
        var engine = tells(blank: false)
        XCTAssertNil(engine.keyDown("a", at: 1))
        XCTAssertEqual(engine.tapeDetent(), .tapeDetent(intensity: 0.5))
        XCTAssertEqual(engine.stretchTick(), .stretchTick(intensity: 0.4))
        XCTAssertEqual(engine.hostDiverged(), .hostDivergedThud(intensity: 0.7))
    }

    func testStrengthFollowsTheProfileAndNeverPassesOne() {
        var mechanical = tells(.mechanical)
        guard case .autocorrectDoubleTick(_, _, let second)? = mechanical.wordFinished(
            typed: "teh", committed: "the", isKnown: false, trigger: .space, at: 1
        ) else { return XCTFail("No double tick") }
        XCTAssertEqual(second, 1)
        var whisper = tells(.whisper)
        XCTAssertEqual(whisper.keyDown("a", at: 1), .keyDownSoft(intensity: 0.45 * 0.6))
    }

    func testTellsSurviveTimesThatAreNotTimes() {
        var engine = tells()
        XCTAssertNotNil(engine.keyDown("a", at: .nan))
        XCTAssertNil(engine.keyUp("a", at: .infinity))
        _ = engine.keyDown("b", at: 5)
        XCTAssertNotNil(engine.keyUp("b", at: 5.2))
    }

    // MARK: - Tape

    /// A text field and the journal beside it, wired as the keyboard wires them.
    private final class Deck {
        let bridge: YapInMemoryTextBridge
        var tape = YapTapeJournalEngine()
        var isSensitive = false

        init(_ text: String = "") {
            bridge = YapInMemoryTextBridge(text: text, documentIdentifier: "one")
            tape.sync(field)
        }

        var field: YapTapeField {
            YapTapeField(
                documentIdentifier: bridge.documentIdentifier,
                isSensitive: isSensitive,
                contextBeforeInput: bridge.documentContextBeforeInput,
                hasSelection: bridge.selectedText != nil
            )
        }
        var text: String { bridge.text }

        func type(_ text: String) {
            for character in text {
                let before = bridge.textBeforeCursor
                bridge.insertText(String(character))
                if YapTapeJournalEngine.endsSentence(typing: String(character), after: before) {
                    tape.record(.sentence, inserted: String(character), in: field)
                } else {
                    tape.noteTyping(inserted: String(character))
                }
            }
        }

        func backspace(_ count: Int = 1) {
            for _ in 0..<count {
                let last = bridge.textBeforeCursor.last.map(String.init) ?? ""
                bridge.deleteBackward()
                tape.noteTyping(deleted: last, inserted: "")
            }
        }

        @discardableResult
        func put(_ kind: YapTapeCheckpointKind, _ inserted: String, replacing deleted: String = "") -> YapTapeCheckpoint? {
            for _ in deleted { bridge.deleteBackward() }
            bridge.insertText(inserted)
            return tape.record(kind, deleted: deleted, inserted: inserted, in: field)
        }

        @discardableResult
        func apply(_ result: YapTapeStepResult) -> YapTapeStepResult {
            if case .edit(let edit) = result {
                for _ in 0..<edit.deleteBackwardCount { bridge.deleteBackward() }
                if !edit.insertText.isEmpty { bridge.insertText(edit.insertText) }
            }
            return result
        }

        @discardableResult func undo() -> YapTapeStepResult { apply(tape.undo(in: field)) }
        @discardableResult func redo() -> YapTapeStepResult { apply(tape.redo(in: field)) }
        @discardableResult func move(to index: Int) -> YapTapeStepResult { apply(tape.move(to: index, in: field)) }
    }

    func testCheckpointsSayWhatTheyAre() {
        let deck = Deck()
        deck.type("Hi there. ")
        deck.put(.dictation, "This was spoken. ")
        deck.put(.paste, "https://example.com")
        XCTAssertEqual(deck.tape.checkpoints.map(\.label), ["Sentence", "Dictation", "Paste"])
        XCTAssertEqual(deck.tape.checkpoints.map(\.deltaText), ["Hi there. ", "This was spoken. ", "https://example.com"])
        XCTAssertEqual(deck.tape.checkpoints[1].tailContext, "Hi there. This was spoken. ")
        XCTAssertEqual(Set(deck.tape.checkpoints.map(\.id)).count, 3)
        XCTAssertEqual(deck.tape.currentIndex, 3)
    }

    func testEveryCheckpointIsReachedExactlyFromEveryOther() {
        let deck = Deck("Before. ")
        var states = [deck.text]
        deck.type("One 👨‍👩‍👧. "); states.append(deck.text)
        deck.put(.dictation, "Café au lait is so"); states.append(deck.text)
        deck.put(.stretch, "sooo", replacing: "so"); states.append(deck.text)
        deck.put(.paste, "\nline\nline"); states.append(deck.text)
        deck.put(.swipeBurst, " swiped"); states.append(deck.text)
        XCTAssertEqual(deck.tape.checkpoints.count, 5)

        for from in states.indices {
            for to in states.indices {
                deck.move(to: from)
                XCTAssertEqual(deck.text, states[from], "at \(from)")
                deck.move(to: to)
                XCTAssertEqual(deck.text, states[to], "\(from) to \(to)")
                XCTAssertEqual(deck.tape.currentIndex, to)
            }
        }
    }

    func testTheRibbonTicksAtEachDetentBothWaysAndStopsAtTheEnds() {
        let deck = Deck()
        for word in ["One. ", "Two. ", "Three. "] { deck.put(.dictation, word) }
        XCTAssertTrue(deck.tape.beginScrub(in: deck.field))

        XCTAssertEqual(deck.tape.scrub(dx: -23), YapTapeScrubTarget(index: 3, checkpoint: deck.tape.checkpoints[2], detentTicks: 0))
        var target = deck.tape.scrub(dx: -24)
        XCTAssertEqual(target.index, 2)
        XCTAssertEqual(target.detentTicks, 1)
        // A finger resting on the edge does not rattle.
        XCTAssertEqual(deck.tape.scrub(dx: -23.5).detentTicks, 0)
        XCTAssertEqual(deck.tape.scrub(dx: -24.2).detentTicks, 0)

        target = deck.tape.scrub(dx: -500)
        XCTAssertEqual(target, YapTapeScrubTarget(index: 0, checkpoint: nil, detentTicks: 2))
        XCTAssertEqual(deck.apply(deck.tape.move(to: target.index, in: deck.field)),
                       .edit(YapTapeStepEdit(deleteBackwardCount: 17, insertText: "", targetIndex: 0)))
        XCTAssertEqual(deck.text, "")

        target = deck.tape.scrub(dx: 0)
        XCTAssertEqual(target.index, 3)
        XCTAssertEqual(target.detentTicks, 3)
        deck.move(to: target.index)
        XCTAssertEqual(deck.text, "One. Two. Three. ")

        for dx in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(deck.tape.scrub(dx: dx).detentTicks, 0)
        }
        deck.tape.endScrub()
        XCTAssertEqual(deck.tape.scrub(dx: -48).index, 3)
    }

    func testTakingHoldOfTheRibbonKeepsWhatWasTyped() {
        let deck = Deck()
        deck.put(.dictation, "Spoken. ")
        deck.type("and typed")
        XCTAssertTrue(deck.tape.beginScrub(in: deck.field))
        XCTAssertEqual(deck.tape.checkpoints.last?.label, "Typing")
        deck.move(to: 1)
        XCTAssertEqual(deck.text, "Spoken. ")
        deck.move(to: 2)
        XCTAssertEqual(deck.text, "Spoken. and typed")
    }

    func testTheRibbonHasNothingToHoldWhenThereIsNoHistoryOrTheTypedTextIsGone() {
        let empty = Deck("Already here. ")
        XCTAssertFalse(empty.tape.beginScrub(in: empty.field))
        let deck = Deck()
        deck.type("typed")
        deck.bridge.setText("replaced")
        XCTAssertFalse(deck.tape.beginScrub(in: deck.field))
        XCTAssertEqual(deck.undo(), .unchanged)
        XCTAssertEqual(deck.text, "replaced")
    }

    func testUndoingADictationLeavesWhatWasTypedAheadOfIt() {
        let deck = Deck()
        deck.type("Hi ")
        deck.put(.dictation, "spoken words")
        XCTAssertEqual(deck.tape.checkpoints.map(\.label), ["Typing", "Dictation"])
        deck.undo()
        XCTAssertEqual(deck.text, "Hi ")
    }

    func testTheHostChangingTheTextStopsEverything() {
        let changes: [(String, (YapInMemoryTextBridge) -> Void)] = [
            ("added", { $0.setText($0.text + "X") }),
            ("rewrote", { $0.setText("Something else") }),
            ("cleared", { $0.setText("") }),
            ("cut the start off", { $0.setText("wo. ") }),
            ("moved the cursor", { $0.moveCursor(toGraphemeOffset: 3) }),
            ("selected", { $0.moveCursor(toGraphemeOffset: 5); $0.selectForward(graphemes: 5) })
        ]
        for (name, change) in changes {
            let deck = Deck()
            deck.put(.dictation, "One. ")
            deck.put(.dictation, "Two. ")
            let whole = deck.text
            change(deck.bridge)
            let after = deck.text
            XCTAssertEqual(deck.undo(), .hostDiverged, name)
            XCTAssertEqual(deck.move(to: 0), .hostDiverged, name)
            XCTAssertEqual(deck.text, after, name)
            XCTAssertEqual(deck.tape.currentIndex, 2, name)
            // Put back, it works again.
            deck.bridge.setText(whole)
            deck.undo()
            XCTAssertEqual(deck.text, "One. ", name)
        }
    }

    func testRedoIsNotPutIntoAFieldThatWasCleared() {
        let deck = Deck()
        deck.put(.dictation, "One. ")
        deck.put(.dictation, "Two. ")
        deck.undo()
        deck.bridge.setText("")
        XCTAssertEqual(deck.redo(), .hostDiverged)
        XCTAssertEqual(deck.text, "")
    }

    func testAHostThatShowsOnlyPartOfTheDeletionIsNotTrusted() {
        let deck = Deck()
        deck.put(.dictation, String(repeating: "word ", count: 40))
        deck.bridge.contextWindow = 100
        XCTAssertEqual(deck.undo(), .hostDiverged)
        deck.bridge.contextWindow = 200
        deck.undo()
        XCTAssertEqual(deck.text, "")
    }

    func testRecordingAfterTheTextChangedStartsOver() {
        let deck = Deck()
        deck.put(.dictation, "One. ")
        deck.bridge.setText("Not ours. ")
        deck.put(.paste, "Pasted")
        XCTAssertEqual(deck.tape.checkpoints.map(\.label), ["Paste"])
        deck.undo()
        XCTAssertEqual(deck.text, "Not ours. ")
        XCTAssertEqual(deck.undo(), .unchanged)
    }

    func testAnotherDocumentOrNoneForgetsEverything() {
        let deck = Deck()
        deck.put(.dictation, "One. ")
        deck.bridge.documentIdentifier = "two"
        XCTAssertEqual(deck.undo(), .unchanged)
        XCTAssertEqual(deck.text, "One. ")
        XCTAssertTrue(deck.tape.checkpoints.isEmpty)
        XCTAssertEqual(deck.tape.documentIdentifier, "two")

        XCTAssertNotNil(deck.put(.dictation, "Two. "))
        deck.bridge.documentIdentifier = nil
        XCTAssertFalse(deck.tape.sync(deck.field))
        XCTAssertTrue(deck.tape.checkpoints.isEmpty)
        XCTAssertNil(deck.put(.dictation, "Three. "))
        XCTAssertFalse(deck.tape.canUndo)
    }

    func testASensitiveFieldIsNeverRemembered() {
        let deck = Deck()
        deck.put(.dictation, "One. ")
        deck.isSensitive = true
        XCTAssertNil(deck.put(.paste, "hunter2"))
        XCTAssertTrue(deck.tape.checkpoints.isEmpty)
        deck.type("secret. ")
        XCTAssertFalse(deck.tape.beginScrub(in: deck.field))
        XCTAssertEqual(deck.undo(), .unchanged)
        XCTAssertFalse(String(reflecting: deck.tape).contains("hunter2"))
        XCTAssertFalse(String(reflecting: deck.tape).contains("secret"))
    }

    func testFortyCheckpointsAreKept() {
        let deck = Deck()
        for index in 0..<50 { deck.put(.dictation, "Part \(index). ") }
        XCTAssertEqual(deck.tape.checkpoints.count, 40)
        XCTAssertEqual(deck.tape.checkpoints.first?.deltaText, "Part 10. ")
        XCTAssertEqual(deck.tape.currentIndex, 40)
        let whole = deck.text
        deck.move(to: 0)
        XCTAssertEqual(deck.text, (0..<10).map { "Part \($0). " }.joined())
        deck.move(to: 40)
        XCTAssertEqual(deck.text, whole)
    }

    func testHugePastesDoNotPileUp() {
        let deck = Deck()
        let paste = String(repeating: "x", count: 150_000)
        for _ in 0..<4 { deck.put(.paste, paste) }
        XCTAssertEqual(deck.tape.checkpoints.count, 2)
        XCTAssertNil(deck.put(.paste, String(repeating: "y", count: YapTapeJournalEngine.maximumRetainedBytes + 1)))
        XCTAssertTrue(deck.tape.checkpoints.isEmpty)
    }

    func testTypingWithoutEndingASentenceStaysWithinTheByteLimit() {
        let limit = YapTapeJournalEngine.maximumRetainedBytes
        let deck = Deck("Before. ")
        func typeOn(_ text: String) {
            deck.bridge.insertText(text)
            deck.tape.noteTyping(inserted: text)
            XCTAssertLessThanOrEqual(deck.tape.retainedBytes, limit)
        }
        deck.put(.dictation, String(repeating: "a", count: 150_000))
        deck.put(.dictation, String(repeating: "b", count: 150_000))
        let spoken = deck.text

        // The oldest checkpoint makes room, and the rest still undoes and redoes exactly.
        for _ in 0..<4 { typeOn(String(repeating: "é", count: 25_000)) }
        XCTAssertEqual(deck.tape.checkpoints.map { $0.deltaText.first }, ["b"])
        XCTAssertEqual(deck.tape.currentIndex, 1)
        let typed = deck.text
        deck.undo()
        XCTAssertEqual(deck.text, spoken)
        deck.redo()
        XCTAssertEqual(deck.text, typed)

        // Too much by itself: exactly at the limit is kept, one byte more is let go. The 64
        // characters the text before it is told by, all "é", count too.
        typeOn(String(repeating: "c", count: limit - 128))
        XCTAssertEqual(deck.tape.retainedBytes, limit)
        XCTAssertTrue(deck.tape.checkpoints.isEmpty)
        XCTAssertTrue(deck.tape.canUndo)
        typeOn("d")
        XCTAssertEqual(deck.tape.retainedBytes, 64)
        XCTAssertFalse(deck.tape.canUndo)
        let kept = deck.text
        XCTAssertEqual(deck.undo(), .unchanged)
        XCTAssertEqual(deck.text, kept)

        // It goes on from there, and still sees the host change the text.
        typeOn("more")
        let more = deck.text
        deck.undo()
        XCTAssertEqual(deck.text, kept)
        deck.bridge.setText("Something else")
        XCTAssertEqual(deck.redo(), .hostDiverged)
        deck.bridge.setText(kept)
        deck.redo()
        XCTAssertEqual(deck.text, more)
    }

    func testDeletingOnAndOnStaysWithinTheByteLimit() {
        let limit = YapTapeJournalEngine.maximumRetainedBytes
        let chunk = String(repeating: "x", count: 100_000)
        let deck = Deck("Start. " + String(repeating: chunk, count: 4))
        for _ in 0..<4 {
            deck.bridge.setText(String(deck.text.dropLast(chunk.count)))
            deck.tape.noteTyping(deleted: chunk, inserted: "")
            XCTAssertLessThanOrEqual(deck.tape.retainedBytes, limit)
        }
        XCTAssertEqual(deck.tape.retainedBytes, 0)
        XCTAssertEqual(deck.undo(), .unchanged)
        XCTAssertEqual(deck.text, "Start. ")
    }

    /// 440 KB in one character.
    private let overloaded = "e" + String(repeating: "\u{301}", count: 220_000)

    func testOneCharacterWithEndlessMarksStaysWithinTheByteLimit() {
        let limit = YapTapeJournalEngine.maximumRetainedBytes
        XCTAssertEqual(overloaded.count, 1)
        let deck = Deck("Before " + overloaded)
        XCTAssertEqual(deck.tape.retainedBytes, 0)
        deck.type("a")
        XCTAssertEqual(deck.tape.retainedBytes, 1)
        XCTAssertFalse(String(reflecting: deck.tape).contains("\u{301}"))

        // What cannot be told is refused, and nothing is touched: also with the field emptied.
        let typed = deck.text
        XCTAssertNotEqual(deck.undo(), .hostDiverged)
        XCTAssertEqual(deck.text, "Before " + overloaded)
        XCTAssertEqual(deck.redo(), .hostDiverged)
        XCTAssertEqual(deck.text, "Before " + overloaded)
        deck.bridge.setText("")
        XCTAssertEqual(deck.redo(), .hostDiverged)
        XCTAssertEqual(deck.text, "")
        deck.bridge.setText(typed)

        // Every way in: typed, pasted, and as the text a checkpoint is told by.
        for round in 0..<2 {
            deck.type(overloaded)
            XCTAssertLessThanOrEqual(deck.tape.retainedBytes, limit)
            deck.put(.paste, overloaded)
            XCTAssertLessThanOrEqual(deck.tape.retainedBytes, limit)
            deck.put(.dictation, "Part \(round). ")
            XCTAssertLessThanOrEqual(deck.tape.retainedBytes, limit)
        }
        for checkpoint in deck.tape.checkpoints {
            XCTAssertLessThanOrEqual(checkpoint.tailContext.utf8.count, 256)
        }
    }

    func testTheTextCheckpointsAreToldByIsCountedAndCutAtWholeCharacters() {
        let family = "👨‍👩‍👧‍👦"
        let size = family.utf8.count
        let deck = Deck(String(repeating: family, count: 100))
        let start = deck.text
        XCTAssertEqual(deck.tape.retainedBytes, 256 / size * size)
        for _ in 0..<3 { deck.put(.dictation, family) }
        XCTAssertEqual(deck.tape.checkpoints.map(\.tailContext.count), [256 / size, 256 / size, 256 / size])
        XCTAssertEqual(deck.tape.retainedBytes, 4 * (256 / size * size) + 3 * size)
        let whole = deck.text
        deck.move(to: 0)
        XCTAssertEqual(deck.text, start)
        deck.move(to: 3)
        XCTAssertEqual(deck.text, whole)
    }

    func testRedoWorksAfterDeletingMoreThanTheLimit() {
        let count = 400_001
        XCTAssertGreaterThan(count, YapTapeJournalEngine.maximumRetainedBytes)
        // At once, and on and on: what is deleted after the limit was reached can be undone.
        let deletions: [(sizes: [Int], undone: String)] = [
            ([count], "Start. "),
            (Array(repeating: 1_000, count: 400) + [1], "Start. x"),
        ]
        for (sizes, undone) in deletions {
            for syncs in [false, true] {
                let deck = Deck("Start. " + String(repeating: "x", count: count))
                deck.bridge.setText("Start. ")
                for size in sizes {
                    deck.tape.noteTyping(deleted: String(repeating: "x", count: size), inserted: "")
                    XCTAssertLessThanOrEqual(deck.tape.retainedBytes, YapTapeJournalEngine.maximumRetainedBytes)
                }
                if syncs { deck.tape.sync(deck.field) }

                deck.type("more")
                for _ in 0..<2 {
                    XCTAssertNotEqual(deck.undo(), .hostDiverged)
                    XCTAssertEqual(deck.text, undone)
                    XCTAssertNotEqual(deck.redo(), .hostDiverged)
                    XCTAssertEqual(deck.text, "Start. more")
                }
                deck.undo()
                deck.bridge.setText("Changed. ")
                XCTAssertEqual(deck.redo(), .hostDiverged)
                XCTAssertEqual(deck.text, "Changed. ")
            }
        }
    }

    func testWhatIsLeftAfterALongDeletionIsLearnedForEveryCheckpoint() {
        // Over the limit, then typing and a dictation: two checkpoints made at once.
        let long = String(repeating: "x", count: YapTapeJournalEngine.maximumRetainedBytes + 1)
        let dropped = Deck("Start. " + long)
        dropped.bridge.setText("Start. ")
        dropped.tape.noteTyping(deleted: long, inserted: "")
        dropped.type("more")
        dropped.put(.dictation, " words")

        // Within it, but further back than the journal remembers the text.
        let kept = Deck("Start. " + String(repeating: "y", count: 100))
        kept.backspace(100)
        kept.put(.dictation, "Spoken. ")

        let states = [
            (dropped, ["Start. ", "Start. more", "Start. more words"]),
            (kept, ["Start. " + String(repeating: "y", count: 100), "Start. ", "Start. Spoken. "]),
        ]
        for (deck, texts) in states {
            XCTAssertEqual(deck.tape.checkpoints.count, 2)
            for index in [1, 0, 1, 2, 0, 2] {
                XCTAssertNotEqual(deck.move(to: index), .hostDiverged)
                XCTAssertEqual(deck.text, texts[index])
            }
        }
    }

    func testRedoAfterALongDeletionDoesNotDependOnHowMuchWasTyped() {
        let long = String(repeating: "x", count: 400_001)
        for count in [1, 63, 64, 65, 200] {
            for syncs in [false, true] {
                let deck = Deck("Start. " + long)
                deck.bridge.setText("Start. ")
                deck.tape.noteTyping(deleted: long, inserted: "")
                if syncs { deck.tape.sync(deck.field) }
                let typed = String(repeating: "a", count: count)
                deck.type(typed)
                deck.put(.dictation, " Spoken.")

                for _ in 0..<2 {
                    XCTAssertNotEqual(deck.undo(), .hostDiverged)
                    XCTAssertEqual(deck.text, "Start. " + typed)
                    XCTAssertNotEqual(deck.undo(), .hostDiverged)
                    XCTAssertEqual(deck.text, "Start. ")
                    XCTAssertNotEqual(deck.redo(), .hostDiverged, "\(count)")
                    XCTAssertEqual(deck.text, "Start. " + typed)
                    XCTAssertNotEqual(deck.redo(), .hostDiverged)
                    XCTAssertEqual(deck.text, "Start. " + typed + " Spoken.")
                }

                deck.move(to: 0)
                for other in ["", "Other. "] {
                    deck.bridge.setText(other)
                    XCTAssertEqual(deck.redo(), .hostDiverged, "\(count)")
                    XCTAssertEqual(deck.text, other)
                }
            }
        }
    }

    func testAHostThatShowsOnlyTheInsertionDoesNotMakeTheFieldEmpty() {
        // One byte too large to tell the text by, and text the journal lost sight of.
        let unreadable = "a" + String(repeating: "\u{301}", count: 128)
        XCTAssertEqual(unreadable.utf8.count, 257)
        XCTAssertEqual(unreadable.count, 1)
        let long = String(repeating: "x", count: 400_001)

        for inserted in ["b", "Spoken words. ", String(repeating: "c", count: 64)] {
            for isDictated in [false, true] {
                for syncsEmpty in [false, true] {
                    let lost = Deck("Start. " + long)
                    lost.bridge.setText("Start. ")
                    lost.tape.noteTyping(deleted: long, inserted: "")
                    for deck in [Deck("Before " + unreadable), Deck(unreadable), lost] {
                        let before = deck.text
                        if syncsEmpty {
                            deck.bridge.contextWindow = 0
                            deck.tape.sync(deck.field)
                        }
                        deck.bridge.contextWindow = inserted.count
                        if isDictated {
                            deck.put(.dictation, inserted)
                        } else {
                            deck.bridge.insertText(inserted)
                            deck.tape.noteTyping(inserted: inserted)
                        }
                        XCTAssertNotEqual(deck.undo(), .hostDiverged)
                        XCTAssertEqual(deck.text, before)

                        deck.bridge.setText("")
                        XCTAssertEqual(deck.redo(), .hostDiverged)
                        XCTAssertEqual(deck.text, "")
                    }
                }
            }
        }
    }

    func testALongTextDeletedToTheStartIsKnownToBeGone() {
        for count in [10, 64, 65, 300] {
            let draft = String(repeating: "z", count: count)
            let deck = Deck(draft)
            deck.backspace(count)
            deck.put(.dictation, "Spoken. ")
            for (index, text) in [(1, ""), (2, "Spoken. "), (0, draft), (1, ""), (0, draft), (2, "Spoken. ")] {
                XCTAssertNotEqual(deck.move(to: index), .hostDiverged, "\(count)")
                XCTAssertEqual(deck.text, text)
            }

            // A host that never showed all of it: clearing the field can still be undone.
            let partly = Deck()
            partly.bridge.setText(draft)
            partly.bridge.contextWindow = count / 2
            partly.tape.reset()
            partly.tape.sync(partly.field)
            for _ in 0..<count { partly.bridge.deleteBackward() }
            for _ in 0..<count { partly.tape.noteTyping(deleted: "z", inserted: "") }
            if count > 128 {
                XCTAssertNotEqual(partly.undo(), .hostDiverged)
                XCTAssertEqual(partly.text, draft)
            }
        }
    }

    func testTheByteCountFollowsEveryChange() {
        let deck = Deck("Start. ")
        /// What is kept besides the checkpoints: the text before them and what is pending.
        func rest() -> Int {
            deck.tape.checkpoints.reduce(deck.tape.retainedBytes) {
                $0 - $1.deltaText.utf8.count - $1.removedText.utf8.count - $1.tailContext.utf8.count
            }
        }
        XCTAssertEqual(rest(), 7)
        deck.type("né")
        XCTAssertEqual(rest(), 7 + 3)
        deck.backspace()
        XCTAssertEqual(rest(), 7 + 1)
        // Deleted as another spelling of the same character than it was typed in.
        deck.type("e\u{301}")
        XCTAssertEqual(rest(), 7 + 4)
        deck.tape.noteTyping(deleted: "\u{e9}", inserted: "")
        deck.bridge.deleteBackward()
        XCTAssertEqual(rest(), 7 + 1)
        deck.backspace(3)
        XCTAssertEqual(rest(), 7 + 2)
        for word in ["these ", "wêre ", "swiped "] { deck.put(.swipeBurst, word) }
        XCTAssertEqual(deck.tape.checkpoints.map(\.label), ["Typing", "Swipe"])
        XCTAssertEqual(rest(), 7)
        deck.put(.stretch, "swipeeed ", replacing: "swiped ")
        deck.undo()
        deck.undo()
        XCTAssertEqual(rest(), 7)
        deck.type("x")
        XCTAssertEqual(deck.tape.checkpoints.count, 1)
        XCTAssertEqual(rest(), 7 + 1)
        // The oldest go, and the text before them is a full tail.
        for index in 0..<60 { deck.put(.dictation, "Part \(index). ") }
        XCTAssertEqual(deck.tape.checkpoints.count, 40)
        XCTAssertEqual(rest(), 64)
        deck.tape.reset()
        XCTAssertEqual(deck.tape.retainedBytes, 0)
    }

    func testTheButtonsGoFiveStepsBackAndAllTheWayForward() {
        let deck = Deck()
        for index in 0..<8 { deck.put(.dictation, "\(index). ") }
        let whole = deck.text
        XCTAssertFalse(deck.tape.canRedo)
        for _ in 0..<5 { XCTAssertNotEqual(deck.undo(), .unchanged) }
        XCTAssertEqual(deck.text, "0. 1. 2. ")
        XCTAssertFalse(deck.tape.canUndo)
        XCTAssertEqual(deck.undo(), .unchanged)
        for _ in 0..<5 { XCTAssertNotEqual(deck.redo(), .unchanged) }
        XCTAssertEqual(deck.text, whole)
        XCTAssertEqual(deck.redo(), .unchanged)
    }

    func testTypingAfterUndoForgetsWhatWasUndone() {
        let deck = Deck()
        deck.put(.dictation, "One. ")
        deck.put(.dictation, "Two. ")
        deck.undo()
        deck.type("x")
        XCTAssertFalse(deck.tape.canRedo)
        deck.undo()
        XCTAssertEqual(deck.text, "One. ")
        deck.redo()
        XCTAssertEqual(deck.text, "One. x")
    }

    func testDeletingIntoACheckpointCanBeUndone() {
        let deck = Deck()
        deck.put(.dictation, "One two three")
        deck.backspace(5)
        deck.type("four. ")
        deck.undo()
        XCTAssertEqual(deck.text, "One two three")
        deck.undo()
        XCTAssertEqual(deck.text, "")
        deck.move(to: 2)
        XCTAssertEqual(deck.text, "One two four. ")
    }

    func testSwipesInARowAreOneCheckpoint() {
        let deck = Deck()
        for word in ["these ", "were ", "swiped "] { deck.put(.swipeBurst, word) }
        XCTAssertEqual(deck.tape.checkpoints.map(\.deltaText), ["these were swiped "])
        deck.type("x")
        deck.put(.swipeBurst, "again ")
        XCTAssertEqual(deck.tape.checkpoints.map(\.label), ["Swipe", "Typing", "Swipe"])
    }

    func testWhatEndsASentence() {
        XCTAssertTrue(YapTapeJournalEngine.endsSentence(typing: " ", after: "Done."))
        XCTAssertTrue(YapTapeJournalEngine.endsSentence(typing: " ", after: "“Done?”"))
        XCTAssertTrue(YapTapeJournalEngine.endsSentence(typing: "\n", after: "Done"))
        XCTAssertTrue(YapTapeJournalEngine.endsSentence(typing: ". ", after: "Done"))
        XCTAssertFalse(YapTapeJournalEngine.endsSentence(typing: " ", after: "Done. "))
        XCTAssertFalse(YapTapeJournalEngine.endsSentence(typing: " ", after: "Done"))
        XCTAssertFalse(YapTapeJournalEngine.endsSentence(typing: ".", after: "Done"))
        XCTAssertFalse(YapTapeJournalEngine.endsSentence(typing: "\n", after: ""))
    }

    // MARK: - Stretch

    private func stretched(_ word: String, by count: Int) -> String? {
        guard var engine = YapStretchWordEngine(word: word) else { return nil }
        return engine.update(dx: Double(count) * 12).text
    }

    func testEachWordIsHeldWhereItIsSaid() {
        let expected = [
            "so": "soooo", "no": "noooo", "NO": "NOOOO", "yes": "yessss", "?": "????", "!": "!!!!",
            "wait": "waaaait", "nice": "niiiice", "hey": "heyyyy", "hmm": "hmmmmm", "shh": "shhhhh",
            "you": "youuuu", "love": "loooove", "the": "theeee", "oh": "ohhhh", "yeah": "yeahhhh",
            "quick": "quiiiick", "Ok": "Ooook", "OK": "OOOOK", "I": "IIII", "don't": "doooon't",
            "what?": "what????", "wait...": "wait......", "café": "caféééé", "😂": "😂😂😂😂", "why": "whyyyy"
        ]
        for (word, long) in expected {
            XCTAssertEqual(stretched(word, by: 3), long, word)
        }
    }

    func testSomeThingsAreNotStretched() {
        for word in ["", " ", "two words", "100", "b4", "'", "“”"] {
            XCTAssertNil(YapStretchWordEngine(word: word), word)
        }
    }

    func testDraggingBackShrinksToTheWordItWas() throws {
        var engine = try XCTUnwrap(YapStretchWordEngine(word: "wait"))
        var shown = "wait"
        for dx in [0.0, 11, 12, 30, 60, 144, 90, 36, 12, 5, 0] {
            let update = engine.update(dx: dx)
            shown = String(shown.dropLast(update.deleteBackwardCount)) + update.insertText
            XCTAssertEqual(shown, update.text, "\(dx)")
        }
        XCTAssertEqual(shown, "wait")
        XCTAssertEqual(engine.extraCount, 0)
        XCTAssertFalse(engine.commit().autocorrectExempt)
        XCTAssertEqual(engine.update(dx: -80).text, "wait")
    }

    func testOneTickForEachCharacterEitherWay() throws {
        var engine = try XCTUnwrap(YapStretchWordEngine(word: "so"))
        XCTAssertEqual(
            engine.update(dx: 12),
            YapStretchUpdate(text: "soo", extraCount: 1, tickCount: 1, deleteBackwardCount: 0, insertText: "o")
        )
        XCTAssertEqual(engine.update(dx: 13).tickCount, 0)
        XCTAssertTrue(engine.update(dx: 11.5).isUnchanged, "The edge does not rattle")
        XCTAssertEqual(engine.update(dx: 49).tickCount, 3)
        XCTAssertEqual(
            engine.update(dx: 24),
            YapStretchUpdate(text: "sooo", extraCount: 2, tickCount: 2, deleteBackwardCount: 2, insertText: "")
        )
        XCTAssertEqual(engine.update(dx: .nan).tickCount, 0)
        XCTAssertEqual(engine.update(dx: 0).tickCount, 2)
    }

    func testTwelveCharactersAreTheMost() throws {
        var engine = try XCTUnwrap(YapStretchWordEngine(word: "so"))
        let update = engine.update(dx: 10_000)
        XCTAssertEqual(update.extraCount, 12)
        XCTAssertEqual(update.tickCount, 12)
        XCTAssertEqual(update.text, "so" + String(repeating: "o", count: 12))
        XCTAssertEqual(engine.update(dx: .greatestFiniteMagnitude).tickCount, 0)
    }

    func testAStretchedWordIsLeftAloneByAutocorrect() throws {
        var engine = try XCTUnwrap(YapStretchWordEngine(word: "so"))
        _ = engine.update(dx: 24)
        XCTAssertEqual(
            engine.commit(),
            YapStretchCommit(originalWord: "so", text: "sooo", extraCount: 2, autocorrectExempt: true)
        )
    }

    // MARK: - Stride

    /// Feeds `seconds` of motion at 25 Hz and returns every posture passed through.
    @discardableResult
    private func feed(
        _ engine: inout YapStridePostureEngine, from start: TimeInterval, seconds: Double,
        amplitude: Double = 0, frequency: Double = 2, flat: Bool = false, radius: Double? = nil
    ) -> [YapStridePosture] {
        var passed = [engine.posture]
        for index in 0..<Int(seconds * 25) {
            let time = start + Double(index) / 25
            if let radius, index % 10 == 0 {
                engine.ingest(YapTouchRadiusSample(majorRadius: radius, timestamp: time))
            }
            let bounce = amplitude * sin(2 * .pi * frequency * time)
            let gravity = flat ? (0.0, 0.0, -1.0) : (0.0, -0.8, -0.6)
            engine.ingest(YapMotionSample(
                accelX: 0, accelY: bounce * gravity.1, accelZ: bounce * gravity.2,
                gravityX: gravity.0, gravityY: gravity.1, gravityZ: gravity.2, timestamp: time
            ))
            if engine.posture != passed.last { passed.append(engine.posture) }
        }
        return passed
    }

    func testWalkingIsNoticedAndForgiven() {
        for frequency in [1.6, 2.0, 2.5, 2.9] {
            var engine = YapStridePostureEngine()
            XCTAssertEqual(feed(&engine, from: 0, seconds: 8, amplitude: 0.2, frequency: frequency), [.standingThumb, .walking])
            XCTAssertEqual(engine.adjustment.hitboxSliverMultiplier, 1.35)
            XCTAssertEqual(engine.adjustment.autocorrectLooseness, 0.25)
            XCTAssertEqual(engine.adjustment.offsetProfile, .thumb)
            XCTAssertEqual(engine.gaitBandVariance, 0.02, accuracy: 0.006, "\(frequency) Hz")
        }
    }

    func testStandingStillOrSwayingOrShakingIsNotWalking() {
        for (amplitude, frequency) in [(0.0, 2.0), (0.02, 2.0), (0.2, 0.4), (0.2, 7.0)] {
            var engine = YapStridePostureEngine()
            XCTAssertEqual(feed(&engine, from: 0, seconds: 8, amplitude: amplitude, frequency: frequency), [.standingThumb])
            XCTAssertEqual(engine.adjustment, .normal)
            XCTAssertEqual(engine.adjustment.hitboxSliverMultiplier, 1)
            XCTAssertEqual(engine.adjustment.autocorrectLooseness, 0)
        }
    }

    func testWalkingDoesNotChatter() {
        var engine = YapStridePostureEngine()
        // Between the two thresholds: not enough to begin walking...
        XCTAssertEqual(feed(&engine, from: 0, seconds: 6, amplitude: 0.055), [.standingThumb])
        feed(&engine, from: 6, seconds: 6, amplitude: 0.2)
        XCTAssertEqual(engine.posture, .walking)
        // ...and not enough to stop.
        XCTAssertEqual(feed(&engine, from: 12, seconds: 10, amplitude: 0.055), [.walking])
        // One step missed at a curb is still a walk.
        XCTAssertEqual(feed(&engine, from: 22, seconds: 0.8), [.walking])
        XCTAssertEqual(feed(&engine, from: 22.8, seconds: 4, amplitude: 0.2), [.walking])
        XCTAssertEqual(feed(&engine, from: 26.8, seconds: 8), [.walking, .standingThumb])
    }

    func testFlatWithSmallTouchesIsAFingertipOnADesk() {
        var engine = YapStridePostureEngine()
        XCTAssertEqual(feed(&engine, from: 0, seconds: 6, flat: true, radius: 14), [.standingThumb, .deskFingertip])
        XCTAssertEqual(engine.adjustment.offsetProfile, .fingertip)
        XCTAssertEqual(engine.adjustment.hitboxSliverMultiplier, 1)
        // Radii between the two thresholds, and then none at all, change nothing.
        XCTAssertEqual(feed(&engine, from: 6, seconds: 6, flat: true, radius: 25), [.deskFingertip])
        XCTAssertEqual(feed(&engine, from: 12, seconds: 20, flat: true), [.deskFingertip])
        // Picked up.
        XCTAssertEqual(feed(&engine, from: 32, seconds: 6, radius: 30), [.deskFingertip, .standingThumb])
        XCTAssertEqual(engine.adjustment.offsetProfile, .thumb)
    }

    func testADeskNeedsBothFlatnessAndSmallTouches() {
        var thumbs = YapStridePostureEngine()
        XCTAssertEqual(feed(&thumbs, from: 0, seconds: 6, flat: true, radius: 32), [.standingThumb])
        var tilted = YapStridePostureEngine()
        XCTAssertEqual(feed(&tilted, from: 0, seconds: 6, flat: false, radius: 14), [.standingThumb])
        var untouched = YapStridePostureEngine()
        XCTAssertEqual(feed(&untouched, from: 0, seconds: 6, flat: true), [.standingThumb])
    }

    func testReadingsThatAreNotNumbersChangeNothing() {
        var engine = YapStridePostureEngine()
        feed(&engine, from: 0, seconds: 6, amplitude: 0.2)
        let before = engine.adjustment
        for bad in [Double.nan, .infinity, -.infinity] {
            for field in 0..<7 {
                var values = [0.1, 0.1, 0.1, 0, -0.8, -0.6, 6.0]
                values[field] = bad
                engine.ingest(YapMotionSample(
                    accelX: values[0], accelY: values[1], accelZ: values[2],
                    gravityX: values[3], gravityY: values[4], gravityZ: values[5], timestamp: values[6]
                ))
            }
            engine.ingest(YapTouchRadiusSample(majorRadius: bad, timestamp: 6))
            engine.ingest(YapTouchRadiusSample(majorRadius: 10, timestamp: bad))
        }
        XCTAssertEqual(engine.adjustment, before)
        XCTAssertEqual(feed(&engine, from: 6, seconds: 3, amplitude: 0.2), [.walking])
        XCTAssertTrue(engine.gaitBandVariance.isFinite)

        // Enormous but finite, and a clock that jumps far ahead and back.
        engine.ingest(YapMotionSample(
            accelX: .greatestFiniteMagnitude, accelY: 0, accelZ: 0,
            gravityX: .greatestFiniteMagnitude, gravityY: 0, gravityZ: 0, timestamp: 1e15
        ))
        XCTAssertEqual(feed(&engine, from: 9, seconds: 8), [.walking, .standingThumb])
        XCTAssertTrue(engine.gaitBandVariance.isFinite)
    }

    // MARK: - Sources

    func testTheSourcesImportFoundationOnly() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Keyboard/TactileCraft", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.count, 5)
        for file in files {
            let imports = try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: .newlines).filter { $0.contains("import ") && !$0.contains("//") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
        }
    }
}
