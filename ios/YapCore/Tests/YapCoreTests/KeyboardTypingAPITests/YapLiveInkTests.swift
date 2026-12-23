import XCTest
@testable import YapCore

/// Words that may still change, in the field as marked text: how they go in, stay, go again,
/// and what is done about an app that makes a mess of them.
final class YapLiveInkTests: XCTestCase {
    /// An app, and what it makes of marked text.
    private final class Host: YapTextInputBridge {
        enum Manner {
            /// As UIKit does.
            case good
            /// Every version is typed after the one before.
            case piles
            /// Marked text goes when the mark comes off.
            case dropsOnUnmark
            /// Marked text is not counted among the text before the cursor.
            case hides
        }

        let field: YapInMemoryTextBridge
        var manner: Manner
        /// The app shows what was there this many calls ago.
        var isFrozen = false { didSet { frozen = field.documentContextBeforeInput } }
        private var frozen: String?
        private(set) var calls: [String] = []
        private var shownMark = ""

        init(_ text: String = "", _ manner: Manner = .good) {
            field = YapInMemoryTextBridge(text: text, documentIdentifier: "field")
            self.manner = manner
        }

        var text: String { field.text }
        var isMarked: Bool { !field.markedText.isEmpty }
        func forgetCalls() { calls = [] }

        var documentContextBeforeInput: String? {
            if isFrozen { return frozen }
            guard manner == .hides, isMarked else { return field.documentContextBeforeInput }
            return String(field.textBeforeCursor.dropLast(field.markedText.count))
        }
        var documentContextAfterInput: String? { field.documentContextAfterInput }
        var selectedText: String? { field.selectedText }
        var hasText: Bool { field.hasText }
        var documentIdentifier: String? { field.documentIdentifier }
        var supportsMarkedText: Bool { true }

        func insertText(_ text: String) { calls.append("insert:\(text)"); field.insertText(text) }
        func deleteBackward() { calls.append("delete"); field.deleteBackward() }
        func adjustTextPosition(byCharacterOffset offset: Int) {
            calls.append("move")
            field.adjustTextPosition(byCharacterOffset: offset)
        }
        func setMarkedText(_ markedText: String, selectedRange: NSRange) {
            calls.append("mark:\(markedText)@\(selectedRange.location),\(selectedRange.length)")
            if manner == .piles { field.insertText(markedText) } else { field.setMarkedText(markedText, selectedRange: selectedRange) }
        }
        func unmarkText() {
            calls.append("unmark")
            if manner == .dropsOnUnmark { field.setMarkedText("", selectedRange: NSRange(location: 0, length: 0)) }
            field.unmarkText()
        }
    }

    private var now: TimeInterval = 100
    private func tick(_ seconds: TimeInterval = 0.1) -> TimeInterval { now += seconds; return now }

    private func typing(
        in host: Host, traits: YapTextFieldTraits = YapTextFieldTraits()
    ) -> YapTypingSessionCoordinator {
        let coordinator = YapTypingSessionCoordinator(bridge: host, spellChecker: MockSpellChecker(), traits: traits, now: now)
        host.forgetCalls()
        return coordinator
    }

    // MARK: - Staging

    func testEachVersionTakesThePlaceOfTheLastAndTheShadowKeepsUp() {
        let host = Host("Note: ")
        let coordinator = typing(in: host)
        XCTAssertEqual(coordinator.handleInkStaged("hello", now: tick()).events, [.inkStaged])
        XCTAssertEqual(coordinator.shadowEngine.shadow.tail, "Note: hello")
        coordinator.handleInkStaged("hello world 👍", now: tick())
        XCTAssertEqual(host.text, "Note: hello world 👍")
        XCTAssertEqual(host.field.markedText, "hello world 👍")
        XCTAssertEqual(coordinator.shadowEngine.shadow.tail, host.text)
        // The cursor is behind the words, in UTF-16 units: the emoji is two.
        XCTAssertEqual(host.calls, ["mark:hello@5,0", "mark:hello world 👍@14,0"])
        // The same words again are not handed over again.
        coordinator.handleInkStaged("hello world 👍", now: tick())
        XCTAssertEqual(host.calls.count, 2)
        XCTAssertTrue(coordinator.ink.isLive)
    }

