import XCTest
@testable import YapCore

/// The Delete scrub, the favourites ribbon, the emoji search and the main guess that turns from
/// one word into the next, held to what Yap for Android does: `DeleteScrubberTest`, `EmojiTest`
/// and `WordMorphTest`. And that none of it keeps or shows anything under Privacy Lock.
final class YapKeyboardHandsTests: XCTestCase {
    // MARK: - Delete Scrub

    /// A finger on Delete and the text before the cursor, wired as the arbiter, the deck and the
    /// typing engine wire them.
    private struct Scrub {
        var engine: YapDeleteScrubEngine
        var before: String
        var taken = YapDeleteScrubText()
        var steps: [YapDeleteScrubEngine.Step] = []

        init(_ text: String = "one two three four five", sensitivity: Double = 1) {
            before = text
            engine = YapDeleteScrubEngine(sensitivity: sensitivity)
        }

        var length: Int { taken.count }

        mutating func move(_ deltaX: CGFloat, elapsed: TimeInterval) {
            for step in engine.move(deltaX: deltaX, elapsed: elapsed) {
                steps.append(step)
                if step.restores {
                    if taken.isEmpty { engine.reachedEnd() } else { before += taken.giveBack(step.unit) }
                } else {
                    let count = YapDeleteScrubText.length(of: step.unit, in: before)
                    guard count > 0 else { engine.reachedEnd(); continue }
                    taken.took(String(before.suffix(count)))
                    before.removeLast(count)
                }
            }
        }

        /// `points` to the left, or to the right when negative, in 120 Hz samples.
        mutating func drag(_ points: CGFloat, at pointsPerSecond: CGFloat) {
            let frame = 0.008
            var left = abs(points)
            while left > 0 {
                let piece = min(pointsPerSecond * frame, left)
                move(points > 0 ? -piece : piece, elapsed: frame)
                left -= piece
            }
        }
    }

    /// Where whole words end in "one two three four five", counted back from the cursor.
    private let wordEnds: Set<Int> = [0, 4, 9, 15, 19, 23]

    func testASlowDragMovesOneCharacterAtATime() {
        var scrub = Scrub()
        for count in 1...12 {
            scrub.drag(YapDeleteScrubEngine.characterStep + 0.01, at: 90)
            XCTAssertEqual(scrub.length, count)
        }
        XCTAssertTrue(scrub.steps.allSatisfy { $0.unit == .character && !$0.restores })
    }

    func testDraggingBackGivesCharactersBackAtOnce() {
        var scrub = Scrub()
        scrub.drag(50, at: 90)
        XCTAssertEqual(scrub.length, 5)
        scrub.drag(-20, at: 90)
        XCTAssertEqual(scrub.length, 3)
        scrub.drag(-200, at: 90)
        XCTAssertEqual(scrub.length, 0, "far past where it began")
        XCTAssertEqual(scrub.before, "one two three four five")
        scrub.drag(10, at: 90)
        XCTAssertEqual(scrub.length, 1, "and to the left still answers on the very next step")
    }

    func testAQuickFlickTakesWholeWords() {
        var scrub = Scrub()
        scrub.drag(45, at: 1_000)
        XCTAssertTrue([4, 9].contains(scrub.length), "\(scrub.length)")
        XCTAssertTrue(scrub.engine.isFast)
    }

    func testEasingOffAtTheEndOfAFlickTakesNoExtraCharacters() {
        var scrub = Scrub()
        scrub.drag(45, at: 1_000)
        scrub.drag(8, at: 400)
        scrub.drag(6, at: 150)
        XCTAssertTrue(wordEnds.contains(scrub.length), "\(scrub.length) is not where a word ends")
    }

    func testSlowingDownGoesFromWordsToCharacters() {
        var scrub = Scrub()
        scrub.drag(75, at: 1_000)
        let swept = scrub.length
        XCTAssertTrue(wordEnds.contains(swept))
        scrub.move(0, elapsed: 0.2)
        XCTAssertFalse(scrub.engine.isFast)
        scrub.drag(YapDeleteScrubEngine.characterStep * 2 + 0.1, at: 80)
        XCTAssertEqual(scrub.length, swept + 2)
        scrub.drag(-YapDeleteScrubEngine.characterStep * 3 - 0.1, at: 80)
        XCTAssertEqual(scrub.length, swept - 1)
    }

    func testItStopsAtTheStartOfTheTextAndTurnsRoundCleanly() {
        var scrub = Scrub("abc")
        scrub.drag(300, at: 90)
        XCTAssertEqual(scrub.length, 3)
        scrub.drag(-10, at: 90)
        XCTAssertEqual(scrub.length, 2)
    }

