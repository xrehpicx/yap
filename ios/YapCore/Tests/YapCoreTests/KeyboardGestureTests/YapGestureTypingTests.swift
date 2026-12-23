import CoreGraphics
import XCTest
@testable import YapCore

/// The sliding gestures from finger to text: the touch arbiter, the glide decoder and the
/// typing coordinator together, wired as the key deck wires them (`YapGestureRig`).
final class YapGestureTypingTests: XCTestCase {
    // MARK: - Space slide

    func testSlidingSpaceMovesTheCursorWithoutTypingASpace() {
        let rig = YapGestureRig(text: "hello world")
        rig.down(1, key: .space, time: 0)
        // 10 pt to become the slide, then 8.5 pt for every character: 4 characters left.
        rig.slide(1, key: .space, byX: -10, time: 0.02)
        XCTAssertTrue(rig.arbiter.isTrackpadActive, "20 ms after the finger landed")
        rig.slide(1, key: .space, byX: -10 - 34, time: 0.10)
        XCTAssertEqual(rig.bridge.cursorGraphemeOffset, 7)
        // And back to the right, two.
        rig.slide(1, key: .space, byX: -10 - 17, time: 0.20)
        XCTAssertEqual(rig.bridge.cursorGraphemeOffset, 9)
        rig.up(1, time: 0.3)
        XCTAssertEqual(rig.text, "hello world", "no space was typed")
        XCTAssertEqual(rig.bridge.textBeforeCursor, "hello wor")

        // The next key types at the new place.
        rig.tap(1, "x", time: 0.5)
        XCTAssertEqual(rig.text, "hello worxld")
    }

    func testTheSlidingCursorKeepsPaceWithTheFingerAtAnySpeed() {
        // The same 85 pt, crawled and flicked: ten characters both times.
        for step in [0.200, 0.004] {
            let rig = YapGestureRig(text: String(repeating: "abcdefghij", count: 3))
            rig.down(1, key: .space, time: 0)
            rig.slide(1, key: .space, byX: -10, time: 0.01)
            var time = 0.01
            for travelled in stride(from: 5, through: 85, by: 5) {
                time += step
                rig.slide(1, key: .space, byX: -10 - CGFloat(travelled), time: time)
            }
            XCTAssertEqual(rig.bridge.cursorGraphemeOffset, 20, "a move every \(step) s")
            rig.up(1, time: time + 0.1)
        }
        XCTAssertEqual(YapTrackpadEngine.slidePointsPerCharacter, 8.5)
        // The held Space still speeds up with the finger, as it did.
        XCTAssertEqual(YapTrackpadEngine.pointsPerCharacter(velocity: 50), 10)
        XCTAssertEqual(YapTrackpadEngine.pointsPerCharacter(velocity: 900), 3.5)
    }

    func testTheSlidingCursorStepsOverAnEmojiWhole() {
        let rig = YapGestureRig(text: "ok 👍🏽 yes")
        rig.down(1, key: .space, time: 0)
        rig.slide(1, key: .space, byX: -10, time: 0.02)
        rig.slide(1, key: .space, byX: -10 - 8.5 * 5, time: 0.2)
        XCTAssertEqual(rig.bridge.textBeforeCursor, "ok ")
        XCTAssertEqual(rig.bridge.textAfterCursor, "👍🏽 yes")
        rig.up(1, time: 0.3)
    }

    func testAQuickTapOnSpaceTypesASpaceAndTheHoldStillWorks() {
        let rig = YapGestureRig(text: "hi")
        rig.down(1, key: .space, time: 0)
        rig.slide(1, key: .space, byX: 5, y: 2, time: 0.02)
        rig.up(1, time: 0.05)
        XCTAssertEqual(rig.text, "hi ")

        // Held still for 380 ms, then moved: the trackpad of before.
        rig.down(1, key: .space, time: 1)
        rig.tick(1.38)
        XCTAssertTrue(rig.arbiter.isTrackpadActive)
        rig.slide(1, key: .space, byX: -30, time: 1.6)
        rig.up(1, time: 1.8)
        XCTAssertEqual(rig.text, "hi ", "and still no second space")
        XCTAssertLessThan(rig.bridge.cursorGraphemeOffset, 3)
    }

    // MARK: - Delete swipe

    func testSwipingLeftFromDeleteTakesOutWholeWords() {
        let rig = YapGestureRig(text: "the quick brown fox")
        rig.down(1, key: .delete, time: 0)
        XCTAssertEqual(rig.text, "the quick brown fo", "the key deletes as it goes down, as ever")
        rig.sweep(1, words: 1, time: 0.02)
        XCTAssertEqual(rig.text, "the quick brown ", "the rest of the word it started on")
        rig.sweep(1, words: 1, time: 0.04)
        XCTAssertEqual(rig.text, "the quick ")
        rig.sweep(1, words: 1, time: 0.06)
        XCTAssertEqual(rig.text, "the ")
        XCTAssertEqual(rig.sweepTicks, 3, "one tick for each word")
        rig.up(1, time: 0.3)
        XCTAssertEqual(rig.text, "the ")
        XCTAssertEqual(rig.coordinator.shadowEngine.shadow.tail, "the ")
    }

    func testSlidingBackRightRestoresTheWordsLastOutFirstIn() {
        let rig = YapGestureRig(text: "the quick brown fox")
        rig.down(1, key: .delete, time: 0)
        rig.sweep(1, words: 3, time: 0)
        XCTAssertEqual(rig.text, "the ")
        // One step back: the last word taken returns first.
        rig.sweep(1, words: -1, time: 0.10)
        XCTAssertEqual(rig.text, "the quick ")
        rig.sweep(1, words: -1, time: 0.12)
        XCTAssertEqual(rig.text, "the quick brown ")
        XCTAssertEqual(rig.restoreTaps, 2)
        // Forward again takes it again, and back again restores it again.
        rig.sweep(1, words: 1, time: 0.14)
        XCTAssertEqual(rig.text, "the quick ")
        rig.sweep(1, words: -1, time: 0.16)
        XCTAssertEqual(rig.text, "the quick brown ")
        // All the way back: the text is as the finger found it, the first letter too.
        rig.sweep(1, words: -1, time: 0.18)
        XCTAssertEqual(rig.text, "the quick brown fox")
        rig.up(1, time: 0.4)
        XCTAssertEqual(rig.text, "the quick brown fox")
        // Nothing was taken in the end, so there is nothing to offer back.
        XCTAssertNil(rig.bar.restoreCandidate)
        XCTAssertNil(rig.coordinator.pinnedQuickType)
    }