    func testLandingPutsTheFinalWordsInPlaceAndTakesTheMarkOff() {
        let host = Host("Note: ")
        let coordinator = typing(in: host)
        coordinator.handleInkStaged("hello wor", now: tick())
        host.forgetCalls()
        XCTAssertEqual(coordinator.handleInkLanded("Hello, world. ", now: tick()).events, [.inkLanded])
        XCTAssertEqual(host.calls, ["mark:Hello, world. @14,0", "unmark"])
        XCTAssertEqual(host.text, "Note: Hello, world. ")
        XCTAssertFalse(host.isMarked)
        XCTAssertFalse(coordinator.ink.isLive)
        XCTAssertTrue(coordinator.ink.isSettling)
        // The app shows it. There is nothing left to look for, and typing goes on.
        coordinator.checkInk(now: tick())
        XCTAssertFalse(coordinator.ink.isSettling)
        coordinator.handleCharacter("s", now: tick())
        XCTAssertEqual(host.text.lowercased(), "note: hello, world. s")
        XCTAssertEqual(coordinator.shadowEngine.shadow.tail, host.text)
    }

    func testDiscardingLeavesTheFieldAsItWas() {
        for before in ["", "Dear Ana, "] {
            let host = Host(before)
            let coordinator = typing(in: host)
            // Longer than the shadow keeps: the text before it has to come back there as well.
            coordinator.handleInkStaged(String(repeating: "word ", count: 30), now: tick())
            host.forgetCalls()
            XCTAssertEqual(coordinator.handleInkDiscarded(now: tick()).events, [.inkDiscarded])
            XCTAssertEqual(host.calls, ["mark:@0,0", "unmark"])
            XCTAssertEqual(host.text, before)
            XCTAssertEqual(coordinator.shadowEngine.shadow.tail, before)
            XCTAssertFalse(coordinator.ink.isLive)
            XCTAssertEqual(coordinator.rememberedText, [])
        }
    }

    // MARK: - Typing goes first

    func testTypingKeepsTheWordsAndGoesOnAfterThem() {
        let host = Host("Note: ")
        let coordinator = typing(in: host)
        var left: [String] = []
        coordinator.onInkLeft = { left.append($0) }
        coordinator.handleInkStaged("hello world", now: tick())
        host.forgetCalls()
        coordinator.handleCharacter("x", now: tick())
        // The mark comes off before anything else: an app has a letter take marked text's place.
        XCTAssertEqual(host.calls, ["unmark", "insert: ", "insert:x"])
        XCTAssertEqual(host.text, "Note: hello world x")
        XCTAssertEqual(left, ["hello world"])
        XCTAssertFalse(coordinator.ink.isLive)
        XCTAssertEqual(coordinator.shadowEngine.shadow.tail, host.text)
    }

    func testEveryWayOfEditingKeepsTheWords() {
        let edits: [(String, (YapTypingSessionCoordinator, TimeInterval) -> Void, String)] = [
            ("space", { $0.handleSpace(now: $1) }, "hello wrld "),
            ("full stop", { $0.handleCharacter(".", now: $1) }, "hello wrld."),
            ("return", { $0.handleReturn(now: $1) }, "hello wrld\n"),
            ("delete", { $0.handleBackspaceDown(now: $1) }, "hello wrl"),
            ("swipe", { $0.handleGlide(candidates: ["there"], now: $1) }, "hello wrld there"),
            ("sweep", { $0.handleBackspaceSweepBegan(now: $1) }, "hello wrld"),
            ("trackpad", { $0.handleTrackpadBegan(now: $1) }, "hello wrld"),
            ("cursor", { $0.handleCursorMoved(now: $1) }, "hello wrld"),
            ("asked to", { $0.handleInkLeft(now: $1) }, "hello wrld")
        ]
        for (name, edit, expected) in edits {
            let host = Host()
            let coordinator = typing(in: host)
            coordinator.handleInkStaged("hello wrld", now: tick())
            host.forgetCalls()
            edit(coordinator, tick())
            XCTAssertEqual(host.calls.first, "unmark", name)
            // A dictated word is not put right by the Space after it either.
            XCTAssertEqual(host.text, expected, name)
            XCTAssertFalse(host.isMarked, name)
            XCTAssertFalse(coordinator.ink.isLive, name)
        }
    }

