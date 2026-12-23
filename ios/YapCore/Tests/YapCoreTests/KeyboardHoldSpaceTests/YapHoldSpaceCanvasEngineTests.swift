import XCTest
@testable import YapCore

/// One finger on Space, and the text it works on.
private struct Canvas {
    static let bands = YapHoldSpaceBands(deckTop: 50, spaceTop: 212)
    /// The middle of Space's row and of the three bands over it.
    static let rows: [YapHoldSpaceGear: CGFloat] = [.character: 235, .word: 185, .clause: 131, .sentence: 77]

    var engine = YapHoldSpaceCanvasEngine()
    var before: String
    var after: String
    var point: CGPoint
    var time: TimeInterval = 10
    var log: [YapHoldSpaceEffect] = []

    init(_ before: String, _ after: String = "", faults: [YapFaultLineCandidate] = [], beforeIsWindow: Bool = false) {
        self.before = before
        self.after = after
        point = CGPoint(x: 200, y: Self.rows[.character]!)
        engine.latch(
            at: point, time: time,
            snapshot: YapHoldSpaceSnapshot(before: before, after: after, beforeIsWindow: beforeIsWindow),
            bands: Self.bands, faultLines: faults
        )
    }

    /// The whole text, with `|` where the cursor is.
    var text: String { before + "|" + after }

    mutating func take(_ effects: [YapHoldSpaceEffect]) {
        log += effects
        for case .moveCaret(let count) in effects {
            if count > 0 {
                before += after.prefix(count)
                after = String(after.dropFirst(count))
            } else {
                after = before.suffix(-count) + after
                before = String(before.dropLast(-count))
            }
        }
    }

    /// Slowly enough to be no flick, unless it is said how long it takes.
    @discardableResult
    mutating func slide(_ dx: CGFloat, _ dy: CGFloat = 0, over duration: TimeInterval? = nil) -> [YapHoldSpaceEffect] {
        let start = log.count, from = point
        let pieces = max(Int(max(abs(dx), abs(dy)) / 5), 1)
        let step = duration.map { $0 / Double(pieces) } ?? 0.02
        for piece in 1...pieces {
            let share = CGFloat(piece) / CGFloat(pieces)
            point = CGPoint(x: from.x + dx * share, y: from.y + dy * share)
            time += step
            take(engine.moved(to: point, time: time))
        }
        return Array(log[start...])
    }

    mutating func shift(to gear: YapHoldSpaceGear) {
        slide(0, Self.rows[gear]! - point.y)
        time += 0.2
    }

    mutating func rest(_ duration: TimeInterval) -> [YapHoldSpaceEffect] {
        time += duration
        let effects = engine.tick(now: time)
        take(effects)
        return effects
    }

    @discardableResult
    mutating func lift() -> YapHoldSpaceEditPlan? {
        let release = engine.ended(at: time)
        take(release.effects)
        if let plan = release.plan {
            XCTAssertEqual(plan.before, before)
            XCTAssertEqual(plan.after, after)
            if let applied = plan.applied() { (before, after) = applied } else { XCTFail("the plan goes past the text") }
        }
        return release.plan
    }
}

final class YapHoldSpaceCanvasEngineTests: XCTestCase {
    // MARK: Leader or canvas

    func testWhatTheFingerDoesFirstSettlesIt() {
        func outcome(_ dx: CGFloat, _ dy: CGFloat, _ held: TimeInterval = 0.1, slides: Bool = true) -> YapHoldSpaceLatch.Outcome {
            YapHoldSpaceLatch.outcome(dx: dx, dy: dy, heldFor: held, allowsSlide: slides)
        }
        XCTAssertEqual(YapHoldSpaceLatch.holdDelay, 0.3)
        XCTAssertEqual(outcome(0, 0), .undecided)
        XCTAssertEqual(outcome(3, -4, 0.299), .undecided)
        XCTAssertEqual(outcome(3, -4, 0.3), .held)
        XCTAssertEqual(outcome(-10, 2), .slid)
        XCTAssertEqual(outcome(10, -10), .slid, "sideways first")
        XCTAssertEqual(outcome(2, -20), .upward)
        XCTAssertEqual(outcome(2, -20, 0.9), .upward, "it went up before it was held")
        XCTAssertEqual(outcome(2, 20), .drifted)
        XCTAssertEqual(outcome(40, 0, slides: false), .drifted, "with sliding switched off")
        XCTAssertEqual(
            YapHoldSpaceLatch.outcome(dx: 0, dy: 0, heldFor: 0.3, holdDelay: 0.5), .undecided, "the delay can be set"
        )
    }