    func testATinyWobbleIsNoScrub() {
        var scrub = Scrub()
        scrub.drag(5, at: 90)
        XCTAssertEqual(scrub.steps, [])
    }

    func testNoEmojiAndNoAccentIsSplit() {
        var text = "ae\u{301}👍👨‍👩‍👧"
        var widths: [Int] = []
        while !text.isEmpty {
            let count = YapDeleteScrubText.length(of: .character, in: text)
            widths.append(String(text.suffix(count)).utf16.count)
            text.removeLast(count)
        }
        XCTAssertEqual(widths, [8, 2, 2, 1])
        // As Delete itself has it.
        XCTAssertEqual(["hello", "👍 ", "ok👍", ""].map { YapDeleteScrubText.length(of: .character, in: $0) }, [1, 1, 1, 0])
    }

    func testAWordLeavesTheSpaceBeforeIt() {
        func ends(_ text: String) -> [Int] {
            var rest = text, ends = [0]
            while case let count = YapDeleteScrubText.length(of: .word, in: rest), count > 0 {
                rest.removeLast(count)
                ends.append(text.count - rest.count)
            }
            return ends
        }
        XCTAssertEqual(ends("four five"), [0, 4, 9])
        XCTAssertEqual(ends("five "), [0, 5])
        XCTAssertEqual(ends(""), [0])
    }

    /// Whatever went a word at a time comes back in the same words, in the other order.
    func testWordsComeBackWhereTheyWereTaken() {
        for text in ["the quick brown fox", "wait... really?\nyes 👍 ok", "a  b\n\n c, (d) don't ", "  two", "👍👍 !"] {
            var before = text, taken = YapDeleteScrubText(), stops = [text]
            while case let count = YapDeleteScrubText.length(of: .word, in: before), count > 0 {
                taken.took(String(before.suffix(count)))
                before.removeLast(count)
                stops.append(before)
            }
            XCTAssertEqual(taken.text, text)
            XCTAssertEqual(taken.words.count, stops.count - 1, text)
            for stop in stops.reversed().dropFirst() {
                before += taken.giveBack(.word)
                XCTAssertEqual(before, stop)
            }
            XCTAssertTrue(taken.isEmpty)
            XCTAssertEqual(taken.giveBack(.word), "")
        }
        // Letter by letter into a word, and it is a whole one all the same.
        var taken = YapDeleteScrubText(seed: "e")
        for letter in ["e", "r", "h", "t", " ", "o"] { taken.took(letter) }
        XCTAssertEqual(taken.words, ["three", "o "])
        XCTAssertEqual(taken.giveBack(.character), "o")
        XCTAssertFalse("\(taken)".contains("three"), "never in a log")
    }

    func testTheSensitivityMakesEachStepShorter() {
        func steps(_ sensitivity: Double) -> Int {
            var scrub = Scrub(String(repeating: "a", count: 200), sensitivity: sensitivity)
            scrub.drag(90, at: 90)
            return scrub.length
        }
        XCTAssertEqual(steps(1), 10)
        XCTAssertEqual(steps(2), 20)
        XCTAssertLessThan(steps(0.5), 10)
    }

    // MARK: The same, on the keys

    @MainActor
    func testOneDragSweepsWordsAndSettlesOnALetter() {
        let rig = YapGestureRig(text: "the quick brown fox")
        rig.down(1, key: .delete, time: 0)
        XCTAssertEqual(rig.text, "the quick brown fo")
        rig.sweep(1, words: 1, time: 0)
        XCTAssertEqual(rig.text, "the quick brown ", "fast: the rest of the word")
        // It rests, and goes on slowly.
        rig.slide(1, key: .delete, byX: -60, time: 0.3)
        rig.slide(1, key: .delete, byX: -69, time: 0.4)
        XCTAssertEqual(rig.text, "the quick brown")
        rig.slide(1, key: .delete, byX: -78, time: 0.5)
        XCTAssertEqual(rig.text, "the quick brow")
        rig.slide(1, key: .delete, byX: -69, time: 0.6)
        XCTAssertEqual(rig.text, "the quick brown")
        rig.up(1, time: 0.8)
        XCTAssertEqual(rig.bar.restoreCandidate?.text, " fox")
        rig.tapBar(slot: 1, time: 1)
        XCTAssertEqual(rig.text, "the quick brown fox")
    }