    /// The capital that starts a field is not for a word typed after a dictation in it.
    func testTheCapitalGoesByTheWordsThatAreThere() {
        for (words, expected) in [("hello world", "hello world x"), ("Hello world.", "Hello world. X")] {
            let host = Host()
            let coordinator = typing(in: host)
            coordinator.handleInkStaged(words, now: tick())
            coordinator.handleCharacter("x", now: tick())
            XCTAssertEqual(host.text, expected)
        }
    }

    func testShiftAloneLeavesTheInkAlone() {
        let host = Host()
        let coordinator = typing(in: host)
        coordinator.handleInkStaged("hello", now: tick())
        coordinator.handleShiftTap(now: tick())
        XCTAssertTrue(coordinator.ink.isLive)
        XCTAssertTrue(host.isMarked)
    }

    func testAnotherFieldIsNeverTouchedForTheLastOnesWords() {
        let host = Host()
        let coordinator = typing(in: host)
        coordinator.handleInkStaged("hello", now: tick())
        host.field.setText("other ")
        host.field.documentIdentifier = "another"
        host.forgetCalls()
        XCTAssertEqual(coordinator.handleInkStaged("hello there", now: tick()).events, [.ignored])
        XCTAssertEqual(host.calls, ["unmark"], "nothing but the mark coming off")
        coordinator.handleHostCallback(now: tick())
        XCTAssertFalse(coordinator.ink.isLive)
        XCTAssertEqual(host.text, "other ")
        XCTAssertEqual(host.calls, ["unmark"])
    }

    // MARK: - No mark is ever left behind

