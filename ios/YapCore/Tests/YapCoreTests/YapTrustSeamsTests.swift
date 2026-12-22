import Darwin
import XCTest
@testable import YapCore

/// The places where Yap could change what somebody meant, or let something across a boundary
/// it should not cross. Each case here is one that a review found.
final class YapTrustSeamsTests: XCTestCase {
    // MARK: - SHARED: the Mac runs everything from here to END SHARED as well

    private typealias Guard = YapProtectedTokenRewriteGuard

    private func assertKept(
        _ original: String, _ candidate: String, _ reason: YapRewriteRejection? = nil,
        policy: YapRewritePolicy = .polish, line: UInt = #line
    ) {
        let verdict = Guard.validateRewrite(original: original, candidate: candidate, policy: policy)
        XCTAssertFalse(verdict.isAccepted, "accepted \(candidate)", line: line)
        XCTAssertEqual(verdict.text, original, line: line)
        if let reason { XCTAssertEqual(verdict.rejection, reason, line: line) }
    }

    private func assertAccepted(
        _ original: String, _ candidate: String, policy: YapRewritePolicy = .polish, line: UInt = #line
    ) {
        let verdict = Guard.validateRewrite(original: original, candidate: candidate, policy: policy)
        XCTAssertNil(verdict.rejection, "refused \(candidate)", line: line)
        XCTAssertEqual(verdict.text, candidate, line: line)
    }

    private func tokens(_ text: String, _ kind: YapProtectedToken.Kind) -> [String] {
        Guard.extractProtectedTokens(from: text).filter { $0.kind == kind }.map(\.text)
    }

    // MARK: Yes and no

    func testAFlippedNegationKeepsTheWords() {
        for (one, other) in [
            ("we did not approve", "we approved"),
            ("we did not approve the budget", "We approved the budget."),
            ("I haven't sent the Q4 deck", "I sent the Q4 deck"),
            ("I haven’t sent the Q4 deck", "I have sent the Q4 deck."),
            ("we never agreed to that price", "We agreed to that price."),
            ("there is no budget left", "There is budget left."),
            ("none of them passed review", "Them passed review."),
            ("ship it without the logo", "Ship it with the logo."),
            ("I dont want the blue one", "I want the blue one."),
            ("you cannot park here", "You can park here."),
            ("the report was approved", "The report was disapproved."),
            ("she is able to come", "She is unable to come.")
        ] {
            assertKept(one, other, .polarityChanged)
            assertKept(other, one, .polarityChanged)
        }
    }