    func testAChordAndTheCanvasNeverHaveTheFingerBoth() throws {
        let request = YapKeyLayoutRequest(availableWidth: 390, keyboardType: .default)
        var arbiter = YapTouchArbiter(layout: request)
        arbiter.gestures = YapTouchGestureOptions(spaceSlide: true, spaceHoldDelay: YapHoldSpaceLatch.holdDelay)
        let snapshot = arbiter.snapshot
        let space = try XCTUnwrap(snapshot.key(.space)).visualFrame, letter = try XCTUnwrap(snapshot.key(typing: "a")).visualFrame
        let start = CGPoint(x: space.midX, y: space.midY), up = CGPoint(x: letter.midX, y: letter.midY)
        let config = YapSpaceLeaderConfig(isEnabled: true, bindings: ["a": .text("hi")])
        func began(_ effects: [YapTouchEffect]) -> Bool {
            effects.contains(.trackpadBegan(touchID: 1)) || effects.contains(.caretSlideBegan(touchID: 1))
        }
        func event(_ point: CGPoint, _ time: TimeInterval) -> YapTouchEvent { YapTouchEvent(touchID: 1, point: point, timestamp: time) }

        // Held a moment, then straight up: a chord, and never the canvas however long it takes.
        var leader = YapSpaceLeaderChordEngine(config: config)
        leader.began(at: start, time: 0)
        _ = arbiter.touchBegan(event(start, 0))
        XCTAssertEqual(arbiter.nextDeadline, 0.3)
        XCTAssertFalse(began(arbiter.touchMoved(event(CGPoint(x: start.x, y: start.y - 40), 0.22))))
        XCTAssertEqual(leader.moved(to: CGPoint(x: start.x, y: start.y - 40), time: 0.22, in: snapshot), .leading(letter: nil))
        XCTAssertFalse(began(arbiter.tick(now: 1)))
        leader.canvasLatched()
        XCTAssertEqual(leader.moved(to: up, time: 1, in: snapshot), .leading(letter: "a"), "a chord that began is kept")
        _ = arbiter.cancelAll()

        // Held on: the canvas, and up is one of its gears from then on.
        leader = YapSpaceLeaderChordEngine(config: config)
        leader.began(at: start, time: 2)
        _ = arbiter.touchBegan(event(start, 2))
        XCTAssertFalse(began(arbiter.tick(now: 2.29)))
        XCTAssertTrue(began(arbiter.tick(now: 2.3)))
        leader.canvasLatched()
        XCTAssertEqual(leader.moved(to: up, time: 2.4, in: snapshot), .trackpad)
        XCTAssertNil(leader.ended())
        _ = arbiter.cancelAll()

        // Sideways first: at once.
        _ = arbiter.touchBegan(event(start, 4))
        XCTAssertTrue(began(arbiter.touchMoved(event(CGPoint(x: start.x + 11, y: start.y - 3), 4.05))))
        _ = arbiter.cancelAll()

        // Without the Lens it is as long as it was.
        arbiter.gestures = .all
        _ = arbiter.touchBegan(event(start, 6))
        XCTAssertEqual(try XCTUnwrap(arbiter.nextDeadline), 6.38, accuracy: 0.0001)
    }

    // MARK: Units

    func testTextIsCutIntoWordsClausesAndSentences() {
        func cut(_ text: String, _ gear: YapHoldSpaceGear) -> [String] {
            let units = YapHoldSpaceUnits(before: text, after: "")
            return units.units(for: gear).map(units.text)
        }
        XCTAssertEqual(cut("Don't stop, well-known 'fox' at 3:30 👍🏽!", .word), ["Don't", "stop", "well-known", "fox", "at", "3:30", "👍🏽"])
        XCTAssertEqual(
            cut("Ask Dr. Li. It is 3.14, e.g. pi! Really?\nNew line", .sentence),
            ["Ask Dr. Li.", "It is 3.14, e.g. pi!", "Really?", "New line"]
        )
        XCTAssertEqual(cut("I came, I saw; it was well-known: at 3:30", .clause), ["I came,", "I saw;", "it was well-known:", "at 3:30"])
        XCTAssertEqual(cut("One — two - three (four), five", .clause), ["One —", "two -", "three", "(four),", "five"])
        XCTAssertEqual(cut("I wanted to go but it was raining", .clause), ["I wanted to go", "but it was raining"])
        XCTAssertEqual(cut("salt and pepper", .clause), ["salt and pepper"], "that joins two words, not two clauses")
        for gear in YapHoldSpaceGear.allCases { XCTAssertEqual(cut("", gear), []) }
        XCTAssertEqual(cut(" \n ", .sentence), [])
    }