    @MainActor
    func testNothingIsScrubbedOrKeptWhereNothingIsRemembered() {
        for traits in [YapTextFieldTraits(isSecureTextEntry: true), YapTextFieldTraits(isCodeOrIdentifierField: true)] {
            let coordinator = YapTypingSessionCoordinator(
                bridge: YapInMemoryTextBridge(text: "hunter two"), spellChecker: MockSpellChecker(), traits: traits
            )
            XCTAssertEqual(coordinator.handleBackspaceSweepBegan(now: 1, isRelative: true).events, [.ignored])
            for unit in [YapDeleteScrubEngine.Unit.character, .word] {
                XCTAssertEqual(coordinator.handleBackspaceSweepDelete(now: 1.1, unit: unit).events, [.ignored])
            }
            XCTAssertEqual(coordinator.rememberedText, [])
            XCTAssertEqual(coordinator.sweptText, [])
        }
        // And what is held goes with the field.
        let bridge = YapInMemoryTextBridge(text: "one two")
        let coordinator = YapTypingSessionCoordinator(bridge: bridge, spellChecker: MockSpellChecker())
        coordinator.handleBackspaceSweepBegan(now: 1, isRelative: true)
        coordinator.handleBackspaceSweepDelete(now: 1.1, unit: .character)
        XCTAssertEqual(coordinator.rememberedText, ["o"])
        coordinator.handleTraitsChanged(YapTextFieldTraits(isSecureTextEntry: true), now: 1.2)
        XCTAssertEqual(coordinator.rememberedText, [])
    }

    // MARK: - The Main Guess

    private var morph = YapWordMorph()
    private func shown(_ time: TimeInterval) -> [String: Double] {
        Dictionary(morph.glyphs.map { ($0.text, $0.presence.value(at: time)) }) { first, _ in first }
    }

    func testSharedLettersStayWhileNewOnesSwellIn() {
        morph.set("the", weight: 700, at: 0)
        XCTAssertTrue(morph.settle(at: 1))
        let before = morph.glyphs
        morph.set("they", weight: 700, at: 1)
        XCTAssertEqual(Array(morph.glyphs.prefix(3)), before, "the very same letters, untouched")
        XCTAssertEqual(morph.glyphs[0].weight.value(at: 1.01), 700)
        let y = morph.glyphs[3]
        XCTAssertLessThan(y.weight.value(at: 1.01), 250, "a hairline at first")
        let heaviest = stride(from: 1.0, through: 1.24, by: 0.008).map { y.weight.value(at: $0) }.max() ?? 0
        XCTAssertGreaterThan(heaviest, 750, "it runs past bold")
        XCTAssertEqual(y.weight.value(at: 1.3), 700, "and settles")
    }

    func testReplacedLettersThinOutAndGo() {
        morph.set("teh", weight: 700, at: 0)
        _ = morph.settle(at: 1)
        morph.set("the", weight: 860, at: 1)
        XCTAssertEqual(morph.word, "the")
        XCTAssertTrue(morph.glyphs.contains { $0.isLeaving })
        XCTAssertFalse(morph.settle(at: 1.05))
        XCTAssertTrue(morph.settle(at: 1.4))
        XCTAssertEqual(shown(1.4), ["t": 1, "h": 1, "e": 1])
        XCTAssertTrue(morph.glyphs.allSatisfy { $0.weight.value(at: 1.4) == 860 })
    }

    func testTypingFasterThanItMovesNeitherJumpsNorPilesUp() {
        var time = 0.0
        for word in ["k", "ke", "key", "keep", "keyb", "keyboard", "keyboards", "keyboard"] {
            let before = Dictionary(uniqueKeysWithValues: morph.glyphs.map { ($0.id, $0.presence.value(at: time)) })
            morph.set(word, weight: 700, at: time)
            for glyph in morph.glyphs {
                if let was = before[glyph.id] { XCTAssertEqual(glyph.presence.value(at: time), was, accuracy: 0.001, "\(glyph.text) jumped") }
            }
            XCTAssertEqual(morph.word, word)
            time += 0.045
        }
        XCTAssertTrue(morph.settle(at: time + 0.5))
        XCTAssertEqual(morph.glyphs.count, "keyboard".count)
    }

    func testTheSameWordAgainDoesNothingAndNoWordClearsIt() {
        morph.set("hello", weight: 700, at: 0)
        _ = morph.settle(at: 1)
        morph.set("hello", weight: 700, at: 1)
        XCTAssertTrue(morph.settle(at: 1))
        morph.set("", weight: 700, at: 1)
        XCTAssertTrue(morph.settle(at: 1.4))
        XCTAssertTrue(morph.glyphs.isEmpty)
    }

