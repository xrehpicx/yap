import CoreGraphics
import XCTest
@testable import YapCore

/// The three sliding gestures as the touch arbiter sees them: Space slid sideways, Delete
/// slid left, and a finger gliding from letter to letter. The arbiter only says what the
/// finger did; what that does to the text is in `YapGestureTypingTests`.
final class YapTouchGestureTests: XCTestCase {
    private func script(_ gestures: YapTouchGestureOptions = .all, layer: YapKeyboardLayer? = nil) -> YapTouchScript {
        var script = YapTouchScript(YapKeyLayoutRequest(availableWidth: 390, layer: layer))
        script.arbiter.gestures = gestures
        return script
    }

    private func slid(_ script: YapTouchScript, _ key: YapKeyID, x: CGFloat, y: CGFloat = 0) -> CGPoint {
        let start = script.snapshot.center(of: key)
        return CGPoint(x: start.x + x, y: start.y + y)
    }

    // MARK: - Space slide

    func testSlidingAlongSpaceMovesTheCursorAtOnce() {
        for direction in [CGFloat(1), -1] {
            var s = script()
            s.down(1, key: .space, time: 0)
            // Nine points is not yet a slide.
            XCTAssertEqual(s.move(1, to: slid(s, .space, x: 9 * direction), time: 0.020), [])
            XCTAssertFalse(s.arbiter.isTrackpadActive)
            // Ten is, 30 ms after the finger came down: no hold is waited out.
            XCTAssertEqual(s.move(1, to: slid(s, .space, x: 10 * direction), time: 0.030), [
                .feedback(.caretSlideActivated),
                .highlight(touchID: 1, key: nil),
                .keycapLabelsDimmed(true),
                .caretSlideBegan(touchID: 1)
            ])
            XCTAssertTrue(s.arbiter.isTrackpadActive)
            XCTAssertEqual(s.arbiter.touches[0].role, .spacebar(isTrackpad: true))
            // What the finger travels from there on is what moves the cursor.
            XCTAssertEqual(
                s.move(1, to: slid(s, .space, x: 27 * direction), time: 0.050),
                [.trackpadMoved(touchID: 1, deltaX: 17 * direction)]
            )
            XCTAssertEqual(s.up(1, time: 0.2), [.trackpadEnded(touchID: 1), .keycapLabelsDimmed(false)])
            // No space, on the way or on lift.
            XCTAssertEqual(s.text, "")
            XCTAssertFalse(s.log.hasCommit)
        }
        XCTAssertEqual(YapTouchArbiter.spaceSlideThreshold, 10)
    }

    func testAQuickTapOnSpaceIsStillASpace() {
        var s = script()
        s.down(1, key: .space, time: 0)
        // A thumb never lands and lifts on the same pixel.
        s.move(1, to: slid(s, .space, x: 6, y: 3), time: 0.03)
        XCTAssertEqual(s.up(1, time: 0.07), [.commitSpace(touchID: 1), .highlight(touchID: 1, key: nil)])
        XCTAssertEqual(s.text, " ")
        XCTAssertFalse(s.log.contains(.caretSlideBegan(touchID: 1)))
    }

    func testHoldingSpaceStillStillBecomesTheTrackpad() {
        var s = script()
        s.down(1, key: .space, time: 0)
        s.move(1, to: slid(s, .space, x: 5), time: 0.1)
        XCTAssertEqual(s.tick(0.380), [
            .feedback(.trackpadActivated),
            .highlight(touchID: 1, key: nil),
            .keycapLabelsDimmed(true),
            .trackpadBegan(touchID: 1)
        ])
        XCTAssertFalse(s.log.contains(.caretSlideBegan(touchID: 1)), "the hold is the hold, not the slide")
        s.up(1, time: 0.6)
        XCTAssertEqual(s.text, "")
    }

