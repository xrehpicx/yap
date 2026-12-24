import XCTest
@testable import YapCore

/// What counts as a message that was sent, and all that does not.
final class YapMessageSendDetectorTests: XCTestCase {
    private var detector = YapMessageSendDetector()
    private var now: TimeInterval = 100
    private let chat = "chat"

    override func setUp() {
        detector = YapMessageSendDetector()
        now = 100
    }

    private func look(_ before: String, hasText: Bool? = nil, after: Bool = false, selection: YapHostLook.Selection = .none,
                      in document: String?? = nil) -> YapSentMessage? {
        detector.looked(
            YapHostLook(before: before, hasTextAfter: after, hasText: hasText ?? (!before.isEmpty || after || selection == .some),
                        selection: selection, documentID: document ?? chat), at: now)
    }

    /// Types `text` a letter at a time into an empty field, with the app keeping up.
    private func type(_ text: String, in document: String?? = nil) {
        _ = look("", in: document)
        var shown = ""
        for letter in text {
            now += 0.1
            detector.inserted(String(letter), at: now)
            shown.append(letter)
            XCTAssertNil(look(shown, in: document))
        }
    }

    /// The field goes empty after `wait`, and is looked at again once it has settled.
    private func clears(after wait: TimeInterval = 0.5, in document: String?? = nil) -> YapSentMessage? {
        now += wait
        if let sent = look("", in: document) { return sent }
        now += YapMessageSendDetector.settleSeconds
        return look("", in: document)
    }

    // MARK: Sent

    func testTheAppsOwnSendButton() throws {
        type("On my way")
        XCTAssertEqual(detector.phase, .drafting)
        now += 0.5
        let cleared = now
        XCTAssertNil(look(""), "not believed yet")
        XCTAssertEqual(detector.phase, .settling)
        XCTAssertEqual(try XCTUnwrap(detector.recheckAt), cleared + 0.35, accuracy: 1e-9)
        now += 0.34
        XCTAssertNil(look(""))
        now += 0.01
        let sent = try XCTUnwrap(look(""))
        XCTAssertEqual(sent, YapSentMessage(text: "On my way", documentID: chat, sentAt: cleared))
        XCTAssertEqual(detector.phase, .idle)
        now += 1
        XCTAssertNil(look(""), "once")
    }

    func testTheSendKeyOnlyMeansItOnceTheFieldIsEmpty() {
        type("On my way")
        now += 0.1
        detector.sendKeyPressed(at: now)
        XCTAssertNil(look("On my way"))
        now += 2
        XCTAssertNil(look("On my way"), "the app did not send it")
        XCTAssertEqual(clears()?.text, "On my way")
    }

    func testASendRightAfterTheLastKey() {
        _ = look("")
        detector.inserted("o", at: now)
        XCTAssertNil(look("o"))
        now += 0.05
        detector.inserted("k", at: now)
        XCTAssertNil(look("o"), "a step behind")
        XCTAssertEqual(clears(after: 0.05)?.text, "ok")
    }

    func testTheNextMessageBegunBeforeTheLastHadSettled() throws {
        type("On my way")
        now += 0.5
        XCTAssertNil(look(""))
        now += 0.1
        detector.inserted("B", at: now)
        let sent = try XCTUnwrap(look("B"))
        XCTAssertEqual(sent.text, "On my way")
        XCTAssertTrue(sent.isWritingOn)
        now += 0.1
        detector.inserted("ye", at: now)
        XCTAssertNil(look("Bye"))
        XCTAssertEqual(clears()?.text, "Bye")
    }

    func testAMessageOfSeveralLines() {
        type("Two things")
        now += 0.1
        detector.inserted("\n", at: now)
        XCTAssertNil(look("Two things\n"))
        for letter in "bread" {
            now += 0.1
            detector.inserted(String(letter), at: now)
        }
        XCTAssertNil(look("bread"), "some apps show only the line the cursor is on")
        XCTAssertEqual(clears()?.text, "Two things\nbread")
    }

    func testALongMessageIsSentButNotKnown() throws {
        type(String(repeating: "a", count: YapMessageSendDetector.maximumDraftLength + 5))
        let sent = try XCTUnwrap(clears())
        XCTAssertNil(sent.text)
    }

    func testADictationInOnePiece() {
        _ = look("")
        detector.inserted("Running ten minutes late ", at: now)
        XCTAssertNil(look(""), "the app is behind")
        XCTAssertNotNil(detector.recheckAt, "not every app calls back for it")
        now += 0.3
        XCTAssertNil(look("Running ten minutes late "))
        XCTAssertEqual(clears()?.text, "Running ten minutes late")
    }

    func testADictationSeenAsItIsHeard() {
        _ = look("")
        for words in ["Running", "Running ten", "Running then minutes"] {
            detector.marked(words, at: now)
            XCTAssertNil(look(words))
            now += 0.4
        }
        detector.marked("Running ten minutes late ", at: now)
        detector.unmarked(at: now)
        XCTAssertNil(look("Running ten minutes late "))
        XCTAssertEqual(clears()?.text, "Running ten minutes late")
    }