    func testMatchingKeepsLettersInOrder() {
        func match(_ old: String, _ new: String) -> [Int?] { YapWordMorph.match(old.map(String.init), new.map(String.init)) }
        // One of e and h can stay without crossing the other.
        XCTAssertEqual(match("teh", "the")[0], 0)
        XCTAssertEqual(match("teh", "the").compactMap { $0 }.count, 2)
        XCTAssertEqual(match("ab", "x"), [nil, nil])
        let places = match("tomorow", "tomorrow").compactMap { $0 }
        XCTAssertEqual(places.count, 7)
        XCTAssertEqual(places, places.sorted())
    }

    func testOnlySimpleLettersAreDrawnOneByOne() {
        for text in ["don't", "café", "Alex’s", ""] { XCTAssertTrue(YapWordMorph.canMorph(text), text) }
        for text in ["नमस्ते", "👍", "שלום", String(repeating: "a", count: 33)] { XCTAssertFalse(YapWordMorph.canMorph(text), text) }
    }

    func testTheWeightSaysHowSureItIs() {
        func weight(_ kind: YapQuickTypeCandidate.Kind, _ applies: Bool) -> Double {
            YapGuessConfidence(YapQuickTypeCandidate(text: "the", kind: kind, willAutoApply: applies)).weight
        }
        XCTAssertEqual(weight(.nextWord, false), 560)
        XCTAssertEqual(weight(.contraction, true), 700)
        XCTAssertEqual(weight(.correction, true), 860)
        XCTAssertEqual(weight(.correction, false), 560)
        morph.set("secret", weight: 560, at: 0)
        XCTAssertFalse("\(morph)".contains("s,"), "never in a log")
        XCTAssertEqual("\(morph)", "YapWordMorph(6 letters)")
    }

    // MARK: - Emoji

    private func top(_ query: String, _ count: Int = 3) -> [String] {
        YapEmojiCatalog.shared.search(query, limit: count).map(\.character)
    }

    func testTheSearchFindsWhatPeopleMean() {
        let wanted = [
            "pizza": "🍕", "lol": "😂", "thumbs up": "👍", "heart eyes": "😍", "fire": "🔥", "party": "🎉",
            "crying laughing": "😂", "coffee": "☕", "india": "🇮🇳", "THUMBS-UP": "👍", "dog": "🐶"
        ]
        for (query, emoji) in wanted {
            let found = top(query, 5).compactMap { YapEmojiCatalog.shared.emoji(for: $0)?.name }
            XCTAssertTrue(found.contains(YapEmojiCatalog.shared.emoji(for: emoji)?.name ?? ""), "\(query): \(found)")
        }
        XCTAssertEqual(top("piz").first, "🍕")
        XCTAssertEqual(top("zzqx") + top("") + top("  "), [])
    }

    func testTheUsersOwnComeFirstAmongEquals() throws {
        let catalog = YapEmojiCatalog.shared
        let hearts = catalog.search("heart", limit: 40).map(\.character)
        let mine = try XCTUnwrap(hearts.last)
        let again = catalog.search("heart", recents: [mine], limit: 40).map(\.character)
        XCTAssertLessThan(try XCTUnwrap(again.firstIndex(of: mine)), hearts.count - 1)
        XCTAssertEqual(again.first, hearts.first, "never before one that is found better")
        // In a skin tone it is the same emoji, and two of them go by which was picked last.
        let hands = catalog.search("hand", limit: 60).map(\.character)
        let last = Array(hands.suffix(2))
        let both = catalog.search("hand", recents: [last[1], last[0]], limit: 60).map(\.character)
        XCTAssertLessThan(try XCTUnwrap(both.firstIndex(of: last[1])), try XCTUnwrap(both.firstIndex(of: last[0])))
    }