    func testAFingerThatDriftsUpOrDownOffSpaceDoesNotSlide() {
        var s = script()
        s.down(1, key: .space, time: 0)
        // Mostly upwards: 11 pt across, 14 pt up.
        XCTAssertEqual(s.move(1, to: slid(s, .space, x: 11, y: -14), time: 0.05), [])
        XCTAssertFalse(s.arbiter.isTrackpadActive)
        // Nor does it slide after coming back level: it was not slid along the key.
        XCTAssertEqual(s.move(1, to: slid(s, .space, x: 30), time: 0.08), [])
        XCTAssertEqual(s.tick(0.6), [])
        XCTAssertEqual(s.up(1, time: 0.7), [.commitSpace(touchID: 1), .highlight(touchID: 1, key: nil)])
    }

    func testSpacePressedBesideAnotherFingerIsNeverSlid() {
        // "a" is down when Space lands: a thumb rolling onto Space, not a slide.
        var s = script()
        s.down(1, "a", time: 0)
        s.down(2, key: .space, time: 0.02)
        XCTAssertEqual(s.move(2, to: slid(s, .space, x: 40), time: 0.05), [])
        s.up(2, time: 0.1)
        s.up(1, time: 0.12)
        XCTAssertEqual(s.text, "a ")

        // And a finger that lands while Space is down ends its chance to slide.
        var t = script()
        t.down(1, key: .space, time: 0)
        t.down(2, "b", time: 0.02)
        XCTAssertEqual(t.text, " ", "Space is typed first, as rollover always has it")
        XCTAssertEqual(t.move(1, to: slid(t, .space, x: 40), time: 0.05), [])
        XCTAssertFalse(t.arbiter.isTrackpadActive)
    }

    func testWithTheGestureOffSpaceIsAsItWas() {
        var s = script(.none)
        s.down(1, key: .space, time: 0)
        XCTAssertEqual(s.move(1, to: slid(s, .space, x: 40), time: 0.05), [])
        XCTAssertNil(s.arbiter.nextDeadline, "dragged off: no trackpad to come")
        XCTAssertEqual(s.up(1, time: 0.1), [.commitSpace(touchID: 1), .highlight(touchID: 1, key: nil)])
    }

    // MARK: - Delete swipe