    func testTheGearIsHowHighTheFingerIs() throws {
        let bands = Canvas.bands
        for (gear, y) in Canvas.rows { XCTAssertEqual(bands.gear(atY: y), gear) }
        XCTAssertEqual(bands.gear(atY: -100), .sentence)
        XCTAssertEqual(bands.gear(atY: 900), .character)
        // It takes a little more than the edge to change, either way.
        XCTAssertEqual(bands.gear(atY: 209, from: .character), .character)
        XCTAssertEqual(bands.gear(atY: 205, from: .character), .word)
        XCTAssertEqual(bands.gear(atY: 214, from: .word), .word)
        XCTAssertEqual(bands.gear(atY: 219, from: .word), .character)
        XCTAssertEqual(bands.gear(atY: 77, from: .character), .sentence, "however far it jumps")
        // On the real deck they are its rows.
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: .default))
        let real = YapHoldSpaceBands(snapshot: snapshot)
        for (key, gear) in [("t", YapHoldSpaceGear.sentence), ("g", .clause), ("v", .word)] {
            XCTAssertEqual(real.gear(atY: try XCTUnwrap(snapshot.key(typing: key)).visualFrame.midY), gear, key)
        }
        XCTAssertEqual(real.gear(atY: try XCTUnwrap(snapshot.key(.space)).visualFrame.midY), .character)
    }

    func testEachGearStepsByItsOwnUnit() {
        let text = "It rained. We stayed in, and we read. Then we slept"
        var canvas = Canvas(text)
        canvas.slide(-17.5)
        XCTAssertEqual(canvas.text, "It rained. We stayed in, and we read. Then we sle|pt")
        canvas.shift(to: .word)
        XCTAssertEqual(canvas.engine.gear, .word)
        XCTAssertTrue(canvas.log.contains(.gearChanged(.word)))
        canvas.slide(-25)
        XCTAssertEqual(canvas.text, "It rained. We stayed in, and we read. Then we| slept")
        canvas.shift(to: .clause)
        canvas.slide(-41)
        XCTAssertEqual(canvas.text, "It rained. We stayed in, and we read.| Then we slept")
        canvas.slide(-41)
        XCTAssertEqual(canvas.text, "It rained. We stayed in,| and we read. Then we slept")
        canvas.shift(to: .sentence)
        canvas.slide(-57)
        XCTAssertEqual(canvas.text, "It rained.| We stayed in, and we read. Then we slept")
        canvas.slide(57 * 2)
        XCTAssertEqual(canvas.text, text + "|")
        canvas.shift(to: .character)
        canvas.slide(-9)
        XCTAssertEqual(canvas.text, "It rained. We stayed in, and we read. Then we slep|t")
        XCTAssertNil(canvas.lift())
        XCTAssertFalse(canvas.engine.isLive)
    }

    func testTheEndOfASentenceIsHeavierThanTheEndOfAWord() {
        var canvas = Canvas("One two. Three", " four")
        func weight(_ dx: CGFloat) -> YapHoldSpaceGear? {
            canvas.slide(dx).compactMap { if case .crossed(let gear) = $0 { return gear } else { return nil } }.max()
        }
        XCTAssertEqual(weight(-9), .word, "out of the end of a word")
        XCTAssertEqual(weight(-9), .character)
        XCTAssertEqual(weight(-9 * 4), .character)
        XCTAssertEqual(weight(-9), .sentence)
    }

    func testMoreTextIsAskedForAtTheEndAndNotSavedUp() {
        var canvas = Canvas("ab", "cd")
        XCTAssertTrue(canvas.slide(-60).contains(.needsText))
        XCTAssertEqual(canvas.text, "|abcd")
        canvas.slide(9)
        XCTAssertEqual(canvas.text, "a|bcd", "what went past the end is not walked back")
        XCTAssertTrue(canvas.engine.holds(YapHoldSpaceSnapshot(before: "a", after: "bcd")))
        canvas.engine.load(YapHoldSpaceSnapshot(before: "One a", after: "bcd"))
        XCTAssertEqual(canvas.engine.caret, 5)
        XCTAssertEqual(canvas.engine.lens.text, "One abcd")
    }

    func testAVeryLongTextIsOnlyKeptRoundTheCursor() {
        let long = String(repeating: "word ", count: 2_000)
        var engine = YapHoldSpaceCanvasEngine()
        let snapshot = YapHoldSpaceSnapshot(before: long, after: long)
        engine.latch(at: .zero, time: 0, snapshot: snapshot, bands: Canvas.bands)
        XCTAssertEqual(engine.caret, YapHoldSpaceCanvasEngine.window)
        XCTAssertFalse(engine.holds(snapshot), "there is more to load at its end")
        XCTAssertEqual(engine.lens.text.count, 2 * YapHoldSpaceCanvasEngine.reach)
    }

    // MARK: The Lens

    func testTheLensIsCentredOnTheCursor() {
        let canvas = Canvas("Line one\nThe quick bro", "wn fox")
        let lens = canvas.engine.lens
        XCTAssertFalse(lens.isTextHidden)
        XCTAssertEqual(lens.text, "Line one↵The quick brown fox")
        XCTAssertEqual(lens.caretOffset, 22)
        XCTAssertEqual(lens.unit, 21..<22)
        XCTAssertNil(lens.tile)
        // Offsets are of the part that is shown.
        let long = Canvas(String(repeating: "abcde ", count: 30) + "here", " now").engine.lens
        XCTAssertEqual(long.caretOffset, YapHoldSpaceCanvasEngine.reach)
        XCTAssertEqual(long.text.count, YapHoldSpaceCanvasEngine.reach + 4)
        var words = Canvas("The quick bro", "wn fox")
        words.shift(to: .word)
        XCTAssertEqual(words.engine.lens.unit, 10..<15)
        XCTAssertEqual(words.engine.lens.gear, .word)
    }

    func testAPrivateFieldShowsNothingAndMovesNothing() {
        for snapshot in [
            YapHoldSpaceSnapshot(before: "hunter2", after: "", isSensitive: true), .hidden,
            YapHoldSpaceSnapshot(before: nil, after: nil), YapHoldSpaceSnapshot(before: "", after: "")
        ] {
            var engine = YapHoldSpaceCanvasEngine()
            engine.latch(
                at: CGPoint(x: 200, y: 77), time: 0, snapshot: snapshot, bands: Canvas.bands,
                faultLines: [YapFaultLineCandidate(word: "hunter2", reason: .glide, alternates: ["hunted"])]
            )
            XCTAssertTrue(engine.isLive)
            XCTAssertTrue(engine.isTextHidden)
            XCTAssertEqual(engine.lens, YapHoldSpaceLens())
            XCTAssertEqual(engine.moved(to: CGPoint(x: 300, y: 77), time: 0.1), [], "the plain trackpad has it")
            XCTAssertNil(engine.nextDeadline)
            XCTAssertEqual(engine.tick(now: 9), [])
            XCTAssertEqual(engine.ended(at: 9), YapHoldSpaceCanvasEngine.Release())
        }
        XCTAssertNil(YapHoldSpaceSnapshot(before: "hunter2", after: "x", isSensitive: true).before)
        let open = Canvas("my words", "", faults: [YapFaultLineCandidate(word: "words", reason: .glide, alternates: ["swords"])])
        for described in ["\(open.engine)", "\(open.engine.lens)", String(reflecting: open.engine)] {
            XCTAssertFalse(described.contains("words\""))
            XCTAssertFalse(described.contains("my words"))
        }
    }

    // MARK: Flicks

    func testALiftInFullFlightThrowsTheCursorToTheNextSeam() {
        var canvas = Canvas("", "One two three four. Five")
        canvas.slide(44, over: 0.04)
        XCTAssertNil(canvas.lift())
        XCTAssertEqual(canvas.text, "One two| three four. Five", "on to the end of the word")
        var words = Canvas("", "One two, three four. Five")
        words.shift(to: .word)
        words.slide(60, over: 0.05)
        words.lift()
        XCTAssertEqual(words.text, "One two,| three four. Five", "and of the clause from the words' gear")
        // One that has come to rest is no throw.
        var still = Canvas("", "One two three four. Five")
        still.slide(44, over: 0.04)
        still.time += 0.1
        still.lift()
        XCTAssertEqual(still.text, "One t|wo three four. Five")
    }

    // MARK: Fault lines

    private let doubtful = YapFaultLineCandidate(word: "quack", reason: .autocorrect, alternates: ["quick", "quirk", "quark", "queue"])

    func testDoubtfulWordsAreMarkedEachOnce() {
        XCTAssertEqual(doubtful.alternates, ["quick", "quirk", "quark"], "three at most")
        XCTAssertEqual(YapFaultLineCandidate(word: "a", reason: .glide, alternates: ["a", "", "b", "b"]).alternates, ["b"])
        let glide = YapFaultLineCandidate(word: "fix", reason: .glide, alternates: ["fox"])
        let canvas = Canvas("The quack and the quack fix", "", faults: [doubtful, glide, YapFaultLineCandidate(word: "gone", reason: .glide)])
        XCTAssertEqual(canvas.engine.lens.marks.map(\.range), [18..<23, 24..<27], "the last of two that look alike")
        XCTAssertEqual(canvas.engine.lens.marks.map(\.reason), [.autocorrect, .glide])
        var placed = doubtful
        placed.range = 4..<9
        XCTAssertEqual(Canvas("The quack and the quack", "", faults: [placed]).engine.lens.marks.map(\.range), [4..<9])
        placed.range = 5..<10
        XCTAssertEqual(Canvas("The quack and", "", faults: [placed]).engine.lens.marks.map(\.range), [4..<9], "it has moved")
    }

    func testAFlickGoesToADoubtfulWordAndAnAlternateTakesItsPlace() {
        for (dx, picked) in [(CGFloat(-60), "quick"), (0, "quirk"), (60, "quark")] {
            var canvas = Canvas("The quack brown fox", " jumps", faults: [doubtful])
            XCTAssertTrue(canvas.slide(-70, over: 0.05).contains(.snappedToFault))
            XCTAssertEqual(canvas.text, "The quack| brown fox jumps")
            XCTAssertEqual(canvas.engine.lens.alternates, ["quick", "quirk", "quark"])
            XCTAssertNil(canvas.engine.lens.selectedAlternate)
            XCTAssertTrue(canvas.engine.lens.marks[0].isSnapped)
            XCTAssertEqual(canvas.engine.lens.unit, 4..<9, "the whole word, whatever the gear")
            // The flick has run out. Up, and along to one of them.
            canvas.time += 0.1
            canvas.slide(0, -24)
            XCTAssertEqual(canvas.engine.lens.selectedAlternate, 1)
            canvas.slide(dx)
            let plan = canvas.lift()
            XCTAssertEqual(plan?.kind, .swap)
            XCTAssertEqual(plan?.steps, [.delete(5), .insert(picked)])
            XCTAssertEqual(canvas.text, "The \(picked)| brown fox jumps")
        }
    }

    func testAFaultLineIsLeftByGoingOn() {
        var canvas = Canvas("The quack brown fox", "", faults: [doubtful])
        canvas.slide(-70, over: 0.05)
        canvas.time += 0.1
        canvas.slide(0, -24)
        canvas.slide(0, 24)
        XCTAssertNil(canvas.engine.lens.selectedAlternate, "back down is none of them")
        canvas.slide(40)
        XCTAssertTrue(canvas.engine.lens.alternates.isEmpty)
        canvas.slide(9)
        XCTAssertGreaterThan(canvas.before.count, "The quack".count)
        XCTAssertNil(canvas.lift())
        // Let go of with none picked, nothing changes.
        var idle = Canvas("The quack brown fox", "", faults: [doubtful])
        idle.slide(-70, over: 0.05)
        idle.time += 0.2
        XCTAssertNil(idle.lift())
        XCTAssertEqual(idle.text, "The quack| brown fox")
        // The other way there is no doubtful word.
        var away = Canvas("The quack", " brown fox and more", faults: [doubtful])
        XCTAssertFalse(away.slide(70, over: 0.05).contains(.snappedToFault))
        // One with nothing to offer is only gone to.
        var bare = Canvas("The quack brown fox", "", faults: [YapFaultLineCandidate(word: "quack", reason: .offRhythm)])
        bare.slide(-70, over: 0.05)
        bare.time += 0.1
        bare.slide(0, -24)
        XCTAssertNil(bare.engine.lens.selectedAlternate)
        XCTAssertNil(bare.lift())
    }

    // MARK: Grip

    func testAFingerAtRestLiftsTheWordUnderIt() {
        var canvas = Canvas("the quick brown fox")
        XCTAssertNil(canvas.engine.nextDeadline, "it has not gone anywhere yet: this is the hold that opened the Lens")
        XCTAssertEqual(canvas.rest(1), [])
        canvas.slide(-9 * 6)
        let start = canvas.time
        XCTAssertEqual(try XCTUnwrap(canvas.engine.nextDeadline), start + 0.35, accuracy: 0.03)
        XCTAssertEqual(canvas.rest(0.3), [])
        canvas.slide(3, 2)
        XCTAssertEqual(canvas.rest(0.06), [.gripped], "a thumb that rolls a little is at rest")
        XCTAssertEqual(canvas.engine.grippedUnit, "brown")
        let lens = canvas.engine.lens
        XCTAssertEqual(lens.tile, YapHoldSpaceLens.Tile(text: "brown", isDiscarding: false))
        XCTAssertEqual(lens.text, "the quick fox")
        XCTAssertEqual(lens.caretOffset, 10)
        XCTAssertNil(canvas.lift(), "put back where it was")
        XCTAssertEqual(canvas.text, "the quick bro|wn fox")
        // Six points are a move.
        var moving = Canvas("the quick brown fox")
        moving.slide(-20)
        _ = moving.rest(0.3)
        moving.slide(-7)
        XCTAssertEqual(moving.rest(0.1), [])
        // Lifted before a clock said so.
        var late = Canvas("the quick brown fox")
        late.slide(-20)
        late.time += 0.4
        XCTAssertNil(late.lift())
        XCTAssertTrue(late.log.contains(.gripped))
    }

    private func gripped(_ before: String, _ after: String = "", gear: YapHoldSpaceGear = .word, isWindow: Bool = false) -> Canvas {
        var canvas = Canvas(before, after, beforeIsWindow: isWindow)
        canvas.shift(to: gear)
        _ = canvas.rest(0.4)
        return canvas
    }

    func testACarriedWordGoesInBetweenOthers() {
        for (dx, result) in [
            (CGFloat(-31), "the brown| quick fox jumps"), (-62, "brown| the quick fox jumps"), (-300, "brown| the quick fox jumps"),
            (31, "the quick fox brown| jumps"), (62, "the quick fox jumps brown|"), (0, "the quick brown| fox jumps")
        ] {
            var canvas = gripped("the quick brown", " fox jumps")
            XCTAssertEqual(canvas.engine.grippedUnit, "brown")
            let effects = canvas.slide(dx)
            XCTAssertEqual(effects.contains(.slotChanged), dx != 0)
            let plan = canvas.lift()
            XCTAssertEqual(plan?.kind, dx == 0 ? nil : .move)
            XCTAssertEqual(canvas.text, result, "\(dx)")
        }
        var plan = gripped("the quick brown", " fox jumps")
        plan.slide(-31)
        XCTAssertEqual(plan.engine.lens.text, "the quick fox jumps")
        XCTAssertEqual(plan.engine.lens.caretOffset, 4, "the gap is where it would go")
        XCTAssertEqual(plan.lift()?.steps, [.move(1), .delete(6), .move(-6), .insert("brown "), .move(-1)])

        // The last word leaves its full stop where it is.
        var last = gripped("the quick fox", ".")
        last.slide(-31)
        last.lift()
        XCTAssertEqual(last.text, "the fox| quick.")
        // Emoji count as one, whatever they are made of.
        var emoji = gripped("a 👩‍👩‍👧 b", "")
        emoji.slide(-31)
        emoji.lift()
        XCTAssertEqual(emoji.text, "a b| 👩‍👩‍👧")
        var clause = gripped("I came, I saw,", " I left.", gear: .clause)
        XCTAssertEqual(clause.engine.grippedUnit, "I saw,")
        clause.slide(-31)
        clause.lift()
        XCTAssertEqual(clause.text, "I saw,| I came, I left.")
    }

    func testAWordCarriedOffTheTopIsDeleted() {
        var canvas = gripped("the quick", " brown fox")
        XCTAssertEqual(canvas.slide(0, 45 - canvas.point.y).filter { $0 == .discardChanged(true) }.count, 1)
        XCTAssertEqual(canvas.engine.lens.tile?.isDiscarding, true)
        let plan = canvas.lift()
        XCTAssertEqual(plan?.kind, .discard)
        XCTAssertEqual(plan?.removed, "quick ", "all of it, for Undo to put back")
        XCTAssertEqual(canvas.text, "the |brown fox")
        // Back down, it is kept.
        var kept = gripped("the quick", " brown fox")
        kept.slide(0, 45 - kept.point.y)
        XCTAssertTrue(kept.slide(0, 60).contains(.discardChanged(false)))
        XCTAssertNil(kept.lift())
        XCTAssertEqual(kept.text, "the quick| brown fox")
    }

    func testHalfAWordIsNotPickedUp() {
        // The app shows the text from somewhere in the middle of a word.
        let canvas = gripped("ick", " brown", isWindow: true)
        XCTAssertNil(canvas.engine.grippedUnit)
        XCTAssertNil(canvas.engine.nextDeadline, "nor asked for again and again")
        var next = gripped("ick brown", "", isWindow: true)
        XCTAssertEqual(next.engine.grippedUnit, "brown")
        next.slide(-90)
        XCTAssertNil(next.lift(), "nothing goes in before the half")
    }

    func testATakenFingerDoesNothing() {
        var canvas = gripped("the quick brown", " fox")
        canvas.slide(-31)
        canvas.engine.cancel()
        XCTAssertNil(canvas.lift())
        XCTAssertEqual(canvas.engine, YapHoldSpaceCanvasEngine())
    }

    func testAPlanThatDoesNotFitIsNone() {
        let plan = YapHoldSpaceEditPlan(kind: .move, steps: [.move(9)], before: "ab", after: "c", removed: "", inserted: "")
        XCTAssertNil(plan.applied())
    }
}