    func testFavouritesArePinsAndThenWhatIsUsedMost() {
        var mine = YapEmojiFavourites()
        func first(_ count: Int) -> [String] { mine.favourites(count).map(\.character) }
        for _ in 0..<3 { mine.used("🍕") }
        for _ in 0..<2 { mine.used("🔥") }
        mine.used("🐶")
        XCTAssertEqual(first(3), ["🍕", "🔥", "🐶"], "what is used most, not what was used last")
        XCTAssertTrue(mine.setPinned(true, "🎈"))
        XCTAssertTrue(mine.setPinned(true, "🐶"))
        XCTAssertFalse(mine.setPinned(true, "🐶"), "once is enough")
        XCTAssertEqual(first(4), ["🎈", "🐶", "🍕", "🔥"])
        XCTAssertEqual(mine.shelf(atLeast: 8, recents: ["🍕"]).prefix(3).map(\.character), ["🎈", "🐶", "🍕"])
        XCTAssertTrue(mine.setPinned(false, "🎈"))
        XCTAssertEqual(first(3), ["🐶", "🍕", "🔥"])
        XCTAssertEqual(Set(first(12)).count, 12, "the rest are everyone's")
        // Any skin tone is the one emoji, and what is no emoji is not kept.
        mine.used("👍🏿")
        XCTAssertNotNil(mine.uses["👍"])
        mine.used("my password")
        XCTAssertFalse(mine.setPinned(true, "my password"))
        XCTAssertTrue(mine.uses.keys.allSatisfy { YapEmojiCatalog.shared.emoji(for: $0) != nil })
    }

    func testOldFavouritesFade() {
        var mine = YapEmojiFavourites()
        for _ in 0..<5 { mine.used("🍕") }
        for use in 0..<80 { mine.used(use % 2 == 0 ? "🔥" : "🐶") }
        XCTAssertEqual(Set(mine.favourites(2).map(\.character)), ["🔥", "🐶"])
        for _ in 0..<300 { mine.used("🔥") }
        XCTAssertNil(mine.uses["🍕"], "and are let go of in the end")
    }

    func testTheRibbonStartsBesideTheFinger() {
        XCTAssertEqual(YapEmojiRibbon.slots(5, anchor: 0, favourites: [1, 2, 3, 4, 5]), [nil, 1, 2, 3, 4])
        XCTAssertEqual(YapEmojiRibbon.slots(5, anchor: 1, favourites: [1, 2, 3, 4]), [4, nil, 1, 2, 3])
        XCTAssertEqual(YapEmojiRibbon.slots(5, anchor: 1, favourites: [1, 2]), [nil, nil, 1, 2, nil])
        XCTAssertEqual([100, 390, 2_000].map(YapEmojiRibbon.slotCount), [6, 8, 16])
    }

    private func ribbon(pinned: [String] = [], canPin: Bool = true) -> YapEmojiRibbon {
        YapEmojiRibbon(
            row: CGRect(x: 0, y: 0, width: 400, height: 44), key: 20, favourites: YapEmojiFavourites().favourites(8),
            pinned: pinned, canPin: canPin, openedAt: 10
        )
    }