    /// Everything that ends a session on a field, or has the keyboard forget what it holds.
    func testEveryTransitionTakesTheMarkOffFirst() {
        typealias Step = (YapTypingSessionCoordinator, Host, TimeInterval) -> Void
        let prose = YapTextFieldTraits(), secure = YapTextFieldTraits(isSecureTextEntry: true)
        let code = YapTextFieldTraits(isCodeOrIdentifierField: true), pad = YapTextFieldTraits(keyboardKind: .numberPad)
        let plainer = YapTextFieldTraits(autocorrectionEnabled: false)
        func moves(_ host: Host) { host.field.documentIdentifier = "another" }
        // The words stay, go, or are in the last field, about which nothing is said here.
        enum End { case stays, goes, isBehind }
        let steps: [(String, End, Step)] = [
            ("becomes a password", .goes, { $0.handleTraitsChanged(secure, now: $2) }),
            ("becomes a code", .goes, { $0.handleTraitsChanged(code, now: $2) }),
            ("becomes a keypad", .goes, { $0.handleTraitsChanged(pad, now: $2) }),
            ("is about to be a password", .goes, { $0.handleHostWillChange(traits: secure, now: $2) }),
            ("the same document, begun again as a password", .goes, { $0.handleDocumentChanged(traits: secure, now: $2) }),
            ("other traits", .stays, { $0.handleTraitsChanged(plainer, now: $2) }),
            ("the same document, begun again", .stays, { $0.handleDocumentChanged(traits: prose, now: $2) }),
            ("the cursor moves", .stays, { $0.handleCursorMoved(now: $2) }),
            ("privacy lock", .stays, { coordinator, _, _ in coordinator.forgetSuggestions() }),
            ("the keyboard goes", .stays, { coordinator, _, _ in coordinator.handleDisappear() }),
            ("another document", .isBehind, { moves($1); $0.handleDocumentChanged(traits: prose, now: $2) }),
            ("another, a password", .isBehind, { moves($1); $0.handleDocumentChanged(traits: secure, now: $2) }),
            ("another, as the host calls", .isBehind, { moves($1); $0.handleHostCallback(now: $2) }),
            ("another, before the host does", .isBehind, { moves($1); $0.handleHostWillChange(traits: secure, now: $2) }),
            ("another, as it lands", .isBehind, { moves($1); $0.handleInkLanded("Hello, world.", now: $2) }),
            ("another, as it is thrown away", .isBehind, { moves($1); $0.handleInkDiscarded(now: $2) }),
            ("another, as it is looked at", .isBehind, { moves($1); $0.checkInk(now: $2) }),
            ("another, as a key is typed", .isBehind, { moves($1); $0.handleShiftTap(now: $2); $0.handleHostCallback(now: $2) })
        ]
        for (name, end, step) in steps {
            let host = Host("Note: ")
            let coordinator = typing(in: host)
            var left: [String] = [], behind = 0
            coordinator.onInkLeft = { left.append($0) }
            coordinator.onInkLeftBehind = { behind += 1 }
            coordinator.handleInkStaged("hello", now: tick())
            host.forgetCalls()
            step(coordinator, host, tick())
            XCTAssertEqual(host.calls, end == .goes ? ["mark:@0,0", "unmark"] : ["unmark"], name)
            XCTAssertFalse(host.isMarked, name)
            XCTAssertFalse(coordinator.ink.isLive, name)
            XCTAssertEqual(host.text, end == .goes ? "Note: " : "Note: hello", name)
            XCTAssertEqual(left, end == .stays ? ["hello"] : [], name)
            XCTAssertEqual(behind, end == .isBehind ? 1 : 0, name)
            XCTAssertFalse(coordinator.rememberedText.contains("hello"), name)
        }
    }

    /// The keyboard's own edits are announced as well: they do not end the ink.
    func testAChangeInTheSameFieldIsNoReasonToEndIt() {
        let host = Host("Note: ")
        let coordinator = typing(in: host)
        coordinator.handleInkStaged("hello", now: tick())
        host.forgetCalls()
        coordinator.handleHostWillChange(traits: YapTextFieldTraits(), now: tick())
        coordinator.handleTraitsChanged(YapTextFieldTraits(), now: tick())
        coordinator.handleHostCallback(now: tick())
        XCTAssertTrue(coordinator.ink.isLive)
        XCTAssertEqual(host.calls, [])
    }

    /// A rewrite that was only shown is no text of the user's. What it stood for is.
    func testAFieldThatBecomesAPasswordKeepsWhatTheUserWrote() {
        let host = Host("Hi. send it now")
        let coordinator = typing(in: host)
        coordinator.handleHostCallback(now: tick())
        coordinator.handleRewriteStaged("Please send it.", replacing: "send it now", now: tick())
        XCTAssertTrue(coordinator.ink.isLive)
        coordinator.handleTraitsChanged(YapTextFieldTraits(isSecureTextEntry: true), now: tick())
        XCTAssertEqual(host.text, "Hi. send it now")
        XCTAssertFalse(host.isMarked)
        XCTAssertEqual(coordinator.rememberedText, [])
    }

    // MARK: - Where there is none