    func testEveryContractionIsANegation() {
        for word in ["didn't", "won't", "haven't", "can't", "don't", "isn't", "wasn't", "shouldn't", "wouldn't", "couldn't"] {
            XCTAssertEqual(tokens("they \(word) go there", .negation), [word])
            XCTAssertEqual(tokens("they \(word.replacingOccurrences(of: "'", with: "’")) go there", .negation).count, 1)
            assertKept("the team \(word) release it", "The team released it.", .polarityChanged)
        }
        for word in ["not", "never", "no", "none", "without", "refused", "declined", "blocked", "rejected", "cancelled", "canceled"] {
            XCTAssertEqual(tokens("so \(word) then", .negation), [word])
        }
    }

    func testARefusalMayNotBecomeAnythingElse() {
        assertKept("the bank refused the loan", "The bank approved the loan.", .polarityChanged)
        assertKept("they declined the offer", "They accepted the offer.", .polarityChanged)
        assertKept("they accepted the offer", "They rejected the offer.", .polarityChanged)
        assertKept("dinner is cancelled", "Dinner is confirmed.", .polarityChanged)
        assertAccepted("dinner is cancelled", "Dinner is canceled.")
    }

    func testANegationMayNotMoveToAnotherWord() {
        assertKept(
            "we did not approve the budget but we approved the hiring",
            "We approved the budget but we did not approve the hiring.", .polarityChanged)
        assertKept("we skipped it because it was not late", "We did not skip it because it was late.", .polarityChanged)
    }

    func testTheSameNegationWrittenAnotherWayIsFine() {
        assertAccepted("we did not approve the budget", "We didn't approve the budget.")
        assertAccepted("i dont think so and i wont go", "I don't think so, and I won't go.")
        assertAccepted("we can not make it on friday", "We cannot make it on Friday.")
        assertAccepted("um I did not I did not approve the budget", "I did not approve the budget.")
    }

    func testTwoNegationsMayNotBecomeOne() {
        assertKept("it is not that we did not approve it", "It is not that we approve it.", .polarityChanged)
    }

    // MARK: Numbers, times and names with numbers

    func testNumbersAndTimesMayNotChange() {
        for (original, candidate) in [
            ("meet me at 3:30 by the door", "Meet me at the door."),
            ("meet me at 3:30 by the door", "Meet me at 3:00 by the door."),
            ("meet me at 3:30 pm by the door", "Meet me at 3:30 am by the door."),
            ("lunch at 12:00 pm works", "Lunch at 12:00 am works."),
            ("it costs $24 a month", "It costs 24 a month."),
            ("it costs $24 a month", "It costs €24 a month."),
            ("it costs $24 a month", "It costs $42 a month."),
            ("growth was 50% last quarter", "Growth was 50 last quarter."),
            ("it was -5 degrees outside", "It was 5 degrees outside."),
            ("move it from 3 to 5", "Move it from 5 to 3."),
            ("send 1,500 units today", "Send 1500000 units today."),
            ("send three units today", "Send four units today."),
            ("the report is ready", "The 3 reports are ready.")
        ] {
            assertKept(original, candidate, .numberChanged)
        }
    }

    func testTheSameNumberWrittenAnotherWayIsFine() {
        assertAccepted("meet me at three thirty pm", "Meet me at 3:30 PM.")
        assertAccepted("meet me at 3 pm by the door", "Meet me at 3:00 p.m. by the door.")
        assertAccepted("it costs twenty four dollars", "It costs $24.")
        assertAccepted("growth was fifty percent", "Growth was 50%.")
        assertAccepted("we sold one thousand five hundred units", "We sold 1,500 units.")
        assertAccepted("they raised five million dollars", "They raised $5 million.")
        assertAccepted("it opened in twenty twenty six", "It opened in 2026.")
        assertAccepted("the twenty first floor is closed", "The 21st floor is closed.")
        assertAccepted("we need milk eggs and bread", "We need:\n1. Milk\n2. Eggs\n3. Bread")
    }

    func testAPlaceWithANumberInItsNameKeepsIt() {
        for place in ["99 Ranch", "Studio 54", "7-Eleven", "24 Hour Fitness", "Pier 39", "Highway 101", "I-80"] {
            let found = Guard.extractProtectedTokens(from: "we met near \(place) yesterday")
            XCTAssertTrue(found.contains { $0.kind == .numberedPlace && place.hasPrefix($0.text) }, place)
            XCTAssertFalse(found.contains { $0.kind == .streetAddress }, place)
            let bare = place.filter { !$0.isNumber }.trimmingCharacters(in: CharacterSet(charactersIn: " -"))
            assertKept("we met near \(place) yesterday", "We met near \(bare) yesterday.")
            assertAccepted("we met near \(place) yesterday", "We met near \(place) yesterday.")
        }
        assertKept("dinner at 99 Ranch tonight", "Dinner at Ranch tonight.", .protectedTokenChanged(.numberedPlace))
        assertAccepted("lets stop at 99 ranch first", "Let's stop at 99 Ranch first.")
    }

    func testAStreetAddressIsNotAPlaceName() {
        for address in ["742 Valencia St", "123 Market Street", "742 valencia st", "1600 Amphitheatre Parkway", "12 N Main St"] {
            XCTAssertEqual(tokens("send it to \(address) today", .streetAddress), [address])
        }
        XCTAssertEqual(tokens("my address is 742 Valencia", .streetAddress), ["742 Valencia"])
        for other in ["99 Ranch is on the corner", "a 24 hour drive", "we live at 99 Ranch", "3 people on Main St", "Pier 39"] {
            XCTAssertEqual(tokens(other, .streetAddress), [], other)
        }
        assertKept("send it to 742 Valencia St today", "Send it to 742 Mission St today.", .protectedTokenChanged(.streetAddress))
        assertAccepted("send it to 742 valencia st today", "Send it to 742 Valencia Street today.")
    }

    func testVersionsMayNotChange() {
        for version in ["Build 12", "iOS 26.3", "v2.1"] {
            XCTAssertEqual(tokens("we shipped \(version) already", .version), [version])
        }
        assertKept("we shipped Build 12 already", "We shipped Build 13 already.")
        assertKept("it needs iOS 26.3 or later", "It needs iOS 26 or later.")
        assertKept("it needs v2.1 or later", "It needs v2.10 or later.")
    }

    func testTomorrowAtMidnightStaysTomorrow() {
        assertKept("the build ends tomorrow at midnight", "The build ends today at midnight.", .dayChanged)
        assertKept("lets meet friday", "Let's meet Thursday.", .dayChanged)
        assertAccepted("the build ends tomorrow at midnight", "The build ends tomorrow at midnight.")
    }

    // MARK: Technical words, links and titles

    func testTechnicalWordsAreKeptWhole() {
        XCTAssertEqual(
            tokens("Node.js and Next.js load YapSpeechService.swift", .technical),
            ["Node.js", "Next.js", "YapSpeechService.swift"])
        XCTAssertEqual(tokens("run it with --filter please", .commandFlag), ["--filter"])
        XCTAssertEqual(tokens("open ~/projects/yap/README today", .filePath), ["~/projects/yap/README"])
        XCTAssertEqual(tokens("see https://example.com/a?b=1.", .link), ["https://example.com/a?b=1"])
        assertKept("we use Node.js for the server", "We use Node for the server.", .protectedTokenChanged(.technical))
        assertKept("we use Node.js for the server", "We use Node. js for the server.", .protectedTokenChanged(.technical))
        assertKept("run swift test --filter now", "Run swift test filter now.", .protectedTokenChanged(.commandFlag))
        assertKept("run swift test --filter now", "Run swift test —filter now.", .protectedTokenChanged(.commandFlag))
        assertKept("open /usr/local/bin please", "Open /usr/local/bin/env please.", .protectedTokenChanged(.filePath))
        assertAccepted("we use node.js for the server", "We use Node.js for the server.")
    }

    func testLinksAreKeptAndNoneAreMadeUp() {
        assertKept("read https://example.com/plan first", "Read https://example.com/plans first.", .protectedTokenChanged(.link))
        assertKept("read https://example.com/plan first", "Read the plan first.", .protectedTokenChanged(.link))
        assertKept("read the plan first", "Read the plan first: https://evil.example/plan", .linkIntroduced)
        assertAccepted("read example dot com first", "Read example.com first.")
        // About to be read aloud: a link is better left out.
        assertAccepted("read the plan https://example.com/plan first", "Read the plan first.", policy: .audioWhisper)
    }

    func testATitleKeepsItsPeriod() {
        for title in ["Dr.", "Mr.", "Mrs.", "Ms.", "Prof.", "Sr.", "Jr.", "St."] {
            XCTAssertEqual(tokens("hello \(title) Lee", .honorific), [title])
        }
        assertKept("Dear Dr.", "Dear Dr,\n", .protectedTokenChanged(.honorific))
        assertKept("Dear Dr.", "Dear Dr,", .protectedTokenChanged(.honorific))
        assertKept("Dear Dr. Lee thanks for coming", "Dear Dr,\nLee thanks for coming", .protectedTokenChanged(.honorific))
        assertKept("Dear Dr Lee thanks for coming", "Dear Dr,\nLee, thanks for coming.", .protectedTokenChanged(.honorific))
        assertKept("Dear Dr. Lee thanks for coming", "Dear Lee, thanks for coming.", .protectedTokenChanged(.honorific))
        assertAccepted("dear dr lee thanks for coming", "Dear Dr. Lee,\nThanks for coming.")
        assertAccepted("Dear Dr. Lee thanks for coming", "Dear Doctor Lee, thanks for coming.")
    }

    // MARK: Words nobody said

    func testGibberishAndEmptinessKeepTheWords() {
        assertKept("Send the report.", "asdf qwer zxcv", .unrelatedWords)
        assertKept("Send the report.", "asdf qwer zxcv", .unrelatedWords, policy: YapRewritePolicy(minimumSharedWords: 0, keepsTechnicalTokens: false))
        assertKept("Send the report.", "Send the report. asdf qwer zxcv plugh", .unrelatedWords)
        assertKept("Send the report.", "", .emptied)
        assertKept("Send the report.", " \n\t", .emptied)
        assertKept("👍", "", .emptied)
        assertKept("👍", "👎", .emptied)
        assertKept("👍", "Sounds good to me.", .unrelatedWords)
        assertAccepted("👍 ", "👍")
        assertAccepted("please recieve teh report", "Please receive the report.")
    }

    func testAThresholdThatIsNotANumberIsTheStrictest() {
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(YapRewritePolicy(minimumSharedWords: value, keepsTechnicalTokens: true).minimumSharedWords, 1)
        }
    }

    func testHugeAndHostileTextIsHandledQuickly() {
        let long = String(repeating: "word ", count: 20_000)
        assertKept(long, long + "x", .tooLong)
        let start = ProcessInfo.processInfo.systemUptime
        for text in [
            String(repeating: "-", count: 2_500), String(repeating: "a.", count: 2_500), String(repeating: "1:", count: 2_500),
            String(repeating: "a/", count: 2_500), String(repeating: "1 ", count: 2_500), String(repeating: "Dr", count: 2_500)
        ] {
            _ = Guard.validateRewrite(original: text, candidate: text + " x")
        }
        // Milliseconds on a quiet Mac. Anything that backtracks takes far longer than this.
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 20)
    }