// MARK: - In the text

final class YapHoldSpaceCoordinatorTests: XCTestCase {
    private struct Checker: YapSpellChecking {
        var guesses: [String: [String]] = [:]
        func isMisspelled(_ word: String, language: String) -> Bool { guesses[word.lowercased()] != nil }
        func guesses(forWord word: String, language: String) -> [String] { guesses[word.lowercased()] ?? [] }
        func completions(forPartialWord partial: String, language: String) -> [String] { [] }
    }

    private func typing(
        _ text: String, cursor: Int? = nil, traits: YapTextFieldTraits = YapTextFieldTraits(), guesses: [String: [String]] = [:]
    ) -> (YapTypingSessionCoordinator, YapInMemoryTextBridge) {
        let bridge = YapInMemoryTextBridge(text: text, cursorGraphemeOffset: cursor)
        let coordinator = YapTypingSessionCoordinator(bridge: bridge, spellChecker: Checker(guesses: guesses), traits: traits)
        coordinator.tracksFaultLines = true
        return (coordinator, bridge)
    }

    private func marked(_ bridge: YapInMemoryTextBridge) -> String { bridge.textBeforeCursor + "|" + bridge.textAfterCursor }

    func testTheCursorMovesByWholeCharacters() {
        let (coordinator, bridge) = typing("hi 👩‍👩‍👧 you", cursor: 4)
        XCTAssertEqual(coordinator.holdSpaceSnapshot, .hidden, "Space is not held")
        coordinator.handleTrackpadBegan(now: 1)
        XCTAssertEqual(coordinator.holdSpaceSnapshot.before, "hi 👩‍👩‍👧")
        XCTAssertEqual(coordinator.handleHoldSpaceMove(graphemes: -1, now: 1).trackpadStep?.graphemeSteps, -1)
        XCTAssertEqual(marked(bridge), "hi |👩‍👩‍👧 you")
        XCTAssertEqual(coordinator.handleHoldSpaceMove(graphemes: 99, now: 1).trackpadStep?.graphemeSteps, 5)
        XCTAssertEqual(coordinator.holdSpaceSnapshot, YapHoldSpaceSnapshot(before: bridge.text, after: ""))
        coordinator.handleTrackpadEnded(now: 2)
        XCTAssertEqual(coordinator.holdSpaceSnapshot, .hidden)
    }