    func testAFastSlideLeftFromDeleteSweepsWords() {
        var s = script()
        XCTAssertEqual(s.down(1, key: .delete, time: 0), [
            .feedback(.keyDown(.delete)), .highlight(touchID: 1, key: .delete), .backspaceDown(touchID: 1)
        ])
        // Thirteen points is still a press, however fast.
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -13), time: 0.01), [])
        // Further on it stops the repeat, and fast as it is takes a word.
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -60), time: 0.03), [
            .backspaceUp(touchID: 1), .backspaceSweepBegan(touchID: 1), .backspaceSweepDelete(touchID: 1, unit: .word)
        ])
        XCTAssertTrue(s.arbiter.isSweepActive)
        XCTAssertEqual(s.arbiter.touches[0].role, .backspaceSweep)
        // The next is a little over half a step on, 30 pt long, and a fast finger may cross
        // several between two events.
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -79), time: 0.05), [])
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -80), time: 0.051), [.backspaceSweepDelete(touchID: 1, unit: .word)])
        XCTAssertEqual(
            s.move(1, to: slid(s, .delete, x: -140), time: 0.09),
            [.backspaceSweepDelete(touchID: 1, unit: .word), .backspaceSweepDelete(touchID: 1, unit: .word)]
        )
        XCTAssertEqual(s.up(1, time: 0.3), [.highlight(touchID: 1, key: nil), .backspaceSweepEnded(touchID: 1)])
        XCTAssertFalse(s.arbiter.isSweepActive)
        // The repeat ended once, when the sweep began.
        XCTAssertEqual(s.log.filter { $0 == .backspaceUp(touchID: 1) }.count, 1)
    }

    func testASlowSlideLeftFromDeleteSweepsCharactersAndGivesThemBack() {
        var s = script()
        s.down(1, key: .delete, time: 0)
        // The key took one as it went down, and that is what the way to the threshold comes to.
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -14), time: 0.2), [
            .backspaceUp(touchID: 1), .backspaceSweepBegan(touchID: 1)
        ])
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -19), time: 0.25), [])
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -20), time: 0.26), [.backspaceSweepDelete(touchID: 1, unit: .character)])
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -29), time: 0.35), [.backspaceSweepDelete(touchID: 1, unit: .character)])
        // A finger that trembles changes nothing.
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -27), time: 0.4), [])
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -29), time: 0.42), [])
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -20), time: 0.52), [.backspaceSweepRestore(touchID: 1, unit: .character)])
        XCTAssertEqual(s.up(1, time: 0.6), [.highlight(touchID: 1, key: nil), .backspaceSweepEnded(touchID: 1)])
    }

    func testPastTheEndOfTheTextTheWayBackAnswersAtOnce() {
        var s = script()
        s.down(1, key: .delete, time: 0)
        s.move(1, to: slid(s, .delete, x: -20), time: 0.2)
        s.arbiter.sweepReachedEnd(touchID: 1)
        // A long way on, with nothing to take.
        for step in 1...20 {
            let effects = s.move(1, to: slid(s, .delete, x: -20 - 5 * CGFloat(step)), time: 0.2 + 0.05 * Double(step))
            if !effects.isEmpty { s.arbiter.sweepReachedEnd(touchID: 1) }
        }
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -114), time: 1.3), [.backspaceSweepRestore(touchID: 1, unit: .character)])
    }

    func testATapAndAHoldOnDeleteAreAsTheyWere() {
        var s = script()
        s.down(1, key: .delete, time: 0)
        s.move(1, to: slid(s, .delete, x: -5, y: 2), time: 0.02)
        XCTAssertEqual(s.up(1, time: 0.06), [.highlight(touchID: 1, key: nil), .backspaceUp(touchID: 1)])
        XCTAssertEqual(s.log.sweepDeletes, 0)

        // Held still: it goes on being Delete for as long as it is held.
        var held = script()
        held.down(1, key: .delete, time: 0)
        XCTAssertEqual(held.tick(1.5), [])
        XCTAssertEqual(held.arbiter.touches[0].role, .backspace)
        XCTAssertEqual(held.up(1, time: 2), [.highlight(touchID: 1, key: nil), .backspaceUp(touchID: 1)])
    }

    func testAHeldDeleteCanStillBeSlidIntoASweep() {
        var s = script()
        s.down(1, key: .delete, time: 0)
        s.tick(1.2)
        XCTAssertEqual(s.move(1, to: slid(s, .delete, x: -20), time: 1.3), [
            .backspaceUp(touchID: 1), .backspaceSweepBegan(touchID: 1), .backspaceSweepDelete(touchID: 1, unit: .character)
        ])
    }

    func testDeleteSlidUpDownOrRightDoesNotSweep() {
        for offset in [CGPoint(x: 30, y: 0), CGPoint(x: -15, y: -30), CGPoint(x: -15, y: 30)] {
            var s = script()
            s.down(1, key: .delete, time: 0)
            XCTAssertEqual(s.move(1, to: slid(s, .delete, x: offset.x, y: offset.y), time: 0.05), [], "\(offset)")
            XCTAssertEqual(s.arbiter.touches[0].role, .backspace)
        }
    }

    func testAnotherKeyEndsTheSweepAndWithTheGestureOffThereIsNone() {
        var s = script()
        s.down(1, key: .delete, time: 0)
        s.move(1, to: slid(s, .delete, x: -40), time: 0.05)
        let landed = s.down(2, "a", time: 0.1)
        XCTAssertEqual(landed.first, .backspaceSweepEnded(touchID: 1))
        // Lifting the sweeping finger afterwards does not end it twice.
        XCTAssertFalse(s.up(1, time: 0.2).contains(.backspaceSweepEnded(touchID: 1)))

        var off = script(.none)
        off.down(1, key: .delete, time: 0)
        XCTAssertEqual(off.move(1, to: slid(off, .delete, x: -80), time: 0.05), [])
        XCTAssertEqual(off.arbiter.touches[0].role, .backspace)

        // A cancelled sweep keeps what it took: it ends, as a lift does.
        var cancelled = script()
        cancelled.down(1, key: .delete, time: 0)
        cancelled.move(1, to: slid(cancelled, .delete, x: -40), time: 0.05)
        XCTAssertTrue(cancelled.cancelAll().contains(.backspaceSweepEnded(touchID: 1)))
    }

    // MARK: - Glide

    func testOneFingerAcrossTwoLettersBecomesAGlide() {
        var s = script()
        let h = s.snapshot.center("h")
        let j = s.snapshot.center("j")
        let down = s.down(1, at: h, time: 0)
        XCTAssertTrue(down.contains(.highlight(touchID: 1, key: .character("h"))))
        // Still on its own key: a press.
        XCTAssertFalse(s.move(1, to: CGPoint(x: h.x + 10, y: h.y), time: 0.02).hasGlide)
        // On the next letter, and more than 28 pt along.
        let crossed = s.move(1, to: CGPoint(x: j.x - 4, y: j.y), time: 0.05)
        guard case .glideBegan(1, let points)? = crossed.last else { return XCTFail("\(crossed)") }
        XCTAssertEqual(points.first, h)
        XCTAssertEqual(points.count, 3)
        // Its keycap is let go and its callout is gone, so nothing hides the trail.
        XCTAssertTrue(crossed.contains(.highlight(touchID: 1, key: nil)))
        XCTAssertTrue(crossed.contains(.dismissCallout(touchID: 1, linger: 0)))
        XCTAssertEqual(s.arbiter.touches[0].role, .glide)
        XCTAssertTrue(s.arbiter.isGlideActive)
        XCTAssertNil(s.arbiter.nextDeadline, "no row of alternates opens under a glide")

        // From here every move is a point of the path, with no callout and no highlight.
        let k = s.snapshot.center("k")
        XCTAssertEqual(s.move(1, to: k, time: 0.08), [.glideMoved(touchID: 1, point: k)])
        let ended = s.up(1, time: 0.12)
        guard case .glideEnded(1, let path, let fallback)? = ended.first else { return XCTFail("\(ended)") }
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(path.first, h)
        XCTAssertEqual(path.last, k)
        XCTAssertEqual(fallback?.key, .character("k"), "the key it lifted on, should the path be no word")
        // The arbiter types nothing itself: the word is the decoder's to say.
        XCTAssertEqual(s.text, "")
        XCTAssertFalse(s.log.hasCommit)
        XCTAssertTrue(s.arbiter.touches.isEmpty)
        XCTAssertEqual(YapTouchArbiter.glideMinimumTravel, 28)
    }

    func testAShortSlipOntoTheNextKeyIsStillAKeyPress() {
        // Landed at the right edge of "h" and slipped 12 pt onto "j": a thumb, not a glide.
        var s = script()
        let h = s.snapshot.typing("h").visualFrame
        let j = s.snapshot.typing("j").visualFrame
        s.down(1, at: CGPoint(x: h.maxX - 2, y: h.midY), time: 0)
        let moved = s.move(1, to: CGPoint(x: j.minX + 5, y: j.midY), time: 0.03)
        XCTAssertFalse(moved.hasGlide)
        XCTAssertEqual(s.arbiter.touches[0].role, .character)
        s.up(1, time: 0.06)
        XCTAssertEqual(s.text, "j", "it types the key it lifted on, as before")
    }

    func testTwoThumbsRollingOverAreNeverAGlide() {
        // t down, h down before t is up, e down before h is up: "the", typed fast.
        var s = script()
        s.down(1, "t", time: 0)
        s.down(2, "h", time: 0.03)
        s.up(1, time: 0.05)
        s.down(3, "e", time: 0.07)
        s.up(2, time: 0.09)
        s.up(3, time: 0.12)
        XCTAssertEqual(s.text, "the")
        XCTAssertFalse(s.log.hasGlide)

        // A finger that lands beside one already down slides as far as it likes and is
        // still a key press: it types where it lifts.
        var rolled = script()
        rolled.down(1, "a", time: 0)
        rolled.down(2, "h", time: 0.02)
        XCTAssertEqual(rolled.text, "a")
        let across = rolled.move(2, to: rolled.snapshot.center("l"), time: 0.06)
        XCTAssertFalse(across.hasGlide)
        rolled.up(2, time: 0.1)
        rolled.up(1, time: 0.12)
        XCTAssertEqual(rolled.text, "al")
        XCTAssertFalse(rolled.log.hasGlide)

        // And the first finger loses its own chance the moment the second lands: its
        // letter is typed at once, in order.
        var first = script()
        first.down(1, "h", time: 0)
        first.move(1, to: CGPoint(x: first.snapshot.center("h").x + 8, y: first.snapshot.center("h").y), time: 0.01)
        first.down(2, "i", time: 0.02)
        XCTAssertEqual(first.text, "h")
        XCTAssertFalse(first.move(1, to: first.snapshot.center("l"), time: 0.05).hasGlide)
    }

    func testAFingerLandingDuringAGlideFinishesTheWordFirst() {
        var s = script()
        s.down(1, "h", time: 0)
        s.move(1, to: s.snapshot.center("j"), time: 0.03)
        s.move(1, to: s.snapshot.center("k"), time: 0.06)
        XCTAssertTrue(s.arbiter.isGlideActive)
        let landed = s.down(2, "a", time: 0.1)
        guard case .glideEnded(1, _, _)? = landed.first else { return XCTFail("\(landed)") }
        XCTAssertFalse(s.arbiter.isGlideActive)
        // The glide's own lift then says nothing more.
        XCTAssertEqual(s.up(1, time: 0.15), [])
        s.up(2, time: 0.2)
        XCTAssertEqual(s.text, "a")
        XCTAssertEqual(s.log.filter { if case .glideEnded = $0 { return true } else { return false } }.count, 1)
    }

    func testAGlideThatLeavesTheKeyboardTypesNothing() {
        var s = script()
        s.down(1, "h", time: 0)
        s.move(1, to: s.snapshot.center("j"), time: 0.03)
        s.move(1, to: s.snapshot.center("u"), time: 0.06)
        // Up into the bar is fine: a path over the top row often overshoots.
        let bar = CGPoint(x: 200, y: s.snapshot.deckTop - 10)
        XCTAssertTrue(s.move(1, to: bar, time: 0.08).contains { if case .glideMoved = $0 { return true } else { return false } })
        // Well above the keyboard it is given up.
        let gone = s.move(1, to: CGPoint(x: 200, y: s.snapshot.deckTop - 40), time: 0.1)
        XCTAssertEqual(gone, [.glideCancelled(touchID: 1)])
        XCTAssertEqual(s.up(1, time: 0.2), [])
        XCTAssertEqual(s.text, "")

        var cancelled = script()
        cancelled.down(1, "h", time: 0)
        cancelled.move(1, to: cancelled.snapshot.center("k"), time: 0.05)
        XCTAssertEqual(cancelled.cancelAll(), [.glideCancelled(touchID: 1)])
    }

    func testThereIsNoGlideOffTheLettersOrWithItSwitchedOff() {
        // The numbers layer: a slide picks the key it ends on, as ever.
        var numbers = script(layer: .numbers)
        numbers.down(1, "1", time: 0)
        XCTAssertFalse(numbers.move(1, to: numbers.snapshot.center("4"), time: 0.05).hasGlide)
        numbers.up(1, time: 0.1)
        XCTAssertEqual(numbers.text, "4")

        // Switched off: the same slide on letters types the letter it ends on.
        var off = script(YapTouchGestureOptions(spaceSlide: true, backspaceSweep: true))
        off.down(1, "h", time: 0)
        XCTAssertFalse(off.move(1, to: off.snapshot.center("l"), time: 0.05).hasGlide)
        off.up(1, time: 0.1)
        XCTAssertEqual(off.text, "l")

        // A finger that slides off Shift onto a letter is a capital, not a glide.
        var chord = script()
        chord.down(1, key: .shift, time: 0)
        XCTAssertFalse(chord.move(1, to: chord.snapshot.center("h"), time: 0.05).hasGlide)
        chord.up(1, time: 0.1)
        XCTAssertEqual(chord.text, "H")
    }

    func testAnOpenRowOfAlternatesIsNotAGlide() {
        var s = script()
        s.down(1, "e", time: 0)
        XCTAssertTrue(s.tick(0.4).contains { if case .openAlternates = $0 { return true } else { return false } })
        let slid = s.move(1, to: s.snapshot.center("t"), time: 0.5)
        XCTAssertFalse(slid.hasGlide)
    }

    func testAGlideUsesUpAOneLetterShiftAndKeepsItsPathBounded() {
        var s = script()
        s.arbiter.shiftMode = .once
        s.down(1, "h", time: 0)
        // A long scribble, back and forth across the row, far more points than are kept.
        let y = s.snapshot.center("h").y
        var time = 0.01
        for pass in 0..<24 {
            for step in 0..<60 {
                let x: CGFloat = pass % 2 == 0 ? 40 + CGFloat(step) * 5 : 340 - CGFloat(step) * 5
                s.move(1, to: CGPoint(x: x, y: y), time: time)
                time += 0.002
            }
        }
        XCTAssertLessThanOrEqual(s.arbiter.touches[0].glidePath.count, YapTouchArbiter.glideMaximumSamples)
        let ended = s.up(1, time: time)
        guard case .glideEnded(1, let path, _)? = ended.first else { return XCTFail("\(ended)") }
        XCTAssertLessThanOrEqual(path.count, YapTouchArbiter.glideMaximumSamples + 1)
        XCTAssertEqual(path.first, s.snapshot.center("h"))
        XCTAssertEqual(s.arbiter.shiftMode, .off)
    }
}