    func testLiftingOffersTheSweptTextBackInOneTap() {
        let rig = YapGestureRig(text: "see you at the meeting tomorrow")
        rig.coordinator.quickTypeMode = .deferred
        rig.down(1, key: .delete, time: 0)
        rig.sweep(1, words: 3, time: 0.04)
        XCTAssertEqual(rig.text, "see you at ")
        // While the finger is down there is no pill: sliding back is the undo.
        XCTAssertNil(rig.coordinator.pinnedQuickType)
        rig.up(1, time: 0.3)

        // The pill, at once, with no bar worked out on any queue.
        let pill = rig.results.last?.pinnedQuickType?.restoreCandidate
        XCTAssertEqual(pill?.kind, .restoreDeleted)
        XCTAssertEqual(pill?.text, "the meeting tomorrow")
        XCTAssertEqual(pill?.displayText, "Undo “the meeting tomor…”")
        XCTAssertEqual(rig.bar.restoreCandidate, pill)
        XCTAssertTrue(rig.bar.isPinned)
        XCTAssertEqual(rig.bar.primary, pill, "alone, in the middle of the bar")
        XCTAssertNil(rig.bar.verbatim)
        XCTAssertNil(rig.bar.secondary)
        // It stays while the host calls back and the idle look runs.
        rig.coordinator.handleIdle(now: 0.8)
        XCTAssertEqual(rig.coordinator.pinnedQuickType?.restoreCandidate, pill)
        // A bar that arrives from the queue for the same text does not cover it.
        XCTAssertTrue(rig.coordinator.publishQuickType(
            YapQuickTypeBarState(primary: YapQuickTypeCandidate(text: "the", kind: .nextWord)),
            forGeneration: rig.coordinator.editGeneration
        ))
        XCTAssertEqual(rig.bar.restoreCandidate, pill)

        let result = rig.tapBar(slot: 1, time: 1.0)
        XCTAssertEqual(result.events, [.sweepUndone])
        XCTAssertEqual(rig.text, "see you at the meeting tomorrow")
        XCTAssertEqual(rig.bridge.insertCallCount, 1, "one insert puts it all back")
        // Used once, and gone.
        XCTAssertNil(rig.coordinator.pinnedQuickType)
        XCTAssertFalse(rig.bar.isPinned)
        XCTAssertTrue(rig.tapBar(slot: 1, time: 1.2).contains(.ignored))
        XCTAssertEqual(rig.text, "see you at the meeting tomorrow")
    }

    func testThePillGoesWithTheNextEditOrCursorMove() {
        func swept() -> YapGestureRig {
            let rig = YapGestureRig(text: "one two three")
            rig.down(1, key: .delete, time: 0)
            rig.sweep(1, words: 2, time: 0.06)
            rig.up(1, time: 0.2)
            XCTAssertEqual(rig.text, "one ")
            XCTAssertEqual(rig.bar.restoreCandidate?.text, "two three")
            return rig
        }
        // A letter.
        let typed = swept()
        typed.tap(1, "x", time: 1)
        XCTAssertNil(typed.coordinator.pinnedQuickType)
        XCTAssertNil(typed.bar.restoreCandidate)
        XCTAssertEqual(typed.text, "one x")

        // Another Delete.
        let deleted = swept()
        deleted.tap(1, key: .delete, time: 1)
        XCTAssertNil(deleted.coordinator.pinnedQuickType)
        XCTAssertEqual(deleted.text, "one")

        // The cursor, moved by a tap in the field: a pill for another place would put
        // the words back in the wrong one.
        let moved = swept()
        moved.bridge.moveCursor(toGraphemeOffset: 1)
        moved.coordinator.handleHostCallback(now: 1)
        XCTAssertNil(moved.coordinator.pinnedQuickType)
        XCTAssertTrue(moved.tapBar(slot: 1, time: 1.1).contains(.ignored))
        XCTAssertEqual(moved.text, "one ")

        // The keyboard going away forgets it, like everything typed.
        let gone = swept()
        gone.coordinator.handleDisappear()
        XCTAssertNil(gone.coordinator.pinnedQuickType)
    }

    func testASweepTakesPunctuationEmojiAndNewlinesOneRunAtATime() {
        let rig = YapGestureRig(text: "wait... really?\nyes 👍 ok")
        rig.down(1, key: .delete, time: 0)
        var steps: [String] = [rig.text]
        for step in 0..<8 {
            rig.sweep(1, words: 1, time: 0.02 * Double(step))
            steps.append(rig.text)
        }
        XCTAssertEqual(steps, [
            "wait... really?\nyes 👍 o",
            "wait... really?\nyes 👍 ",
            "wait... really?\nyes ",
            "wait... really?\n",
            "wait... really?",
            "wait... really",
            "wait... ",
            "wait",
            ""
        ])
        // And every one of them comes back.
        rig.sweep(1, words: -8, time: 0.2)
        XCTAssertEqual(rig.text, "wait... really?\nyes 👍 ok")
        rig.up(1, time: 1.1)
    }

    func testSwipingPastTheStartOfTheTextAndBackLosesNothing() {
        let rig = YapGestureRig(text: "hi there")
        rig.down(1, key: .delete, time: 0)
        // Far more steps than there are words.
        rig.sweep(1, words: 7, time: 0)
        XCTAssertEqual(rig.text, "")
        XCTAssertEqual(rig.sweepTicks, 2, "only the steps that found a word are felt")
        // The way back answers at once, however far the finger went.
        rig.sweep(1, words: -1, time: 0.2)
        XCTAssertEqual(rig.text, "hi ")
        rig.sweep(1, words: -3, time: 0.22)
        XCTAssertEqual(rig.text, "hi there")
        XCTAssertEqual(rig.restoreTaps, 2)
        // And so does the way on again.
        rig.sweep(1, words: 1, time: 0.28)
        XCTAssertEqual(rig.text, "hi ")
        rig.up(1, time: 0.6)
    }