    func testTokensAreInOrderAndPointAtTheirText() {
        let text = "👩‍💻 Dr. Lee didn't pay $24 at 99 Ranch at 3:30 pm, see Node.js Build 12"
        let found = Guard.extractProtectedTokens(from: text)
        XCTAssertEqual(found.map(\.kind), [.honorific, .negation, .amount, .numberedPlace, .clockTime, .technical, .version])
        for token in found { XCTAssertEqual((text as NSString).substring(with: token.range), token.text) }
    }

    func testOrdinaryPolishGoesThrough() {
        for (original, candidate) in [
            ("no we approved it yesterday", "No, we approved it yesterday."),
            ("so um the deck is uh ready for review", "The deck is ready for review."),
            ("i think we should go but im not sure", "I think we should go, but I'm not sure."),
            ("whats the plan for monday", "What's the plan for Monday?"),
            ("it is on", "It is on."),
            ("ok", "OK."),
            ("call me at 415 555 1234", "Call me at 415-555-1234."),
            ("the first one is better", "The first one is better."),
            ("and/or both", "And/or both."),
            ("meet at I-80 exit 12", "Meet at I-80, Exit 12."),
            ("e.g. the blue one", "E.g., the blue one."),
            ("wir haben das nicht genehmigt", "Wir haben das nicht genehmigt."),
            ("", "")
        ] {
            assertAccepted(original, candidate)
        }
    }

    func testMoreWaysToChangeTheMeaningAreRefused() {
        assertKept("wir haben das nicht genehmigt", "Wir haben das genehmigt.", .polarityChanged)
        assertKept("nous ne sommes pas prêts", "Nous sommes prêts.", .polarityChanged)
        assertKept("on ira à 3:30", "On ira à 4:30.", .numberChanged)
        assertKept("copy a.json then main.swift to disk", "Copy main.swift to disk.")
        assertKept("copy notes.txt over main.swift", "Copy main.swift over notes.txt.", .protectedTokenChanged(.technical))
        assertKept("it is $3 million", "It is $3 billion.", .numberChanged)
        assertKept("it is $3 million", "It is $3.", .numberChanged)
        assertKept("5 people came", "1. People came.", .numberChanged)
        assertKept("我们没有批准预算", "我们批准预算", .polarityChanged)
        assertKept("hamne budget approve nahi kiya", "Hamne budget approve kiya.", .polarityChanged)
        assertKept(
            "I approved it on the condition that legal signs off and finance agrees to the terms",
            "I approved it.", .unrelatedWords)
    }