extension YapTouchGestureTests {
    /// The surface asks which fingers need every coalesced point: only one that is
    /// gliding or may be.
    func testOnlyAFingerThatMayBeGlidingIsFollowedPointByPoint() {
        var s = YapTouchScript()
        s.arbiter.gestures = .all
        s.down(1, "h", time: 0)
        XCTAssertTrue(s.arbiter.tracksPath(of: 1), "alone on a letter: it may be a glide")
        s.move(1, to: s.snapshot.center("k"), time: 0.05)
        XCTAssertTrue(s.arbiter.tracksPath(of: 1), "gliding")
        s.up(1, time: 0.1)
        XCTAssertFalse(s.arbiter.tracksPath(of: 1))

        s.down(2, key: .space, time: 1)
        XCTAssertFalse(s.arbiter.tracksPath(of: 2))
        s.up(2, time: 1.05)
        s.down(3, key: .delete, time: 2)
        XCTAssertFalse(s.arbiter.tracksPath(of: 3))
        s.up(3, time: 2.05)

        // Two thumbs: neither is followed.
        s.down(4, "a", time: 3)
        s.down(5, "b", time: 3.02)
        XCTAssertFalse(s.arbiter.tracksPath(of: 4))
        XCTAssertFalse(s.arbiter.tracksPath(of: 5))

        var off = YapTouchScript()
        off.down(1, "h", time: 0)
        XCTAssertFalse(off.arbiter.tracksPath(of: 1), "with the glide switched off")
    }