    func testReedsStepsArePlacesAndTheEmptyOnesAreWalkedBackFirst() {
        let bridge = YapInMemoryTextBridge(text: "hi there")
        let coordinator = YapTypingSessionCoordinator(bridge: bridge, spellChecker: MockSpellChecker())
        coordinator.handleBackspaceSweepBegan(now: 0)
        for _ in 0..<4 { coordinator.handleBackspaceSweepDelete(now: 0.1) }
        XCTAssertEqual(bridge.text, "")
        for text in ["", "", "hi ", "hi there"] {
            coordinator.handleBackspaceSweepRestore(now: 0.2)
            XCTAssertEqual(bridge.text, text)
        }
    }

    func testAHeldDeleteThatIsThenSweptGivesBackWhatItsRepeatTookToo() {
        let rig = YapGestureRig(text: "alpha beta gamma")
        rig.down(1, key: .delete, time: 0)
        // Held: the repeat takes two more letters.
        rig.tick(0.50)
        XCTAssertEqual(rig.text, "alpha beta ga")
        rig.sweep(1, words: 2, time: 0.51)
        XCTAssertEqual(rig.text, "alpha ")
        rig.up(1, time: 0.7)
        XCTAssertEqual(rig.bar.restoreCandidate?.text, "beta gamma")
        rig.tapBar(slot: 1, time: 1)
        XCTAssertEqual(rig.text, "alpha beta gamma")
    }

    func testATapAndAHoldOnDeleteDeleteAsTheyDid() {
        let rig = YapGestureRig(text: "hello")
        rig.tap(1, key: .delete, time: 0)
        XCTAssertEqual(rig.text, "hell")
        XCTAssertNil(rig.coordinator.pinnedQuickType)
        rig.down(1, key: .delete, time: 1)
        rig.tick(1.6)
        rig.up(1, time: 1.62)
        XCTAssertEqual(rig.text, "", "one on the way down, then the repeat")
        XCTAssertNil(rig.coordinator.pinnedQuickType)
    }

    func testNothingIsSweptWhereNothingTypedIsRemembered() {
        // A password: the words would have to be kept to be given back.
        let secure = YapGestureRig(text: "", traits: YapTextFieldTraits(isSecureTextEntry: true))
        secure.bridge.setText("correct horse battery")
        secure.coordinator.handleHostCallback(now: 0)
        XCTAssertTrue(secure.coordinator.handleBackspaceSweepBegan(now: 1).contains(.ignored))
        XCTAssertTrue(secure.coordinator.handleBackspaceSweepDelete(now: 1.1).contains(.ignored))
        XCTAssertEqual(secure.text, "correct horse battery")
        secure.coordinator.handleBackspaceSweepEnded(now: 1.2)
        XCTAssertNil(secure.coordinator.pinnedQuickType)
    }

    func testASweepNeverDeletesTextTheHostDoesNotShow() {
        // A host that reports no text before the cursor, and nothing typed yet to go on.
        let host = StaleHostBridge(text: "some words here")
        host.reporting = .nilContext
        let coordinator = YapTypingSessionCoordinator(bridge: host, spellChecker: MockSpellChecker(), now: 0)
        coordinator.handleBackspaceSweepBegan(now: 1)
        XCTAssertTrue(coordinator.handleBackspaceSweepDelete(now: 1.1).contains(.ignored))
        XCTAssertEqual(host.text, "some words here")
        coordinator.handleBackspaceSweepEnded(now: 1.2)
        XCTAssertNil(coordinator.pinnedQuickType)
    }

    func testTheUndoPillSaysWhatItPutsBack() {
        XCTAssertEqual(YapTypingSessionCoordinator.sweepUndoLabel(for: "fox"), "Undo “fox”")
        XCTAssertEqual(YapTypingSessionCoordinator.sweepUndoLabel(for: "brown fox "), "Undo “brown fox”")
        XCTAssertEqual(YapTypingSessionCoordinator.sweepUndoLabel(for: "one\ntwo"), "Undo “one two”")
        let long = YapTypingSessionCoordinator.sweepUndoLabel(for: "the meeting tomorrow at nine in the morning")
        XCTAssertEqual(long, "Undo “the meeting tomor…”")
        XCTAssertLessThanOrEqual(long.count, "Undo “”".count + YapTypingSessionCoordinator.sweepUndoLabelLimit)
    }

    // MARK: - Glide

    func testGlidedWordsAreTypedWithTheSpacesBetweenThem() {
        let rig = YapGestureRig()
        var time = 0.0
        for word in ["hello", "world"] {
            let effects = rig.glide(word, from: time)
            XCTAssertTrue(effects.hasGlideBegan, word)
            XCTAssertTrue(effects.hasGlideEnded, word)
            XCTAssertFalse(effects.hasCommit, "the arbiter types nothing of its own for a glide")
            time += 1
        }
        XCTAssertEqual(rig.text, "Hello world")
        XCTAssertEqual(rig.results.filter { $0.contains(.glideInserted) }.count, 2)
    }

    func testEveryNamedWordGlidesThroughTheWholeKeyboard() {
        let words = YapGlideDecoderTests.namedWords
        let rig = YapGestureRig()
        var time = 0.0
        for word in words {
            rig.glide(word, from: time, seed: 21)
            time += 1
        }
        XCTAssertEqual(rig.text, "Hello the meeting tomorrow thanks keyboard quick swipe apple world")
    }

