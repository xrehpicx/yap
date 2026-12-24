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

    // MARK: - Privacy Lock

    /// A store of the test's own, with Privacy Lock saved as it says.
    private func makeStore(locked: Bool?) throws -> YapSharedStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("burst-\(UUID().uuidString)", isDirectory: true)
        let suite = "burst.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        if let locked { lock(store, locked) }
        return store
    }

    private func lock(_ store: YapSharedStore, _ isLocked: Bool) {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: isLocked), explicitUnlock: !isLocked))
    }

    /// Says what it is told to, and does something while it reads.
    private final class Decoder: YapSentenceDecoding, @unchecked Sendable {
        var asked = 0
        var whileReading: () -> Void = {}
        func decode(_ lattice: YapSentenceLattice, in context: YapSilentContext) -> YapSilentDecoding? {
            asked += 1
            whileReading()
            return YapSilentDecoding(text: "the", words: [.init("the", typed: lattice.source, confidence: 1)])
        }
    }

    private func type(_ text: String, into run: YapBurstRun) {
        var field = ""
        for letter in text {
            field.append(letter)
            run.typed(String(letter), at: geometry.center(of: letter), before: field)
        }
    }

    /// - Returns: what came of it, and the edits that went in.
    private func write(_ run: YapBurstRun, _ before: String, _ decoder: Decoder) -> (YapBurstRun.Outcome, [String]) {
        var edits: [String] = [], prepared = 0
        let outcome = run.write(before: before, gate: .closed, decoder: decoder) {
            prepared += 1
            return $0 ?? YapBurstReader(geometry: geometry)
        } apply: {
            edits.append($0.inserted)
            return true
        }
        XCTAssertEqual(prepared, decoder.asked, "the user's words are asked for to read a sentence, and for nothing else")
        return (outcome, edits)
    }

    private func gate(locked: Bool) -> YapSilentGate {
        var config = YapSilentTypingConfig.default
        config.burst = true
        return YapSilentGate(config: config, isSensitiveField: false, isPrivacyLocked: locked, hasFullAccess: true)
    }

    private func assertNothingIsLeft(of run: YapBurstRun, _ name: String = "", line: UInt = #line) {
        XCTAssertFalse(run.isOn, name, line: line)
        XCTAssertTrue(run.sentence.isEmpty, name, line: line)
        XCTAssertNil(run.reader, name, line: line)
        XCTAssertNil(run.latch.deadline, name, line: line)
    }

    func testBurstRunsWithTheLockOff() throws {
        let run = YapBurstRun(store: try makeStore(locked: false)), decoder = Decoder()
        XCTAssertTrue(run.mayBegin)
        XCTAssertTrue(run.begin(at: 1))
        XCTAssertEqual(run.tokenGuard(for: gate(locked: false))?.protects("teh"), true)
        type("thr", into: run)
        let (outcome, edits) = write(run, "thr", decoder)
        XCTAssertEqual(outcome, .wrote(doubts: 0))
        XCTAssertEqual(edits, ["the"])
        XCTAssertTrue(run.isOn, "it goes on with the next sentence")
        XCTAssertTrue(run.sentence.isEmpty)
    }

    func testBurstDoesNotBeginUnderPrivacyLock() throws {
        let decoder = Decoder()
        let runs = [
            ("on", YapBurstRun(store: try makeStore(locked: true))),
            ("never saved", YapBurstRun(store: try makeStore(locked: nil))),
            ("no store", YapBurstRun(store: nil))
        ]
        for (name, run) in runs {
            XCTAssertFalse(run.mayBegin, name)
            XCTAssertFalse(run.begin(at: 1), name)
            type("thr", into: run)
            assertNothingIsLeft(of: run, name)
            let (outcome, edits) = write(run, "thr", decoder)
            XCTAssertEqual(outcome, .nothing, name)
            XCTAssertEqual(edits, [], name)
        }
        XCTAssertEqual(decoder.asked, 0)

        // Nor where the settings cannot be read, or their two copies do not agree.
        let store = try makeStore(locked: false), run = YapBurstRun(store: store)
        let file = store.containerURL.appendingPathComponent(YapDrawerSharedFiles.settingsName)
        let off = try Data(contentsOf: file)
        lock(store, true)
        try off.write(to: file)
        XCTAssertFalse(run.begin(at: 1), "the copy says on")
        lock(store, false)
        XCTAssertTrue(run.begin(at: 1))
        try Data("{".utf8).write(to: file)
        XCTAssertFalse(run.begin(at: 1), "a file that cannot be read")
        assertNothingIsLeft(of: run)
    }

    /// The keyboard hears of the lock, and Burst with it.
    func testTheLockEndsBurstAtOnce() throws {
        let store = try makeStore(locked: false), run = YapBurstRun(store: store), decoder = Decoder()
        XCTAssertTrue(run.begin(at: 1))
        let guarding = try XCTUnwrap(run.tokenGuard(for: gate(locked: false)))
        type("thr", into: run)
        XCTAssertEqual(run.sentence.raw, "thr")
        lock(store, true)
        XCTAssertNil(run.tokenGuard(for: gate(locked: true)))
        assertNothingIsLeft(of: run)
        XCTAssertFalse(guarding.protects("teh"), "autocorrect has its words back")
        // A key that was on its way, and the lock going off again, bring nothing back.
        type("thr", into: run)
        lock(store, false)
        XCTAssertEqual(write(run, "thr", decoder).0, .nothing)
        XCTAssertEqual(decoder.asked, 0)
        assertNothingIsLeft(of: run)
    }

    /// Nobody told the keyboard. It finds out before it reads a sentence.
    func testNothingIsReadUnderPrivacyLock() throws {
        let store = try makeStore(locked: false), decoder = Decoder()
        let file = store.containerURL.appendingPathComponent(YapDrawerSharedFiles.settingsName)
        let changes: [(String, () throws -> Void)] = [
            ("on", { self.lock(store, true) }),
            ("on for a moment", { self.lock(store, true); self.lock(store, false) }),
            ("cannot be read", { try Data("{".utf8).write(to: file) }),
            ("gone", { try FileManager.default.removeItem(at: file) })
        ]
        for (name, change) in changes {
            lock(store, false)
            let run = YapBurstRun(store: store)
            XCTAssertTrue(run.begin(at: 1), name)
            type("thr", into: run)
            try change()
            let (outcome, edits) = write(run, "thr", decoder)
            XCTAssertEqual(outcome, .locked, name)
            XCTAssertEqual(edits, [], name)
            assertNothingIsLeft(of: run, name)
        }
        XCTAssertEqual(decoder.asked, 0)
    }

    /// The lock goes on while the decoder is at work: what it found does not go in.
    func testNothingGoesInUnderPrivacyLock() throws {
        let store = try makeStore(locked: false), run = YapBurstRun(store: store), decoder = Decoder()
        XCTAssertTrue(run.begin(at: 1))
        type("thr", into: run)
        decoder.whileReading = { self.lock(store, true) }
        let (outcome, edits) = write(run, "thr", decoder)
        XCTAssertEqual(decoder.asked, 1)
        XCTAssertEqual(outcome, .locked)
        XCTAssertEqual(edits, [])
        assertNothingIsLeft(of: run)
    }

    /// Whoever puts the edit in asks for the lock once more. Refused for that, Burst is over, and the
    /// gesture that would have ended it is still kept.
    func testAnEditRefusedForTheLockEndsBurst() throws {
        let store = try makeStore(locked: false), run = YapBurstRun(store: store)
        func write(_ apply: (YapSilentEdit) -> Bool) -> YapBurstRun.Outcome {
            type("thr", into: run)
            return run.write(before: "thr", gate: gate(locked: false), decoder: Decoder(), prepare: {
                $0 ?? YapBurstReader(geometry: geometry)
            }, apply: apply)
        }
        XCTAssertTrue(run.begin(at: 1))
        XCTAssertEqual(write { _ in false }, .nothing, "the text is another by now")
        XCTAssertTrue(run.isOn)
        XCTAssertEqual(write { _ in
            self.lock(store, true)
            XCTAssertNil(run.tokenGuard(for: self.gate(locked: true)))
            return false
        }, .locked)
        assertNothingIsLeft(of: run)
        XCTAssertTrue(run.holdsGesture)
        XCTAssertTrue(run.keeps(.return))

        // Refused because the field is another by now: that is no lock.
        lock(store, false)
        XCTAssertTrue(run.begin(at: 2))
        XCTAssertEqual(write { _ in
            run.leave(isSameField: false, isPrivacyLocked: false)
            return false
        }, .nothing)
        // Refused for a lock that Burst was not told of.
        XCTAssertTrue(run.begin(at: 3))
        XCTAssertEqual(write { _ in
            self.lock(store, true)
            return false
        }, .locked)
        XCTAssertTrue(run.holdsGesture)
    }

    // MARK: - Shorthand's decoder

    private func shorthand(_ sentence: YapBurstSentence, locked: Bool = false, expand: Bool = true) -> YapSilentDecoding? {
        var gate = gate(locked: locked), reader = YapBurstReader(geometry: geometry)
        gate.config.expand = expand
        return YapShorthandDecoder().decode(
            reader.lattice(for: sentence), in: YapSilentContext(before: sentence.raw, gate: gate))
    }

    /// Burst's readings have the marks round a word in them. They are not put round it once more.
    func testTheMarksRoundAWordStayAsTheyAre() throws {
        for (hit, meant) in [("Hellp, are yoi there?", "Hello, are you there?"), ("I can come (reslly) at 7:30!", "I can come (really) at 7:30!")] {
            var sentence = YapBurstSentence(), field = ""
            for (letter, aimed) in zip(hit, meant) {
                field.append(letter)
                let point = geometry.center(of: letter).map { at in
                    let to = geometry.center(of: aimed) ?? at
                    return CGPoint(x: at.x * 0.55 + to.x * 0.45, y: at.y * 0.55 + to.y * 0.45)
                }
                sentence.typed(String(letter), at: point, before: field)
            }
            for expand in [true, false] {
                let read = try XCTUnwrap(shorthand(sentence, expand: expand))
                XCTAssertEqual(read.text, meant)
                for word in read.words { XCTAssertFalse(word.alternates.contains { $0.contains(",,") || $0.contains("((") }) }
            }
        }
    }

    /// Where the fingers were still counts for more than which word often follows which.
    func testShorthandsDecoderReadsBlindSentencesAsWellAsTheReference() {
        let sentences = [
            "i will be there in about ten minutes", "please start the meeting without me", "can you send me the address again",
            "the train is late so i will call you tonight", "what time does the shop close today", "he said that it was not his fault"
        ]
        var wrong = 0, wrongReference = 0, words = 0
        for (index, text) in sentences.enumerated() {
            for seed in 1...6 {
                let sentence = typed(text, dx: 0.4, dy: 0.2, spread: 0.2, seed: UInt64(index * 10 + seed)), meant = text.split(separator: " ")
                func misses(_ read: String) -> Int { zip(meant, read.split(separator: " ")).filter { $0.lowercased() != $1.lowercased() }.count }
                words += meant.count
                wrong += misses(shorthand(sentence)?.text ?? sentence.raw)
                wrongReference += misses(read(sentence))
            }
            XCTAssertEqual((shorthand(typed(text))?.text ?? text).lowercased(), text, "clean taps stay")
        }
        print("Blind Burst with Shorthand's decoder: \(wrong) of \(words) wrong, \(wrongReference) with the reference")
        XCTAssertLessThan(wrong, words / 10)
        XCTAssertLessThanOrEqual(wrong, wrongReference + words / 50)
    }

    /// Under the lock, or where nobody can tell, it gives nothing. The sentence is left as it was typed.
    func testADecoderThatGivesNothingLeavesTheSentence() throws {
        XCTAssertNil(shorthand(typed("see you there", dx: 0.4, spread: 0.2), locked: true))
        let run = YapBurstRun(store: try makeStore(locked: false))
        XCTAssertTrue(run.begin(at: 1))
        type("thr", into: run)
        let outcome = run.write(before: "thr", gate: gate(locked: true), decoder: YapShorthandDecoder(), prepare: {
            $0 ?? YapBurstReader(geometry: geometry)
        }, apply: { _ in
            XCTFail("nothing goes in")
            return true
        })
        guard case .asTyped = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(run.isOn, "and it goes on")
        XCTAssertTrue(run.sentence.isEmpty)
    }

    // MARK: The Return after the lock

    /// The keyboard hears of the lock, by either of the two ways it gets to Burst.
    func testTheReturnAfterTheLockIsKeptOnce() throws {
        let store = try makeStore(locked: false)
        let ways: [(String, (YapBurstRun) -> Void)] = [
            ("told", { _ = $0.tokenGuard(for: self.gate(locked: true)) }),
            ("forgotten first", {
                $0.leave(isSameField: true, isPrivacyLocked: true)
                _ = $0.tokenGuard(for: self.gate(locked: true))
            }),
            ("forgotten, and only the disk knows", { $0.leave(isSameField: true, isPrivacyLocked: false) })
        ]
        for (name, hear) in ways {
            lock(store, false)
            let run = YapBurstRun(store: store)
            XCTAssertTrue(run.begin(at: 1), name)
            type("thr", into: run)
            XCTAssertFalse(run.holdsReturn, name)
            lock(store, true)
            hear(run)
            // As the lane lets go of it.
            run.forget()
            assertNothingIsLeft(of: run, name)
            XCTAssertTrue(run.holdsReturn, name)
            XCTAssertTrue(run.keeps(.return), "\(name): it does not send")
            XCTAssertFalse(run.keeps(.return), "\(name): the second one does")
        }
    }

    /// Nobody told the keyboard, and a sentence was to be read.
    func testTheReturnAfterTheLockIsKeptWhenBurstFindsOut() throws {
        let store = try makeStore(locked: false), run = YapBurstRun(store: store), decoder = Decoder()
        XCTAssertTrue(run.begin(at: 1))
        type("thr", into: run)
        lock(store, true)
        XCTAssertEqual(write(run, "thr", decoder).0, .locked)
        run.keepingHeld { run.leave(isSameField: true, isPrivacyLocked: true) }
        XCTAssertTrue(run.keeps(.return))
        XCTAssertFalse(run.keeps(.return))
    }

    func testNoReturnIsKeptAfterAnythingElse() throws {
        let store = try makeStore(locked: false)
        func ended(typing text: String = "thr") -> YapBurstRun {
            lock(store, false)
            let run = YapBurstRun(store: store)
            XCTAssertTrue(run.begin(at: 1))
            type(text, into: run)
            lock(store, true)
            XCTAssertNil(run.tokenGuard(for: gate(locked: true)))
            return run
        }
        for key in [YapSilentKeystroke.Key.text("a"), .space, .delete] {
            let run = ended()
            XCTAssertTrue(run.holdsReturn)
            XCTAssertFalse(run.keeps(key), "it is typed")
            XCTAssertFalse(run.keeps(.return), "\(key)")
        }
        // Another field, or the keyboard went.
        for isSameField in [true, false] {
            let run = ended()
            run.leave(isSameField: isSameField, isPrivacyLocked: true)
            XCTAssertFalse(run.keeps(.return))
        }
        // Burst again, with the lock off.
        let again = ended()
        lock(store, false)
        XCTAssertTrue(again.begin(at: 2))
        XCTAssertFalse(again.holdsReturn)
        // Nothing was typed that anyone would have to look at.
        XCTAssertFalse(ended(typing: "").holdsReturn)
        XCTAssertFalse(ended(typing: " ").holdsReturn)
    }

    /// Right after a sentence there is nothing typed. The two fingers that would have ended Burst type
    /// nothing all the same, however it came to hear of the lock, and Return is the app's.
    func testTheClosingGestureAfterTheLockIsKeptBetweenSentences() throws {
        let store = try makeStore(locked: false)
        let ways: [(String, (YapBurstRun) -> Void)] = [
            ("told", { _ = $0.tokenGuard(for: self.gate(locked: true)) }),
            ("forgotten first", {
                $0.leave(isSameField: true, isPrivacyLocked: true)
                _ = $0.tokenGuard(for: self.gate(locked: true))
            }),
            ("by the gesture", { run in
                XCTAssertEqual(self.write(run, "the ", Decoder()).0, .locked)
                run.keepingHeld { run.leave(isSameField: true, isPrivacyLocked: true) }
            })
        ]
        func ended(_ hear: (YapBurstRun) -> Void) -> YapBurstRun {
            lock(store, false)
            let run = YapBurstRun(store: store)
            XCTAssertTrue(run.begin(at: 1))
            type("thr", into: run)
            XCTAssertEqual(write(run, "thr", Decoder()).0, .wrote(doubts: 0))
            XCTAssertTrue(run.sentence.isEmpty)
            XCTAssertFalse(run.holdsGesture)
            lock(store, true)
            hear(run)
            // As the lane lets go of it.
            run.forget()
            return run
        }
        for (name, hear) in ways {
            for key in [YapSilentKeystroke.Key.text("a"), .space, .delete, .return] {
                let run = ended(hear)
                assertNothingIsLeft(of: run, name)
                XCTAssertTrue(run.holdsGesture, name)
                XCTAssertFalse(run.holdsReturn, "\(name): there is nothing to look at")
                XCTAssertFalse(run.keeps(key), "\(name): \(key) is the app's")
                XCTAssertFalse(run.holdsGesture, "\(name): none after \(key)")
            }
            // Another field, or the keyboard went.
            for isSameField in [true, false] {
                let run = ended(hear)
                run.leave(isSameField: isSameField, isPrivacyLocked: true)
                XCTAssertFalse(run.holdsGesture, name)
            }
            // Burst again, with the lock off.
            let again = ended(hear)
            lock(store, false)
            XCTAssertTrue(again.begin(at: 2), name)
            XCTAssertFalse(again.holdsGesture, name)
        }
    }

    /// Whatever else ends Burst leaves Return alone, and the gesture.
    func testNoReturnIsKeptWithTheLockOff() throws {
        let store = try makeStore(locked: false)
        var noBurst = gate(locked: false)
        noBurst.config.burst = false
        let ends: [(String, (YapBurstRun) -> Void)] = [
            ("the gesture, or ten seconds", { $0.forget() }),
            ("the field closed to it", { $0.leave(isSameField: true, isPrivacyLocked: false) }),
            ("another field", { $0.leave(isSameField: false, isPrivacyLocked: false) }),
            ("another field, and the lock", { $0.leave(isSameField: false, isPrivacyLocked: true) }),
            ("switched off", { _ = $0.tokenGuard(for: noBurst) })
        ]
        for (name, end) in ends {
            let run = YapBurstRun(store: store)
            XCTAssertTrue(run.begin(at: 1), name)
            type("thr", into: run)
            end(run)
            assertNothingIsLeft(of: run, name)
            XCTAssertFalse(run.holdsGesture, name)
            XCTAssertFalse(run.keeps(.return), name)
        }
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

    /// Privacy Lock closes the Pocket and ends Burst while fingers are down, and nobody hears of them
    /// lifting. The two that would have ended Burst are still found, and type nothing.
    func testTheClosingGestureOnReedAfterFingersThatNeverLift() throws {
        let store = try makeStore(locked: false)
        for down in 1...3 {
            lock(store, false)
            let run = YapBurstRun(store: store)
            XCTAssertTrue(run.begin(at: 1))
            var strip = YapBurstStripRecognizer()
            for id in 1...UInt64(down) {
                _ = strip.touched(touch(id, .began, 50 * CGFloat(id), 1 + 0.02 * Double(id)), isLatched: true) { true }
            }
            lock(store, true)
            run.leave(isSameField: true, isPrivacyLocked: true)
            // What the lane does as it is told to forget.
            strip.forget()
            strip.reset()
            XCTAssertNil(strip.holdDeadline)

            let first = strip.touched(touch(11, .began, 50, 5), isLatched: run.isOn) { run.holdsGesture }
            XCTAssertFalse(first.keeps, "it may be a tap of Reed's")
            let second = strip.touched(touch(12, .began, 200, 5.04), isLatched: run.isOn) { run.holdsGesture }
            XCTAssertTrue(second.keeps, "\(down) down")
            XCTAssertEqual(second.effects, [.withdraw(touch(11, .cancelled, 50, 5.04))], "\(down) down")
            XCTAssertEqual(strip.tick(at: 5.45), [.held], "\(down) down")
            for id in [UInt64(11), 12] {
                let lifted = strip.touched(touch(id, .ended, 50, 6), isLatched: run.isOn) { run.holdsGesture }
                XCTAssertTrue(lifted.keeps, "\(down) down")
                XCTAssertEqual(lifted.effects, [], "neither finger types")
            }
            XCTAssertTrue(run.holdsGesture, "no key was pressed")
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