    func testLettingGoTypesTheOneUnderTheFinger() throws {
        // 9 places of 44.4 points: the key's, and then the favourites from the first on.
        var row = ribbon()
        XCTAssertEqual(row.lifted(at: 10.5), .key(held: 0.5), "it never left the key")
        XCTAssertTrue(row.move(to: CGPoint(x: 70, y: 20), at: 10.6))
        XCTAssertFalse(row.move(to: CGPoint(x: 72, y: 20), at: 10.7), "still the same one")
        XCTAssertEqual(row.lifted(at: 10.8), .type(try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: "😂"))))
        XCTAssertTrue(row.move(to: CGPoint(x: 120, y: 20), at: 10.9))
        XCTAssertEqual(row.lifted(at: 11), .type(try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: "❤️"))))
        // Well off the bar is a change of mind, and so is the way back to the key.
        XCTAssertTrue(row.move(to: CGPoint(x: 120, y: 200), at: 11.1))
        XCTAssertNil(row.slot)
        XCTAssertEqual(row.lifted(at: 11.2), .nothing)
        XCTAssertTrue(row.move(to: CGPoint(x: 10, y: 20), at: 11.3))
        XCTAssertEqual(row.lifted(at: 11.4), .nothing)
    }

    func testStayingOnOnePinsItAndTypesNothing() throws {
        var row = ribbon(pinned: ["❤️"])
        _ = row.move(to: CGPoint(x: 70, y: 20), at: 11)
        XCTAssertEqual(row.pinning(at: 11.5), 0)
        XCTAssertNil(row.pin(at: 12.2), "not all the way down")
        XCTAssertEqual(row.pinning(at: 11.925), 0.5, accuracy: 0.001)
        let change = try XCTUnwrap(row.pin(at: 12.26))
        XCTAssertEqual(change.emoji.character, "😂")
        XCTAssertTrue(change.isPinned)
        XCTAssertEqual(row.pinned, ["❤️", "😂"])
        XCTAssertNil(row.pin(at: 20), "once")
        XCTAssertEqual(row.lifted(at: 20), .nothing, "whoever pinned it was after the pin")
        // On to a pinned one: its pin comes out.
        _ = row.move(to: CGPoint(x: 120, y: 20), at: 21)
        XCTAssertEqual(row.pin(at: 23)?.isPinned, false)
        XCTAssertEqual(row.pinned, ["😂"])
        // The key itself, and off the bar, have nothing to pin.
        _ = row.move(to: CGPoint(x: 10, y: 20), at: 24)
        XCTAssertNil(row.pinsAt)
        // Under Privacy Lock nothing has.
        var locked = ribbon(canPin: false)
        _ = locked.move(to: CGPoint(x: 70, y: 20), at: 11)
        XCTAssertNil(locked.pinsAt)
        XCTAssertNil(locked.pin(at: 30))
        XCTAssertEqual(locked.lifted(at: 30), .type(try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: "😂"))))
    }

    // MARK: - Kept, and Privacy Lock

    private var folder: URL!
    private var suite = ""

    override func tearDown() {
        if !suite.isEmpty { UserDefaults.standard.removePersistentDomain(forName: suite) }
        if let folder { try? FileManager.default.removeItem(at: folder) }
        super.tearDown()
    }

    private func makeStore() throws -> YapSharedStore {
        suite = "yap-hands-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        setLock(false, in: store)
        return store
    }

    private func setLock(_ isOn: Bool, in store: YapSharedStore) {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: isOn), explicitUnlock: !isOn))
    }

    func testFavouritesAreKeptBesideTheRecentOnesAndProtected() throws {
        let store = try makeStore()
        let kept = YapEmojiFavouritesStore(store: store)
        XCTAssertEqual(kept.load(), YapEmojiFavourites())
        try kept.record("🍕")
        try kept.setPinned(true, "🎈")
        XCTAssertEqual(YapEmojiFavouritesStore(store: store).load().favourites(2).map(\.character), ["🎈", "🍕"])
        XCTAssertEqual(kept.fileURL.lastPathComponent, "emoji-favourites.json")
        XCTAssertEqual(
            kept.fileURL.deletingLastPathComponent(), YapEmojiRecentsStore(store: store).fileURL.deletingLastPathComponent()
        )
        // One that makes no sense is not written over.
        try Data("{".utf8).write(to: kept.fileURL)
        XCTAssertThrowsError(try kept.record("🔥"))
        XCTAssertEqual(try Data(contentsOf: kept.fileURL), Data("{".utf8))
        XCTAssertEqual(kept.load(), YapEmojiFavourites())
    }

    func testUnderPrivacyLockThereIsOnlyWhatEveryoneGetsAndNothingIsWritten() throws {
        let store = try makeStore()
        let kept = YapEmojiFavouritesStore(store: store)
        setLock(true, in: store)
        try kept.record("🍕")
        try kept.setPinned(true, "🎈")
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.fileURL.path), "not so much as made")

        setLock(false, in: store)
        try kept.record("🍕")
        try kept.setPinned(true, "🎈")
        let written = try Data(contentsOf: kept.fileURL)
        setLock(true, in: store)
        XCTAssertEqual(kept.load(), YapEmojiFavourites())
        XCTAssertEqual(kept.load().favourites(16).map(\.character), YapEmojiFavourites.starters)
        try kept.record("🔥")
        try kept.setPinned(false, "🎈")
        XCTAssertEqual(try Data(contentsOf: kept.fileURL), written)
        setLock(false, in: store)
        XCTAssertEqual(kept.load().pinned, ["🎈"], "and it is all there again")
    }

    @MainActor
    private func settle(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    @MainActor
    func testTheRibbonShowsTheUsersOwnAndForgetsThem() async throws {
        let store = try makeStore()
        try YapEmojiFavouritesStore(store: store).setPinned(true, "🎈")
        try YapEmojiRecentsStore(store: store).record("🐙")
        let model = YapKeyboardDrawerModel(store: store), row = CGRect(x: 0, y: 0, width: 400, height: 44)
        func shown() -> [String] { model.ribbon(over: row, key: 20, openedAt: 0).emoji.compactMap { $0?.character } }
        XCTAssertEqual(shown().first, "😂", "nothing is read before a finger is on the key")
        model.prepareRibbon()
        await settle { !model.favourites.pinned.isEmpty }
        XCTAssertEqual(Array(shown().prefix(3)), ["🎈", "🐙", "😂"])
        XCTAssertTrue(model.setPinned(true, try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: "🔥"))))
        XCTAssertEqual(Array(shown().prefix(2)), ["🎈", "🔥"])
        await settle { YapEmojiFavouritesStore(store: store).load().pinned == ["🎈", "🔥"] }
        // It is rolled up again, and nothing is held.
        model.endRibbon()
        XCTAssertEqual(model.favourites, YapEmojiFavourites())
        XCTAssertTrue(model.recents.entries.isEmpty)
    }

    @MainActor
    func testALockTheRibbonHasNotHeardOfCounts() async throws {
        let store = try makeStore()
        try YapEmojiFavouritesStore(store: store).setPinned(true, "🎈")
        let model = YapKeyboardDrawerModel(store: store)
        model.prepareRibbon()
        await settle { !model.favourites.pinned.isEmpty }
        setLock(true, in: store)
        let written = try Data(contentsOf: YapEmojiFavouritesStore(store: store).fileURL)
        let row = model.ribbon(over: CGRect(x: 0, y: 0, width: 400, height: 44), key: 20, openedAt: 0)
        XCTAssertEqual(row.emoji.compactMap { $0?.character }, Array(YapEmojiFavourites.starters.prefix(8)))
        XCTAssertTrue(row.pinned.isEmpty)
        XCTAssertTrue(model.isPrivacyLocked)
        XCTAssertEqual(model.favourites, YapEmojiFavourites(), "and what was read has gone")
        XCTAssertFalse(model.setPinned(true, try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: "🔥"))))
        model.picked("🔥")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(try Data(contentsOf: YapEmojiFavouritesStore(store: store).fileURL), written)
    }

    @MainActor
    func testWhatIsLookedForIsNeverSaved() async throws {
        let store = try makeStore()
        let model = YapKeyboardDrawerModel(store: store)
        model.beginSearch()
        XCTAssertNil(model.searchQuery, "from the emoji drawer, and from nowhere else")
        model.show(.emoji)
        model.beginSearch()
        XCTAssertNil(model.open)
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertEqual(model.searchResults.first?.character, "😂", "what is at hand, before anything is typed")
        model.search(for: "pizzasecret")
        XCTAssertTrue(model.searchResults.isEmpty)
        model.search(for: "pizza")
        XCTAssertEqual(model.searchResults.first?.character, "🍕")
        model.picked("🍕")
        await settle { YapEmojiFavouritesStore(store: store).load().uses["🍕"] != nil }
        let files = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            XCTAssertNil(data.range(of: Data("pizza".utf8)), file.lastPathComponent)
        }
        model.show(.kaomoji)
        XCTAssertNil(model.searchQuery)
        XCTAssertTrue(model.searchResults.isEmpty)
        // The lock takes what is the user's own off it, and the search goes on.
        model.show(.emoji)
        await settle { !model.recents.entries.isEmpty }
        model.beginSearch()
        XCTAssertEqual(model.searchResults.first?.character, "🍕")
        model.setPrivacyLocked(true)
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertEqual(model.searchResults.map(\.character), YapEmojiFavourites.starters)
    }

    // MARK: - "Reset Keyboard Dictionary"

    func testAResetTakesThePinsAndTheCountsOffTheDisk() throws {
        let store = try makeStore()
        let kept = YapEmojiFavouritesStore(store: store)
        try kept.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.fileURL.path), "none is made for it")
        func keepSome() throws {
            try kept.record("🍕")
            try kept.setPinned(true, "🎈")
            XCTAssertEqual(kept.load().pinned, ["🎈"])
            XCTAssertEqual(kept.load().uses["🍕"], 1)
        }
        func assertForgotten(_ message: String) throws {
            if let data = try? Data(contentsOf: kept.fileURL) {
                for emoji in ["🍕", "🎈"] { XCTAssertNil(data.range(of: Data(emoji.utf8)), message) }
            }
            XCTAssertEqual(YapEmojiFavouritesStore(store: store).load(), YapEmojiFavourites(), message)
        }
        try keepSome()
        try kept.clear()
        try assertForgotten("cleared")
        // The user asked for them to go: neither the lock nor a damaged file keeps them.
        try keepSome()
        setLock(true, in: store)
        try kept.clear()
        setLock(false, in: store)
        try assertForgotten("under Privacy Lock")
        try Data("{🎈".utf8).write(to: kept.fileURL)
        try kept.clear()
        try assertForgotten("damaged")
        try keepSome()
    }

    /// Runs what the drawers do off the main thread when it is told to.
    private final class Jobs: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [@Sendable () -> Void] = []
        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { waiting.append(job) } }
        func run() {
            let jobs = lock.withLock { defer { waiting = [] }; return waiting }
            jobs.forEach { $0() }
        }
    }

    @MainActor
    func testAResetReachesTheKeyboardThatIsUp() async throws {
        let store = try makeStore(), jobs = Jobs()
        let kept = YapEmojiFavouritesStore(store: store)
        try kept.record("🍕")
        try kept.setPinned(true, "🎈")
        let model = YapKeyboardDrawerModel(store: store, worker: { jobs.add($0) })
        func turn() async { try? await Task.sleep(for: .milliseconds(30)) }

        // What was read before does not come back after it, nor does a use from just before.
        model.prepareRibbon()
        jobs.run()
        model.picked("🍕")
        model.forgetFavourites()
        await turn()
        XCTAssertEqual(model.favourites, YapEmojiFavourites())
        jobs.run()
        await turn()
        XCTAssertEqual(kept.load(), YapEmojiFavourites())
        XCTAssertEqual(model.favourites, YapEmojiFavourites())

        // A search that is open goes on without them.
        try kept.setPinned(true, "🎈")
        model.show(.emoji)
        jobs.run()
        await turn()
        XCTAssertEqual(model.favourites.pinned, ["🎈"])
        model.beginSearch()
        XCTAssertEqual(model.searchResults.first?.character, "🎈")
        model.forgetFavourites()
        jobs.run()
        await turn()
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertFalse(model.searchResults.contains { $0.character == "🎈" })
        XCTAssertEqual(kept.load(), YapEmojiFavourites())
    }

    /// The app's side cannot be run here: that it asks for the same thing is read off its source.
    func testBothSidesOfTheResetForgetTheFavourites() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for (file, function, call) in [
            ("Yap/Services/YapDictationBridge", "func resetKeyboardLearning()", "YapEmojiFavouritesStore(store: store).clear()"),
            ("Yap/Services/YapDictationBridge", "func resetKeyboardLearning()", "YapEmojiRecentsStore(store: store).clear()"),
            ("Shared/Keyboard/YapKeyboardTypingSession", "func honorReset(", "drawers.forgetFavourites()"),
            ("Yap/Services/YapDictationBridge", "func resetKeyboardLearning()", "makeFollowUpStore().resetAllLearnedData()"),
            ("Shared/Keyboard/YapKeyboardTypingSession", "func honorReset(", "followUps.forgetLearned()"),
            ("Shared/Keyboard/YapKeyboardTypingSession", "func forgetLearning()", "followUps.forgetLearned()"),
            ("Shared/Keyboard/YapKeyboardTypingSession", "func forgetLearning()", "drawers.forgetFavourites()")
        ] {
            let source = try String(contentsOf: ios.appendingPathComponent("\(file).swift"), encoding: .utf8)
            let start = try XCTUnwrap(source.range(of: function), function).upperBound
            let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start..<source.endIndex), function).lowerBound
            XCTAssertTrue(source[start..<end].contains(call), "\(file): \(function)")
        }
    }

    // MARK: - Sources

    /// What the four views may be made of: an extension that links more is ended for it.
    func testTheViewsImportNothingButUIKitAndItsOwn() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let allowed: Set<String> = ["import UIKit", "import QuartzCore", "import CoreText", "import Foundation", "import YapCore"]
        for name in ["YapMorphingWordView", "YapEmojiRibbonView", "YapEmojiSearchViews", "YapEmojiPickerView"] {
            let source = try String(contentsOf: ios.appendingPathComponent("Shared/Keyboard/\(name).swift"), encoding: .utf8)
            let imports = source.components(separatedBy: "\n").filter { $0.contains("import ") && !$0.hasPrefix("//") }
            XCTAssertTrue(Set(imports).isSubset(of: allowed), "\(name): \(imports)")
            for call in ["print(", "NSLog(", "os_log(", "Logger(", "yapLog", "UserDefaults", "FileManager"] {
                XCTAssertFalse(source.contains(call), "\(name): \(call)")
            }
        }
        for name in ["PolishCore/YapDeleteScrubEngine", "PolishCore/YapWordMorph", "PowerPack/YapEmojiFavourites"] {
            let source = try String(
                contentsOf: ios.appendingPathComponent("YapCore/Sources/YapCore/Keyboard/\(name).swift"), encoding: .utf8
            )
            XCTAssertEqual(source.components(separatedBy: "\n").filter { $0.hasPrefix("import ") }, ["import Foundation"], name)
        }
    }
}