    func testTheSpaceBeforeAGlidedWordGoesOnlyWhereOneBelongs() {
        func glided(after text: String) -> String {
            let rig = YapGestureRig(text: text)
            rig.glide("world", from: 0)
            return rig.text
        }
        XCTAssertEqual(glided(after: ""), "World", "the start of the field")
        XCTAssertEqual(glided(after: "hello"), "hello world", "after a word")
        XCTAssertEqual(glided(after: "hello "), "hello world", "not a second one")
        XCTAssertEqual(glided(after: "hello,"), "hello, world", "after a comma")
        XCTAssertEqual(glided(after: "Hello."), "Hello. World", "after a full stop, and a capital")
        XCTAssertEqual(glided(after: "(hello)"), "(hello) world", "after a closing bracket")
        XCTAssertEqual(glided(after: "hello ("), "hello (world", "not after an opening one")
        XCTAssertEqual(glided(after: "say “"), "say “world", "nor after an opening quote")
        XCTAssertEqual(glided(after: "said ”"), "said ” world")
        XCTAssertEqual(glided(after: "line\n"), "line\nWorld", "nor after a new line")
        XCTAssertEqual(glided(after: "nice 👍"), "nice 👍 world", "after an emoji")
        XCTAssertEqual(glided(after: "well-"), "well-world", "a hyphen joins")
        XCTAssertEqual(glided(after: "#"), "#world")
        XCTAssertEqual(glided(after: "100%"), "100% world")

        XCTAssertTrue(YapTypingSessionCoordinator.needsSpaceBeforeWord(after: "it's"))
        XCTAssertTrue(YapTypingSessionCoordinator.needsSpaceBeforeWord(after: "\"quoted\""))
        XCTAssertFalse(YapTypingSessionCoordinator.needsSpaceBeforeWord(after: "said \""))
        XCTAssertFalse(YapTypingSessionCoordinator.needsSpaceBeforeWord(after: ""))
        XCTAssertFalse(YapTypingSessionCoordinator.needsSpaceBeforeWord(after: "a\t"))
    }

    func testTheBarGoesOnToTheNextWordAsSoonAsOneIsSwiped() {
        for mode in [YapTypingSessionCoordinator.QuickTypeMode.inline, .deferred] {
            let rig = YapGestureRig(text: "this is a")
            let coordinator = rig.coordinator
            coordinator.quickTypeMode = mode
            let result = coordinator.handleGlide(candidates: ["lot", "loot", "lit"], now: 1)
            XCTAssertEqual(rig.text, "this is a lot", "no space goes in for it")
            XCTAssertNil(result.pinnedQuickType)
            if mode == .deferred {
                // As the keyboard asks for it: from another queue, with what is handed out.
                let request = coordinator.quickTypeRequest!
                XCTAssertTrue(coordinator.publishQuickType(
                    coordinator.corrector.barState(in: request), forGeneration: coordinator.editGeneration
                ))
            }
            let bar = coordinator.quickType
            XCTAssertEqual(bar.slots.compactMap { $0?.kind }, [.nextWord, .nextWord, .nextWord])
            XCTAssertEqual([bar.primary?.text, bar.secondary?.text, bar.verbatim?.text], ["of", "more", "to"])
            XCTAssertFalse(bar.isPinned)
            // Just what Space would have brought.
            let spaced = YapGestureRig(text: "this is a lot ")
            XCTAssertEqual(bar, spaced.bar)
            XCTAssertEqual(rig.text, "this is a lot")
        }
    }

    func testNextWordsCanBeTappedOneAfterAnotherStraightAfterASwipe() {
        for mode in [YapTypingSessionCoordinator.QuickTypeMode.inline, .deferred] {
            let rig = YapGestureRig(text: "this is a")
            let coordinator = rig.coordinator
            coordinator.quickTypeMode = mode
            coordinator.handleGlide(candidates: ["lot", "loot"], now: 1)
            coordinator.handleHostCallback(now: 1.01)
            coordinator.refreshQuickType()
            XCTAssertEqual(rig.tapBar(slot: 1, time: 2).events, [.suggestionAccepted])
            XCTAssertEqual(rig.text, "this is a lot of ")
            coordinator.refreshQuickType()
            XCTAssertEqual(rig.tapBar(slot: 1, time: 3).events, [.suggestionAccepted])
            XCTAssertEqual(rig.text, "this is a lot of the ")
            // The swipe is long past: Delete is a Delete, and another swipe needs no space.
            coordinator.handleGlide(candidates: ["day"], now: 4)
            coordinator.handleHostCallback(now: 4.01)
            XCTAssertEqual(rig.text, "this is a lot of the day")
        }
        // Yap's own space goes again where a mark follows.
        let marked = YapGestureRig(text: "a")
        marked.coordinator.handleGlide(candidates: ["lot"], now: 1)
        marked.coordinator.handleHostCallback(now: 1.01)
        marked.tapBar(slot: 2, time: 2)
        XCTAssertEqual(marked.text, "a lot more ")
        marked.tap(1, key: .layerToggle, time: 3)
        marked.tap(1, ".", time: 3.2)
        XCTAssertEqual(marked.text, "a lot more.")
    }

    func testBackspaceAfterASwipeOffersTheOtherWordsItCouldHaveBeen() {
        for mode in [YapTypingSessionCoordinator.QuickTypeMode.inline, .deferred] {
            let rig = YapGestureRig(text: "see you")
            rig.coordinator.quickTypeMode = mode
            rig.coordinator.handleGlide(candidates: ["tomorrow", "tomato", "to"], now: 1)
            rig.coordinator.handleHostCallback(now: 1.01)
            let undone = rig.coordinator.handleBackspaceDown(now: 2)
            rig.coordinator.handleHostCallback(now: 2.01)
            rig.coordinator.handleBackspaceUp(now: 2.05)
            XCTAssertEqual(undone.events, [.undidGlide])
            XCTAssertEqual(rig.text, "see you ")
            // At once, and without the one that was wrong. The likelier in the middle.
            XCTAssertEqual(undone.pinnedQuickType?.slots.map { $0?.text }, [nil, "tomato", "to"])
            XCTAssertEqual(undone.pinnedQuickType?.slots.compactMap { $0?.kind }, [.glide, .glide])
            XCTAssertEqual(rig.bar, undone.pinnedQuickType)

            XCTAssertEqual(rig.tapBar(slot: 1, time: 3).events, [.glideReplaced])
            XCTAssertEqual(rig.text, "see you tomato", "with its space")
            XCTAssertFalse(rig.bar.isPinned, "and on to the next word")
            // It stands as the swiped word: Delete takes the word out and keeps the space.
            rig.tap(1, key: .delete, time: 4)
            XCTAssertEqual(rig.text, "see you ")
            XCTAssertEqual(rig.bar.slots.compactMap { $0?.text }, ["to"])
            rig.tap(1, key: .space, time: 5)
            XCTAssertFalse(rig.bar.isPinned, "gone with the next key")
            XCTAssertEqual(rig.text, "see you  ")
        }
        // The capital a sentence begins with comes with each of them.
        let start = YapGestureRig(text: "Done.")
        start.coordinator.handleGlide(candidates: ["thanks", "thinks"], now: 1)
        start.coordinator.handleHostCallback(now: 1.01)
        start.tap(1, key: .delete, time: 2)
        XCTAssertEqual(start.text, "Done. ")
        start.tapBar(slot: 1, time: 3)
        XCTAssertEqual(start.text, "Done. Thinks")
        // A swipe that could only have been one word leaves nothing to offer.
        let only = YapGestureRig(text: "see")
        only.coordinator.handleGlide(candidates: ["you"], now: 1)
        only.coordinator.handleHostCallback(now: 1.01)
        only.tap(1, key: .delete, time: 2)
        XCTAssertEqual(only.text, "see ")
        XCTAssertFalse(only.bar.isPinned)
        // The cursor went elsewhere.
        let moved = YapGestureRig(text: "see")
        moved.coordinator.handleGlide(candidates: ["there", "three"], now: 1)
        moved.coordinator.handleHostCallback(now: 1.01)
        moved.tap(1, key: .delete, time: 2)
        let offer = moved.bar.primary!
        moved.coordinator.handleCursorMoved(now: 3)
        XCTAssertFalse(moved.bar.isPinned)
        XCTAssertTrue(moved.coordinator.handleSuggestionTap(offer, now: 4).contains(.ignored))
        XCTAssertEqual(moved.text, "see ")
    }

