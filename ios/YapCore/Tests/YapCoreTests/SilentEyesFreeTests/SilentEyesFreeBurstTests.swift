import XCTest
@testable import YapCore

final class SilentEyesFreeBurstTests: XCTestCase {
    private static let deck = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
    private var geometry: YapReedGeometry { YapReedGeometry.deck(Self.deck)! }

    /// Always the same numbers, spread as a normal distribution is.
    private struct Noise {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func normal() -> Double { (-2 * log(max(uniform(), 1e-12))).squareRoot() * cos(2 * .pi * uniform()) }
    }

    /// `text` typed with every tap off by `dx`, `dy` and some more, in key widths. What goes into the
    /// field is the letter that was hit.
    private func typed(_ text: String, dx: Double = 0, dy: Double = 0, spread: Double = 0, seed: UInt64 = 7) -> YapBurstSentence {
        var sentence = YapBurstSentence(), field = "", noise = Noise(state: seed)
        let geometry = geometry, unit = geometry.unit
        for character in text {
            var output = String(character), point: CGPoint?
            if let center = geometry.center(of: character) {
                let at = CGPoint(
                    x: center.x + (dx + noise.normal() * spread) * unit, y: center.y + (dy + noise.normal() * spread) * unit)
                point = at
                let hit = geometry.nearestKeys(at: at, limit: 1)[0]
                output = character.isUppercase ? hit.uppercased() : String(hit)
            }
            field += output
            sentence.typed(output, at: point, before: field)
        }
        XCTAssertEqual(sentence.raw, field)
        return sentence
    }

    private func read(_ sentence: YapBurstSentence) -> String {
        var reader = YapBurstReader(geometry: geometry)
        let lattice = reader.lattice(for: sentence)
        XCTAssertEqual(lattice.source, sentence.raw, "what it is made from is what is in the field")
        let context = YapSilentContext(before: sentence.raw, gate: .closed)
        return YapReferenceSentenceDecoder().decode(lattice, in: context)?.text ?? sentence.raw
    }

    // MARK: - The latch

    func testTheLatchEndsByTheSameGestureAndByItself() {
        var latch = YapBurstLatch()
        XCTAssertFalse(latch.isIdle(at: 1_000))
        XCTAssertTrue(latch.toggle(at: 10))
        latch.keyTyped(at: 15)
        XCTAssertFalse(latch.isIdle(at: 24.9))
        XCTAssertTrue(latch.isIdle(at: 25))
        XCTAssertFalse(latch.toggle(at: 20))
        latch.keyTyped(at: 30)
        XCTAssertFalse(latch.isOn, "a key does not bring it back")
    }

    // MARK: - Following the field

    func testTheSentenceFollowsWhatIsInTheField() {
        var sentence = YapBurstSentence()
        var field = "Before. "
        func type(_ text: String, becomes: String? = nil) {
            field = becomes ?? field + text
            sentence.typed(text, at: .zero, before: field)
        }
        type("h", becomes: "Before. H")
        type("i")
        type(" ")
        XCTAssertEqual(sentence.raw, "Hi ", "with the capital the field gave it")
        type(" ", becomes: "Before. Hi. ")
        XCTAssertEqual(sentence.raw, "Hi. ")
        XCTAssertTrue(sentence.isFinished)
        field = "Before. Hi"
        sentence.shortened(before: field)
        XCTAssertEqual(sentence.raw, "Hi")
        sentence.shortened(before: field)
        XCTAssertEqual(sentence.raw, "Hi", "nothing went")
        // The app put something else there: none of it is ours, and nothing before it is.
        type("x", becomes: "Else entirely")
        XCTAssertTrue(sentence.isEmpty)
        XCTAssertFalse("\(typed("secret"))".contains("secret"))
    }

    func testWhereASentenceEnds() {
        for ended in ["ok. ", "ok?", "ok!", "ok\n", "see you."] { XCTAssertTrue(typed(ended).isFinished, ended) }
        for open in ["", "ok", "ok ", "dr. ", "e.g.", "3."] { XCTAssertFalse(typed(open).isFinished, open) }
    }

    // MARK: - Reading

    func testCleanTapsAreLeftAlone() {
        for text in ["see you at the station", "Tell Priyanka hello", "I'll be there at 7:30, ok"] {
            XCTAssertEqual(read(typed(text)), text)
        }
    }

