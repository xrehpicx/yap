import XCTest
@testable import YapCore

final class YapOneRoomDeduplicatorTests: XCTestCase {
    private let base: TimeInterval = 1_800_000_000

    private func turn(
        _ text: String,
        at offset: TimeInterval,
        mac: Bool = false,
        speaker: String = "Speaker",
        source: YapTurnSource = .ambient,
        session: UUID? = nil,
        copyOf original: UUID? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: Date(timeIntervalSince1970: base + offset),
            source: source, sessionId: session, origin: mac ? .mac : nil, duplicateOfTurnID: original
        )
    }

    private func shown(_ turns: [YapTranscriptTurn], skew: TimeInterval = 0) -> [String] {
        YapOneRoomDeduplicator.linking(turns, macClockOffset: skew).withoutOneRoomDuplicates.map(\.text)
    }

    private func estimate(_ trips: [(offset: Double, roundTrip: Double)]) -> Double {
        var estimator = YapPeerClockSkewEstimator()
        for (index, trip) in trips.enumerated() {
            let t0 = base + Double(index) * 10
            estimator.record(t0: t0, tServer: t0 + trip.roundTrip / 2 + trip.offset, t1: t0 + trip.roundTrip)
        }
        return estimator.offset
    }

    // MARK: - Clock skew

    func testSkewIsZeroWithNothingToGoBy() {
        XCTAssertEqual(YapPeerClockSkewEstimator().offset, 0)
        XCTAssertEqual(YapPeerClockSkewEstimator.offset(of: []), 0)
    }

    func testSkewHasTheSignOfAMacThatIsAhead() {
        XCTAssertEqual(estimate([(2, 0.1)]), 2, accuracy: 1e-5)
        XCTAssertEqual(estimate([(-2, 0.1)]), -2, accuracy: 1e-5)
    }

    func testSkewSurvivesJitterAndRejectsSlowRoundTrips() {
        let jitter: [(offset: Double, roundTrip: Double)] = [
            (2.01, 0.04), (1.98, 0.06), (2.02, 0.05), (1.99, 0.08), (2.00, 0.05)
        ]
        XCTAssertEqual(estimate(jitter), 2, accuracy: 0.03)
        // More slow answers than quick ones, and all of them wrong the same way.
        let slow = Array(repeating: (offset: 4.0, roundTrip: 4.5), count: 8)
        XCTAssertEqual(estimate(jitter + slow), 2, accuracy: 0.03)
        XCTAssertEqual(estimate(slow + jitter), 2, accuracy: 0.03)
    }

    func testAQuickRoundTripWeighsMoreThanASlowerOne() {
        XCTAssertEqual(estimate([(1, 0.02), (3, 0.26), (3, 0.26)]), 1, accuracy: 1e-5)
    }

    func testTheMedianOfTwoEqualSamplesIsBetweenThem() {
        XCTAssertEqual(estimate([(1, 0.125), (2, 0.125)]), 1.5, accuracy: 1e-5)
    }

    func testSkewLeavesOutWhatIsNotARoundTrip() {
        var estimator = YapPeerClockSkewEstimator()
        let bad: [Double] = [.nan, .infinity, -.infinity]
        for value in bad {
            XCTAssertFalse(estimator.record(t0: value, tServer: base, t1: base))
            XCTAssertFalse(estimator.record(t0: base, tServer: value, t1: base))
            XCTAssertFalse(estimator.record(t0: base, tServer: base, t1: value))
        }
        XCTAssertFalse(estimator.record(t0: -.greatestFiniteMagnitude, tServer: base, t1: .greatestFiniteMagnitude))
        XCTAssertFalse(estimator.record(t0: base + 1, tServer: base, t1: base), "answered before it was asked")
        XCTAssertFalse(estimator.record(t0: base, tServer: 0, t1: base + 0.1), "a Mac that sends no time")
        XCTAssertFalse(estimator.record(t0: base, tServer: base, t1: base + 30), "too slow to say anything")
        XCTAssertEqual(estimator.offset, 0)
        XCTAssertTrue(estimator.record(t0: base, tServer: base + 3, t1: base))
        XCTAssertEqual(estimator.offset, 3, accuracy: 1e-5)
    }

    func testSkewIsClamped() {
        let limit = YapPeerClockSkewEstimator.maxOffset
        XCTAssertEqual(estimate([(90_000, 0.1)]), limit)
        XCTAssertEqual(estimate([(-90_000, 0.1)]), -limit)
        XCTAssertEqual(YapPeerClockSkewEstimator.clamped(.nan), 0)
        XCTAssertEqual(YapPeerClockSkewEstimator.clamped(.infinity), 0)
    }

    func testOldSamplesStopCounting() {
        var estimator = YapPeerClockSkewEstimator()
        estimator.record(t0: base, tServer: base + 5, t1: base)
        let later = base + YapPeerClockSkewEstimator.maxSampleAge + 1
        estimator.record(t0: later, tServer: later + 1, t1: later + 0.2)
        XCTAssertEqual(estimator.samples.count, 1)
        for step in 0..<40 { estimator.record(t0: later + Double(step), tServer: later, t1: later + Double(step)) }
        XCTAssertEqual(estimator.samples.count, YapPeerClockSkewEstimator.sampleLimit)
    }

    // MARK: - One sentence, two devices

    func testOneSentenceHeardTwiceIsShownOnceAndKeptTwice() throws {
        let phone = turn("um we should ship the new keyboard on friday", at: 0)
        let mac = turn("We should ship the new keyboard on Friday.", at: 2, mac: true, speaker: "Maya")
        let linked = YapOneRoomDeduplicator.linking([phone, mac], macClockOffset: 2)

        XCTAssertEqual(linked.count, 2)
        XCTAssertEqual(linked.withoutOneRoomDuplicates.map(\.id), [mac.id])
        var kept = try XCTUnwrap(linked.first { $0.id == phone.id })
        XCTAssertEqual(kept.duplicateOfTurnID, mac.id)
        kept.duplicateOfTurnID = nil
        XCTAssertEqual(kept, phone, "nothing about it changed but the link")
        XCTAssertEqual(linked.last, mac)
    }

    func testTheClockOffsetIsWhatLinesTheTwoUp() {
        let turns = [
            turn("We should ship the new keyboard on Friday.", at: 0),
            turn("We should ship the new keyboard on Friday.", at: 60, mac: true)
        ]
        XCTAssertEqual(shown(turns).count, 2)
        XCTAssertEqual(shown(turns, skew: 60).count, 1)
        XCTAssertEqual(shown(turns, skew: -60).count, 2)
        XCTAssertEqual(shown(turns, skew: .nan).count, 2)
    }

    func testTheClearerVersionIsShown() {
        let named = turn("Send the draft to the design team tonight.", at: 0, speaker: "Maya")
        let numbered = turn("Send the draft to the design team tonight.", at: 0, mac: true, speaker: "Speaker 2")
        XCTAssertEqual(shownIDs([named, numbered]), [named.id], "a name")

        let punctuated = turn("Send the draft to the design team tonight.", at: 0)
        let plain = turn("send the draft to the design team tonight", at: 0, mac: true, speaker: "Maya")
        XCTAssertEqual(shownIDs([punctuated, plain]), [punctuated.id], "punctuation")

        let whole = turn("send the draft to the design team tonight before we all leave", at: 0)
        let cut = turn("Send the draft to the design team tonight.", at: 0, mac: true, speaker: "Maya")
        XCTAssertEqual(shownIDs([whole, cut]), [whole.id], "more of what was said")

        let tie = turn("Send the draft to the design team tonight.", at: 0)
        let macTie = turn("Send the draft to the design team tonight.", at: 0, mac: true)
        XCTAssertEqual(shownIDs([tie, macTie]), [macTie.id], "the Mac when nothing else decides")
    }

    private func shownIDs(_ turns: [YapTranscriptTurn]) -> [UUID] {
        YapOneRoomDeduplicator.linking(turns).withoutOneRoomDuplicates.map(\.id)
    }

    func testCasingPunctuationAccentsAndFillersDoNotMatter() {
        XCTAssertEqual(shown([
            turn("so uh lets meet at the the cafe tomorrow morning", at: 0),
            turn("So, let’s meet at the café tomorrow morning!", at: 1, mac: true)
        ]), ["So, let’s meet at the café tomorrow morning!"])
    }

    func testALongTurnCoversTheShorterOnesItWasCutInto() {
        let whole = turn(
            "The budget review moved to Tuesday afternoon, and after that Priya will present the hiring plan to everyone.",
            at: 0, mac: true
        )
        let first = turn("The budget review moved to Tuesday afternoon.", at: 0)
        let second = turn("After that Priya will present the hiring plan to everyone.", at: 4)
        let linked = YapOneRoomDeduplicator.linking([whole, first, second])
        XCTAssertEqual(linked.map(\.duplicateOfTurnID), [nil, whole.id, whole.id])
    }

    func testASentenceSaidTwiceStaysTwice() {
        let text = "Please send me the quarterly report."
        XCTAssertEqual(shown([
            turn(text, at: 0), turn(text, at: 3), turn(text, at: 0.2, mac: true), turn(text, at: 3.2, mac: true)
        ]).count, 2)
        // The Mac missed one of them: the other is not hidden behind the same turn.
        XCTAssertEqual(shown([turn(text, at: 0), turn(text, at: 3), turn(text, at: 0.2, mac: true)]).count, 2)
    }

    // MARK: - What is never a copy

    func testTurnsOfOneDeviceAreNeverCollapsed() {
        for mac in [false, true] {
            let turns = [
                turn("We should ship the new keyboard on Friday.", at: 0, mac: mac),
                turn("We should ship the new keyboard on Friday.", at: 1, mac: mac)
            ]
            XCTAssertEqual(YapOneRoomDeduplicator.linking(turns), turns)
        }
    }

    func testShortRepliesAreNeverCollapsed() {
        let replies = [
            "yeah", "Okay.", "sounds good", "right", "Got it!", "um, yeah", "yeah yeah yeah yeah",
            "Yeah, that makes sense.", "Okay, sounds good to me.", "ship it now", "", "?!", "👍"
        ]
        for reply in replies {
            let turns = [turn(reply, at: 0), turn(reply, at: 0.5, mac: true)]
            XCTAssertEqual(YapOneRoomDeduplicator.linking(turns), turns, reply)
        }
    }

    func testAShortReplyIsNotHiddenInsideALongerTurn() {
        let turns = [turn("sounds good", at: 1), turn("That sounds good, let us book the room for Monday.", at: 0, mac: true)]
        XCTAssertEqual(YapOneRoomDeduplicator.linking(turns), turns)
    }

    func testDifferentSentencesAreNotCollapsed() {
        let pairs = [
            ("I think we should go home now", "I think we should do lunch now"),
            ("The budget review is on Tuesday", "Who is bringing snacks to the party"),
            // Its words are all there, but not in one place.
            ("send Maya the final numbers", "Send the invite to Raj, then book the room, ask Maya about lunch, print the badges, " +
                "and once that is done we can look at final seating and the parking numbers")
        ]
        for (phone, mac) in pairs {
            let turns = [turn(phone, at: 0), turn(mac, at: 0, mac: true)]
            XCTAssertEqual(YapOneRoomDeduplicator.linking(turns), turns, phone)
        }
    }

    /// Neither of the two is ever hidden, whichever device heard which.
    private func assertBothStay(_ pairs: [(String, String)], file: StaticString = #filePath, line: UInt = #line) {
        for (one, other) in pairs {
            for (phone, mac) in [(one, other), (other, one)] {
                let turns = [turn(phone, at: 0), turn(mac, at: 0, mac: true)]
                XCTAssertEqual(YapOneRoomDeduplicator.linking(turns), turns, "\(phone) / \(mac)", file: file, line: line)
            }
        }
    }

    func testAStatementAndItsNegationAreNotCollapsed() {
        assertBothStay([
            ("We should do it.", "We should not do it."),
            ("We can ship it", "We can't ship it"),
            ("We can ship it", "We can’t ship it"),
            ("We can ship it", "We cannot ship it"),
            // Long enough that the rest of the words are most of both.
            ("We can ship the new keyboard on Friday", "We can't ship the new keyboard on Friday"),
            ("We will ship the new keyboard on Friday", "We won’t ship the new keyboard on Friday")
        ])
        let negations = [
            "not", "no", "never", "none", "nothing", "nobody", "neither", "nor", "without", "don't", "doesn't", "didn't",
            "won't", "wouldn't", "can't", "cannot", "couldn't", "shouldn't", "mustn't", "isn't", "aren't", "wasn't",
            "weren't", "haven't", "hasn't", "hadn't"
        ]
        assertBothStay(negations.map {
            ("The team will send the budget report to Maya today", "The team will \($0) send the budget report to Maya today")
        })
        // As many on both sides, but not about the same thing.
        assertBothStay([
            ("We should not ship the keyboard, we should wait for Maya", "We should ship the keyboard, we should not wait for Maya"),
            ("We should not ship the keyboard, just wait", "We should ship the keyboard, not just wait"),
            ("Do not ship the new keyboard on Friday", "Do not worry Raj, ship the new keyboard on Friday"),
            ("We should not do it, so ship the keyboard on Friday", "We should do it, so do not ship the keyboard on Friday")
        ])
        // Part of a longer turn that says the opposite.
        assertBothStay([
            ("We should ship the new keyboard on Friday",
             "I talked to Priya about it again this morning and I do not think we should ship the new keyboard on Friday")
        ])
    }

    func testOppositeStatementsAreNotCollapsed() {
        assertBothStay([
            ("We should approve the budget today.", "We should reject the budget today."),
            ("They approved the new budget this morning", "They rejected the new budget this morning"),
            ("They are approving the new budget this morning", "They denied the new budget this morning")
        ])
        let opposites = [
            ("approve", "deny"), ("approve", "decline"), ("accept", "reject"), ("accept", "decline"), ("confirm", "cancel"),
            ("allow", "block"), ("allow", "deny"), ("allow", "forbid"), ("enable", "disable"), ("yes", "no"),
            ("always", "never"), ("agree", "disagree"), ("remember", "forget"), ("buy", "sell"), ("pay", "refund"),
            ("include", "exclude"), ("add", "remove"), ("add", "delete"), ("start", "stop"), ("open", "close"),
            ("lock", "unlock"), ("increase", "decrease"), ("pass", "fail"), ("ship", "hold"), ("ship", "delay"),
            ("keep", "drop"), ("keep", "delete"), ("paid", "refunded"), ("bought", "sold"), ("kept", "dropped"),
            ("remembered", "forgot"), ("locked", "unlocking"), ("available", "unavailable"), ("on", "off")
        ]
        assertBothStay(opposites.map {
            ("The team will \($0.0) the keyboard order for Maya today", "The team will \($0.1) the keyboard order for Maya today")
        })
        // The same words, the other way round.
        assertBothStay([
            ("Approve the budget for Maya and reject the invoice from Raj", "Reject the budget for Maya and approve the invoice from Raj")
        ])
    }

    /// What tells opposites apart must not keep two versions of one sentence apart.
    func testVersionsOfANegatedOrDecisiveSentenceStillCollapse() {
        let pairs = [
            ("we can't ship it on friday", "We cannot ship it on Friday."),
            ("we can not ship it on friday", "We can’t ship it on Friday."),
            ("um we do not want the the old keyboard", "We don't want the old keyboard."),
            ("i will not send the budget report to maya", "I won't send the budget report to Maya."),
            ("so we should not approve the budget today", "We shouldn't approve the budget today."),
            ("they never approved a new budget this morning", "They never approved the new budget this morning."),
            ("we should reject the budget and approve the invoice", "We should reject the budget, and approve the invoice."),
            ("turn the lights off before you open the door", "Turn the lights off before you open that door."),
            ("we should approved the budget today", "We should approve the budget today."),
            ("dont forget to add the invoice for maya", "Don't forget to add the invoice for Maya!"),
            ("i'm not gonna send the budget report today", "I'm not going to send the budget report today."),
            // One device misheard the very word the "not" is about.
            ("we should not chip the new keyboard on friday", "We should not ship the new keyboard on Friday.")
        ]
        for (phone, mac) in pairs {
            XCTAssertEqual(shown([turn(phone, at: 0), turn(mac, at: 0.5, mac: true)]), [mac], phone)
        }
        // A reply is still counted in words as they were said, however "can't" is read.
        let replies = [turn("um, I can't go", at: 0), turn("Um, I can't go.", at: 0, mac: true)]
        XCTAssertEqual(YapOneRoomDeduplicator.linking(replies), replies)
    }

    func testOnlyTheWordsThatMatterMakeTwoNegatedSentencesOne() {
        assertBothStay([
            ("No, we should not do lunch", "No, we should not do dinner"),
            ("I can't and I won't do lunch", "I can't and I won't do dinner")
        ])
    }

    func testAnEarlierLinkBetweenOppositesIsTakenOff() {
        let mac = turn("We should not do it.", at: 0, mac: true)
        let phone = turn("We should do it.", at: 0, copyOf: mac.id)
        XCTAssertEqual(YapOneRoomDeduplicator.linking([phone, mac]).map(\.duplicateOfTurnID), [nil, nil])
    }

    /// The same decisions about other things: every word is there, only not where it was.
    private let swapped = [
        ("Approve the budget and reject the invoice", "Approve the invoice and reject the budget"),
        ("Ship on Friday, not on Monday", "Ship on Monday, not on Friday"),
        ("We should approve the marketing budget and reject the travel budget",
         "We should approve the travel budget and reject the marketing budget"),
        ("The budget was approved and the invoice was rejected", "The invoice was approved and the budget was rejected"),
        ("Maya will approve it but Raj will not", "Raj will approve it but Maya will not"),
        ("We should approve this one and reject that one", "We should approve that one and reject this one"),
        ("Invite Maya to the review but never Raj", "Invite Raj to the review but never Maya"),
        ("Turn the lights on and the heating off", "Turn the heating on and the lights off"),
        ("Undo the header change and do the footer change", "Undo the footer change and do the header change")
    ]

    func testDecisionsWithTheirObjectsSwappedAreNotCollapsed() {
        assertBothStay(swapped)
        // One device also missed a word, and the same things are mentioned elsewhere.
        assertBothStay([
            ("Approve budget and reject the invoice",
             "Yesterday the budget and the invoice came up with Raj. Approve the invoice and reject the budget"),
            ("Approve the budget and the invoice",
             "Approve the invoice and reject the budget. Then we talk about the invoice and the budget on Monday."),
            ("Arm the garage and the front door", "Arm the front door and disarm the garage")
        ])
        // In the middle of a longer turn.
        assertBothStay(swapped.map { one, other in
            ("Okay so this is what we said yesterday. \(one). Then Priya writes it all down.",
             "Okay so this is what we said yesterday. \(other). Then Priya writes it all down.")
        })
    }

    func testDecisionsAboutDifferentThingsAreNotCollapsed() {
        assertBothStay([
            ("We should approve the budget today", "We should approve the invoice today"),
            ("The budget was approved this morning", "The invoice was approved this morning"),
            ("We should approve the budget today", "We should discuss the budget today"),
            ("Do not ship the keyboard on Friday", "Do not ship the keyboard on Monday"),
            ("Do not ship the keyboard on Sunday", "Do not ship the keyboard on Monday"),
            ("We should pay them 1500 dollars today", "We should pay them 1600 dollars today")
        ])
    }

    func testAnEarlierLinkBetweenSwappedDecisionsIsTakenOff() {
        for (one, other) in swapped {
            let mac = turn(other, at: 0, mac: true)
            let phone = turn(one, at: 0, copyOf: mac.id)
            XCTAssertEqual(YapOneRoomDeduplicator.linking([phone, mac]).map(\.duplicateOfTurnID), [nil, nil], one)
        }
    }

    /// One device misheard, missed or wrote differently a word a decision is about.
    func testAMisheardObjectStillCollapses() {
        let pairs = [
            ("we should approve the budged and reject the invoice", "We should approve the budget and reject the invoice."),
            ("approve budget and reject the invoice today", "Approve the budget and reject the invoice today."),
            ("we should approve the new budget and not the invoice", "We should approve the budget and not the invoice."),
            ("ship it on fry day not on monday", "Ship it on Friday, not on Monday."),
            ("don't pay prea for the second invoice", "Don't pay Priya for the second invoice."),
            ("we should not order two keyboards today", "We should not order 2 keyboards today."),
            ("i am not going to approve the budget today", "I'm not going to approve the budget today."),
            ("it is not okay to delete the old invoice", "It's not ok to delete the old invoice.")
        ]
        for (phone, mac) in pairs {
            XCTAssertEqual(shown([turn(phone, at: 0), turn(mac, at: 0.5, mac: true)]).count, 1, phone)
        }
        // Part of a longer turn, misheard at either end of it.
        let whole = turn(
            "Raj asked about it again. We should approve the budget and reject the invoice. Then Maya will book the room.",
            at: 0, mac: true
        )
        for part in ["he should approve the budget and reject the invoice", "we should approve the budget and reject the in voice"] {
            let linked = YapOneRoomDeduplicator.linking([whole, turn(part, at: 2)])
            XCTAssertEqual(linked.last?.duplicateOfTurnID, whole.id, part)
        }
    }

    func testShortWordsAndTheirOppositesAreNotCollapsed() {
        assertBothStay([("The pilot is fit for duty today", "The pilot is unfit for duty today")])
        let opposites = [
            ("fit", "unfit"), ("arm", "disarm"), ("apt", "inapt"), ("own", "disown"), ("use", "unuse"), ("use", "disuse"),
            ("bar", "unbar"), ("tie", "untie"), ("cut", "uncut"), ("wed", "unwed"), ("set", "unset"), ("zip", "unzip"),
            ("cap", "uncap"), ("box", "unbox"), ("do", "undo"), ("did", "undid"), ("ban", "unban"), ("pin", "unpin"),
            ("legal", "illegal"), ("relevant", "irrelevant"), ("refundable", "non-refundable")
        ]
        assertBothStay(opposites.map {
            ("The team said \($0.0) the keyboard order for Maya today", "The team said \($0.1) the keyboard order for Maya today")
        })
    }

    /// "union" is not the opposite of "ion", nor "unit" of "it".
    func testWordsThatOnlyLookLikeOppositesStillCollapse() {
        for (one, other) in [("ion", "union"), ("it", "unit"), ("ear", "disappear"), ("to", "into"), ("put", "input"), ("der", "under"), ("til", "until"),
                             ("voice", "invoice"), ("side", "inside"), ("port", "import"), ("play", "display")] {
            let mac = "The team said \(one) the keyboard order for Maya today."
            XCTAssertEqual(shown([
                turn("the team said \(other) the keyboard order for maya today", at: 0), turn(mac, at: 0, mac: true)
            ]), [mac], other)
        }
    }

    func testTheSameSentenceMuchLaterIsNotACopy() {
        let text = "Please send me the quarterly report."
        // Six words take 2.4 seconds to say, and 3.5 more are tolerated.
        XCTAssertEqual(shown([turn(text, at: 0), turn(text, at: 5.5, mac: true)]).count, 1)
        XCTAssertEqual(shown([turn(text, at: 0), turn(text, at: 6.5, mac: true)]).count, 2)
    }

    // MARK: - Links

    func testALinkStandsWhateverTheClockSaysLater() {
        let turns = [
            turn("We should ship the new keyboard on Friday.", at: 0),
            turn("We should ship the new keyboard on Friday.", at: 2, mac: true)
        ]
        let once = YapOneRoomDeduplicator.linking(turns, macClockOffset: 2)
        XCTAssertEqual(YapOneRoomDeduplicator.linking(once, macClockOffset: 2), once)
        XCTAssertEqual(YapOneRoomDeduplicator.linking(once, macClockOffset: -300), once)
    }

    func testABrokenLinkHidesNothingAndIsTakenOff() {
        let orphan = turn("We should ship the new keyboard on Friday.", at: 0, copyOf: UUID())
        XCTAssertEqual([orphan].withoutOneRoomDuplicates, [orphan])
        XCTAssertNil(YapOneRoomDeduplicator.linking([orphan])[0].duplicateOfTurnID)

        var a = turn("One two three four five.", at: 0)
        let b = turn("Six seven eight nine ten.", at: 0, mac: true, copyOf: a.id)
        a.duplicateOfTurnID = b.id
        XCTAssertEqual([a, b].withoutOneRoomDuplicates.count, 2, "a circle")
        XCTAssertTrue(YapOneRoomDeduplicator.linking([a, b]).allSatisfy { $0.duplicateOfTurnID == nil })
    }

    func testTurnsLinkedInACircleAllStayShownOnceItIsRepaired() {
        let text = "We should ship the new keyboard on Friday."
        var phone = turn(text, at: 0)
        let mac = turn(text, at: 0, mac: true, copyOf: phone.id)
        phone.duplicateOfTurnID = mac.id
        for turns in [[phone, mac], [mac, phone]] {
            let repaired = YapOneRoomDeduplicator.linking(turns)
            XCTAssertEqual(repaired.map(\.duplicateOfTurnID), [nil, nil])
            XCTAssertEqual(repaired.withoutOneRoomDuplicates.map(\.id), turns.map(\.id))
            // Only the pass that repairs them leaves them be: they are ordinary turns after it.
            XCTAssertEqual(YapOneRoomDeduplicator.linking(repaired).withoutOneRoomDuplicates.map(\.id), [mac.id])
        }
    }

    func testOnlyTheTurnsInTheCircleAreHeldBack() {
        let text = "We should ship the new keyboard on Friday."
        // Three in a circle, and one linked to itself.
        var a = turn(text, at: 0)
        let b = turn(text, at: 0, mac: true, copyOf: a.id)
        let c = turn(text, at: 0, copyOf: b.id)
        a.duplicateOfTurnID = c.id
        var alone = turn("Send the draft to the design team tonight.", at: 60)
        alone.duplicateOfTurnID = alone.id
        let itsCopy = turn("Send the draft to the design team tonight.", at: 60, mac: true)
        // This one leads into a circle without being in it, so it is matched as usual.
        let outside = turn("The budget review moved to Tuesday afternoon.", at: 120, copyOf: a.id)
        let original = turn("The budget review moved to Tuesday afternoon.", at: 120, mac: true)

        let linked = YapOneRoomDeduplicator.linking([outside, a, b, c, alone, itsCopy, original])
        XCTAssertEqual(linked.map(\.duplicateOfTurnID), [original.id, nil, nil, nil, nil, nil, nil])
    }

    func testTurnsWithoutAUsableTimeAreLeftAlone() {
        let odd = [Double.nan, .infinity].map {
            YapTranscriptTurn(speaker: "A", text: "We should ship the keyboard on Friday.", timestamp: Date(timeIntervalSince1970: $0))
        }
        let linked = YapOneRoomDeduplicator.linking(odd + [turn("We should ship the keyboard on Friday.", at: 0, mac: true)])
        XCTAssertTrue(linked.allSatisfy { $0.duplicateOfTurnID == nil })
    }

    /// Whatever is put in, nothing is lost or changed, and what is hidden has a shown
    /// version from the other device.
    func testInvariantsHoldForRandomRooms() {
        var random = SplitMix(state: 42)
        let vocabulary = ["ship", "keyboard", "friday", "budget", "maya", "review", "the", "we", "should", "yeah", "okay", "plan", "not", "never", "approve", "reject"]
        for _ in 0..<150 {
            let turns = (0..<Int.random(in: 0...24, using: &random)).map { _ in
                turn(
                    (0..<Int.random(in: 0...9, using: &random)).map { _ in vocabulary.randomElement(using: &random)! }.joined(separator: " "),
                    at: Double.random(in: 0...25, using: &random), mac: Bool.random(using: &random)
                )
            }
            let skew = Double.random(in: -4...4, using: &random)
            let linked = YapOneRoomDeduplicator.linking(turns, macClockOffset: skew)
            XCTAssertEqual(linked.map { var bare = $0; bare.duplicateOfTurnID = nil; return bare }, turns)
            XCTAssertEqual(YapOneRoomDeduplicator.linking(linked, macClockOffset: skew), linked, "idempotent")

            let byID = Dictionary(uniqueKeysWithValues: linked.map { ($0.id, $0) })
            let visible = Set(linked.withoutOneRoomDuplicates.map(\.id))
            for copy in linked where copy.duplicateOfTurnID != nil {
                let original = copy.duplicateOfTurnID.flatMap { byID[$0] }
                XCTAssertNotNil(original)
                XCTAssertNotEqual(original?.origin, copy.origin)
                XCTAssertTrue(original.map { visible.contains($0.id) } ?? false)
                XCTAssertFalse(visible.contains(copy.id))
                XCTAssertGreaterThan(copy.text.split(separator: " ").count, YapOneRoomDeduplicator.shortReplyWordLimit)
            }
        }
    }

    // MARK: - Long timelines

    /// Counts what is compared as well as timing it: a count is the same on a busy machine.
    func testFourThousandTurnsAreMatchedWithoutComparingThemAll() {
        let topics = ["keyboard", "budget", "calendar", "printer", "garden", "invoice", "airport", "website"]
        var turns: [YapTranscriptTurn] = []
        for index in 0..<2_000 {
            let text = "Please review the \(topics[index % topics.count]) proposal number \(index) before lunch."
            turns.append(turn(text, at: Double(index) * 8))
            turns.append(turn(text, at: Double(index) * 8 + 2.5, mac: true))
        }
        // The order they come in must not matter.
        var random = SplitMix(state: 7)
        turns.shuffle(using: &random)

        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let linked = YapOneRoomDeduplicator.linking(turns, macClockOffset: 2)
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e9
        XCTAssertLessThan(seconds, 10, "processor time, of which it takes a small part")
        XCTAssertEqual(linked.count, 4_000)
        XCTAssertEqual(linked.withoutOneRoomDuplicates.count, 2_000)

        let index = YapOneRoomDeduplicator.SpanIndex((0..<2_000).map { (index: $0, span: Double($0) * 8...Double($0) * 8 + 3) })
        let compared = (0..<2_000).reduce(0) { count, position in
            let start = Double(position) * 8
            return count + index.candidates(near: start...start + 3, within: YapOneRoomDeduplicator.timeTolerance).count
        }
        XCTAssertEqual(compared, 2_000, "each with the one near it, not 4,000,000 pairs")
    }

    /// The linked turns, and the least processor time it took in three goes: a busy machine
    /// makes any one of them slow.
    private func timedLinking(_ turns: [YapTranscriptTurn]) -> (linked: [YapTranscriptTurn], seconds: Double) {
        var linked: [YapTranscriptTurn] = []
        let seconds = (0..<3).map { _ in
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            linked = YapOneRoomDeduplicator.linking(turns)
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e9
        }
        return (linked, seconds.min() ?? 0)
    }

    /// 250 turns from each device, all at one moment, so that time tells none of them apart.
    func testManyTurnsAtOneMomentAreMatchedQuickly() {
        let nouns = ["keyboard", "budget", "calendar", "printer", "garden", "invoice", "airport", "website", "kitchen", "contract"]
        let verbs = ["review", "rewrite", "cancel", "schedule", "measure"]
        let rooms: [(name: String, sentence: (Int) -> String)] = [
            ("little in common", { "Topic\($0) needs owner\($0) and budget\($0) before review\($0)." }),
            ("much alike", { "Please review the proposal number \($0) with everyone before lunch." }),
            ("some words in common", {
                "Could Maya \(verbs[$0 % 5]) the \(nouns[$0 / 5 % 10]) and then \(verbs[$0 / 50]) the \(nouns[$0 % 10]) for client\($0)?"
            }),
            ("long and partly the same", { index in
                "Item\(index) " + (0..<40).map { "\(nouns[($0 + index) % 10])\($0 % 7)" }.joined(separator: " ") + " done\(index)."
            }),
            ("for and against", {
                "We \(["should", "should not"][$0 % 2]) \(["approve", "reject"][$0 / 2 % 2]) the proposal number \($0 / 4) before lunch."
            })
        ]
        for room in rooms {
            let phone = (0..<250).map { turn(room.sentence($0).lowercased(), at: 0) }
            let mac = (0..<250).map { turn(room.sentence($0), at: 0, mac: true) }
            var random = SplitMix(state: 3)
            let turns = (phone + mac).shuffled(using: &random)

            let (linked, seconds) = timedLinking(turns)
            XCTAssertLessThan(seconds, 1, "\(room.name): processor time")

            let links = Dictionary(uniqueKeysWithValues: linked.map { ($0.id, $0.duplicateOfTurnID) })
            XCTAssertEqual(phone.map { links[$0.id] ?? nil }, mac.map(\.id), "\(room.name): each with its own sentence")
            XCTAssertEqual(Set(linked.withoutOneRoomDuplicates.map(\.id)), Set(mac.map(\.id)), room.name)
        }

        // Nothing at all tells these apart, and still no two share a copy.
        let same = (0..<500).map { turn("Please send me the quarterly report.", at: 0, mac: $0 % 2 == 0) }
        let (linked, seconds) = timedLinking(same)
        XCTAssertLessThan(seconds, 1)
        XCTAssertEqual(linked.withoutOneRoomDuplicates.count, 250)
        XCTAssertEqual(Set(linked.compactMap(\.duplicateOfTurnID)).count, 250)

        // Everybody contradicts everybody, so every pair has to be looked at and turned down.
        for (one, other) in [("approve", "reject"), ("not approve", "never approve")] {
            let opposed = (0..<500).map {
                turn("We should \($0 % 2 == 0 ? one : other) the proposal number \($0 / 2) before lunch.", at: 0, mac: $0 % 2 == 0)
            }
            let (untouched, seconds) = timedLinking(opposed)
            XCTAssertLessThan(seconds, 1, "\(one) / \(other): processor time")
            XCTAssertEqual(untouched, opposed)
        }

        // The same decisions, each about something else, and told apart by nothing but that.
        let decisions: [(String, (Int) -> String)] = [
            ("numbers", { "We should not approve the proposal number \($0) before lunch." }),
            ("swapped", {
                "Approve the \(["budget", "invoice"][$0 % 2]) and reject the \(["invoice", "budget"][$0 % 2]) with everybody before lunch."
            })
        ]
        for (name, sentence) in decisions {
            let opposed = (0..<500).map { turn(sentence($0), at: 0, mac: $0 % 2 == 0) }
            let (untouched, seconds) = timedLinking(opposed)
            XCTAssertLessThan(seconds, 10, "\(name): processor time, about 0.07 when optimised")
            XCTAssertEqual(untouched, opposed, name)
        }

        // And turns that only share their small words are left alone.
        let apart = (0..<250).flatMap { index in
            [turn("I think that we should have the alpha\(index) for you", at: 0),
             turn("I think that we should have the omega\(index) for you", at: 0, mac: true)]
        }
        XCTAssertEqual(YapOneRoomDeduplicator.linking(apart), apart)
    }

    /// The most memory this process has ever held.
    private func peakMemory() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return info.ledger_phys_footprint_peak
    }

    /// Two turns with nothing to trim at either end, and with as many negations.
    private func longTurns(ofWords count: Int) -> (phone: String, mac: String) {
        let words = (0..<(count - 2)).map { "word\($0 % 700)" }
        return ((["alpha", "not"] + words).joined(separator: " "), (["not"] + words.reversed() + ["omega"]).joined(separator: " "))
    }

    /// Lining up every word of one with every word of the other would take 800 MB.
    func testTwoVeryLongTurnsTakeNoTimeOrMemory() {
        let (one, other) = longTurns(ofWords: 10_000)
        for text in [other, one] {
            let mac = turn(text, at: 0, mac: true)
            let turns = [turn(one, at: 0), mac]
            let before = peakMemory()
            let (linked, seconds) = timedLinking(turns)
            XCTAssertLessThan(peakMemory() - before, 20_000_000, "bytes")
            XCTAssertLessThan(seconds, 0.01, "processor time")
            XCTAssertEqual(linked, turns, "shown twice")
            // Nor is a link made earlier trusted.
            XCTAssertEqual(YapOneRoomDeduplicator.linking([turn(one, at: 0, copyOf: mac.id), mac]).map(\.duplicateOfTurnID), [nil, nil])
        }
    }

    /// Short enough to be read, and too long to be lined up word for word.
    func testLongTurnsThatCannotBeToldApartAreShownTwice() {
        let (one, other) = longTurns(ofWords: 1_500)
        let turns = [turn(one, at: 0), turn(other, at: 0, mac: true)]
        let before = peakMemory()
        XCTAssertEqual(YapOneRoomDeduplicator.linking(turns), turns)
        XCTAssertLessThan(peakMemory() - before, 20_000_000, "bytes")

        // Long is no reason to miss a plain copy, or one with a misheard word in it.
        let mac = turn(one + ".", at: 0, mac: true)
        var misheard = one
        misheard.replaceSubrange(misheard.range(of: "word650")!, with: "work")
        for copy in [one, misheard] {
            XCTAssertEqual(YapOneRoomDeduplicator.linking([turn(copy, at: 0), mac]).first?.duplicateOfTurnID, mac.id)
        }
    }

    /// The search finds exactly what looking at every turn would, long turns included.
    func testTheTimeWindowMissesNothing() {
        var random = SplitMix(state: 11)
        let tolerance = YapOneRoomDeduplicator.timeTolerance
        func span() -> ClosedRange<TimeInterval> {
            let start = base + Double.random(in: 0...300, using: &random)
            let length = Int.random(in: 0..<10, using: &random) == 0 ? 90.0 : 4.0
            return start...(start + Double.random(in: 0...length, using: &random))
        }
        func isNear(_ a: ClosedRange<TimeInterval>, _ b: ClosedRange<TimeInterval>) -> Bool {
            max(a.lowerBound, b.lowerBound) - min(a.upperBound, b.upperBound) <= tolerance
        }
        for _ in 0..<100 {
            let entries = (0..<Int.random(in: 0...60, using: &random)).map { (index: $0, span: span()) }
            let index = YapOneRoomDeduplicator.SpanIndex(entries)
            for _ in 0..<20 {
                let heard = span()
                let found = index.candidates(near: heard, within: tolerance).filter { isNear($0.span, heard) }.map(\.index)
                XCTAssertEqual(found.sorted(), entries.filter { isNear($0.span, heard) }.map(\.index))
            }
        }
        // Said while a long turn was going on, with others in between.
        let long = "The budget review moved to Tuesday afternoon, and " + (0..<60).map { "item\($0)" }.joined(separator: " ")
            + ", and after that Priya will present the hiring plan."
        let whole = turn(long, at: 0, mac: true)
        let between = (1..<6).map { turn("Something else entirely, part \($0) of it.", at: Double($0) * 3, mac: true) }
        let late = turn("After that Priya will present the hiring plan.", at: 26)
        XCTAssertEqual(YapOneRoomDeduplicator.linking([whole] + between + [late]).last?.duplicateOfTurnID, whole.id)
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: - Stored turns

    func testATurnStoredByAnOlderBuildStillDecodes() throws {
        let id = UUID()
        let old = #"{"id":"\#(id.uuidString)","speaker":"Maya","text":"Hi there.","timestamp":100,"source":"meeting","soundTags":[]}"#
        let decoded = try JSONDecoder().decode(YapTranscriptTurn.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.text, "Hi there.")
        XCTAssertNil(decoded.duplicateOfTurnID)
        // And a turn that is no copy is written as it always was.
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("duplicateOfTurnID"))

        let odd = #"{"id":"\#(id.uuidString)","timestamp":100,"duplicateOfTurnID":"not an id"}"#
        XCTAssertNil(try JSONDecoder().decode(YapTranscriptTurn.self, from: Data(odd.utf8)).duplicateOfTurnID)
    }

    func testALinkIsStored() throws {
        let copy = turn("Hi there.", at: 0, copyOf: UUID())
        XCTAssertEqual(try JSONDecoder().decode(YapTranscriptTurn.self, from: JSONEncoder().encode(copy)), copy)
    }

    // MARK: - Through a sync

    private func response(_ turns: [YapSyncAmbientTurn]) -> YapSyncResponse {
        YapSyncResponse(ambientTurns: turns, serverTime: base, macName: "Mac Studio")
    }

    func testASyncCollapsesWhatBothDevicesHeard() throws {
        let sentence = turn("we should ship the new keyboard on friday", at: 0)
        let yeah = turn("Yeah.", at: 4)
        let macID = UUID()
        let remote = response([
            YapSyncAmbientTurn(id: macID.uuidString, speaker: "Maya", text: "We should ship the new keyboard on Friday.", timestamp: base + 42, source: "ambient"),
            YapSyncAmbientTurn(id: UUID().uuidString, speaker: "Alex", text: "Yeah.", timestamp: base + 46, source: "ambient")
        ])
        var skew = YapPeerClockSkewEstimator()
        skew.record(t0: base, tServer: base + 42.05, t1: base + 0.1)

        let local = YapSyncSnapshot(turns: [sentence, yeah])
        let once = YapSyncMerger.merge(local: local, remote: remote, macClockOffset: skew.offset)
        XCTAssertEqual(once.turns.count, 4, "nothing is lost")
        XCTAssertEqual(once.turns.first { $0.id == sentence.id }?.duplicateOfTurnID, macID)
        XCTAssertEqual(once.turns.withoutOneRoomDuplicates.filter { $0.text == "Yeah." }.count, 2)
        XCTAssertEqual(once.turns.withoutOneRoomDuplicates.count, 3)
        XCTAssertEqual(YapSyncMerger.merge(local: once, remote: remote, macClockOffset: 0), once, "again changes nothing")
    }

    func testTheTimelineAndCatchUpShowASentenceOnce() {
        let phone = turn("we should ship the new keyboard on friday", at: 0)
        let mac = turn("We should ship the new keyboard this Friday.", at: 0.5, mac: true, speaker: "Maya")
        let linked = YapOneRoomDeduplicator.linking([phone, mac])
        let episodes = YapAmbientTimeline.days(turns: linked).flatMap(\.items).compactMap { item -> YapAmbientEpisode? in
            if case .episode(let episode) = item { return episode }
            return nil
        }
        XCTAssertEqual(episodes.flatMap(\.turns).map(\.id), [mac.id])
        let recap = YapQuickRecapEngine().filterAndDeduplicate(
            turns: linked, window: .fiveMinutes, now: Date(timeIntervalSince1970: base + 10)
        )
        XCTAssertEqual(recap.map(\.id), [mac.id])
    }

    /// The sentence was said as the window began. The Mac wrote it down a moment earlier, so
    /// only this iPhone's version is in the window.
    func testASentenceWhoseClearerVersionIsOutsideTheWindowIsStillShown() {
        let now = Date(timeIntervalSince1970: base)
        let engine = YapQuickRecapEngine()
        for window in YapCatchUpWindow.allCases {
            let edge = -window.seconds
            let mac = turn("We should ship the new keyboard on Friday.", at: edge - 1, mac: true, speaker: "Maya")
            let phone = turn("we should ship the new keyboard on friday", at: edge + 1)
            let linked = YapOneRoomDeduplicator.linking([mac, phone])
            XCTAssertEqual(linked.map(\.duplicateOfTurnID), [nil, mac.id])

            XCTAssertEqual(engine.filterAndDeduplicate(turns: linked, window: window, now: now).map(\.id), [phone.id])
            let summary = engine.summarize(turns: linked, window: window, now: now)
            XCTAssertEqual(summary.turnCount, 1)
            XCTAssertTrue(summary.bullets.contains { $0.contains("ship the new keyboard") })
            // The deck: everything since listening began, with no end.
            let since = now.addingTimeInterval(edge)
            XCTAssertEqual(linked.withoutOneRoomDuplicates(from: since).map(\.id), [phone.id])

            // With both of them in it, once, and the clearer one.
            XCTAssertEqual(linked.withoutOneRoomDuplicates(from: since.addingTimeInterval(-2)).map(\.id), [mac.id])
        }

        // The other end: a Mac whose clock is ahead writes down what is still to come here.
        let ahead = turn("Send the draft to the design team tonight.", at: 30, mac: true)
        let heard = turn("send the draft to the design team tonight", at: -5)
        let linked = YapOneRoomDeduplicator.linking([ahead, heard], macClockOffset: 35)
        XCTAssertEqual(linked[1].duplicateOfTurnID, ahead.id)
        XCTAssertEqual(engine.filterAndDeduplicate(turns: linked, window: .fiveMinutes, now: now).map(\.id), [heard.id])
    }

    /// The deck and the Catch-Up sheet are compiled where no test target reaches, so that
    /// they ask for a stretch of time the way tested above is read from their source.
    func testTheDeckAndTheCatchUpSheetCutOutTheTimeFirst() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (file, call) in [
            ("YapAmbientDeckView", "model.turns.withoutOneRoomDuplicates(from: from)"),
            ("QuickCatchUpSheetView", "model.turns.withoutOneRoomDuplicates(from: from, through: summary.generatedAt)")
        ] {
            let code = try String(contentsOf: ios.appendingPathComponent("Yap/Views/\(file).swift"), encoding: .utf8)
            XCTAssertTrue(code.contains(call), file)
            XCTAssertFalse(code.contains("withoutOneRoomDuplicates.filter"), file)
        }
    }

    func testTheMacsVersionIsShownWithTheMoodAndSoundsMeasuredHere() {
        var phone = turn("we should ship the new keyboard on friday", at: 0)
        phone.moodTag = .upbeat
        phone.moodConfidence = 0.8
        phone.soundTags = [.decision]
        let mac = turn("We should ship the new keyboard on Friday.", at: 0, mac: true)
        let linked = YapOneRoomDeduplicator.linking([phone, mac])
        XCTAssertNil(linked[1].moodTag, "what is stored stays as it is")
        let shown = linked.withoutOneRoomDuplicates
        XCTAssertEqual(shown.map(\.id), [mac.id])
        XCTAssertEqual(shown.first?.moodTag, .upbeat)
        XCTAssertEqual(shown.first?.moodConfidence, 0.8)
        XCTAssertEqual(shown.first?.soundTags, [.decision])
        XCTAssertEqual(shown.first?.text, mac.text)
    }

    func testAMeetingRecordedHereKeepsItsWholeTranscript() {
        let session = UUID()
        let phone = turn("we should ship the new keyboard on friday", at: 0, source: .meeting, session: session)
        let mac = turn("We should ship the new keyboard on Friday.", at: 0, mac: true, speaker: "Maya")
        let linked = YapOneRoomDeduplicator.linking([phone, mac])
        XCTAssertEqual(linked[0].duplicateOfTurnID, mac.id)

        let meeting = YapMeetingSession(id: session, title: "Planning", startedAt: phone.timestamp, isActive: false)
        let entries = YapMeetingLibrary.entries(sessions: [meeting], vibes: [], turns: linked)
        XCTAssertEqual(entries.first?.turns.map(\.id), [phone.id])
        let markers = YapAmbientTimeline.days(turns: linked, sessions: [meeting]).flatMap(\.items).filter {
            if case .meeting = $0 { return true }
            return false
        }
        XCTAssertEqual(markers.count, 1)
    }

    // MARK: - Deleting

    func testDeletingASentenceDeletesTheOtherVersionToo() throws {
        let suite = "yap.one-room.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)

        let phone = turn("we should ship the new keyboard on friday", at: 0)
        let recorded = turn("send the draft to the design team tonight", at: 20, source: .meeting, session: UUID())
        let mac = turn("We should ship the new keyboard on Friday.", at: 0, mac: true)
        let macMeeting = turn("Send the draft to the design team tonight.", at: 20, mac: true)
        store.saveTurns(YapOneRoomDeduplicator.linking([phone, mac, recorded, macMeeting]))

        store.deleteTurn(id: mac.id)
        XCTAssertEqual(Set(store.loadTurns().map(\.id)), [recorded.id, macMeeting.id])
        XCTAssertEqual(Set(store.loadSyncState().deletedTurnIds ?? []), [phone.id, mac.id])

        // A meeting's own transcript does not lose a line with the Mac's version of it.
        XCTAssertEqual(store.loadTurns().first { $0.id == recorded.id }?.duplicateOfTurnID, macMeeting.id)
        store.deleteTurns(ids: [macMeeting.id])
        XCTAssertEqual(store.loadTurns(), [recorded], "kept as it was recorded, and linked to nothing")
        XCTAssertEqual(store.loadTurns().withoutOneRoomDuplicates.map(\.id), [recorded.id])
    }
}