    func testAnAutocorrectionJustBeforeSendingIsNoDelete() {
        type("omw")
        now += 0.1
        for _ in 0..<3 { detector.deleted(at: now) }
        detector.inserted("On my way", at: now)
        XCTAssertNil(look("On my way"))
        XCTAssertEqual(clears(after: 0.2)?.text, "On my way")
    }

    // MARK: Not sent

    func testDeletedByHand() {
        type("Hey")
        for left in ["He", "H", ""] {
            now += 0.1
            detector.deleted(at: now)
            XCTAssertNil(look(left))
        }
        XCTAssertNil(clears(after: 0))
        XCTAssertNil(clears(after: 5))
        XCTAssertEqual(detector.phase, .idle)
    }

    func testAnAppThatShowsADeleteLate() {
        type("Hey there")
        now += 0.1
        detector.deleted(at: now)
        XCTAssertNil(look("Hey ther"))
        // A held Delete takes whole words, and the app has only one report of it.
        XCTAssertNil(clears(after: 0.6), "within a second of a Delete")
        type("Hey there")
        detector.deleted(at: now)
        XCTAssertNil(look("Hey ther"))
        XCTAssertEqual(clears(after: 1.1)?.text, "Hey ther")
    }

    func testAllSelectedAndCut() {
        type("Hey")
        now += 0.3
        XCTAssertNil(look("", selection: .some))
        XCTAssertNil(clears())
        type("Hey")
        now += 0.3
        XCTAssertNil(look("", selection: .some))
        detector.deleted(at: now)
        XCTAssertNil(clears())
    }

    func testAnotherFieldOrDocument() {
        type("Hey")
        XCTAssertNil(clears(in: "another chat"))
        XCTAssertEqual(detector.phase, .idle)
        type("Hey")
        detector.forget()
        XCTAssertNil(clears())
        // It went away while the field was settling.
        type("Hey")
        now += 0.5
        XCTAssertNil(look(""))
        now += 0.4
        XCTAssertNil(look("", in: "another chat"))
    }

    func testNothingIsEverSentWithoutADocumentIdentifier() {
        type("Hey", in: .some(nil))
        XCTAssertNil(clears(in: .some(nil)))
        type("Hey")
        XCTAssertNil(clears(in: .some(nil)), "lost on the way")
        type("Hey", in: .some(nil))
        XCTAssertNil(clears(), "found on the way")
    }

    func testTextThatComesBackWasNotSent() {
        type("Hey")
        now += 0.5
        XCTAssertNil(look(""))
        now += 0.2
        XCTAssertNil(look("Hey"))
        XCTAssertEqual(detector.phase, .drafting)
        XCTAssertEqual(clears()?.text, "Hey")
    }

    func testAnEmptyLineInAFieldThatHasTextIsNotEmpty() {
        type("Hey")
        now += 0.5
        XCTAssertNil(look("", hasText: true))
        now += 1
        XCTAssertNil(look("", hasText: true))
        XCTAssertNil(look("", after: true))
        XCTAssertEqual(detector.phase, .drafting)
    }

    func testAFieldNobodyTypedInFromHere() {
        XCTAssertNil(look("A draft of the app's own"))
        XCTAssertNil(clears())
    }

    // MARK: Sent, but not all of it known

    func testWhatWasThereBeforeIsNotTakenForTheUsers() throws {
        XCTAssertNil(look("Earlier "))
        detector.inserted("on", at: now)
        XCTAssertNil(look("Earlier on"))
        XCTAssertNil(try XCTUnwrap(clears()).text)
    }

    func testTypingInTheMiddleIsNotMistakenForTheEnd() throws {
        type("On my way")
        now += 0.5
        XCTAssertNil(look("On my "), "the user tapped into it")
        detector.inserted("w", at: now)
        XCTAssertNil(look("On my w"))
        XCTAssertNil(try XCTUnwrap(clears()).text)

        type("On my way")
        detector.cursorMoved(at: now)
        XCTAssertNil(look("On my way"))
        XCTAssertNil(try XCTUnwrap(clears()).text)
    }

    func testWhatIsPastedIsNotTheUsersOwn() throws {
        _ = look("")
        detector.inserted("From somewhere else", isUsersOwn: false, at: now)
        XCTAssertNil(look("From somewhere else"))
        XCTAssertNil(try XCTUnwrap(clears()).text)
        type("Hey")
        XCTAssertNil(look("Hey, pasted by the app"))
        XCTAssertNil(try XCTUnwrap(clears()).text)
    }

    func testAClockThatGoesBackForgetsTheDraft() {
        type("Hey")
        now -= 50
        XCTAssertNil(look("Hey"))
        XCTAssertEqual(detector.phase, .idle)
        now = .nan
        XCTAssertNil(look(""))
    }

    func testNothingOfItIsPrinted() {
        type("Secretword")
        for text in ["\(detector)", "\(YapSentMessage(text: "Secretword", documentID: "x", sentAt: 0))",
                     "\(YapHostLook(before: "Secretword", hasText: true, documentID: nil))",
                     "\(YapFollowUp(text: "Secretword", source: .personal, score: 1))"] {
            XCTAssertFalse(text.contains("Secretword"), text)
        }
        var out = ""
        dump(detector, to: &out)
        XCTAssertFalse(out.contains("Secretword"))
    }
}