    func testFastLiftPeelDoesNotStartCaretSlideGlideOrDeleteSweep() {
        // Space tap with a sideways peel on lift types Space instead of starting a 0-frame caret slide.
        var space = script()
        space.down(1, key: .space, time: 0)
        let spaceUp = space.arbiter.touchEnded(
            YapTouchEvent(touchID: 1, point: slid(space, .space, x: 18), timestamp: 0.04)
        )
        XCTAssertEqual(spaceUp.committedText, " ")
        XCTAssertFalse(spaceUp.contains(.caretSlideBegan(touchID: 1)))

        // Letter tap whose lift coordinate jumps across a neighbor types the lift key instead of a 0-frame glide.
        var letter = script()
        letter.down(1, "h", time: 0)
        let letterUp = letter.arbiter.touchEnded(
            YapTouchEvent(touchID: 1, point: letter.snapshot.center("j"), timestamp: 0.04)
        )
        XCTAssertEqual(letterUp.committedText, "j")
        XCTAssertFalse(letterUp.hasGlide)

        // Delete tap whose lift coordinate peels left does not start a word-deleting sweep on release.
        var del = script()
        del.down(1, key: .delete, time: 0)
        let delUp = del.arbiter.touchEnded(
            YapTouchEvent(touchID: 1, point: slid(del, .delete, x: -30), timestamp: 0.04)
        )
        XCTAssertEqual(delUp, [.highlight(touchID: 1, key: nil), .backspaceUp(touchID: 1)])
        XCTAssertEqual(delUp.sweepDeletes, 0)
    }
}