    func testNoInkWhereItCouldNotBeTakenBackOrWouldBeSeen() {
        func isRefused(_ host: Host, _ traits: YapTextFieldTraits = YapTextFieldTraits()) -> Bool {
            let coordinator = typing(in: host, traits: traits)
            let result = coordinator.handleInkStaged("hello", now: tick())
            return result.events == [.ignored] && host.calls.isEmpty && !coordinator.ink.isLive
        }
        XCTAssertTrue(isRefused(Host(), YapTextFieldTraits(isSecureTextEntry: true)), "a password")
        XCTAssertTrue(isRefused(Host(), YapTextFieldTraits(isCodeOrIdentifierField: true)), "a user name")
        XCTAssertTrue(isRefused(Host(), YapTextFieldTraits(keyboardKind: .numberPad)), "a keypad")
        let selected = Host("keep this")
        selected.field.moveCursor(toGraphemeOffset: 0)
        selected.field.selectForward(graphemes: 4)
        XCTAssertTrue(isRefused(selected), "a selection")
        XCTAssertEqual(selected.text, "keep this")

        // An app that shows nothing could not be seen to make a mess of it.
        let blind = Host("text")
        blind.field.reportsNilForEmptyContext = true
        blind.field.contextWindow = 0
        XCTAssertTrue(isRefused(blind), "nothing is shown")
        // A bridge that knows nothing of it, as the sandbox's.
        let plain = StaleHostBridge(text: "")
        let coordinator = YapTypingSessionCoordinator(bridge: plain, spellChecker: MockSpellChecker(), now: now)
        XCTAssertEqual(coordinator.handleInkStaged("hello", now: tick()).events, [.ignored])
        XCTAssertEqual(plain.text, "")
    }

    // MARK: - What the app shows is late

    func testAnAppThatIsBehindIsNotHeldAgainstTheInk() {
        let host = Host("Note: ")
        let coordinator = typing(in: host)
        host.isFrozen = true
        for words in ["a", "a man", "a man walks", "a man walks in"] {
            coordinator.handleInkStaged(words, now: tick(0.4))
            XCTAssertFalse(coordinator.handleHostCallback(now: tick(0.4)).needsReconcileRetry)
        }
        XCTAssertTrue(coordinator.ink.isLive)
        // The shadow is what is believed meanwhile, for as long as it takes.
        XCTAssertEqual(coordinator.shadowEngine.shadow.tail, "Note: a man walks in")
        coordinator.handleInkLanded("A man walks in. ", now: tick())
        coordinator.checkInk(now: tick(0.4))
        host.isFrozen = false
        XCTAssertEqual(host.text, "Note: A man walks in. ")
        XCTAssertTrue(coordinator.ink.mayInk(documentID: "field"))
    }

    func testAnAppThatDoesNotCountMarkedTextIsFine() {
        let host = Host("Note: ", .hides)
        let coordinator = typing(in: host)
        for words in ["one", "one two", "one two three"] {
            coordinator.handleInkStaged(words, now: tick(0.5))
            coordinator.handleHostCallback(now: tick(0.5))
        }
        XCTAssertTrue(coordinator.ink.isLive)
        coordinator.handleInkLanded("One two three. ", now: tick())
        coordinator.checkInk(now: tick(0.4))
        XCTAssertEqual(host.text, "Note: One two three. ")
        XCTAssertTrue(coordinator.ink.mayInk(documentID: "field"))
    }

    func testWhenTheCursorIsPutElsewhereTheWordsStayWhereTheyAre() {
        let host = Host("Start here. ")
        let coordinator = typing(in: host)
        var left: [String] = []
        coordinator.onInkLeft = { left.append($0) }
        coordinator.handleInkStaged("hello world", now: tick())
        host.field.moveCursor(toGraphemeOffset: 3)
        // One look may be a state in between. The second is asked for at once.
        XCTAssertTrue(coordinator.handleHostCallback(now: tick()).needsReconcileRetry)
        XCTAssertTrue(coordinator.ink.isLive)
        coordinator.handleHostCallback(now: tick(0.01))
        XCTAssertFalse(coordinator.ink.isLive)
        XCTAssertEqual(left, ["hello world"])
        XCTAssertEqual(host.text, "Start here. hello world")
    }