    /// The bar does not show them, but a voice pick may still name one of a swipe's words.
    func testAnotherReadingCanStillTakeTheSwipedWordsPlace() {
        let rig = YapGestureRig(text: "see you ")
        rig.coordinator.handleGlide(candidates: ["tomorrow", "tomato", "to"], now: 1)
        rig.coordinator.handleHostCallback(now: 1.01)
        func pick(_ word: String, at time: TimeInterval) -> [YapTypingResult.Event] {
            let result = rig.coordinator.handleSuggestionTap(YapQuickTypeCandidate(text: word, kind: .glide), now: time)
            rig.coordinator.handleHostCallback(now: time)
            return result.events
        }
        XCTAssertEqual(pick("tomato", at: 2), [.glideReplaced])
        XCTAssertEqual(rig.text, "see you tomato")
        XCTAssertEqual(pick("tomato", at: 3), [.ignored], "the one already there does nothing")
        XCTAssertEqual(pick("tomorrow", at: 4), [.glideReplaced])
        XCTAssertEqual(pick("tornado", at: 5), [.ignored], "never one of them")
        XCTAssertEqual(rig.text, "see you tomorrow")
    }

    func testASwappedWordKeepsTheSpaceThatWentInBeforeIt() {
        let rig = YapGestureRig(text: "see you")
        rig.coordinator.handleGlide(candidates: ["tomorrow", "tomato"], now: 1)
        rig.coordinator.handleHostCallback(now: 1.01)
        XCTAssertEqual(rig.text, "see you tomorrow")
        rig.tap(1, key: .delete, time: 1.5)
        XCTAssertEqual(rig.text, "see you ")
        rig.tapBar(slot: 1, time: 2)
        XCTAssertEqual(rig.text, "see you tomato")
        // Backspace takes the swiped word back out and keeps the space after the previous word.
        rig.tap(1, key: .delete, time: 3)
        XCTAssertEqual(rig.text, "see you ")
        XCTAssertFalse(rig.bar.isPinned, "there is nothing left to offer")
    }

    func testBackspaceStraightAfterAGlideTakesTheWholeWordOut() {
        let rig = YapGestureRig(text: "thanks")
        rig.glide("tomorrow", from: 0)
        XCTAssertEqual(rig.text, "thanks tomorrow")
        let deletesBefore = rig.bridge.deleteCallCount
        rig.down(1, key: .delete, time: 2)
        XCTAssertEqual(rig.results.last?.events, [.undidGlide])
        XCTAssertEqual(rig.text, "thanks ", "the word is gone, keeping the space after the previous word")
        XCTAssertEqual(rig.bridge.deleteCallCount - deletesBefore, "tomorrow".count)
        rig.up(1, time: 2.05)
        XCTAssertFalse(rig.bar.slots.contains { $0?.text == "tomorrow" })
        // The one after it is an ordinary Delete (deletes the kept space).
        rig.tap(1, key: .delete, time: 3)
        XCTAssertEqual(rig.text, "thanks")
        XCTAssertFalse(rig.bar.isPinned)
    }

    func testBackspaceTakesOutOnlyTheGlideItFollows() {
        // Something typed after the glide: Delete is one character again.
        let rig = YapGestureRig()
        rig.glide("hello", from: 0)
        rig.tap(1, "s", time: 1)
        XCTAssertEqual(rig.text, "Hello s")
        rig.tap(1, key: .delete, time: 2)
        XCTAssertEqual(rig.text, "Hello ")
        rig.tap(1, key: .delete, time: 3)
        XCTAssertEqual(rig.text, "Hello")
        rig.tap(1, key: .delete, time: 4)
        XCTAssertEqual(rig.text, "Hell", "the glide is long past")

        // The cursor moved away and back: the same.
        let moved = YapGestureRig()
        moved.glide("hello", from: 0)
        moved.bridge.moveCursor(toGraphemeOffset: 2)
        moved.coordinator.handleHostCallback(now: 1)
        moved.bridge.moveCursor(toGraphemeOffset: 5)
        moved.coordinator.handleHostCallback(now: 1.1)
        moved.tap(1, key: .delete, time: 2)
        XCTAssertEqual(moved.text, "Hell")
    }

    func testAGlidedWordIsNotTakenOutUntilTheHostShowsIt() {
        // The host is a callback behind when Delete comes down: nothing is deleted on the
        // shadow's word alone, and the word goes once the host has caught up.
        let host = StaleHostBridge(text: "thanks")
        let coordinator = YapTypingSessionCoordinator(bridge: host, spellChecker: MockSpellChecker(), now: 0)
        host.reporting = .frozen
        coordinator.handleGlide(candidates: ["tomorrow"], now: 1)
        XCTAssertEqual(host.text, "thanks tomorrow")
        let pressed = coordinator.handleBackspaceDown(now: 1.2)
        XCTAssertEqual(pressed.events, [.deferredBackspace])
        XCTAssertEqual(host.text, "thanks tomorrow")
        host.reporting = .live
        let settled = coordinator.handleHostCallback(now: 1.25)
        XCTAssertEqual(settled.events, [.undidGlide])
        XCTAssertEqual(host.text, "thanks ")
        coordinator.handleBackspaceUp(now: 1.3)
    }