    func testMoreIsReadAtTheEndOfAWindow() {
        let (coordinator, bridge) = typing("one two three four", cursor: 13)
        bridge.contextWindow = 5
        coordinator.handleTrackpadBegan(now: 1)
        coordinator.handleHoldSpaceMove(graphemes: -5, now: 1)
        XCTAssertEqual(coordinator.holdSpaceSnapshot.before, "")
        XCTAssertEqual(coordinator.refreshHoldSpaceSnapshot().before, " two ")
    }

    private func carried(_ coordinator: YapTypingSessionCoordinator, up: Bool) throws -> YapHoldSpaceEditPlan {
        var engine = YapHoldSpaceCanvasEngine()
        let bands = YapHoldSpaceBands(deckTop: 50, spaceTop: 212)
        engine.latch(at: CGPoint(x: 0, y: 230), time: 0, snapshot: coordinator.holdSpaceSnapshot, bands: bands)
        _ = engine.moved(to: CGPoint(x: 0, y: 185), time: 0.1)
        XCTAssertEqual(engine.tick(now: 0.5), [.gripped])
        _ = engine.moved(to: up ? CGPoint(x: 0, y: 20) : CGPoint(x: -31, y: 185), time: 0.6)
        return try XCTUnwrap(engine.ended(at: 1).plan)
    }