    // MARK: - An app that makes a mess of it

    func testAnAppThatPilesVersionsUpIsTidiedAndGetsNoMore() {
        for before in ["", "Note: "] {
            let host = Host(before, .piles)
            let coordinator = typing(in: host)
            coordinator.handleInkStaged("hel", now: tick())
            coordinator.handleHostCallback(now: tick())
            XCTAssertTrue(coordinator.ink.isLive, "one version looks as it should")
            coordinator.handleInkStaged("hello", now: tick())
            XCTAssertEqual(host.text, before + "helhello")
            coordinator.handleHostCallback(now: tick())
            XCTAssertTrue(coordinator.ink.isTidying)
            XCTAssertFalse(coordinator.ink.isLive)
            coordinator.checkInk(now: tick())
            XCTAssertEqual(host.text, before, "nothing of it is left, and nothing else is gone")
            XCTAssertFalse(coordinator.ink.isTidying)

            // From here on it is the old way in this field, and the new one in another.
            host.forgetCalls()
            XCTAssertEqual(coordinator.handleInkStaged("hello there", now: tick()).events, [.ignored])
            XCTAssertEqual(host.calls, [])
            XCTAssertFalse(coordinator.ink.mayInk(documentID: "field"))
            XCTAssertTrue(coordinator.ink.mayInk(documentID: "another"))
            // The keyboard going away does not make it forget that.
            coordinator.handleDisappear()
            XCTAssertFalse(coordinator.ink.mayInk(documentID: "field"))
        }
    }

    /// Two versions the app was not looked at in between, and then the end.
    func testAMessThatOnlyShowsOnceItLandedIsPutRight() {
        let host = Host("Note: ", .piles)
        let coordinator = typing(in: host)
        coordinator.handleInkStaged("hello", now: tick())
        coordinator.handleInkLanded("Hello. ", now: tick())
        XCTAssertEqual(host.text, "Note: helloHello. ")
        coordinator.checkInk(now: tick(0.4))
        XCTAssertEqual(host.text, "Note: Hello. ")
        XCTAssertFalse(coordinator.ink.mayInk(documentID: "field"))
    }

    func testWordsAnAppDropsAsTheMarkComesOffAreTyped() {
        let host = Host("Note: ", .dropsOnUnmark)
        let coordinator = typing(in: host)
        coordinator.handleInkStaged("hello", now: tick())
        coordinator.handleHostCallback(now: tick())
        XCTAssertTrue(coordinator.ink.isProven)
        coordinator.handleInkLanded("Hello. ", now: tick())
        XCTAssertEqual(host.text, "Note: ")
        // Not at once: some apps take marked text out before they put it in.
        coordinator.checkInk(now: tick(0.05))
        XCTAssertEqual(host.text, "Note: ")
        coordinator.checkInk(now: tick(0.4))
        XCTAssertEqual(host.text, "Note: Hello. ")
        XCTAssertEqual(host.calls.last, "insert:Hello. ")
    }

    /// A message that was sent the moment it landed leaves an empty field too.
    func testAnEmptiedFieldIsAMessageThatWasSent() {
        let host = Host()
        let coordinator = typing(in: host)
        coordinator.handleInkStaged("on my way", now: tick())
        coordinator.handleHostCallback(now: tick())
        coordinator.handleInkLanded("On my way. ", now: tick())
        host.field.setText("")
        coordinator.checkInk(now: tick(0.4))
        XCTAssertEqual(host.text, "")
        XCTAssertTrue(coordinator.ink.mayInk(documentID: "field"))
    }