    func testALetterTypedAfterAGlideStartsANewWordAndPunctuationDoesNot() {
        let rig = YapGestureRig()
        rig.glide("hello", from: 0)
        rig.type("there", from: 1)
        XCTAssertEqual(rig.text, "Hello there", "one space, with the first letter")

        let stopped = YapGestureRig()
        stopped.glide("hello", from: 0)
        stopped.tap(1, key: .layerToggle, time: 1)
        stopped.tap(1, ".", time: 1.2)
        XCTAssertEqual(stopped.text, "Hello.")
        // Space after a glide is a plain space, and a second glide does not double it.
        let spaced = YapGestureRig()
        spaced.glide("hello", from: 0)
        spaced.tap(1, key: .space, time: 1)
        spaced.glide("world", from: 2)
        XCTAssertEqual(spaced.text, "Hello world")
    }

    func testAGlidedWordIsNotAutocorrected() {
        // "thanks" is not in this checker's dictionary... nor does that matter: a word the
        // user swiped was chosen, not mistyped.
        let checker = MockSpellChecker(validWords: ["hello"], guesses: ["thanks": ["thank"]])
        let rig = YapGestureRig(checker: checker)
        rig.glide("thanks", from: 0)
        XCTAssertEqual(rig.text, "Thanks")
        rig.tap(1, key: .space, time: 1)
        XCTAssertEqual(rig.text, "Thanks ")
        XCTAssertFalse(rig.results.contains { $0.contains(.autocorrected) })
        // The same letters typed by hand are still corrected.
        let typed = YapGestureRig(checker: MockSpellChecker(validWords: ["hello"], guesses: ["thanks": ["thank"]]))
        typed.type("thanks ", from: 0)
        XCTAssertEqual(typed.text, "Thank ")
    }

    func testShiftAndCapsLockShapeAGlidedWord() {
        // The start of a sentence capitalizes it, as it does a typed one.
        let sentence = YapGestureRig(text: "Done. ")
        sentence.glide("thanks", from: 0)
        XCTAssertEqual(sentence.text, "Done. Thanks")
        XCTAssertEqual(sentence.coordinator.shiftState, .off)

        // Shift, tapped once: one capital.
        let once = YapGestureRig(text: "hello ")
        once.tap(1, key: .shift, time: 0)
        once.glide("world", from: 1)
        XCTAssertEqual(once.text, "hello World")
        once.glide("apple", from: 2)
        XCTAssertEqual(once.text, "hello World apple", "and only one")

        // Caps Lock: all of it, and the alternates with it.
        let locked = YapGestureRig(text: "hello ")
        locked.tap(1, key: .shift, time: 0)
        locked.tap(1, key: .shift, time: 0.15)
        XCTAssertEqual(locked.coordinator.shiftState, .capsLock)
        locked.glide("world", from: 1)
        XCTAssertEqual(locked.text, "hello WORLD")
        XCTAssertTrue(locked.bar.slots.compactMap { $0?.text }.allSatisfy { $0 == $0.uppercased() })

        // A word with capitals of its own keeps them.
        let named = YapGestureRig(text: "see you on ")
        named.coordinator.handleGlide(candidates: ["Monday", "money"], now: 1)
        XCTAssertEqual(named.text, "see you on Monday")
        let pronoun = YapGestureRig(text: "ok ")
        pronoun.coordinator.handleGlide(candidates: ["I'm"], now: 1)
        XCTAssertEqual(pronoun.text, "ok I'm")
    }

    func testAGlideReplacesASelectionAndIsRefusedInARestrictedField() {
        let rig = YapGestureRig(text: "hello world")
        rig.bridge.moveCursor(toGraphemeOffset: 6)
        rig.bridge.selectForward(graphemes: 5)
        rig.coordinator.handleHostCallback(now: 0)
        rig.coordinator.handleGlide(candidates: ["there"], now: 1)
        XCTAssertEqual(rig.text, "hello there")

        let secure = YapGestureRig(traits: YapTextFieldTraits(isSecureTextEntry: true))
        XCTAssertTrue(secure.coordinator.handleGlide(candidates: ["secret"], now: 1).contains(.ignored))
        XCTAssertEqual(secure.text, "")
        XCTAssertTrue(secure.coordinator.handleGlide(candidates: [], now: 2).contains(.ignored))
    }

    func testAPathThatIsNoWordTypesTheKeyItEndsOn() {
        // From "q" to "w" and up: no word runs that way, so it is the slide onto a key
        // that it always was.
        let rig = YapGestureRig(text: "ok ")
        let q = rig.snapshot.center("q")
        let w = rig.snapshot.center("w")
        let effects = rig.glide(along: YapGlideSynthesizer.densify([q, w], spacing: 4), from: 0, duration: 0.15)
        XCTAssertTrue(effects.hasGlideEnded)
        XCTAssertEqual(rig.text, "ok w")
        XCTAssertFalse(rig.results.contains { $0.contains(.glideInserted) })
        XCTAssertFalse(rig.bar.isPinned)

        // The same short slide between two keys that do spell a word is that word.
        let word = YapGestureRig(text: "ok ")
        let a = word.snapshot.center("a")
        let s = word.snapshot.center("s")
        word.glide(along: YapGlideSynthesizer.densify([a, s], spacing: 4), from: 0, duration: 0.15)
        XCTAssertEqual(word.text, "ok as")
    }

    func testTwoThumbTypingIsTypingWithGlideOn() {
        // "hello there", every key rolled onto while the one before is still down.
        let rig = YapGestureRig()
        let keys = Array("hello there")
        var time = 0.0
        for (index, key) in keys.enumerated() {
            let id = UInt64(index + 1)
            if key == " " {
                rig.down(id, key: .space, time: time)
            } else {
                rig.down(id, String(key), time: time)
            }
            // The thumb drifts a little while it is down.
            if let point = key == " " ? nil : Optional(rig.snapshot.center(String(key))) {
                rig.move(id, to: CGPoint(x: point.x + 7, y: point.y - 4), time: time + 0.02)
            }
            if index > 0 { rig.up(UInt64(index), time: time + 0.03) }
            time += 0.07
        }
        rig.up(UInt64(keys.count), time: time)
        XCTAssertEqual(rig.text, "Hello there")
        XCTAssertFalse(rig.effects.hasGlide)
        XCTAssertFalse(rig.results.contains { $0.contains(.glideInserted) })
    }

