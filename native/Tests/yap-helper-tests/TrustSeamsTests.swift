import XCTest
@testable import yap_helper

/// The places where Yap could change what somebody meant, or let something across a boundary
/// it should not cross. The same cases as `YapTrustSeamsTests` in YapCore.
final class TrustSeamsTests: XCTestCase {
    /// The Mac and the iPhone must not come to disagree about any of this.
    func testTheTwinsInYapCoreAreTheSame() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let phone = root.appendingPathComponent("ios/YapCore/Sources/YapCore/TrustSeams")
        let mac = root.appendingPathComponent("native/Sources/yap-helper/TrustSeams")
        guard FileManager.default.fileExists(atPath: phone.path) else { throw XCTSkip("no YapCore next to this checkout") }
        func code(_ url: URL) throws -> [String] {
            try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: #"\bYap(?=[A-Z])"#, with: "", options: .regularExpression)
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        }
        for name in ["TrustSeamsText", "ProtectedTokenRewriteGuard", "BoundaryShutter", "ObservedState"] {
            let theirs = try code(phone.appendingPathComponent("Yap\(name).swift"))
            XCTAssertTrue(try code(mac.appendingPathComponent("\(name).swift")) == theirs, "\(name) differs from its twin")
        }
    }

    private typealias Guard = ProtectedTokenRewriteGuard

    private func assertKept(
        _ original: String, _ candidate: String, _ reason: RewriteRejection? = nil,
        policy: RewritePolicy = .polish, line: UInt = #line
    ) {
        let verdict = Guard.validateRewrite(original: original, candidate: candidate, policy: policy)
        XCTAssertFalse(verdict.isAccepted, "accepted \(candidate)", line: line)
        XCTAssertEqual(verdict.text, original, line: line)
        if let reason { XCTAssertEqual(verdict.rejection, reason, line: line) }
    }

    private func assertAccepted(
        _ original: String, _ candidate: String, policy: RewritePolicy = .polish, line: UInt = #line
    ) {
        let verdict = Guard.validateRewrite(original: original, candidate: candidate, policy: policy)
        XCTAssertNil(verdict.rejection, "refused \(candidate)", line: line)
        XCTAssertEqual(verdict.text, candidate, line: line)
    }

    private func tokens(_ text: String, _ kind: ProtectedToken.Kind) -> [String] {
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
        assertKept("Send the report.", "asdf qwer zxcv", .unrelatedWords, policy: RewritePolicy(minimumSharedWords: 0, keepsTechnicalTokens: false))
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
            XCTAssertEqual(RewritePolicy(minimumSharedWords: value, keepsTechnicalTokens: true).minimumSharedWords, 1)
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
        var settled = SettledTextGuard()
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
        let shutter = PrivacyShutter(isPrivacyLocked: false)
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
        let shutter = PrivacyShutter()
        XCTAssertTrue(shutter.isPrivacyLocked, "starts closed")
        let ticket = shutter.beginRequest()
        shutter.setPrivacyLocked(false)
        XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: 1))
    }

    func testTheEpochAdvancesOnEveryLockAndReset() {
        let shutter = PrivacyShutter(isPrivacyLocked: false)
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
            let shutter = PrivacyShutter(isPrivacyLocked: false)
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
        let shutter = PrivacyShutter(isPrivacyLocked: false)
        XCTAssertFalse(shutter.shouldBlankKeyboardKeys)
        shutter.setPrivacyLocked(true)
        XCTAssertTrue(shutter.shouldBlankKeyboardKeys)
    }

    func testTheWordBeingTypedIsPrivateBackToTheLastSpace() {
        for (text, word) in [
            ("my name is May", "May"), ("May", "May"), ("one\ntwo", "two"), ("a\u{A0}b", "b"), ("tab\tx", "x"),
            ("maya@example.com", "maya@example.com"), ("the 👩‍💻é", "👩‍💻é"), ("line\r\nnext", "next")
        ] {
            XCTAssertEqual(BoundaryShutter.retroactivePrivateWordRange(in: text).map { String(text[$0]) }, word)
        }
        for text in ["", "done ", "done\n"] {
            XCTAssertNil(BoundaryShutter.retroactivePrivateWordRange(in: text))
        }
    }

    func testAWordTypedPartlyUnderTheLockIsNeverLearned() {
        var word = PrivateWordGuard()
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
        for route in PrivateAudioRoute.allCases {
            for locked in [false, true] {
                for car in [false, true] {
                    func decide(handoff: Bool) -> PrivateAudioDecision {
                        BoundaryShutter.audioRouteDecision(route: route, isPrivacyLocked: locked, isHandoff: handoff, allowCarSpeaker: car)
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

    private typealias State = ObservedState<String>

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
            XCTAssertEqual(ObservedAge.text(age), text)
        }
    }

    // MARK: Nothing is printed

    func testNothingSaidEndsUpInALog() {
        let secret = "hunter2"
        var settled = SettledTextGuard()
        settled.settle(secret)
        let values: [Any] = [
            ProtectedToken(kind: .number, text: secret, range: NSRange(location: 0, length: 7)),
            RewriteVerdict.accept(secret), RewriteVerdict.keepOriginal(secret, reason: .emptied),
            settled, settled.decide(proposed: secret), SettledTextDecision.offerOnly(proposed: secret),
            State.fresh(secret, observedAt: 1), State.stale(lastObserved: secret, observedAt: 1, ageSeconds: 2)
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] { XCTAssertFalse(text.contains(secret), text) }
        }
    }
}