    func testAWordIsCarriedInTheField() throws {
        let (coordinator, bridge) = typing("the quick brown fox", cursor: 15)
        coordinator.handleTrackpadBegan(now: 1)
        let plan = try carried(coordinator, up: false)
        XCTAssertTrue(coordinator.handleHoldSpaceEdit(plan, now: 2).contains(.inserted))
        XCTAssertEqual(marked(bridge), "the brown| quick fox")
        coordinator.handleTrackpadEnded(now: 2)
        coordinator.handleCharacter("s", now: 3)
        XCTAssertEqual(marked(bridge), "the browns| quick fox", "typing goes on from there")
    }

    func testAWordThatWasDroppedComesBackWithUndo() throws {
        let (coordinator, bridge) = typing("the quick brown fox", cursor: 9)
        coordinator.handleTrackpadBegan(now: 1)
        let plan = try carried(coordinator, up: true)
        XCTAssertTrue(coordinator.handleHoldSpaceEdit(plan, now: 2).contains(.sweepDeleted(graphemes: 6)))
        XCTAssertEqual(marked(bridge), "the |brown fox")
        coordinator.handleTrackpadEnded(now: 2)
        coordinator.handleHostCallback(now: 2.1)
        let pill = try XCTUnwrap(coordinator.pinnedQuickType?.slots.compactMap { $0 }.first { $0.kind == .restoreDeleted })
        coordinator.handleSuggestionTap(pill, now: 3)
        XCTAssertEqual(bridge.text, "the quick brown fox")
    }