    /// What cannot be told apart from the user's own text is not deleted.
    func testNothingIsDeletedOnAGuess() {
        var ink = YapLiveInkEngine()
        XCTAssertTrue(ink.begin(documentID: "d", before: "ab", startsAtFieldStart: true))
        XCTAssertTrue(ink.stage("x"))
        XCTAssertTrue(ink.stage("xy"))
        XCTAssertEqual(ink.look(before: "abxxy", hasText: true, now: 1), .mangled)
        for _ in 0..<3 { XCTAssertEqual(ink.look(before: "something else", hasText: true, now: 1), .unclear) }
        XCTAssertEqual(ink.look(before: "something else", hasText: true, now: 1), .idle)
        XCTAssertFalse(ink.isTidying)
    }

    func testAnAppMayWriteQuotationMarksItsOwnWay() {
        var ink = YapLiveInkEngine()
        XCTAssertTrue(ink.begin(documentID: "d", before: "", startsAtFieldStart: true))
        XCTAssertTrue(ink.stage("it's \"fine\""))
        XCTAssertEqual(ink.look(before: "it’s “fine”", hasText: true, now: 1), .shown)
    }

    // MARK: - A rewrite

    func testARewriteIsShownInPlaceTakenOrPutBack() {
        for isTaken in [true, false] {
            let host = Host("Hi. send it now")
            let coordinator = typing(in: host)
            coordinator.handleHostCallback(now: tick())
            coordinator.handleRewriteStaged("Please send it.", replacing: "send it now", now: tick())
            XCTAssertEqual(host.text, "Hi. Please send it.")
            XCTAssertEqual(host.field.markedText, "Please send it.")
            // Another suggestion for the same words.
            coordinator.handleRewriteStaged("Could you send it?", replacing: "send it now", now: tick())
            XCTAssertEqual(host.text, "Hi. Could you send it?")
            if isTaken { coordinator.handleInkLanded(now: tick()) } else { coordinator.handleInkDiscarded(now: tick()) }
            XCTAssertEqual(host.text, isTaken ? "Hi. Could you send it?" : "Hi. send it now")
            XCTAssertFalse(host.isMarked)
        }
    }

    func testARewriteOfWordsThatAreNotThereChangesNothing() {
        let host = Host("Hi. send it now")
        let coordinator = typing(in: host)
        XCTAssertEqual(coordinator.handleRewriteStaged("No", replacing: "other words", now: tick()).events, [.ignored])
        XCTAssertEqual(host.calls, [])
    }

    // MARK: - The rest of a dictation

    func testOnlyWhatIsNotInTheFieldYetIsLeftOfADictation() {
        func rest(_ final: String, _ left: String) -> YapLiveInkRest { .rest(of: final, after: left) }
        XCTAssertEqual(rest("Hello, world. How are you?", "hello world"), .words("How are you?"))
        XCTAssertEqual(rest("Hello, world.", "hello world"), .nothing)
        XCTAssertEqual(rest("Hello - world and more", "hello world"), .words("and more"))
        XCTAssertEqual(rest("Yellow world and more", "hello world"), .different)
        XCTAssertEqual(rest("Hello", "hello world"), .different)
        XCTAssertEqual(rest("Hello", ""), .words("Hello"))
        XCTAssertEqual(rest("", "hello"), .different)
    }

    // MARK: - The microphone key

    func testAHeldKeyIsFlickedToTheLeftToThrowAway() {
        XCTAssertTrue(YapMicKeyGesture.discards(dx: -60, dy: 10))
        XCTAssertFalse(YapMicKeyGesture.discards(dx: -30, dy: 0), "too short")
        XCTAssertFalse(YapMicKeyGesture.discards(dx: 60, dy: 0), "to the right")
        XCTAssertFalse(YapMicKeyGesture.discards(dx: -60, dy: 70), "down")
    }

    func testTheInkSaysNothingOfTheWordsInALog() {
        var ink = YapLiveInkEngine()
        _ = ink.begin(documentID: "d", before: "secret", startsAtFieldStart: true)
        _ = ink.stage("words")
        XCTAssertFalse("\(ink)".contains("secret") || "\(ink)".contains("words"))
        XCTAssertFalse(String(reflecting: ink).contains("words"))
    }
}