    func testAGlideAfterASweepAndASweepAfterAGlideLeaveOneBarStanding() {
        let rig = YapGestureRig(text: "one two three")
        rig.down(1, key: .delete, time: 0)
        rig.sweep(1, words: 1, time: 0.08)
        rig.up(1, time: 0.2)
        XCTAssertNotNil(rig.bar.restoreCandidate)
        // A glide is an edit: the pill goes and the next words come.
        rig.coordinator.handleGlide(candidates: ["there", "three"], now: 1)
        rig.coordinator.handleHostCallback(now: 1.01)
        XCTAssertEqual(rig.text, "one two there")
        XCTAssertNil(rig.bar.restoreCandidate)
        XCTAssertEqual(rig.bar.slots.compactMap { $0?.kind }, [.nextWord, .nextWord, .nextWord])
        // And a sweep after it: the alternates come with the first Delete, and the pill in
        // their place.
        rig.down(1, key: .delete, time: 2)
        XCTAssertEqual(rig.text, "one two ", "Delete took the glided word out whole")
        XCTAssertEqual(rig.bar.slots.compactMap { $0?.text }, ["three"])
        rig.sweep(1, words: 1, time: 2)
        XCTAssertEqual(rig.text, "one ")
        rig.up(1, time: 2.2)
        // The pill gives back all that the press took: the swept word and the swiped one.
        XCTAssertEqual(rig.bar.restoreCandidate?.text, "two there")
        XCTAssertEqual(rig.bar.restoreCandidate?.displayText, "Undo “two there”")
        rig.tapBar(slot: 1, time: 3)
        XCTAssertEqual(rig.text, "one two there")
        XCTAssertFalse(rig.bar.slots.contains { $0?.kind == .glide })
    }
}

// MARK: - Nothing held past its session

extension YapGestureTypingTests {
    private static let secureField = YapTextFieldTraits(isSecureTextEntry: true)

    /// Every state in which the typing engine is holding some of the user's text to give
    /// back, each named, with the text it must be holding.
    private func rigsHoldingText() -> [(name: String, rig: YapGestureRig, held: String)] {
        // The Undo pill after a Delete swipe.
        let pill = YapGestureRig(text: "one two three")
        pill.down(1, key: .delete, time: 0)
        pill.sweep(1, words: 2, time: 0.04)
        pill.up(1, time: 0.2)
        XCTAssertEqual(pill.bar.restoreCandidate?.text, "two three")

        // A Delete swipe with the finger still down.
        let sweeping = YapGestureRig(text: "one two three")
        sweeping.down(1, key: .delete, time: 0)
        sweeping.sweep(1, words: 2, time: 0.04)
        XCTAssertEqual(sweeping.text, "one ")

        // One tap on Delete: the character it took, which a swipe would give back.
        let deleted = YapGestureRig(text: "hunter2")
        deleted.tap(1, key: .delete, time: 0)
        XCTAssertEqual(deleted.text, "hunter")

        // Delete held until its repeat ran, the finger still down.
        let held = YapGestureRig(text: "correct horse")
        held.down(1, key: .delete, time: 0)
        held.tick(0.9)
        XCTAssertLessThan(held.text.count, "correct hors".count)

        // A swiped word, with the others it could have been.
        let glided = YapGestureRig(text: "see")
        glided.coordinator.handleGlide(candidates: ["there", "three", "tree"], now: 1)
        glided.coordinator.handleHostCallback(now: 1.01)
        XCTAssertEqual(glided.text, "see there")

        // The same taken back, with the others on the bar (space after previous word stays).
        let undone = YapGestureRig(text: "see")
        undone.coordinator.handleGlide(candidates: ["there", "three", "tree"], now: 1)
        undone.coordinator.handleHostCallback(now: 1.01)
        undone.tap(1, key: .delete, time: 1.5)
        XCTAssertEqual(undone.text, "see ")

        return [
            ("the Undo pill", pill, "two three"),
            ("a swipe in hand", sweeping, "two three"),
            ("a tap on Delete", deleted, "2"),
            ("a held Delete", held, String("correct horse".dropFirst(held.text.count))),
            ("a swiped word", glided, " there"),
            ("a swipe taken back", undone, "three")
        ]
    }

    /// What the bar is offering to put into the text that came out of it or was swiped
    /// into it: the Undo pill, a swiped word's alternates. Read before a session ends, to
    /// be tapped after it, as a finger already on its way to the bar would.
    private func offers(of rig: YapGestureRig) -> [YapQuickTypeCandidate] {
        rig.bar.slots.compactMap { $0 }.filter { $0.kind == .restoreDeleted || $0.kind == .glide }
    }

    /// Taps each of `offers`, which are from a session that has ended. None does anything.
    private func assertNoLongerHonoured(
        _ offers: [YapQuickTypeCandidate], by rig: YapGestureRig, _ name: String, time: TimeInterval,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let before = rig.text
        for offer in offers {
            let result = rig.coordinator.handleSuggestionTap(offer, now: time)
            XCTAssertTrue(result.contains(.ignored), "\(name): \(offer.text)", file: file, line: line)
            rig.coordinator.handleHostCallback(now: time)
        }
        XCTAssertEqual(rig.text, before, name, file: file, line: line)
    }

    private func assertHoldsNothing(
        _ rig: YapGestureRig, _ name: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(rig.coordinator.rememberedText, [], name, file: file, line: line)
        XCTAssertNil(rig.coordinator.pinnedQuickType, name, file: file, line: line)
        XCTAssertNil(rig.bar.restoreCandidate, name, file: file, line: line)
        XCTAssertFalse(rig.bar.isPinned, name, file: file, line: line)
    }

    func testTheStatesTheseTestsStartFromDoHoldText() {
        var offered = 0
        for (name, rig, held) in rigsHoldingText() {
            XCTAssertTrue(rig.coordinator.rememberedText.contains(held), "\(name): \(rig.coordinator.rememberedText)")
            offered += offers(of: rig).count
        }
        XCTAssertEqual(offered, 3, "the pill, and the two other words of the swipe")
    }