    func testAPlanForOtherTextIsNotDone() throws {
        let (coordinator, bridge) = typing("the quick brown fox", cursor: 15)
        coordinator.handleTrackpadBegan(now: 1)
        var plan = try carried(coordinator, up: false)
        plan.before = "some other text"
        XCTAssertTrue(coordinator.handleHoldSpaceEdit(plan, now: 2).contains(.ignored))
        // An external change in the host field mid-drag also cancels before any delete fires.
        plan.before = "the quick brown"
        bridge.setText("something completely different", cursorGraphemeOffset: 15)
        XCTAssertTrue(coordinator.handleHoldSpaceEdit(plan, now: 2).contains(.ignored), "live host text changed mid-drag")
        XCTAssertEqual(bridge.text, "something completely different")
        XCTAssertEqual(bridge.deleteCallCount, 0)
        bridge.setText("the quick brown fox", cursorGraphemeOffset: 15)
        coordinator.handleTrackpadEnded(now: 2)
        XCTAssertTrue(coordinator.handleHoldSpaceEdit(plan, now: 2).contains(.ignored), "Space was let go of")
        XCTAssertEqual(bridge.text, "the quick brown fox")
        XCTAssertEqual(bridge.deleteCallCount, 0)
    }

    func testDoubtfulWordsAreRememberedAndPutRight() throws {
        let (coordinator, bridge) = typing("")
        coordinator.handleGlide(candidates: ["fix", "fox", "fux"], now: 1)
        XCTAssertEqual(coordinator.faultLines.candidates.map(\.alternates), [["Fox", "Fux"]], "as they would be typed here")
        let word = try XCTUnwrap(coordinator.faultLines.candidates.first).word
        coordinator.handleTrackpadBegan(now: 2)
        let plan = YapHoldSpaceEditPlan(
            kind: .swap, steps: [.delete(word.count), .insert("Fox")], before: bridge.text, after: "", removed: word, inserted: "Fox"
        )
        XCTAssertTrue(coordinator.handleHoldSpaceEdit(plan, now: 3).contains(.suggestionAccepted))
        XCTAssertEqual(bridge.text, "Fox")
        XCTAssertTrue(coordinator.faultLines.candidates.isEmpty, "it is not doubtful any more")
    }