    // MARK: Settled text

    func testSettledTextNeverMoves() {
        var settled = YapSettledTextGuard()
        XCTAssertEqual(settled.decide(proposed: "Hello there"), .applyInPlace("Hello there"))
        XCTAssertTrue(settled.settle("We did not approve"))
        XCTAssertEqual(settled.decide(proposed: "We did not approve it."), .applyInPlace("We did not approve it."))
        for late in ["We didn't approve it.", "we did not approve", "We did not", "", "We did not approved it", "We did not approve\u{301}"] {
            XCTAssertEqual(settled.decide(proposed: late), .offerOnly(proposed: late), late)
        }
        XCTAssertFalse(settled.settle("Something else"))
        XCTAssertEqual(settled.settledText, "We did not approve")
        settled.replaceSettledText(with: "caf\u{E9}")
        XCTAssertEqual(settled.decide(proposed: "cafe\u{301} now"), .offerOnly(proposed: "cafe\u{301} now"))
    }

    // MARK: - The shutter

    func testALockWhileAResponseIsOnItsWayDropsIt() {
        let shutter = YapPrivacyShutter(isPrivacyLocked: false)
        let ticket = shutter.beginRequest()
        XCTAssertEqual(shutter.acceptResponse(ticket: ticket, value: "words"), "words")
        shutter.setPrivacyLocked(true)
        XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: "words"))
        XCTAssertEqual(shutter.acceptResponse(ticket: ticket, value: "words", redact: { _ in "hidden" }), "hidden")
        // On and off again is not the same as never having been on.
        shutter.setPrivacyLocked(false)
        XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: "words"))
        XCTAssertFalse(shutter.showResponse(ticket: ticket, value: "words") { _ in XCTFail("shown") })
        XCTAssertEqual(shutter.acceptResponse(ticket: shutter.beginRequest(), value: "words"), "words")
    }

    func testARequestMadeUnderTheLockStaysPrivate() {
        let shutter = YapPrivacyShutter()
        XCTAssertTrue(shutter.isPrivacyLocked, "starts closed")
        let ticket = shutter.beginRequest()
        shutter.setPrivacyLocked(false)
        XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: 1))
    }

    func testTheEpochAdvancesOnEveryLockAndReset() {
        let shutter = YapPrivacyShutter(isPrivacyLocked: false)
        var seen: Set<UUID> = [shutter.shutterEpoch]
        shutter.setPrivacyLocked(false)
        XCTAssertTrue(seen.contains(shutter.shutterEpoch), "unlocking is no new epoch")
        shutter.setPrivacyLocked(true)
        XCTAssertTrue(seen.insert(shutter.shutterEpoch).inserted)
        shutter.setPrivacyLocked(true)
        XCTAssertTrue(seen.insert(shutter.shutterEpoch).inserted)
        shutter.setPrivacyLocked(false)
        let ticket = shutter.beginRequest()
        shutter.reset()
        XCTAssertTrue(seen.insert(shutter.shutterEpoch).inserted)
        XCTAssertFalse(shutter.isPrivacyLocked)
        XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: 1))
    }

    func testNothingIsShownOnceTheLockIsOnFromAnotherThread() {
        for _ in 0..<200 {
            let shutter = YapPrivacyShutter(isPrivacyLocked: false)
            let ticket = shutter.beginRequest()
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) { shutter.setPrivacyLocked(true) }
            DispatchQueue.global().async(group: group) {
                shutter.showResponse(ticket: ticket, value: 1) { _ in XCTAssertFalse(shutter.isPrivacyLocked) }
            }
            group.wait()
            XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: 1))
        }
    }

    func testTheKeysGoBlankUnderTheLock() {
        let shutter = YapPrivacyShutter(isPrivacyLocked: false)
        XCTAssertFalse(shutter.shouldBlankKeyboardKeys)
        shutter.setPrivacyLocked(true)
        XCTAssertTrue(shutter.shouldBlankKeyboardKeys)
    }

    func testTheWordBeingTypedIsPrivateBackToTheLastSpace() {
        for (text, word) in [
            ("my name is May", "May"), ("May", "May"), ("one\ntwo", "two"), ("a\u{A0}b", "b"), ("tab\tx", "x"),
            ("maya@example.com", "maya@example.com"), ("the 👩‍💻é", "👩‍💻é"), ("line\r\nnext", "next")
        ] {
            XCTAssertEqual(YapBoundaryShutter.retroactivePrivateWordRange(in: text).map { String(text[$0]) }, word)
        }
        for text in ["", "done ", "done\n"] {
            XCTAssertNil(YapBoundaryShutter.retroactivePrivateWordRange(in: text))
        }
    }

    func testAWordTypedPartlyUnderTheLockIsNeverLearned() {
        var word = YapPrivateWordGuard()
        word.note(textBeforeCursor: "hi May", isPrivacyLocked: false)
        XCTAssertTrue(word.finishWord(isPrivacyLocked: false))
        // Locked halfway through, and unlocked again before the space.
        word.note(textBeforeCursor: "hi Ma", isPrivacyLocked: false)
        word.note(textBeforeCursor: "hi Ma", isPrivacyLocked: true)
        word.note(textBeforeCursor: "hi Maya", isPrivacyLocked: false)
        XCTAssertFalse(word.finishWord(isPrivacyLocked: false))
        // The next one is judged by itself.
        word.note(textBeforeCursor: "hi Maya so", isPrivacyLocked: false)
        XCTAssertTrue(word.finishWord(isPrivacyLocked: false))
        word.note(textBeforeCursor: "hi Maya ", isPrivacyLocked: true)
        XCTAssertFalse(word.isCurrentWordPrivate)
        XCTAssertFalse(word.finishWord(isPrivacyLocked: true))
    }

    func testPrivateAudioNeverStartsByItselfInTheOpen() {
        for route in YapPrivateAudioRoute.allCases {
            for locked in [false, true] {
                for car in [false, true] {
                    func decide(handoff: Bool) -> YapPrivateAudioDecision {
                        YapBoundaryShutter.audioRouteDecision(route: route, isPrivacyLocked: locked, isHandoff: handoff, allowCarSpeaker: car)
                    }
                    XCTAssertEqual(decide(handoff: true), .paused)
                    if locked { XCTAssertFalse(decide(handoff: false).playsNow) }
                    switch route {
                    case .earpiece, .airPods, .headphones:
                        XCTAssertEqual(decide(handoff: false), locked ? .paused : .allowPrivatePlayback)
                    case .openSpeaker, .unknown:
                        XCTAssertEqual(decide(handoff: false), .pausedAtEarOrHold)
                    case .carPlaySpeaker:
                        XCTAssertEqual(decide(handoff: false), car && !locked ? .allowCarSpeakerPlayback : .pausedAtEarOrHold)
                    }
                }
            }
        }
    }

    // MARK: - Observed state

    private typealias State = YapObservedState<String>

    func testOneLostPollSaysHowOldTheTruthIs() {
        var state = State.unobserved
        XCTAssertTrue(state.adoptPoll("recording", at: 100))
        XCTAssertEqual(state.statusText { $0 }, "recording")
        state.pollTimedOut(at: 140)
        XCTAssertEqual(state, .stale(lastObserved: "recording", observedAt: 100, ageSeconds: 40))
        XCTAssertEqual(state.statusText { $0 }, "recording, as of 40 s ago")
        XCTAssertNil(state.currentValue)
        XCTAssertEqual(state.lastObservedValue, "recording")
        state.pollTimedOut(at: 160)
        XCTAssertEqual(state, .stale(lastObserved: "recording", observedAt: 100, ageSeconds: 60))
        state.adoptPoll("standby", at: 161)
        XCTAssertEqual(state, .fresh("standby", observedAt: 161))
    }

    func testAnActionResponseCountsAsAPoll() {
        var acted = State.unobserved, polled = State.unobserved
        acted.adoptActionResponse("recording", at: 5)
        polled.adoptPoll("recording", at: 5)
        XCTAssertEqual(acted, polled)
        acted.pollTimedOut(at: 8)
        XCTAssertEqual(acted.lastObservedValue, "recording")
    }

    func testNeverHavingHeardStaysThatWay() {
        var state = State.unobserved
        state.pollTimedOut(at: 50)
        state.refresh(at: 60, freshFor: 1)
        XCTAssertEqual(state, .unobserved)
        XCTAssertNil(state.statusText { $0 })
    }

    func testTimesThatAreNotTimesAreRefused() {
        for time in [Double.nan, .infinity, -.infinity, -1] {
            var state = State.unobserved
            XCTAssertFalse(state.adoptPoll("x", at: time))
            XCTAssertFalse(state.adoptActionResponse("x", at: time))
            XCTAssertEqual(state, .unobserved)
            state.adoptPoll("x", at: 10)
            state.pollTimedOut(at: 30)
            state.pollTimedOut(at: time)
            XCTAssertEqual(state, .stale(lastObserved: "x", observedAt: 10, ageSeconds: 20))
        }
        for window in [Double.nan, .infinity, -1] {
            var state = State.fresh("x", observedAt: 10)
            state.refresh(at: 11, freshFor: window)
            XCTAssertNil(state.currentValue)
        }
    }

    func testAClockSetBackNeverGivesANegativeAge() {
        var state = State.fresh("x", observedAt: 100)
        state.refresh(at: 40, freshFor: 30)
        XCTAssertEqual(state, .stale(lastObserved: "x", observedAt: 100, ageSeconds: 0))
        state.pollTimedOut(at: 130)
        state.pollTimedOut(at: 90)
        XCTAssertEqual(state, .stale(lastObserved: "x", observedAt: 100, ageSeconds: 30))
        XCTAssertTrue(state.adoptPoll("y", at: 41))
        XCTAssertEqual(state.currentValue, "y")
    }

    func testFreshLastsForItsWindow() {
        var state = State.fresh("x", observedAt: 100)
        state.refresh(at: 105, freshFor: 5)
        XCTAssertEqual(state.currentValue, "x")
        state.refresh(at: 105.5, freshFor: 5)
        XCTAssertEqual(state, .stale(lastObserved: "x", observedAt: 100, ageSeconds: 5.5))
        state.refresh(at: 101, freshFor: 5)
        XCTAssertNil(state.currentValue, "stale does not turn fresh by itself")
    }

    func testAgesReadWell() {
        for (age, text) in [
            (0.4, "a moment ago"), (40, "40 s ago"), (59.9, "59 s ago"), (60, "1 min ago"), (7_300, "2 h ago"),
            (200_000, "2 d ago"), (Double(Int.max), "over a year ago"), (.greatestFiniteMagnitude, "over a year ago"),
            (.nan, "some time ago"), (.infinity, "some time ago"), (-1, "some time ago")
        ] as [(Double, String)] {
            XCTAssertEqual(YapObservedAge.text(age), text)
        }
    }

    // MARK: Nothing is printed

    func testNothingSaidEndsUpInALog() {
        let secret = "hunter2"
        var settled = YapSettledTextGuard()
        settled.settle(secret)
        let values: [Any] = [
            YapProtectedToken(kind: .number, text: secret, range: NSRange(location: 0, length: 7)),
            YapRewriteVerdict.accept(secret), YapRewriteVerdict.keepOriginal(secret, reason: .emptied),
            settled, settled.decide(proposed: secret), YapSettledTextDecision.offerOnly(proposed: secret),
            State.fresh(secret, observedAt: 1), State.stale(lastObserved: secret, observedAt: 1, ageSeconds: 2)
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] { XCTAssertFalse(text.contains(secret), text) }
        }
    }

    // END SHARED

    // MARK: - The scrubber

    private func kinds(_ text: String) -> [YapPrivacyScrubber.Kind] { YapPrivacyScrubber.findings(in: text).map(\.kind) }

    func testACodeSplitOverLinesIsFound() {
        for text in [
            "Your verification code is 123\n456", "Your verification code is 123456", "code: 12 34 56",
            "Your verification code is 123\u{A0}\u{2009}\n\t  456", "OTP 4821", "482 913 is your Yap code",
            "Your login code is\n\n482913", "your code is 1\u{200B}2\u{200B}3456", "Your security code is A7X9Q2"
        ] {
            XCTAssertEqual(kinds(text), [.oneTimeCode], text)
            XCTAssertTrue(YapPrivacyScrubber.containsSecret(text))
        }
        XCTAssertEqual(YapPrivacyScrubber.scrub("Your verification code is 123\n456 ok"), "Your verification code is [code] ok")
        for text in ["zip code 94110", "area code 4155", "error code 5003", "pin the note at 3:30", "we met 123 people"] {
            XCTAssertEqual(kinds(text), [], text)
        }
    }

    func testAnIndentedCardIsFound() {
        for text in [
            "4111 1111\n    1111 1111", "4111111111111111", "card 4111-1111-1111-1111 ok", "4111 1111\u{3000}1111\t\t1111",
            "4111 1111\n" + String(repeating: " ", count: 500) + "1111 1111", "order 5 4111 1111 1111 1111", "3782 822463 10005"
        ] {
            XCTAssertEqual(kinds(text), [.paymentCard], text)
        }
        XCTAssertEqual(YapPrivacyScrubber.scrub("pay 4111 1111\n    1111 1111 now"), "pay [card] now")
        XCTAssertEqual(kinds("4111 1111 1111 1112"), [])
    }

    func testAPasswordOnAnyLineIsFound() {
        for text in [
            "Notes\nxK9#mQ2$vL7!pR", "xK9#mQ2$vL7!pR", "a\r\nb\r\n  \"xK9#mQ2$vL7!pR\"\nc", "$9kL#mQ2vR!x", "password: tr0ub4dor",
            "password is hunter2", "aB3dE6gH9kL2mN5p"
        ] {
            XCTAssertEqual(kinds(text), [.password], text)
        }
        XCTAssertEqual(YapPrivacyScrubber.scrub("Notes\nxK9#mQ2$vL7!pR\nBye"), "Notes\n[password]\nBye")
        for text in ["YapSpeechService.swift", "iPhone15ProMax", "the password is wrong", "$24.99/Month", "2026-12-21T18:36:00Z", "Wi-Fi/Bluetooth"] {
            XCTAssertEqual(kinds(text), [], text)
        }
    }

    func testKeysAreFound() {
        for text in [
            "Authorization: Bearer abc123def456", "eyJhbGciOiJI.eyJzdWIiOiIx.SflKxwRJSM", "sk-abcdefghijklmnop1234",
            "ghp_abcdefghijklmnopqrstuvwxyz0123456789", "AKIAIOSFODNN7EXAMPLE", "api_key=abcd1234efgh"
        ] {
            XCTAssertEqual(kinds("first line\n" + text), [.credential], text)
        }
        let pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQ\nIBADAN\n-----END PRIVATE KEY-----"
        XCTAssertEqual(YapPrivacyScrubber.scrub("a\n\(pem)\nb"), "a\n[key]\nb")
        XCTAssertEqual(YapPrivacyScrubber.scrub("a\n-----BEGIN RSA PRIVATE KEY-----\nMIIEvQ\nIB"), "a\n[key]", "cut off")
    }

    func testLongRunsOfOneCharacterTakeNoTime() {
        let start = ProcessInfo.processInfo.systemUptime
        for unit in ["-", "-----BEGIN ", "1 ", "1", " ", "a.", "a@", "code ", "N 1 ", "\n", "eyJ", "key ", "1 a "] {
            _ = YapPrivacyScrubber.findings(in: String(repeating: unit, count: 2_500))
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 20)
        XCTAssertEqual(kinds(String(repeating: "-", count: 2_500)), [])
        XCTAssertEqual(kinds(String(repeating: "a ", count: 300_000)), [.uncheckedText])
    }

    func testCoordinatesAreFoundHoweverTheyAreWritten() {
        for text in [
            "37.7749, -122.4194", "37.7749 -122.4194", "37.7749° N, 122.4194° W", "37 45 35 N, 122 24 53 W",
            "37°45'35\"N 122°24'53\"W", "37° 45′ 35″ N, 122° 24′ 53″ W", "37 45 35 north 122 24 53 west", "37 45 35 N,\n    122 24 53 W",
            "N 37 45 35, W 122 24 53"
        ] {
            XCTAssertEqual(kinds("at " + text), [.coordinates], text)
        }
        for text in ["go 5 north 3 west", "ratio 1.5, 2.5", "137.7749, 200.4194"] { XCTAssertEqual(kinds(text), [], text) }
    }

    func testAddressesAreToldFromPlaces() {
        for text in ["742 Valencia St", "123 Market Street"] { XCTAssertEqual(kinds("at \(text) now"), [.streetAddress]) }
        for text in ["99 Ranch", "Pier 39", "Studio 54", "7-Eleven", "Highway 101"] { XCTAssertEqual(kinds("at \(text) now"), []) }
        XCTAssertEqual(YapPrivacyScrubber.scrub("from 99 Ranch to 742 Valencia St"), "from 99 Ranch to [address]")
    }

    func testLinksAreToldFromTechnicalWords() {
        for text in ["例え.jp/plan", "example.com:8/private", "https://example.com", "例え.テスト", "xn--r8jz45g.jp", "localhost:3000/x", "example.sh/private"] {
            XCTAssertEqual(YapPrivacyScrubber.scrub("see \(text) now"), "see [link] now", text)
        }
        let kept = "Node.js at 3:30 with Next.js, ASP.NET and install.sh v2.1"
        XCTAssertEqual(YapPrivacyScrubber.scrub(kept), kept)
    }

    func testOnlyPlainPromptsWithNobodyInThemPass() {
        XCTAssertTrue(YapPrivacyScrubber.isSafeNonHumanImagePrompt("a red cassette on black glass, 35mm"))
        for prompt in ["a 👩‍💻", "a \u{1F600}", "a ☺", "a mаn", "a woman", "Two People", "", "   ", "a\u{200D}b", "naïve", String(repeating: "a", count: 2_001)] {
            XCTAssertFalse(YapPrivacyScrubber.isSafeNonHumanImagePrompt(prompt), prompt)
        }
    }

    // MARK: - The store

    private struct Item: Codable, Equatable { var words: [String] }
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-seams-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func store(_ directory: URL? = nil, maximumBytes: Int = 10_000) throws -> YapAtomicProtectedStore<Item> {
        try YapAtomicProtectedStore(directory: directory ?? folder, fileName: "items.json", maximumBytes: maximumBytes)
    }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    private func assertThrows(_ expected: YapProtectedStoreError, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? YapProtectedStoreError, expected, line: line) }
    }

    func testAValueIsKeptAndReset() throws {
        let store = try store(folder.appendingPathComponent("new/deep"))
        XCTAssertNil(try store.load().value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("new")), "reading makes nothing")
        try store.update { XCTAssertNil($0); return Item(words: ["a"]) }
        let read = try store.load()
        XCTAssertEqual(read.value, Item(words: ["a"]))
        let stamp = try store.reset()
        XCTAssertNotEqual(stamp, read.stamp)
        XCTAssertNil(try store.load().value)
        XCTAssertEqual(try store.load().stamp, stamp)
        assertThrows(.superseded) { try store.save(Item(words: ["late"]), readWith: read.stamp) }
        XCTAssertNil(try store.load().value)
        try store.save(Item(words: ["b"]), readWith: stamp)
        XCTAssertEqual(try store.load().value, Item(words: ["b"]))
        XCTAssertFalse("\(try store.load())".contains("b\""))
    }

    func testDataFromBeforeAnInterruptedResetDoesNotCount() throws {
        let store = try store()
        try store.update { _ in Item(words: ["a"]) }
        let old = try Data(contentsOf: folder.appendingPathComponent("items.json"))
        try store.reset()
        try old.write(to: folder.appendingPathComponent("items.json"))
        XCTAssertNil(try store.load().value)
    }

    func testLinksAreRefusedWhereverTheyAre() throws {
        let elsewhere = folder.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let bait = elsewhere.appendingPathComponent("bait")
        try Data("bait".utf8).write(to: bait)

        for target in [elsewhere.path, path("nowhere")] {
            let link = path("linked")
            XCTAssertEqual(symlink(target, link), 0)
            for url in [URL(fileURLWithPath: link), URL(fileURLWithPath: link + "/"), URL(fileURLWithPath: link + "/.")] {
                let store = try store(url)
                assertThrows(.symbolicLink) { _ = try store.load() }
                assertThrows(.symbolicLink) { try store.update { _ in Item(words: []) } }
                assertThrows(.symbolicLink) { try store.reset() }
            }
            unlink(link)
        }
        for name in ["items.json", ".items.json.stamp", ".items.json.lock"] {
            for target in [bait.path, path("nowhere")] {
                unlink(path(name))
                XCTAssertEqual(symlink(target, path(name)), 0)
                let store = try store()
                assertThrows(.symbolicLink) { _ = try store.load() }
                assertThrows(.symbolicLink) { try store.update { _ in Item(words: []) } }
                assertThrows(.symbolicLink) { try store.reset() }
                var info = stat()
                XCTAssertEqual(lstat(path(name), &info), 0, "the link is left where it is")
                unlink(path(name))
            }
        }
        XCTAssertEqual(try Data(contentsOf: bait), Data("bait".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("nowhere")))
    }

    func testAPipeOrAFolderInPlaceOfTheFileIsRefused() throws {
        XCTAssertEqual(mkfifo(path("items.json"), 0o600), 0)
        assertThrows(.unexpectedFileType) { _ = try self.store().load() }
        unlink(path("items.json"))
        XCTAssertEqual(mkdir(path("items.json"), 0o700), 0)
        assertThrows(.unexpectedFileType) { _ = try self.store().load() }
        assertThrows(.unexpectedFileType) { _ = try self.store(self.folder.appendingPathComponent(".items.json.lock")).load() }
    }

    func testCorruptIsNotEmpty() throws {
        let store = try store()
        try store.update { _ in Item(words: ["a"]) }
        for junk in ["", "{", "{\"words\":[]}", "null"] {
            try Data(junk.utf8).write(to: folder.appendingPathComponent("items.json"))
            assertThrows(.corrupt) { _ = try store.load() }
            assertThrows(.corrupt) { try store.update { _ in XCTFail("asked"); return Item(words: []) } }
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("items.json")), Data(junk.utf8))
        }
        try store.reset()
        XCTAssertNil(try store.load().value)
        try Data("not a stamp".utf8).write(to: folder.appendingPathComponent(".items.json.stamp"))
        assertThrows(.corrupt) { _ = try store.load() }
        try store.reset()
        try store.update { _ in Item(words: ["b"]) }
        unlink(path(".items.json.stamp"))
        assertThrows(.corrupt) { _ = try store.load() }
    }

    func testSizeIsCheckedBeforeReadingAndBeforeWriting() throws {
        let small = try store(maximumBytes: 200)
        try small.update { _ in Item(words: ["a"]) }
        assertThrows(.tooLarge) { try small.update { _ in Item(words: Array(repeating: "word", count: 100)) } }
        XCTAssertEqual(try small.load().value, Item(words: ["a"]))
        // A sparse file of a terabyte: reading it at all would not end well.
        XCTAssertEqual(truncate(path("items.json"), 1 << 40), 0)
        assertThrows(.tooLarge) { _ = try small.load() }
        let largest = try store(maximumBytes: .max)
        XCTAssertEqual(largest.maximumBytes, YapAtomicProtectedStore<Item>.largestAllowedSize)
        assertThrows(.tooLarge) { _ = try largest.load() }
        try small.reset()
        XCTAssertNil(try small.load().value)
    }

    func testNamesAndLimitsThatMakeNoSenseAreRefused() {
        for name in ["", ".", "..", "a/b", "../a", ".hidden", "a\0b", String(repeating: "a", count: 300)] {
            assertThrows(.invalidConfiguration) { _ = try YapAtomicProtectedStore<Item>(directory: self.folder, fileName: name, maximumBytes: 10) }
        }
        for limit in [0, -1, Int.min] { assertThrows(.invalidConfiguration) { _ = try self.store(maximumBytes: limit) } }
    }

    func testAFailedChangeLeavesTheOldValue() throws {
        struct Stop: Error {}
        let store = try store()
        try store.update { _ in Item(words: ["a"]) }
        XCTAssertThrowsError(try store.update { _ in throw Stop() })
        XCTAssertEqual(try store.load().value, Item(words: ["a"]))
        let numbers = try YapAtomicProtectedStore<Double>(directory: folder, fileName: "n.json", maximumBytes: 500)
        for value in [Double.nan, .infinity] { assertThrows(.couldNotEncode) { try numbers.update { _ in value } } }
        XCTAssertNil(try numbers.load().value)
    }

    func testNoChangeIsLostAndNoDescriptorIsLeftOpen() throws {
        func openFiles() -> Int { (0..<Int32(1_024)).filter { fcntl($0, F_GETFD) != -1 }.count }
        try store().update { _ in Item(words: []) }
        let before = openFiles()
        DispatchQueue.concurrentPerform(iterations: 60) { index in
            // One store each, as separate processes would have.
            let store = try? self.store()
            _ = try? store?.update { Item(words: ($0?.words ?? []) + ["\(index)"]) }
            _ = try? store?.load()
        }
        XCTAssertEqual(try store().load().value?.words.count, 60)
        XCTAssertLessThan(openFiles() - before, 20, "each round would leave at least one")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path(".items.json.new")))
    }

    func testAnotherHolderOfTheLockIsWaitedFor() throws {
        let store = try store()
        try store.update { _ in Item(words: []) }
        let other = open(path(".items.json.lock"), O_RDWR)
        XCTAssertEqual(flock(other, LOCK_EX), 0)
        let done = expectation(description: "loaded")
        var released = false
        let guardLock = NSLock()
        DispatchQueue.global().async {
            _ = try? store.load()
            guardLock.withLock { XCTAssertTrue(released) }
            done.fulfill()
        }
        usleep(200_000)
        guardLock.withLock { released = true }
        close(other)
        wait(for: [done], timeout: 60)
    }

    func testFilesAreProtectedAndPrivate() throws {
        let store = try store()
        try store.update { _ in Item(words: ["a"]) }
        for name in ["items.json", ".items.json.stamp", ".items.json.lock"] {
            var info = stat()
            XCTAssertEqual(lstat(path(name), &info), 0)
            XCTAssertEqual(info.st_mode & 0o077, 0)
            let file = open(path(name), O_RDONLY)
            defer { close(file) }
            let level = fcntl(file, F_GETPROTECTIONCLASS)
            // Where the disk has protection classes at all, it is the one asked for.
            if level > 0 { XCTAssertEqual(level, 2, name) }
        }
    }
}
