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
        for name in [
            "TrustSeamsText", "ProtectedTokenRewriteGuard", "BoundaryShutter", "ObservedState", "AtomicProtectedStore", "PrivacyScrubber"
        ] {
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

    func testAWordMayNotBecomeItsOpposite() {
        for (one, other) in [
            ("the answer is true", "The answer is false."), ("the feature is enabled", "The feature is disabled."),
            ("enable the camera now", "Disable the camera now."), ("the door is open", "The door is closed."),
            ("please open the garage", "Please close the garage."), ("allow access for guests", "Deny access for guests."),
            ("allows guests inside", "Denies guests inside."), ("approve the budget today", "Reject the budget today."),
            ("they approved the budget", "They rejected the budget."), ("turn the lights on", "Turn the lights off."),
            ("yes we are going there", "No we are going there."), ("yes we are not going", "No, we are going."),
            ("make the room public", "Make the room private."), ("start the recording now", "Stop the recording now."),
            ("we started the recording", "We stopped the recording."), ("include the logo please", "Exclude the logo please."),
            ("including the logo", "Excluding the logo."), ("add maya to the list", "Remove Maya to the list."),
            ("we added maya yesterday", "We removed Maya yesterday."), ("the tests pass today", "The tests fail today."),
            ("the tests passed", "The tests failed."), ("call me before lunch", "Call me after lunch."),
            ("accept the offer today", "Decline the offer today."), ("activate the account", "Deactivate the account."),
            ("sales went up again", "Sales went down again.")
        ] {
            assertKept(one, other, .polarityChanged)
            assertKept(other, one, .polarityChanged)
        }
        assertKept("enable wifi and disable bluetooth", "Enable Bluetooth and disable wifi.", .polarityChanged)
        assertKept("turn wifi on and bluetooth off", "Turn Bluetooth on and wifi off.", .polarityChanged)
        assertKept("enable wifi and disable bluetooth", "Enable wifi and Bluetooth.", .polarityChanged)
        assertKept("we approved wifi and disapproved bluetooth", "We approved Bluetooth and disapproved wifi.", .polarityChanged)
        for (one, other) in [
            ("turn wifi on and bluetooth off", "Turn wifi on and Bluetooth off."), ("the door is closed", "The door is closed."),
            ("yes um we should start before lunch and stop after dinner", "Yes, we should start before lunch and stop after dinner."),
            ("he enable the camera", "He enabled the camera."), ("she is off monday on account of rain", "She is off on Monday on account of rain."),
            ("the right answer is on the left", "The right answer is on the left."), ("lets go out after we are done", "Let's go out after we're done.")
        ] {
            assertAccepted(one, other)
        }
    }

    func testAnyApostropheMakesAContraction() {
        for mark in ["\u{2BC}", "\u{2019}", "\u{2018}", "\u{2032}", "\u{FF07}", "`", "\u{B4}"] {
            XCTAssertEqual(tokens("we can\(mark)t go", .negation), ["can\(mark)t"])
            assertKept("we can\(mark)t go there", "We can go there.", .polarityChanged)
            assertKept("we can go there", "We can\(mark)t go there.", .polarityChanged)
            assertAccepted("we can\(mark)t go there", "We can't go there.")
        }
    }

    func testANegationMayNotMoveToAnotherClause() {
        for (one, other) in [
            ("I need not 5 but 3", "I need 5 but not 3."), ("he can but she can not", "He can not but she can."),
            ("it is on him and not on her", "It is not on him and on her."),
            ("I did not say that he left", "I said that he did not leave."),
            ("we did not approve the budget but approved the hiring", "We did not approve the hiring but approved the budget."),
            ("not all of the tests passed", "All of the tests not passed."),
            ("if it rains we are not going", "If it does not rain we are going.")
        ] {
            assertKept(one, other, .polarityChanged)
            assertKept(other, one, .polarityChanged)
        }
        assertAccepted("the deck is uh is not in the the folder", "The deck is not in the folder.")
        assertAccepted("he can but she can not", "He can, but she cannot.")
    }

    func testANegationMayNotMoveToAnotherPerson() {
        for (one, other) in [
            ("I can't swim but you can", "You can't swim but I can"), ("she didn't go, he did", "he didn't go, she did"),
            ("you can swim but I can't", "I can swim but you can't"), ("I can swim but you can not", "I can't swim, you can."),
            ("he didn't hit her", "She didn't hit him."), ("it was not him but her", "It was not her but him."),
            ("Maya didn't go, Tom did", "Tom didn't go, Maya did"), ("Maya went, Tom didn't", "Tom went, Maya didn't"),
            ("Maya can, I can't", "I can, Maya can't"), ("he will go, she won't", "He won't, she will go."),
            ("they never pay, we do", "We never pay, they do."), ("I refused but you accepted", "You refused but I accepted."),
            ("I passed but you failed", "You passed but I failed."), ("I said you can't go", "You said I can't go."),
            ("my deck is not ready but yours is", "Your deck is not ready but mine is."), ("he can't she can", "She can't, he can."),
            ("im not going but youre going", "You're not going, but I'm going."), ("without me you can go", "Without you I can go."),
            ("the red one isn't mine, the blue one is", "The blue one isn't mine, the red one is."),
            ("this one doesn't work, that one does", "That one doesn't work, this one does."),
            ("those are not ready, these are", "These are not ready, those are.")
        ] {
            assertKept(one, other, .polarityChanged)
            assertKept(other, one, .polarityChanged)
        }
        for (one, other) in [
            ("i cant swim but you can", "I can't swim, but you can."), ("she didnt go he did", "She didn't go; he did."),
            ("why we cant go", "Why can't we go?"), ("i mean the deck is not ready", "The deck is not ready."),
            ("we are you know not ready yet", "We are not ready yet."), ("honestly i dont think so", "I honestly don't think so."),
            ("tomorrow im not going", "I'm not going tomorrow."), ("i think we should go but im not sure", "I think we should go, but I'm not sure."),
            ("he said were not ready", "He said we're not ready."), ("um i dont think i can make it", "Don't think I can make it."),
            ("there not coming i heard", "They're not coming, I heard."), ("the deck thing isnt done", "The deck isn't done."),
            ("tell him i cant come and tell her i can", "Tell him I can't come, and tell her I can."),
            ("so like we cant make it on friday sorry", "Sorry, we can't make it on Friday."),
            ("this friday we are not going to ship that", "We are not going to ship that this Friday."), ("i think that this isnt ready", "I think this isn't ready.")
        ] {
            assertAccepted(one, other)
        }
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

    /// Time this thread spent working. Unlike the time on the wall, it does not grow when the
    /// Mac is busy with something else.
    private func secondsOfWork() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000 }

    func testHugeAndHostileTextIsHandledQuickly() {
        let long = String(repeating: "word ", count: 20_000)
        assertKept(long, long + "x", .tooLong)
        let start = secondsOfWork()
        for text in [
            String(repeating: "-", count: 2_500), String(repeating: "a.", count: 2_500), String(repeating: "1:", count: 2_500),
            String(repeating: "a/", count: 2_500), String(repeating: "1 ", count: 2_500), String(repeating: "Dr", count: 2_500)
        ] {
            _ = Guard.validateRewrite(original: text, candidate: text + " x")
        }
        // About a second at most. Anything that backtracks takes far longer than this.
        XCTAssertLessThan(secondsOfWork() - start, 12)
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
        let shutter = PrivacyShutter(isPrivacyLocked: false, isVaultLocked: false)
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
        let shutter = PrivacyShutter(isVaultLocked: false)
        XCTAssertTrue(shutter.isPrivacyLocked, "starts closed")
        let ticket = shutter.beginRequest()
        shutter.setPrivacyLocked(false)
        XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: 1))
    }

    func testTheEpochAdvancesOnEveryLockAndReset() {
        let shutter = PrivacyShutter(isPrivacyLocked: false, isVaultLocked: false)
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
            let shutter = PrivacyShutter(isPrivacyLocked: false, isVaultLocked: false)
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
        let shutter = PrivacyShutter(isPrivacyLocked: false, isVaultLocked: false)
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
                        BoundaryShutter.audioRouteDecision(route: route, isPrivacyLocked: locked, isVaultLocked: false, isHandoff: handoff, allowCarSpeaker: car)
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

    func testALockNobodyCouldReadCountsAsOn() {
        let states: [Bool?] = [nil, true, false]
        for privacy in states {
            for vault in states {
                let isOpen = privacy == false && vault == false
                XCTAssertEqual(BoundaryShutter.isClosed(isPrivacyLocked: privacy, isVaultLocked: vault), !isOpen)
                let shutter = PrivacyShutter(isPrivacyLocked: privacy, isVaultLocked: vault)
                XCTAssertEqual(shutter.isClosed, !isOpen)
                XCTAssertEqual(shutter.shouldBlankKeyboardKeys, privacy != false)
                XCTAssertEqual(shutter.acceptResponse(ticket: shutter.beginRequest(), value: 1), isOpen ? 1 : nil)
                for route in PrivateAudioRoute.allCases where !isOpen {
                    XCTAssertFalse(shutter.audioRouteDecision(route: route, isHandoff: false, allowCarSpeaker: true).playsNow)
                }
                // Each lock by itself drops what was on its way, and going off again does not bring it back.
                let live = PrivacyShutter(isPrivacyLocked: false, isVaultLocked: false)
                let ticket = live.beginRequest()
                live.setPrivacyLocked(privacy)
                live.setVaultLocked(vault)
                XCTAssertEqual(live.acceptResponse(ticket: ticket, value: 1), isOpen ? 1 : nil)
                live.setPrivacyLocked(false)
                live.setVaultLocked(false)
                XCTAssertEqual(live.acceptResponse(ticket: ticket, value: 1), isOpen ? 1 : nil)
                XCTAssertEqual(live.acceptResponse(ticket: live.beginRequest(), value: 1), 1)
            }
        }
        XCTAssertTrue(PrivacyShutter().isClosed)
        var word = PrivateWordGuard()
        word.note(textBeforeCursor: "Ma", isPrivacyLocked: nil)
        XCTAssertFalse(word.finishWord(isPrivacyLocked: false))
        XCTAssertFalse(word.finishWord(isPrivacyLocked: nil))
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

    func testALateAnswerChangesNothing() {
        var state = State.unobserved
        XCTAssertTrue(state.adoptPoll("recording", at: 100))
        XCTAssertFalse(state.adoptPoll("idle", at: 99))
        XCTAssertEqual(state, .fresh("recording", observedAt: 100))
        state.pollTimedOut(at: 160)
        let stale = State.stale(lastObserved: "recording", observedAt: 100, ageSeconds: 60)
        for time in [0, 99, 101, 159.9] {
            XCTAssertFalse(state.adoptPoll("idle", at: time))
            XCTAssertFalse(state.adoptActionResponse("idle", at: time))
            XCTAssertEqual(state, stale)
        }
        // An earlier timeout that comes in late does not open the way for one either.
        state.pollTimedOut(at: 120)
        state.refresh(at: 110, freshFor: 5)
        XCTAssertEqual(state, stale)
        XCTAssertFalse(state.adoptPoll("idle", at: 130))
        XCTAssertTrue(state.adoptPoll("idle", at: 160))
        XCTAssertEqual(state, .fresh("idle", observedAt: 160))
    }

    func testAnAnswerAtTheTimeOfTheTimeoutIsNotLostToRounding() {
        for index in 1...2_000 {
            let first = Double(index) * 0.1, second = first + Double(index) * 0.7
            var state = State.fresh("x", observedAt: first)
            state.pollTimedOut(at: second)
            XCTAssertTrue(state.adoptPoll("y", at: second))
        }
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
        XCTAssertFalse(state.adoptPoll("y", at: 41), "from before the last thing heard")
        XCTAssertEqual(state.lastObservedValue, "x")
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

    // MARK: - The scrubber

    private func kinds(_ text: String) -> [PrivacyScrubber.Kind] { PrivacyScrubber.findings(in: text).map(\.kind) }

    func testACodeSplitOverLinesIsFound() {
        for text in [
            "Your verification code is 123\n456", "Your verification code is 123456", "code: 12 34 56",
            "Your verification code is 123\u{A0}\u{2009}\n\t  456", "OTP 4821", "482 913 is your Yap code",
            "Your login code is\n\n482913", "your code is 1\u{200B}2\u{200B}3456", "Your security code is A7X9Q2"
        ] {
            XCTAssertEqual(kinds(text), [.oneTimeCode], text)
            XCTAssertTrue(PrivacyScrubber.containsSecret(text))
        }
        XCTAssertEqual(PrivacyScrubber.scrub("Your verification code is 123\n456 ok"), "Your verification code is [code] ok")
        for text in ["zip code 94110", "area code 4155", "error code 5003", "pin the note at 3:30", "we met 123 people"] {
            XCTAssertEqual(kinds(text), [], text)
        }
    }

    func testACodeIsHiddenToBothEndsOfItsWord() {
        for (text, scrubbed) in [
            ("OTP 1234AB", "OTP [code]"), ("OTP AB1234", "OTP [code]"), ("OTP 123-4AB", "OTP [code]"), ("OTP 1234-AB", "OTP [code]"),
            ("code: A1B2C3", "code: [code]"), ("code: A1B-2C3 ok", "code: [code] ok"), ("OTP 12AB-34CD.", "OTP [code]."),
            ("OTP 1234ab, thanks", "OTP [code], thanks"), ("OTP ab1234cd ok", "OTP [code] ok"), ("OTP: a1b2c3", "OTP: [code]"),
            ("OTP is 12AB", "OTP is [code]"), ("pin: AB-123", "pin: [code]"), ("your verification code is A1B2C3D4E5F6 ok", "your verification code is [code] ok"),
            ("Your code is G-482913.", "Your code is [code]."), ("OTP 123\n456AB ok", "OTP [code] ok"), ("OTP AB_1234_CD ok", "OTP [code] ok"),
            ("1234AB is your Yap code", "[code] is your Yap code"), ("ab1234 is your code", "[code] is your code"),
            ("A1B-2C3 is your Yap code", "[code] is your Yap code"), ("482 913 is your Yap code", "[code] is your Yap code"),
            ("OTP 1234A\u{301}B ok", "OTP [code] ok"), ("OTP 1234\u{1}AB ok", "OTP [code] ok"), ("OTP 1234\u{2011}AB ok", "OTP [code] ok"), ("OTP 1234\u{2013}AB ok", "OTP [code] ok"),
            ("OTP 1234\u{416}\u{416} ok", "OTP [code] ok"), ("one-time password: 1234!x#y ok", "one-time password: [code] ok"),
            ("OTP " + String(repeating: "Z1", count: 300) + " ok", "OTP [code] ok")
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub(text), scrubbed)
            XCTAssertTrue(PrivacyScrubber.containsSecret(text), text)
            XCTAssertFalse(PrivacyScrubber.containsSecret(scrubbed), scrubbed)
        }
        for text in [
            "OTP is ready", "OTP is READY", "the OTP expires in 10min", "enter the 6-digit OTP", "OTP 6-DIGIT ONLY", "OTP at 10am", "login code for COVID-19 tests", "login code for COVID\u{2013}19 tests",
            "the code uses SHA-256", "the code is in python3", "sign-in code sent, see you at 3:30", "code-review and pass-code", "OTP or no OTP"
        ] {
            XCTAssertEqual(kinds(text), [], text)
        }
    }

    func testACodeInPartsIsHiddenAsOne() {
        for (text, scrubbed) in [
            ("Your OTP code is a1b2c3", "Your OTP code is [code]"), ("OTP: A1B 2C3", "OTP: [code]"), ("OTP: 12AB 34CD", "OTP: [code]"),
            ("OTP code: a1b2c3", "OTP code: [code]"), ("OTP code - a1b2c3 ok", "OTP code - [code] ok"), ("Your 2FA code is a1b2c3.", "Your 2FA code is [code]."),
            ("MFA: a1b2c3", "MFA: [code]"), ("MFA is 482913", "MFA is [code]"), ("one-time: a1b2c3", "one-time: [code]"), ("your passcode is a1b2c3", "your passcode is [code]"),
            ("Your security code for Yap is a1b2c3", "Your security code for Yap is [code]"), ("OTP number is a1b2c3 ok", "OTP number is [code] ok"),
            ("OTP: a1b 2c3 ok", "OTP: [code] ok"), ("OTP: AB12 CD34", "OTP: [code]"), ("OTP: 123 456", "OTP: [code]"), ("OTP: 123 456 789 ok", "OTP: [code] ok"),
            ("OTP 12AB\n  34CD is valid", "OTP [code] is valid"), ("OTP: 1234 ab12 ok", "OTP: [code] ok"), ("OTP: A1 B2 C3 D4, ok", "OTP: [code], ok"),
            ("code: A1B 2C3 ok", "code: [code] ok"), ("your code for Yap is A1B 2C3", "your code for Yap is [code]"), ("OTP: 12-AB 34-CD ok", "OTP: [code] ok"),
            ("A1B 2C3 is your code", "[code] is your code"), ("12AB 34CD is your Yap code", "[code] is your Yap code"), ("a1b2c3 is your OTP code", "[code] is your OTP code"),
            ("OTP: A1B\u{200B} \u{1}2C\u{301}3 ok", "OTP: [code] ok"), ("\u{41E}TP: 12AB 34CD ok", "\u{41E}TP: [code] ok"),
            // What follows is not part of it.
            ("OTP: 12AB 34CD 2FA: 482913", "OTP: [code] 2FA: [code]"), ("OTP 12AB 2FA 456 - 1234 ok", "OTP [code] 2FA [code] ok"),
            ("OTP: 123456 expires soon", "OTP: [code] expires soon"), ("OTP 1234 is valid", "OTP [code] is valid"), ("OTP: 12AB 34CD expires soon", "OTP: [code] expires soon"),
            ("OTP: A1B2C3 10 minutes left", "OTP: [code] 10 minutes left"), ("OTP: A1B2C3 10min left", "OTP: [code] 10min left"), ("OTP A1B2C3 3:30 today", "OTP [code] 3:30 today"),
            ("OTP A1B2C3 50% off", "OTP [code] 50% off"), ("OTP a1b2c3 DO NOT SHARE", "OTP [code] DO NOT SHARE")
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub(text), scrubbed)
            XCTAssertTrue(PrivacyScrubber.containsSecret(text), text)
            XCTAssertFalse(PrivacyScrubber.containsSecret(scrubbed), scrubbed)
        }
        XCTAssertEqual(PrivacyScrubber.scrub("OTP A1B2C3 2026-12-21"), "OTP [code] 2026-12-21")
        for text in [
            "OTP is ready", "OTP code is ready", "Your OTP code is on its way", "one-time payment of 1500", "an MFA in 2019", "MFA is on", "2FA is off for 3 people",
            "login code expiry: 12h 30m", "OTP code is valid for 10 minutes", "ios17 is the code", "the code is in v2 of python3", "one-time 1on1 session"
        ] {
            XCTAssertEqual(kinds(text), [], text)
        }
    }

    func testAFindingNeverEndsInTheMiddleOfACharacter() {
        let text = "pa\u{DF}word: demo\u{200D}\u{301}"
        XCTAssertEqual(PrivacyScrubber.scrub(text), "pa\u{DF}word: [password]")
        XCTAssertEqual(PrivacyScrubber.findings(in: text).map(\.range), [NSRange(location: 9, length: 6)])
        for (text, scrubbed) in [
            ("password: demo\u{301}\u{200D} ok", "password: [password] ok"), ("OTP 1234AB\u{200D}\u{301} ok", "OTP [code] ok"),
            ("OTP 1234\u{FE0F}\u{20E3} ok", "OTP [code] ok"), ("api_key=demo\u{200D}\u{301}", "api_key=[key]"),
            ("pay 4111 1111 1111 1111\u{200D}\u{301} now", "pay [card] now"), ("mail a@example.com\u{200D}\u{301} now", "mail [email] now"),
            ("at 37.8, -122.4\u{200D}\u{301} now", "at [location] now"), ("password: abc\r\nok", "password: [password]\r\nok")
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub(text), scrubbed)
        }
        // Wherever these go, no finding starts or ends inside a character.
        for text in ["password: demo ok", "OTP 1234AB ok", "AB1234 is your code", "api_key=demo", "4111 1111 1111 1111", "a@example.com", "742 Valencia St", "37.8, -122.4", "xK9#mQ2$vL7!pR ok"] {
            for extra in ["\u{200D}\u{301}", "\u{301}", "\u{FE0F}", "\u{200D}", "\u{1F3FD}", "\u{93F}"] {
                for place in 0...text.unicodeScalars.count {
                    var scalars = Array(text.unicodeScalars)
                    scalars.insert(contentsOf: extra.unicodeScalars, at: place)
                    let changed = String(String.UnicodeScalarView(scalars))
                    var edges: Set<Int> = [0]
                    var end = 0
                    for character in changed { end += character.utf16.count; edges.insert(end) }
                    for finding in PrivacyScrubber.findings(in: changed) {
                        XCTAssertTrue(edges.contains(finding.range.location) && edges.contains(NSMaxRange(finding.range)), changed.debugDescription)
                    }
                }
            }
        }
    }

    func testAnIndentedCardIsFound() {
        for text in [
            "4111 1111\n    1111 1111", "4111111111111111", "card 4111-1111-1111-1111 ok", "4111 1111\u{3000}1111\t\t1111",
            "4111 1111\n" + String(repeating: " ", count: 500) + "1111 1111", "order 5 4111 1111 1111 1111", "3782 822463 10005"
        ] {
            XCTAssertEqual(kinds(text), [.paymentCard], text)
        }
        XCTAssertEqual(PrivacyScrubber.scrub("pay 4111 1111\n    1111 1111 now"), "pay [card] now")
        XCTAssertEqual(kinds("4111 1111 1111 1112"), [])
    }

    func testAPasswordOnAnyLineIsFound() {
        for text in [
            "Notes\nxK9#mQ2$vL7!pR", "xK9#mQ2$vL7!pR", "a\r\nb\r\n  \"xK9#mQ2$vL7!pR\"\nc", "$9kL#mQ2vR!x", "password: tr0ub4dor",
            "password is hunter2", "aB3dE6gH9kL2mN5p"
        ] {
            XCTAssertEqual(kinds(text), [.password], text)
        }
        XCTAssertEqual(PrivacyScrubber.scrub("Notes\nxK9#mQ2$vL7!pR\nBye"), "Notes\n[password]\nBye")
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
        XCTAssertEqual(PrivacyScrubber.scrub("a\n\(pem)\nb"), "a\n[key]\nb")
        XCTAssertEqual(PrivacyScrubber.scrub("a\n-----BEGIN RSA PRIVATE KEY-----\nMIIEvQ\nIB"), "a\n[key]", "cut off")
    }

    func testALabelledPasswordIsFoundHoweverFarDown() {
        for (text, scrubbed) in [
            ("DB_PASSWORD=\nsecret", "DB_PASSWORD=\n[password]"), ("Password:\n\nswordfish", "Password:\n\n[password]"),
            ("Password:\r\n\r\nswordfish", "Password:\r\n\r\n[password]"), ("password : abc", "password : [password]"),
            ("Password:" + String(repeating: "\n \t", count: 400) + "swordfish", "Password:" + String(repeating: "\n \t", count: 400) + "[password]"),
            ("{\"password\": \"correct horse battery\"}", "{\"password\": \"[password]\"}"), ("password: \"\nabc", "password: \"\n[password]"), ("passphrase: correct horse battery\nok", "passphrase: [password]\nok"),
            ("DB_PASS=swordfish", "DB_PASS=[password]"),
            ("password_2 := swordfish ok", "password_2 := [password] ok"), ("password is\n\nhunter2", "password is\n\n[password]")
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub(text), scrubbed)
            XCTAssertTrue(PrivacyScrubber.containsSecret(text), text)
            XCTAssertFalse(PrivacyScrubber.containsSecret(scrubbed), scrubbed)
        }
    }

    func testSomethingUnseenInALabelDoesNotHideWhatItLabels() {
        XCTAssertEqual(PrivacyScrubber.scrub("Pass\u{0001}word:\nswordfish"), "Pass\u{0001}word:\n[password]")
        let marks: [UInt32] = Array(0...0x1F) + Array(0x7F...0x9F)
            + [0xAD, 0x34F, 0x61C, 0x115F, 0x180B, 0x200B, 0x200D, 0x202E, 0x2060, 0x3164, 0xFE0F, 0xFEFF, 0xE0001]
        for mark in marks.map({ String(Unicode.Scalar($0)!) }) {
            for label in ["Password:\n", "DB_PASS=", "api_key=", "Authorization: ", "bearer "] {
                for place in 0...label.count {
                    var text = "Notes\n" + label + "swordfish"
                    text.insert(contentsOf: mark, at: text.index(text.startIndex, offsetBy: 6 + place))
                    let scrubbed = PrivacyScrubber.scrub(text)
                    XCTAssertFalse(scrubbed.contains("swordfish"), text.debugDescription)
                    XCTAssertTrue(PrivacyScrubber.containsSecret(text), text.debugDescription)
                }
            }
            XCTAssertFalse(PrivacyScrubber.scrub("your verifi\(mark)cation co\(mark)de is 48\(mark)2913").contains("2913"))
        }
        for (text, scrubbed) in [
            ("Pass\u{1}\u{B}\u{1B}word\u{0}:\u{1}\n\u{1}\nswordfish ok", "Pass\u{1}\u{B}\u{1B}word\u{0}:\u{1}\n\u{1}\n[password] ok"),
            ("Password: sword\u{1}fish ok", "Password: [password] ok"), ("sk-abcdef\u{1}ghijklmnop1234 ok", "[key] ok"),
            ("a 4111 1111\u{1}1111 1111 ok", "a [card] ok"), ("xK9#mQ\u{1}2$vL7!pR ok", "[password] ok"),
            ("password\u{1}is\u{1}hunter2", "password\u{1}is\u{1}[password]")
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub(text), scrubbed)
        }
        for text in ["👩‍💻 with the family 👨‍👩‍👧 at 99 Ranch ❤️ at 3:30", "the password is wrong 👩‍💻", "Hello\u{1}World"] {
            XCTAssertEqual(kinds(text), [], text)
        }
    }

    func testAnAccentInALabelDoesNotHideWhatItLabels() {
        for (text, scrubbed) in [
            ("pa\u{301}ssword: demo", "pa\u{301}ssword: [password]"), ("p\u{E1}ssword: demo", "p\u{E1}ssword: [password]"),
            ("p\u{1EA5}\u{15F}\u{15B}w\u{F6}r\u{10F}: demo ok", "p\u{1EA5}\u{15F}\u{15B}w\u{F6}r\u{10F}: [password] ok"),
            ("password\u{301}\u{20DD}:\u{327} demo", "password\u{301}\u{20DD}:\u{327} [password]"),
            ("pa\u{301}\u{1}\u{200B}\u{308}ssword: demo", "pa\u{301}\u{1}\u{200B}\u{308}ssword: [password]"),
            ("👩‍💻 é p\u{E1}ssword: de\u{301}mo\u{301} é 👍", "👩‍💻 é p\u{E1}ssword: [password] é 👍"),
            // Full width, bold, circled, Cyrillic, and letters with a stroke.
            ("ｐａｓｓｗｏｒｄ： demo", "ｐａｓｓｗｏｒｄ： [password]"), ("𝐩𝐚𝐬𝐬𝐰𝐨𝐫𝐝: demo ok", "𝐩𝐚𝐬𝐬𝐰𝐨𝐫𝐝: [password] ok"),
            ("ⓟⓐⓢⓢⓦⓞⓡⓓ: demo", "ⓟⓐⓢⓢⓦⓞⓡⓓ: [password]"), ("p\u{430}ssw\u{43E}rd: demo", "p\u{430}ssw\u{43E}rd: [password]"),
            ("pa\u{DF}word: demo", "pa\u{DF}word: [password]"), ("P\u{E4}ssw0rd#2024 ok", "[password] ok"),
            ("passw\u{F8}r\u{111}: demo", "passw\u{F8}r\u{111}: [password]"),
            ("DB_P\u{C1}SS=demo", "DB_P\u{C1}SS=[password]"), ("p\u{E1}ssphrase: correct horse\nok", "p\u{E1}ssphrase: [password]\nok"),
            ("p\u{E1}ssword is hunter2", "p\u{E1}ssword is [password]"),
            ("\u{E1}pi_k\u{E9}y=demo", "\u{E1}pi_k\u{E9}y=[key]"), ("tok\u{E9}n: demo", "tok\u{E9}n: [key]"), ("s\u{E9}cret=demo", "s\u{E9}cret=[key]"),
            ("send b\u{E9}arer abc now", "send [key] now"), ("\u{C1}uthorization: Basic dXNlcg==", "\u{C1}uthorization: Basic [key]"),
            ("s\u{301}k-abcdefghijklmnop1234 ok", "[key] ok"), ("\u{15B}k-abcdefghijklmnop1234 ok", "[key] ok"),
            ("ghp_abcdefgh\u{EC}jklmnopqrstuvwxyz ok", "[key] ok"), ("\u{C1}KIAIOSFODNN7EXAMPLE ok", "[key] ok"),
            ("a\n-----B\u{C9}GIN PRIVATE KEY-----\nMII\n-----E\u{301}ND PRIVATE KEY-----\nb", "a\n[key]\nb"),
            ("your v\u{E9}rification c\u{F3}de is 482913 ok", "your v\u{E9}rification c\u{F3}de is [code] ok"),
            ("pay 4111 1\u{301}111 1111 1111\u{301} now", "pay [card] now"), ("xK9#mQ\u{301}2$vL7!pR ok", "[password] ok")
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub(text), scrubbed)
            XCTAssertTrue(PrivacyScrubber.containsSecret(text), text)
            XCTAssertFalse(PrivacyScrubber.containsSecret(scrubbed), scrubbed)
        }
    }

    func testNoCombiningMarkAnywhereInALabelHidesWhatItLabels() {
        let marks = (0x300...0xFFFF).compactMap { Unicode.Scalar(UInt32($0)) }.filter {
            [.nonspacingMark, .spacingMark, .enclosingMark].contains($0.properties.generalCategory)
        }
        XCTAssertGreaterThan(marks.count, 1_000)
        for (index, mark) in marks.enumerated() {
            for label in ["Password: ", "api_key=", "bearer "] {
                // Every mark in one place, and the usual ones in every place.
                let places = mark.value < 0x370 ? Array(1...label.count) : [1 + index % label.count]
                for place in places {
                    var scalars = Array((label + "swordfish").unicodeScalars)
                    scalars.insert(mark, at: place)
                    let text = String(String.UnicodeScalarView(scalars))
                    XCTAssertFalse(PrivacyScrubber.scrub(text).contains("wordfish"), text.debugDescription)
                }
            }
        }
    }

    func testOrdinaryAccentsAndScriptsAreLeftAlone() {
        for text in [
            "Café señor naïve résumé, Zoë à 3:30", "Le mot de passe est ici, déjà vu à 99 Ranch", "Пароль неверный, приходи завтра в офис",
            "Ο κωδικός είναι λάθος", "विद्यालय में मिलते हैं", "パスワードが違います", "ภาษาไทยไม่มีปัญหา", "Tiếng Việt rất đẹp", "½ cup, 1ª, 37º and ™",
            "the pássword is wrong", "the béarer of good news", "a tokén of thanks", "3\u{FE0F}\u{20E3} steps ❤️",
            "Schüler*innen", "Müller&Söhne", "trennen|Trenner|anhängen", "Ditt %1$@-lösenord slutar att gälla"
        ] {
            XCTAssertEqual(kinds(text), [], text)
            XCTAssertEqual(PrivacyScrubber.scrub(text), text)
        }
    }

    func testShortAndLetterOnlyKeysAreFound() {
        for (text, scrubbed) in [
            ("Authorization: bearer abc", "Authorization: [key]"), ("send bearer abc now", "send [key] now"),
            ("Authorization: Basic dXNlcg==", "Authorization: Basic [key]"), ("authorization:\n\nabc", "authorization:\n\n[key]"),
            ("api_key=abcdefghijkl", "api_key=[key]"), ("API_KEY=\n\nabc", "API_KEY=\n\n[key]"), ("x-api-key: abcdef", "x-api-key: [key]"),
            ("AWS_SECRET_ACCESS_KEY=abcdefgh", "AWS_SECRET_ACCESS_KEY=[key]"), ("{\"accessToken\":\"abcdef\"}", "{\"accessToken\":\"[key]\"}"),
            ("GITHUB_TOKEN=abcdef", "GITHUB_TOKEN=[key]"), ("STRIPE_KEY=abcdefgh", "STRIPE_KEY=[key]")
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub(text, kinds: PrivacyScrubber.secrets), scrubbed)
            XCTAssertFalse(PrivacyScrubber.containsSecret(scrubbed), scrubbed)
        }
        for text in ["the bearer of good news", "bearer bonds", "the key is under the mat", "a token of thanks"] {
            XCTAssertEqual(kinds(text), [], text)
        }
    }

    func testCoordinatesWithFewDigitsOrFractionsAreFound() {
        for text in [
            "37.8, -122.4", "-122.4, 37.8", "37.8 -122.4", "37.8,-122.4", "+37.8 +122.4", "37 −122", "37 -122", "−122 37", "37, −122",
            "37½° N, 122⅛° W", "122⅛° W, 37½° N", "N 37½°, W 122⅛°", "W 122⅛° N 37½°", "37½ N 122⅛ W", "51½ -⅛", "-⅛ 51½", "51½, −⅛",
            "37 1/2, -122 1/8", "37 1⁄2° N 122 1⁄8° W", "37½,\n\n   -122⅛", "37.8°, 122.4°", "lat: 37.8, lng: 122.4", "37 N 122 W",
            "122 24 53 W, 37 45 35 N", "minus 33.9, 151.2"
        ] {
            XCTAssertEqual(PrivacyScrubber.scrub("at \(text) now"), "at [location] now", text)
        }
        XCTAssertEqual(PrivacyScrubber.scrub("geo:37.8,-122.4"), "geo:[location]")
        for text in [
            "1½ 2½ cups", "add ½ cup and ¼ spoon", "3 -2", "5 - 3", "2026-12-21 18:36", "call +44 20", "scores 1.5 and 2.5", "from 10-20 people",
            "137.8, -200.4", "$85.50, $120.00", "version 1.2.3 -4"
        ] {
            XCTAssertFalse(kinds(text).contains(.coordinates), text)
        }
    }

    func testLongRunsOfOneCharacterTakeNoTime() {
        let start = secondsOfWork()
        for unit in ["-", "-----BEGIN ", "1 ", "1", " ", "a.", "a@", "code ", "N 1 ", "\n", "eyJ", "key ", "1 a ", "½ ", "-½", "1/1 ",
                     "password ", "password:", "password: \"", "api_key", "secret is ", "bearer ", "authorization: ", "lat 1 ", "a_", "[key]", "\u{1}", "p\u{1}", "Pass\u{1}word:", "api\u{1}_", "password\u{1}is\u{1}", "code\u{1}", "1\u{1}", "\u{301}", "é", "p\u{301}", "pásswórd:", "pásswórd ", "а", "OTP ", "OTP A1B2 A1 ", "OTP: A1B 2C3 ", "A1 ", "A1B 2C3 is ", "a1b2 is your ", "OTP for ", "OTP code ", "MFA: ", "one-time ", "OTP A1B2", "OTP 1234", "A1", "1-", "A-", "OTP-", "code:"] {
            _ = PrivacyScrubber.findings(in: String(repeating: unit, count: 2_500))
        }
        for blank in [" \n", "\u{1}", "\u{1}\n", "\u{301}"].map({ String(repeating: $0, count: 10_000) }) {
            for start in ["password", "password:", "api_key", "api_key=", "bearer", "authorization:", "1", "37 N", "lat"] {
                _ = PrivacyScrubber.findings(in: start + blank)
            }
        }
        XCTAssertLessThan(secondsOfWork() - start, 12)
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
        XCTAssertEqual(PrivacyScrubber.scrub("from 99 Ranch to 742 Valencia St"), "from 99 Ranch to [address]")
    }

    func testLinksAreToldFromTechnicalWords() {
        for text in ["例え.jp/plan", "example.com:8/private", "https://example.com", "例え.テスト", "xn--r8jz45g.jp", "localhost:3000/x", "example.sh/private"] {
            XCTAssertEqual(PrivacyScrubber.scrub("see \(text) now"), "see [link] now", text)
        }
        let kept = "Node.js at 3:30 with Next.js, ASP.NET and install.sh v2.1"
        XCTAssertEqual(PrivacyScrubber.scrub(kept), kept)
    }

    func testOnlyPlainPromptsWithNobodyInThemPass() {
        XCTAssertTrue(PrivacyScrubber.isSafeNonHumanImagePrompt("a red cassette on black glass, 35mm"))
        for prompt in ["a 👩‍💻", "a \u{1F600}", "a ☺", "a mаn", "a woman", "Two People", "", "   ", "a\u{200D}b", "naïve", String(repeating: "a", count: 2_001)] {
            XCTAssertFalse(PrivacyScrubber.isSafeNonHumanImagePrompt(prompt), prompt)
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

    private func store(_ directory: URL? = nil, maximumBytes: Int = 10_000, lockTimeout: TimeInterval = 60) throws -> AtomicProtectedStore<Item> {
        try AtomicProtectedStore(
            directory: directory ?? folder, fileName: "items.json", maximumBytes: maximumBytes, lockTimeout: lockTimeout)
    }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    private func assertThrows(_ expected: ProtectedStoreError, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? ProtectedStoreError, expected, line: line) }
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

    private func assertRefused(_ error: ProtectedStoreError, at directory: URL, line: UInt = #line) throws {
        let store = try store(directory)
        assertThrows(error, line: line) { _ = try store.load() }
        assertThrows(error, line: line) { try store.update { _ in Item(words: []) } }
        assertThrows(error, line: line) { try store.reset() }
    }

    func testALinkAnywhereOnTheWayIsRefused() throws {
        let other = folder.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("there"), withIntermediateDirectories: true)
        XCTAssertEqual(symlink("other", path("via")), 0)
        XCTAssertEqual(symlink("nowhere", path("dangling")), 0)
        for way in ["via/sub", "via/sub/deep", "via/there", "via/there/deep", "dangling/sub", "dangling/sub/deep"] {
            try assertRefused(.symbolicLink, at: folder.appendingPathComponent(way))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), ["there"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path + "/there"), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("nowhere")))
        try Data().write(to: folder.appendingPathComponent("file"))
        try assertRefused(.unexpectedFileType, at: folder.appendingPathComponent("file/sub"))
    }

    func testAPathThatGoesBackUpIsRefusedAsItStands() throws {
        XCTAssertEqual(symlink("/", path("via")), 0)
        for url in [
            URL(fileURLWithPath: path("via/../x")), URL(fileURLWithPath: path("x/..")), URL(fileURLWithPath: path("../x")),
            URL(string: "file://\(folder.path)/a/%2E%2E/x")!, URL(fileURLWithPath: "../x", relativeTo: folder),
            URL(fileURLWithPath: "x", relativeTo: URL(fileURLWithPath: path("a/../b/"))), URL(string: "https://example.com/x")!
        ] {
            assertThrows(.invalidConfiguration) { _ = try self.store(url) }
        }
        // Two dots inside a name are only a name.
        try store(folder.appendingPathComponent("a..b/...")).update { _ in Item(words: ["a"]) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("a..b/.../items.json")))
    }

    func testAPathIsReadByteByByte() throws {
        for url in [
            URL(string: "file:///private/tmp/%CC%81../x")!, URL(string: "file:///private/tmp/a%00b")!, URL(fileURLWithPath: "/tmp/\0foo"),
            URL(fileURLWithPath: "/tmp/../\u{301}escape"), URL(fileURLWithPath: "/tmp/\u{301}../x"), URL(string: "file:///private/tmp/..%CC%81/x")!,
            URL(string: "file:///private/tmp/%E2%80%8B../x")!, URL(string: "file:///private/tmp/.%01./x")!,
            URL(string: "file:///private/tmp/a%2F..%2Fb")!, URL(string: "file:///private/tmp/a%2f%2e%2e%2fb")!, URL(string: "file:///private/tmp/a%2Fb")!,
            URL(string: "file:///private/tmp/%FF/x")!, URL(string: "file:///private/tmp/%C0%AE%C0%AE/x")!, URL(string: "file:///private/tmp/a?b=../c")!,
            URL(fileURLWithPath: "/tmp/a\0/../b"), folder.appendingPathComponent("a\0b"), folder.appendingPathComponent("../\u{301}escape"),
            URL(string: "%2e%2e/x", relativeTo: folder)!, URL(string: "%CC%81../x", relativeTo: folder)!, URL(string: "a%00b", relativeTo: folder)!,
            URL(string: "x", relativeTo: URL(string: "file:///private/tmp/%CC%81../")!)!, URL(string: "x", relativeTo: URL(string: "file:///private/tmp/%00/")!)!,
            URL(string: "/private/tmp/x", relativeTo: URL(string: "file:///private/tmp/a/../b/")!)!
        ] {
            assertThrows(.invalidConfiguration) { _ = try self.store(url) }
        }
        for name in ["a/\u{301}b", "..\u{301}/\u{301}x", ".\u{301}hidden", "a\0\u{301}b"] {
            assertThrows(.invalidConfiguration) {
                _ = try AtomicProtectedStore<Item>(directory: self.folder, fileName: name, maximumBytes: 10)
            }
        }
        // A percent sign, an accent or a question mark is as good as any other letter.
        for name in ["a%00b", "a%2500b", "a%2F..%2Fb", "100%", "caf\u{E9} \u{1F44D}", "\u{301}escape", "a?b#c"] {
            try store(folder.appendingPathComponent(name).appendingPathComponent("in")).update { _ in Item(words: [name]) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: path(name) + "/in/items.json"), name)
        }
        let encoded = try store(URL(string: folder.absoluteString + "/a%2500b/in")!)
        XCTAssertEqual(try encoded.load().value, Item(words: ["a%00b"]))
        XCTAssertEqual(try store(URL(string: "in", relativeTo: folder.appendingPathComponent("100%", isDirectory: true))!).load().value, Item(words: ["100%"]))
    }

    func testOnlyTheSystemsOwnLinksAreFollowed() throws {
        let name = "trust-seams-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: "/private/tmp/\(name)") }
        try store(URL(fileURLWithPath: "/tmp/\(name)/sub")).update { _ in Item(words: ["a"]) }
        XCTAssertEqual(try store(URL(fileURLWithPath: "/private/tmp/\(name)/sub")).load().value, Item(words: ["a"]))
        for start in ["/tmpfoo", "/varfoo", "/data/var"] {
            XCTAssertNil(try store(URL(fileURLWithPath: "\(start)-\(name)")).load().value)
        }
        XCTAssertEqual(mkdir(path("var"), 0o700), 0)
        try store(folder.appendingPathComponent("var")).update { _ in Item(words: ["b"]) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("var/items.json")))
    }

    func testABusyLockIsGivenUpOn() throws {
        try store().update { _ in Item(words: ["a"]) }
        let other = open(path(".items.json.lock"), O_RDWR)
        XCTAssertEqual(flock(other, LOCK_EX), 0)
        let start = ProcessInfo.processInfo.systemUptime
        for timeout in [0, 0.1] {
            let store = try store(lockTimeout: timeout)
            assertThrows(.lockTimedOut) { _ = try store.load() }
            assertThrows(.lockTimedOut) { try store.update { _ in XCTFail("ran"); return Item(words: []) } }
            assertThrows(.lockTimedOut) { try store.reset() }
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 30)
        close(other)
        XCTAssertEqual(try store(lockTimeout: 5).load().value, Item(words: ["a"]))
        let inside = try store(lockTimeout: 0.05)
        assertThrows(.lockTimedOut) { try inside.update { _ in try inside.load().value ?? Item(words: []) } }
        XCTAssertEqual(try AtomicProtectedStore<Item>(directory: folder, fileName: "a", maximumBytes: 1).lockTimeout, 2)
        for timeout in [Double.nan, .infinity, -1] { assertThrows(.invalidConfiguration) { _ = try self.store(lockTimeout: timeout) } }
    }

    func testTheLockFileStaysAndManyMayMakeItAtOnce() throws {
        for round in 0..<30 {
            let place = folder.appendingPathComponent("round-\(round)/deep")
            let errors = NSMutableArray()
            let errorLock = NSLock()
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                do {
                    try self.store(place).update { Item(words: ($0?.words ?? []) + ["x"]) }
                } catch { errorLock.withLock { errors.add("\(error)") } }
            }
            XCTAssertEqual(errors, [])
            XCTAssertEqual(try store(place).load().value?.words.count, 8)
        }
        try store().update { _ in Item(words: []) }
        var before = stat(), after = stat()
        XCTAssertEqual(lstat(path(".items.json.lock"), &before), 0)
        try store().reset()
        XCTAssertEqual(lstat(path(".items.json.lock"), &after), 0)
        XCTAssertEqual(before.st_ino, after.st_ino)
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
        XCTAssertEqual(largest.maximumBytes, AtomicProtectedStore<Item>.largestAllowedSize)
        assertThrows(.tooLarge) { _ = try largest.load() }
        try small.reset()
        XCTAssertNil(try small.load().value)
    }

    func testNamesAndLimitsThatMakeNoSenseAreRefused() {
        for name in ["", ".", "..", "a/b", "../a", ".hidden", "a\0b", String(repeating: "a", count: 300)] {
            assertThrows(.invalidConfiguration) { _ = try AtomicProtectedStore<Item>(directory: self.folder, fileName: name, maximumBytes: 10) }
        }
        for limit in [0, -1, Int.min] { assertThrows(.invalidConfiguration) { _ = try self.store(maximumBytes: limit) } }
    }

    func testAFailedChangeLeavesTheOldValue() throws {
        struct Stop: Error {}
        let store = try store()
        try store.update { _ in Item(words: ["a"]) }
        XCTAssertThrowsError(try store.update { _ in throw Stop() })
        XCTAssertEqual(try store.load().value, Item(words: ["a"]))
        let numbers = try AtomicProtectedStore<Double>(directory: folder, fileName: "n.json", maximumBytes: 500)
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