    func testNothingSweptDeletedOrSwipedIsHeldOnceTheFieldIsSecure() {
        for (name, rig, _) in rigsHoldingText() {
            let before = rig.text
            let stale = offers(of: rig)
            // The same document, now a password field: `textDidChange` with new traits.
            let result = rig.coordinator.handleTraitsChanged(Self.secureField, now: 5)
            XCTAssertTrue(result.contains(.wiped), name)
            assertHoldsNothing(rig, name)
            XCTAssertEqual(rig.coordinator.shadowEngine.shadow.tail, "", name)
            rig.coordinator.handleHostCallback(now: 5.01)
            assertHoldsNothing(rig, name)

            // Nothing on the bar gives anything back, and a finger still on Delete can
            // neither sweep on nor slide anything back in.
            XCTAssertTrue(rig.bar.isSuppressed, name)
            XCTAssertTrue(rig.tapBar(slot: 1, time: 5.1).contains(.ignored), name)
            assertNoLongerHonoured(stale, by: rig, name, time: 5.15)
            XCTAssertTrue(rig.coordinator.handleBackspaceSweepRestore(now: 5.2).contains(.ignored), name)
            XCTAssertTrue(rig.coordinator.handleBackspaceSweepDelete(now: 5.3).contains(.ignored), name)
            rig.coordinator.handleBackspaceSweepEnded(now: 5.4)
            rig.coordinator.handleBackspaceUp(now: 5.5)
            XCTAssertEqual(rig.text, before, name)
            assertHoldsNothing(rig, name)

            // What is typed and deleted in the password field is not kept either.
            rig.coordinator.handleCharacter("x", now: 6)
            rig.coordinator.handleBackspaceDown(now: 6.1)
            rig.coordinator.handleBackspaceUp(now: 6.2)
            rig.coordinator.handleHostCallback(now: 6.3)
            XCTAssertEqual(rig.text, before, name)
            assertHoldsNothing(rig, name)

            // Back in an ordinary field, nothing from before comes back.
            rig.coordinator.handleTraitsChanged(YapTextFieldTraits(), now: 7)
            rig.coordinator.handleHostCallback(now: 7.01)
            assertHoldsNothing(rig, name)
            assertNoLongerHonoured(stale, by: rig, name, time: 7.1)
            XCTAssertEqual(rig.text, before, name)
        }
    }

    func testNothingIsHeldOnceTheKeyboardHasGone() {
        for (name, rig, _) in rigsHoldingText() {
            let before = rig.text
            let stale = offers(of: rig)
            XCTAssertTrue(rig.coordinator.handleDisappear().contains(.wiped), name)
            assertHoldsNothing(rig, name)
            XCTAssertEqual(rig.coordinator.shadowEngine.shadow.tail, "", name)
            // The keyboard comes back on the same field: nothing is offered.
            rig.coordinator.handleDocumentChanged(traits: YapTextFieldTraits(), now: 9)
            assertHoldsNothing(rig, name)
            assertNoLongerHonoured(stale, by: rig, name, time: 9.1)
            XCTAssertEqual(rig.text, before, name)
        }
    }

    func testNothingIsHeldInAnotherFieldHoweverItIsNoticed() {
        // Told of the new field by the host.
        for (name, rig, _) in rigsHoldingText() {
            rig.coordinator.handleDocumentChanged(traits: Self.secureField, now: 5)
            assertHoldsNothing(rig, name)
        }
        // Found out from the document's identifier, when the host calls back.
        for (name, rig, _) in rigsHoldingText() {
            rig.bridge.documentIdentifier = "another-document"
            XCTAssertTrue(rig.coordinator.handleHostCallback(now: 5).contains(.wiped), name)
            assertHoldsNothing(rig, name)
        }
        // Found out by the next tap, before the host has said anything: a tap on what
        // the bar was offering puts nothing of the old field into the new one.
        for (name, rig, _) in rigsHoldingText() {
            let stale = offers(of: rig)
            rig.bridge.documentIdentifier = "another-document"
            if stale.isEmpty {
                rig.coordinator.handleSpace(now: 5)
            } else {
                let before = rig.text
                XCTAssertTrue(rig.coordinator.handleSuggestionTap(stale[stale.count - 1], now: 5).contains(.ignored), name)
                XCTAssertEqual(rig.text, before, name)
            }
            assertHoldsNothing(rig, name)
        }
    }

    func testATraitThatLeavesTheFieldOrdinaryStillRetiresWhatWasOffered() {
        for (name, rig, _) in rigsHoldingText() where name != "a swipe in hand" {
            var traits = YapTextFieldTraits()
            traits.autocorrectionEnabled = false
            XCTAssertFalse(rig.coordinator.handleTraitsChanged(traits, now: 5).contains(.wiped), name)
            assertHoldsNothing(rig, name)
        }
    }

    func testWhatDeleteTookIsHeldOnlyWhileASwipeCouldGiveItBack() {
        let rig = YapGestureRig(text: "hello")
        rig.down(1, key: .delete, time: 0)
        XCTAssertEqual(rig.coordinator.rememberedText, ["o"], "one copy: the swipe's seed")
        rig.up(1, time: 0.05)
        // The next edit of any kind retires it.
        rig.tap(1, "p", time: 1)
        XCTAssertEqual(rig.text, "hellp")
        XCTAssertEqual(rig.coordinator.rememberedText, [])

        // A swiped word that Delete took back whole is held the same way, and no longer.
        let glided = YapGestureRig(text: "see")
        glided.coordinator.handleGlide(candidates: ["there", "three"], now: 1)
        glided.coordinator.handleHostCallback(now: 1.01)
        glided.tap(1, key: .delete, time: 2)
        XCTAssertEqual(glided.text, "see ")
        XCTAssertEqual(glided.coordinator.rememberedText.sorted(), ["there", "three"], "and the word it may have been")
        glided.tap(1, key: .space, time: 3)
        XCTAssertEqual(glided.coordinator.rememberedText, [])

        // And the cursor moving, by a tap in the field.
        let moved = YapGestureRig(text: "hello")
        moved.tap(1, key: .delete, time: 0)
        moved.coordinator.handleCursorMoved(now: 1)
        XCTAssertEqual(moved.coordinator.rememberedText, [])
    }
}