    func testSlipsAndMarks() {
        var sentence = YapBurstSentence(), field = ""
        for (letter, aimed) in zip("(Helli)!", "(Hello)!") {
            field.append(letter)
            // Between the two keys, a little nearer to the wrong one.
            let point = geometry.center(of: letter).map { hit in
                let meant = geometry.center(of: aimed) ?? hit
                return CGPoint(x: (hit.x * 0.55 + meant.x * 0.45), y: hit.y)
            }
            sentence.typed(String(letter), at: point, before: field)
        }
        XCTAssertEqual(read(sentence), "(Hello)!", "with its capital, and what is round it")
    }

    /// The hand has slid over by almost half a key: read as it was hit it is nonsense, and most of it
    /// comes out right.
    func testABlindSentenceIsPutRight() {
        let sentences = [
            "i will be there in about ten minutes", "please start the meeting without me", "can you send me the address again",
            "the train is late so i will call you tonight", "thank you for the help with everything yesterday"
        ]
        var wrongTyped = 0, wrongRead = 0, words = 0
        for (index, text) in sentences.enumerated() {
            for seed in 1...4 {
                let sentence = typed(text, dx: 0.4, dy: 0.2, spread: 0.2, seed: UInt64(index * 10 + seed))
                let meant = text.split(separator: " ")
                words += meant.count
                wrongTyped += zip(meant, sentence.raw.split(separator: " ")).filter { $0 != $1 }.count
                wrongRead += zip(meant, read(sentence).split(separator: " ")).filter { $0.lowercased() != $1.lowercased() }.count
            }
        }
        print("Blind Burst: \(wrongTyped) of \(words) words wrong as typed, \(wrongRead) as read")
        XCTAssertGreaterThan(wrongTyped, words / 2)
        XCTAssertLessThan(wrongRead, words / 10)
    }