    func testAutocorrectsChangesAreMarkedWithWhatWasTyped() {
        let (coordinator, bridge) = typing("", guesses: ["teh": ["the"]])
        for (index, letter) in "see teh ".enumerated() {
            let now = Double(index) * 0.1
            if letter == " " { coordinator.handleSpace(now: now) } else { coordinator.handleCharacter(String(letter), now: now) }
        }
        XCTAssertEqual(bridge.text.lowercased(), "see the ")
        XCTAssertEqual(coordinator.faultLines.candidates, [YapFaultLineCandidate(word: "the", reason: .autocorrect, alternates: ["teh"])])
        coordinator.handleDisappear()
        XCTAssertTrue(coordinator.faultLines.candidates.isEmpty)
        XCTAssertTrue(coordinator.rememberedText.isEmpty)
    }

    func testNothingIsRememberedOrShownOfAPrivateField() {
        for traits in [YapTextFieldTraits(isSecureTextEntry: true), YapTextFieldTraits(isCodeOrIdentifierField: true)] {
            let (coordinator, _) = typing("hunter2", traits: traits)
            coordinator.handleGlide(candidates: ["fix", "fox"], now: 1)
            coordinator.handleTrackpadBegan(now: 2)
            XCTAssertEqual(coordinator.holdSpaceSnapshot, .hidden)
            XCTAssertEqual(coordinator.refreshHoldSpaceSnapshot(), .hidden)
            XCTAssertTrue(coordinator.faultLines.candidates.isEmpty)
        }
        let (coordinator, _) = typing("")
        coordinator.handleGlide(candidates: ["fix", "fox"], now: 1)
        coordinator.tracksFaultLines = false
        XCTAssertTrue(coordinator.faultLines.candidates.isEmpty)
    }

    func testAWordTypedHaltinglyIsDoubtful() {
        var ledger = YapFaultLineLedger()
        var now = 0.0
        func type(_ word: String, pause: TimeInterval? = nil) {
            for (index, _) in word.enumerated() {
                now += index == 2 ? pause ?? 0.12 : 0.12
                ledger.letterTyped(at: now)
            }
            ledger.wordFinished(word)
            now += 0.3
        }
        type("strange", pause: 0.9)
        XCTAssertTrue(ledger.candidates.isEmpty, "it is not known yet how fast these thumbs are")
        for _ in 0..<4 { type("steady") }
        XCTAssertTrue(ledger.candidates.isEmpty)
        type("rhythm", pause: 0.9)
        XCTAssertEqual(ledger.candidates, [YapFaultLineCandidate(word: "rhythm", reason: .offRhythm)])
        type("coffee", pause: 30)
        XCTAssertEqual(ledger.candidates.count, 1, "the user was away")
        for index in 0..<40 { ledger.note(YapFaultLineCandidate(word: "w\(index)", reason: .glide, alternates: ["x"])) }
        XCTAssertEqual(ledger.candidates.count, YapFaultLineLedger.capacity)
        XCTAssertEqual(ledger.candidates.last?.word, "w39")
    }
}