    /// On a deck whose rows are bent there is only the key that was hit to go by.
    func testADeckWithoutEvenRowsGoesByItsKeys() {
        XCTAssertNil(YapReedGeometry.deck(YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, layer: .numbers))))
        var reader = YapBurstReader(keys: YapLetterKeyMap.qwerty)
        var sentence = YapBurstSentence(), field = ""
        for letter in "thr station" {
            field.append(letter)
            sentence.typed(String(letter), at: CGPoint(x: -900, y: 4_000), before: field)
        }
        let lattice = reader.lattice(for: sentence)
        let context = YapSilentContext(before: field, gate: .closed)
        XCTAssertEqual(YapReferenceSentenceDecoder().decode(lattice, in: context)?.text, "the station")
        XCTAssertEqual(reader.touchModel, YapBurstTouchModel(), "and nothing is learned from it")
    }

    func testADoubtfulWordIsMarkedAndTicks() throws {
        // Right between "on" and "in", as far as the fingers say.
        var sentence = YapBurstSentence()
        let o = try XCTUnwrap(geometry.center(of: "o")), i = try XCTUnwrap(geometry.center(of: "i"))
        sentence.typed("o", at: CGPoint(x: (o.x + i.x) / 2, y: o.y), before: "o")
        sentence.typed("n", at: geometry.center(of: "n"), before: "on")
        sentence.typed(",", at: nil, before: "on,")
        var reader = YapBurstReader(geometry: geometry)
        let lattice = reader.lattice(for: sentence)
        XCTAssertEqual(YapBurstReader.doubts(in: lattice), 1)
        let context = YapSilentContext(before: "on,", gate: .closed)
        let decoding = YapReferenceSentenceDecoder().decode(lattice, in: context)
            ?? YapSilentDecoding(text: "on,", words: [.init("on,", typed: "on,", confidence: 0.1, alternates: ["in,"])])
        let doubts = YapBurstReader.doubts(in: decoding)
        XCTAssertEqual(doubts.map(\.reason), [.burst])
        XCTAssertTrue(["on", "in"].contains(try XCTUnwrap(doubts.first).word), "without the comma")

        // And they get to the ledger with the edit.
        let h = TypingHarness()
        h.coordinator.tracksFaultLines = true
        h.type("jello there")
        let edit = YapSilentEdit(source: .burst, replacing: "Jello there", with: "Hello there", doubts: [.init(word: "Hello", reason: .burst)])
        XCTAssertTrue(h.coordinator.handleSilentEdit(edit, now: 10).contains(.suggestionAccepted))
        XCTAssertEqual(h.coordinator.faultLines.candidates.last?.reason, .burst)

        XCTAssertEqual(YapBurstTicks.times(doubts: 0), [])
        XCTAssertEqual(YapBurstTicks.times(doubts: 2).count, 2)
        XCTAssertEqual(YapBurstTicks.times(doubts: 40).count, YapBurstTicks.maximum)
    }

    func testAutocorrectLeavesTheWordsAloneWhileItIsOn() {
        let guarding = YapBurstTokenGuard()
        XCTAssertFalse(guarding.protects("teh"))
        guarding.isOn = true
        XCTAssertTrue(guarding.protects("teh"))
    }

    // MARK: - On Reed

    private func touch(_ id: UInt64, _ phase: YapSilentTouch.Phase, _ x: CGFloat, _ time: TimeInterval, y: CGFloat = 70) -> YapSilentTouch {
        YapSilentTouch(id: id, phase: phase, point: CGPoint(x: x, y: y), time: time)
    }

    func testTwoFingersHeldOnReed() {
        var strip = YapBurstStripRecognizer()
        var step = strip.touched(touch(1, .began, 50, 1), isLatched: false) { true }
        XCTAssertFalse(step.keeps, "it may be a tap of Reed's")
        step = strip.touched(touch(2, .began, 200, 1.04), isLatched: false) { true }
        XCTAssertTrue(step.keeps)
        XCTAssertEqual(step.effects, [.withdraw(touch(1, .cancelled, 50, 1.04))])
        XCTAssertEqual(strip.tick(at: 1.4), [])
        XCTAssertEqual(strip.tick(at: 1.45), [.held])
        for id in [UInt64(1), 2] {
            step = strip.touched(touch(id, .ended, 50, 2), isLatched: true) { true }
            XCTAssertTrue(step.keeps)
            XCTAssertEqual(step.effects, [], "neither finger types")
        }
    }

    func testTwoQuickTapsAreReedsInTheOrderTheyLanded() {
        var strip = YapBurstStripRecognizer()
        let one = touch(1, .began, 50, 1), two = touch(2, .began, 200, 1.04), up = touch(2, .ended, 200, 1.1)
        _ = strip.touched(one, isLatched: false) { true }
        _ = strip.touched(two, isLatched: false) { true }
        let step = strip.touched(up, isLatched: false) { true }
        XCTAssertEqual(step.effects, [.replay([one, two, up])])
        XCTAssertNil(strip.holdDeadline)
        let last = strip.touched(touch(1, .ended, 50, 1.2), isLatched: false) { true }
        XCTAssertFalse(last.keeps, "the rest of the first is Reed's again")
        // Where Burst is off, no finger is ever held back.
        var off = YapBurstStripRecognizer()
        _ = off.touched(one, isLatched: false) { false }
        XCTAssertFalse(off.touched(two, isLatched: false) { false }.keeps)
    }

    func testTapsAndFlicksWhileItIsOn() {
        var strip = YapBurstStripRecognizer()
        func press(_ id: UInt64, from: CGFloat, to: CGFloat, at time: TimeInterval) -> [YapBurstStripRecognizer.Effect] {
            _ = strip.touched(touch(id, .began, from, time), isLatched: true) { true }
            _ = strip.touched(touch(id, .moved, to, time + 0.05), isLatched: true) { true }
            return strip.touched(touch(id, .ended, to, time + 0.1), isLatched: true) { true }.effects
        }
        XCTAssertEqual(press(1, from: 50, to: 52, at: 1), [.tap(CGPoint(x: 50, y: 70), at: 1)])
        XCTAssertEqual(press(2, from: 50, to: 90, at: 2), [.space(at: 2.1)])
        XCTAssertEqual(press(3, from: 90, to: 50, at: 3), [.delete(at: 3.1)])
        // The second thumb lands before the first is up: two letters, in order.
        _ = strip.touched(touch(4, .began, 50, 4), isLatched: true) { true }
        XCTAssertEqual(strip.touched(touch(5, .began, 80, 4.1), isLatched: true) { true }.effects, [.tap(CGPoint(x: 50, y: 70), at: 4)])
        XCTAssertEqual(strip.touched(touch(4, .ended, 50, 4.2), isLatched: true) { true }.effects, [])
        XCTAssertEqual(strip.touched(touch(5, .ended, 80, 4.3), isLatched: true) { true }.effects, [.tap(CGPoint(x: 80, y: 70), at: 4.1)])
        // Down together and up at once: two letters as well.
        _ = strip.touched(touch(6, .began, 50, 5), isLatched: true) { true }
        _ = strip.touched(touch(7, .began, 80, 5.02), isLatched: true) { true }
        XCTAssertEqual(strip.touched(touch(7, .ended, 80, 5.1), isLatched: true) { true }.effects, [
            .tap(CGPoint(x: 50, y: 70), at: 5), .tap(CGPoint(x: 80, y: 70), at: 5.02)
        ])
    }
}
