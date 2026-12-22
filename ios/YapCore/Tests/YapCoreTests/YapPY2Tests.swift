import XCTest
@testable import YapCore

/// The tape at the ear, the brief before a meeting, the status light and the spoken split.
final class YapPY2Tests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    /// Every way the two locks and Privacy Mute can stand that is not "all known to be off".
    private let closedGates: [YapPY2Gate] = {
        let states: [Bool?] = [false, true, nil]
        return states.flatMap { privacy in
            states.flatMap { vault in states.map { YapPY2Gate(privacyLockEnabled: privacy, vaultLocked: vault, privacyMuted: $0) } }
        }.filter { $0 != .open }
    }()

    private func assertFast(_ limit: TimeInterval, _ what: String, line: UInt = #line, _ body: () -> Void) {
        // Processor time of this thread: other work on the Mac does not count.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        body()
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        XCTAssertLessThan(seconds, limit, what, line: line)
    }

    private let muted = YapPY2Gate(privacyLockEnabled: false, vaultLocked: false, privacyMuted: true)

    func testOnlyKnownOpenLocksWithoutAMuteAreOpen() {
        XCTAssertEqual(closedGates.count, 26)
        XCTAssertTrue(closedGates.allSatisfy { !$0.isOpen })
        XCTAssertTrue(YapPY2Gate.open.isOpen)
        XCTAssertFalse(YapPY2Gate(nil, privacyMuted: false).isOpen)
        XCTAssertTrue(YapPY2Gate(.unlocked, privacyMuted: false).isOpen)
        XCTAssertFalse(YapPY2Gate(.locked, privacyMuted: false).isOpen)
        for mute in [true, nil] as [Bool?] { XCTAssertFalse(YapPY2Gate(.unlocked, privacyMuted: mute).isOpen) }
    }

    func testPrivacyMuteAloneStopsEverything() {
        for mute in [true, nil] as [Bool?] {
            let gate = YapPY2Gate(.unlocked, privacyMuted: mute)
            let held = tape(.held, at: 1, selection(10, 12), gate: gate)
            XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(held), .blocked(.locked))
            var player = YapLiftToEarSourceTapeEngine()
            _ = player.update(tape(.away, at: 0, selection(10, 12)))
            XCTAssertNotEqual(player.update(tape(.held, at: 1, selection(10, 12))), .none)
            XCTAssertEqual(player.update(tape(.held, at: 2, selection(10, 12), gate: gate)), .stop)

            var context = listening
            context.gate = gate
            var briefs = YapPreMeetingWhisperBriefEngine()
            XCTAssertEqual(briefs.nextBrief(events: [event()], history: [], context: context, now: now), .refuse(.locked))

            let split = YapReceiptSpokenSplitEngine(knownParticipants: ["Maya"]).split(receipt(), segments: said(["split this two ways"]), gate: gate)
            XCTAssertEqual(split, .refused(.locked))
            XCTAssertNil(YapReceiptLineReader.receipt(lines: ["Total 10.00"], capturedAt: now, currencyHint: "USD", gate: gate))
        }
    }

    // MARK: - Lift To Ear

    private let segment = UUID()

    private func selection(
        _ start: Double, _ end: Double?, _ text: String = "", quote: String? = nil, occurrence: Int = 0
    ) -> YapSourceTapeSelection {
        YapSourceTapeSelection(
            segmentID: segment, segmentStart: start, segmentEnd: end, segmentText: text, quote: quote, quoteOccurrence: occurrence
        )
    }

    private func tape(
        _ ear: YapEarSensing, at uptime: TimeInterval = 0, _ selection: YapSourceTapeSelection?, duration: Double = 60,
        route: YapAudioOutputRoute = .builtInSpeaker, gate: YapPY2Gate = .open, call: Bool? = false, dictation: Bool? = false
    ) -> YapSourceTapeInput {
        YapSourceTapeInput(
            ear: ear, selection: selection, audioDuration: duration, route: route, gate: gate, isCallActive: call,
            isDictationActive: dictation, uptime: uptime
        )
    }

    private func window(_ selection: YapSourceTapeSelection, duration: Double = 60) -> [Int]? {
        YapLiftToEarSourceTapeEngine.window(for: selection, audioDuration: duration)
            .map { [$0.startMilliseconds, $0.endMilliseconds] }
    }

    func testTapeIsFiveSecondsWithALeadIn() {
        XCTAssertEqual(window(selection(10, 12)), [9_500, 14_500])
        XCTAssertEqual(window(selection(10, nil)), [9_500, 14_500])
        // 4.6 seconds: the end of it is kept, with a little room behind.
        XCTAssertEqual(window(selection(10, 14.6)), [9_900, 14_900])
        // Exactly five seconds leave no room at either end.
        XCTAssertEqual(window(selection(10, 15)), [10_000, 15_000])
        // Longer than the tape: from its beginning.
        XCTAssertEqual(window(selection(10, 40)), [9_500, 14_500])
    }

    func testTapeStaysInsideTheAudio() {
        XCTAssertEqual(window(selection(0, 1)), [0, 5_000])
        XCTAssertEqual(window(selection(59, 60)), [55_000, 60_000])
        XCTAssertEqual(window(selection(1, 2), duration: 3.2), [0, 3_200])
        XCTAssertEqual(window(selection(3, 99), duration: 7), [2_000, 7_000])
        XCTAssertNil(window(selection(60, 61)))
        for bad in [Double.nan, .infinity, -.infinity, -1, 1e300] {
            XCTAssertNil(window(selection(bad, 5)))
            XCTAssertNil(window(selection(1, 2), duration: bad))
            // An end that makes no sense is no end.
            XCTAssertEqual(window(selection(10, bad)), [9_500, 14_500])
        }
        // An end before the start as well.
        XCTAssertEqual(window(selection(10, 4)), [9_500, 14_500])
    }

    func testEveryTapeIsInsideTheAudioAndExactlyAsLongAsItCanBe() throws {
        for duration in stride(from: 0.5, through: 21, by: 1.7) {
            for start in stride(from: 0.0, to: duration, by: 0.37) {
                for length in [0.0, 0.2, 3, 4.9, 5, 30] {
                    let window = try XCTUnwrap(YapLiftToEarSourceTapeEngine.window(for: selection(start, start + length), audioDuration: duration))
                    XCTAssertGreaterThanOrEqual(window.startMilliseconds, 0)
                    XCTAssertLessThanOrEqual(window.end, duration)
                    XCTAssertEqual(window.durationMilliseconds, min(5_000, Int(duration * 1_000)))
                    XCTAssertLessThanOrEqual(window.startMilliseconds, Int(start * 1_000))
                }
            }
        }
    }

    func testTapeFindsTheQuoteInItsSegment() {
        let text = String(repeating: "a", count: 50) + "we ship on Friday" + String(repeating: "b", count: 33)
        XCTAssertEqual(window(selection(10, 30, text, quote: "We ship on friday")), [19_500, 24_500])
        // Not in there: from the start of the segment.
        XCTAssertEqual(window(selection(10, 30, text, quote: "something else")), [9_500, 14_500])
        let twice = "yes " + String(repeating: "a", count: 92) + " yes"
        XCTAssertEqual(window(selection(10, 30, twice, quote: "yes")), [9_500, 14_500])
        XCTAssertEqual(window(selection(10, 30, twice, quote: "yes", occurrence: 1)), [28_900, 33_900])
        XCTAssertEqual(window(selection(10, 30, twice, quote: "yes", occurrence: 7)), [9_500, 14_500])
    }

    func testTapeFrames() {
        let window = YapSourceTapeWindow(startMilliseconds: 9_500, endMilliseconds: 14_500)
        XCTAssertEqual(window.frames(sampleRate: 16_000), 152_000..<232_000)
        XCTAssertNil(window.frames(sampleRate: 0))
    }

    func testTapeIsBlockedWhenAnythingIsLockedBusyOrUnknown() {
        let quote = selection(10, 12)
        for gate in closedGates {
            XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, quote, gate: gate)), .blocked(.locked))
            // The lock hides why else it would not play.
            XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, nil, gate: gate, call: true)), .blocked(.locked))
        }
        for state in [true, nil] as [Bool?] {
            XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, quote, call: state)), .blocked(.callActive))
            XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, quote, dictation: state)), .blocked(.dictationActive))
        }
        XCTAssertNil(YapLiftToEarSourceTapeEngine.decide(tape(.held, quote, gate: .unknown)).window)
        XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, nil)), .blocked(.nothingSelected))
        XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, quote, duration: 0)), .blocked(.noAudio))
        XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, quote, duration: .nan)), .blocked(.noAudio))
        XCTAssertEqual(YapLiftToEarSourceTapeEngine.decide(tape(.held, quote, duration: 5)), .blocked(.outsideAudio))
    }

    func testTapePrefersTheEarpieceAndNeverALoudspeaker() {
        let expected: [YapAudioOutputRoute: YapSourceTapeRoute] = [
            .builtInSpeaker: .earpiece, .builtInReceiver: .earpiece, .airPods: .headphones,
            .bluetoothHeadphones: .headphones, .wiredHeadphones: .headphones
        ]
        for route in YapAudioOutputRoute.allCases {
            let decision = YapLiftToEarSourceTapeEngine.decide(tape(.held, selection(10, 12), route: route))
            if let output = expected[route] {
                XCTAssertEqual(decision, .ready(YapSourceTapeWindow(startMilliseconds: 9_500, endMilliseconds: 14_500), output))
            } else {
                XCTAssertEqual(decision, .blocked(.routeNotPrivate))
            }
        }
    }

    func testTapePlaysOnALiftPausesAwayAndGoesOn() {
        var engine = YapLiftToEarSourceTapeEngine()
        let quote = selection(10, 12)
        let tapeWindow = YapSourceTapeWindow(startMilliseconds: 9_500, endMilliseconds: 14_500)
        XCTAssertEqual(engine.update(tape(.away, at: 100, quote)), .none)
        XCTAssertEqual(engine.update(tape(.held, at: 101, quote)), .play(tapeWindow, fromMilliseconds: 9_500, .earpiece))
        XCTAssertEqual(engine.finishesAt, 106)
        XCTAssertEqual(engine.update(tape(.held, at: 102, quote, route: .builtInReceiver)), .none)
        XCTAssertEqual(engine.update(tape(.away, at: 103, quote, route: .builtInReceiver)), .pause)
        XCTAssertEqual(engine.state, .paused(tapeWindow, at: 11_500, since: 103))
        // Half a second again, so that the thread is not lost.
        XCTAssertEqual(engine.update(tape(.held, at: 105, quote)), .play(tapeWindow, fromMilliseconds: 11_000, .earpiece))
        XCTAssertEqual(engine.update(tape(.away, at: 106, quote, route: .builtInReceiver)), .pause)
        // Much later it starts over.
        XCTAssertEqual(engine.update(tape(.held, at: 200, quote)), .play(tapeWindow, fromMilliseconds: 9_500, .earpiece))
        XCTAssertEqual(engine.update(tape(.held, at: 205, quote, route: .builtInReceiver)), .stop)
        XCTAssertEqual(engine.state, .finished(tapeWindow))
        // Still at the ear: not again until it is lifted again.
        XCTAssertEqual(engine.update(tape(.held, at: 206, quote)), .none)
        XCTAssertEqual(engine.update(tape(.away, at: 207, quote)), .none)
        XCTAssertEqual(engine.update(tape(.held, at: 208, quote)), .play(tapeWindow, fromMilliseconds: 9_500, .earpiece))
    }

    func testTapePausesWhenTheSensorOrTheEarpieceIsLost() {
        for (ear, route) in [(YapEarSensing.unknown, YapAudioOutputRoute.builtInReceiver), (.held, .builtInSpeaker)] {
            var engine = YapLiftToEarSourceTapeEngine()
            _ = engine.update(tape(.away, at: 0, selection(10, 12)))
            _ = engine.update(tape(.held, at: 1, selection(10, 12)))
            XCTAssertEqual(engine.update(tape(ear, at: 2, selection(10, 12), route: route)), .pause)
        }
    }

    func testTapeStopsAtOnceForALockOrACallAndDoesNotStartByItself() {
        let quote = selection(10, 12)
        let interruptions: [YapSourceTapeInput] = [
            tape(.held, at: 2, quote, gate: .unknown), tape(.held, at: 2, quote, call: true),
            tape(.held, at: 2, quote, dictation: true), tape(.held, at: 2, quote, route: .carAudio), tape(.held, at: 2, nil)
        ]
        for interruption in interruptions {
            var engine = YapLiftToEarSourceTapeEngine()
            _ = engine.update(tape(.away, at: 0, quote))
            _ = engine.update(tape(.held, at: 1, quote))
            XCTAssertEqual(engine.update(interruption), .stop)
            // The call is over, and the iPhone is still where it was during the call.
            XCTAssertEqual(engine.update(tape(.held, at: 3, quote)), .none)
            XCTAssertEqual(engine.update(tape(.away, at: 4, quote)), .none)
            XCTAssertNotEqual(engine.update(tape(.held, at: 5, quote)), .none)
        }
    }

    func testTapeNeedsToSeeTheLift() {
        var engine = YapLiftToEarSourceTapeEngine()
        XCTAssertEqual(engine.update(tape(.held, at: 0, selection(10, 12))), .none)
        XCTAssertEqual(engine.update(tape(.unknown, at: 1, selection(10, 12))), .none)
        XCTAssertEqual(engine.update(tape(.held, at: 2, selection(10, 12))), .none)
        XCTAssertEqual(engine.update(tape(.held, at: .nan, selection(10, 12))), .none)
    }

    func testAnotherQuoteStopsTheOneBeingPlayed() {
        var engine = YapLiftToEarSourceTapeEngine()
        _ = engine.update(tape(.away, at: 0, selection(10, 12)))
        _ = engine.update(tape(.held, at: 1, selection(10, 12)))
        XCTAssertEqual(engine.update(tape(.held, at: 2, selection(30, 32))), .stop)
        XCTAssertEqual(engine.state, .ready(YapSourceTapeWindow(startMilliseconds: 29_500, endMilliseconds: 34_500)))
    }

    func testTapeTimeGrowsWithTheTextOnly() {
        let huge = String(repeating: "a", count: 2_000_000)
        let repeated = String(repeating: "ab ", count: 2_700)
        assertFast(0.5, "a long segment") {
            XCTAssertNotNil(window(selection(10, 30, huge, quote: huge)))
            XCTAssertNotNil(window(selection(10, 30, repeated, quote: "ab", occurrence: 1_000_000)))
        }
    }

    // MARK: - Secrets

    private let secrets = [
        "send the password hunter2", "the Wi-Fi password is sunflower", "OTP 482913", "your code is 4829", "use token ghp_abcdefghijklmnopqrstuv",
        "sk-proj-abcdefghijklmnop1234", "card 4111 1111 1111 1111", "PIN: 4821", "the passcode for the door is 9921",
        // Characters nobody can see, inside the label and inside the value.
        "pass\u{200B}word hunter2", "pass\u{0000}word: hunter2", "pass\u{00AD}word: hunter2", "p\u{2060}assword: hunter2", "pass\u{202E}word: hunter2",
        "pass\u{FE0F}word: hunter2", "pass\u{034F}word: hunter2", "pass\u{180E}word: hunter2", "O\u{200D}TP 482913", "pass\u{0007}word hunter2",
        "OTP 48\u{200B}2913", "gh\u{200B}p_abcdefghijklmnopqrstuv", "id\u{200B}ghp_abcdefghijklmnopqrstuv",
        // Accents piled on, look-alikes, wide letters.
        "p\u{0301}a\u{0301}s\u{0301}s\u{0301}w\u{0301}o\u{0301}r\u{0301}d\u{0301}: hunter2", "pa\u{0336}s\u{0336}s\u{0336}word: hunter2",
        "\u{0440}\u{0430}ssw\u{043E}rd: hunter2", "\u{FF50}\u{FF41}\u{FF53}\u{FF53}\u{FF57}\u{FF4F}\u{FF52}\u{FF44}: hunter2",
        "\u{1D5C9}\u{1D5BA}\u{1D5CC}\u{1D5CC}word: hunter2", "OTP \u{0664}\u{0668}\u{0662}\u{0669}\u{0661}\u{0663}",
        // Broken in two by a tab, a line break, another space, an escape or a mark.
        "pa\tssword: demo", "pa\u{1B}ssword: demo", "O\u{1B}TP 4829", "pa\u{0301}ssword: demo", "p\u{00E1}ssword: demo", "pa\u{00DF}word: demo",
        "Authorization: bearer foo", "pa\nssword: demo", "pa\r\nssword: demo", "pa\u{2028}ssword: demo", "pa\u{0085}ssword: demo",
        "pa\u{7F}ssword: demo", "pa\u{9B}ssword: demo", "pa\u{00A0}ssword: demo", "pa\u{200A}ssword: demo", "pa ssword: demo",
        "pa\tssword\tis\tdemo", "my\tpa\tss\tword\tdemo", "db_pa\tssword\tdemo", "p4\t$$w0rd demo", "pa\t\u{00DF}word\tdemo",
        "O\tTP 4829", "my\tO\tTP\t4829", "O TP 4829", "O\tTP\t48\t29", "P\tIN 4829", "to\tken: demo", "sec\tret: demo", "sec ret\t: demo",
        "be\tarer foobar", "pass\tcode demo", "a\tpi key demo", "author\tization: bearer foo", "p\u{0301}a\u{1B}s\tsword demo", "pa.ssword: demo",
        "to.ken: demo", "s-e-c-r-e-t: demo", "\u{1D18}\u{1D00}ss\u{1D21}\u{1D0F}\u{0280}\u{1D05}: demo", "p\u{0251}ssword: demo",
        // Spelled out.
        "p a s s w o r d is sunflower", "the code is four eight two nine one three", "type four, eight, two, nine",
        // Without a label, but nothing a listener could use.
        "dial 482 913", "meeting ID 891 2345 6789"
    ]

    func testSecretsAreNeverSpoken() {
        for secret in secrets {
            XCTAssertNil(YapPY2SecretScrubber.spoken(secret), secret.debugDescription)
            XCTAssertNil(YapPY2SecretScrubber.spoken("Maya will \(secret)"), secret.debugDescription)
        }
    }

    func testASecretWordBrokenAnywhereIsFound() {
        let breaks = ["\t", "\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2029}", "\u{00A0}", "\u{3000}", "\u{200B}", "\u{0301}", "\u{0}", "\u{1B}", "\u{7F}"]
        for (word, value) in [("password", ": demo"), ("passcode", " demo"), ("OTP", " 4829"), ("token", ": demo"), ("secret", ": demo"), ("bearer", " foobar")] {
            for index in 1..<word.count {
                for mark in breaks {
                    let text = word.prefix(index) + mark + word.dropFirst(index) + value
                    XCTAssertNil(YapPY2SecretScrubber.spoken(String(text)), text.debugDescription)
                    XCTAssertNil(YapPY2SecretScrubber.label(String(text), limit: 40), text.debugDescription)
                }
            }
        }
    }

    func testTabsInOrdinaryTextAreOnlySpaces() {
        XCTAssertEqual(YapPY2SecretScrubber.spoken("Send\tthe deck\nto Ken by Friday"), "Send the deck to Ken by Friday")
        XCTAssertEqual(YapPY2SecretScrubber.label("Green\tCurry\u{00A0}Large", limit: 40), "Green Curry Large")
        for text in ["Give it to Ken: he asked", "Hot potato soup", "Group P in the main hall", "Compass code review", "Bypass the queue"] {
            XCTAssertEqual(YapPY2SecretScrubber.spoken(text), text)
        }
    }

    func testOrdinaryPromisesAreSpoken() {
        for text in [
            "Send the pricing deck by Friday", "Book the room for 12 people", "Review the Q3 plan", "Pay back 250 dollars",
            "Move the launch to March 14 2027", "Compare iOS 26 and iOS 27", "Naïve résumé for Zoë", "प्रस्ताव भेजना", "提案を送る",
            "Đặt phòng họp cho Nguyễn", "One on one with Sam", "Order lunch 🍕 for the team"
        ] {
            XCTAssertEqual(YapPY2SecretScrubber.spoken(text), text)
        }
    }

    func testLinksAreLeftOut() {
        XCTAssertEqual(YapPY2SecretScrubber.spoken("Read https://zoom.us/j/99887?x=abc before we meet"), "Read before we meet")
        for link in [
            "zoom.us/j/99887", "meet.google.com/abc-defg-hij", "abc-defg-hij", "maya@acme.com", "www.acme.com/x", "teams.microsoft.com",
            "zoom\u{200B}.us/j/99", "https%3A%2F%2Fzoom.us", "192.168.1.20:8080"
        ] {
            XCTAssertEqual(YapPY2SecretScrubber.spoken("Join \(link) now"), "Join now", link.debugDescription)
        }
        XCTAssertNil(YapPY2SecretScrubber.spoken("https://zoom.us/j/1"))
        XCTAssertNil(YapPY2SecretScrubber.spoken("zoom dot us slash j slash nine nine"))
    }

    func testScrubbingTakesLinearTime() {
        let limit = YapPY2SecretScrubber.maxBytes
        let hostile = ["a", "a.", "A ", "1 ", "1-", "a@", "password", "pa\tss", "pa ", "o\tt\t", "1\t", "\t", "p.", "\u{0301}", "\u{200B}", "%2F", "four ", "://", "= ", "aA1", "."]
        assertFast(3, "text as long as is read") {
            for piece in hostile {
                let text = String(repeating: piece, count: limit / piece.utf8.count)
                _ = YapPY2SecretScrubber.spoken(text)
                _ = YapPY2SecretScrubber.label(text, limit: 40)
            }
        }
        assertFast(0.5, "text that is too long") {
            for piece in hostile {
                let text = "x" + String(repeating: piece, count: 1_000_000)
                XCTAssertNil(YapPY2SecretScrubber.spoken(text))
                XCTAssertNil(YapPY2SecretScrubber.label(text, limit: 40))
            }
        }
    }

    // MARK: - Whisper Brief

    private let listening = YapWhisperBriefContext(
        route: .airPods, gate: .open, isCallActive: false, isDictationActive: false, focusAllowsBrief: true
    )

    private func event(
        _ id: String = "e1", _ title: String = "Design Review", in seconds: TimeInterval = 110,
        with people: [String] = ["Maya Chen", "Alex Kim"], allDay: Bool = false
    ) -> YapCalendarEventSnapshot {
        let start = now.addingTimeInterval(seconds)
        return YapCalendarEventSnapshot(
            id: id, title: title, startDate: start, endDate: start.addingTimeInterval(1_800), attendeeNames: people, isAllDay: allDay
        )
    }

    private func prior(
        _ daysAgo: Double, with people: [String] = ["Maya Chen"], promises: [YapWhisperPromise] = [], summary: String? = nil
    ) -> YapWhisperPriorMeeting {
        YapWhisperPriorMeeting(date: now.addingTimeInterval(-daysAgo * 86_400), attendeeNames: people, promises: promises, summary: summary)
    }

    private func brief(
        _ events: [YapCalendarEventSnapshot], _ history: [YapWhisperPriorMeeting] = [], owner: [String] = []
    ) -> YapWhisperBrief? {
        let engine = YapPreMeetingWhisperBriefEngine(ownerNames: owner)
        guard case .speak(let brief) = engine.preview(events: events, history: history, context: listening, now: now) else { return nil }
        return brief
    }

    func testBriefSaysWhoIsComingAndWhatIsOpen() throws {
        let said = try XCTUnwrap(brief([event()], [
            prior(7, promises: [
                YapWhisperPromise(text: "Send the pricing deck", owedBy: "You"),
                YapWhisperPromise(text: "Fix the login bug", owedBy: "Alex Kim", isDone: true)
            ], summary: "Launch moved to March")
        ]))
        XCTAssertEqual(said.text, "In two minutes: Design Review, with Maya and Alex. You promised: Send the pricing deck. Last time: Launch moved to March.")
        XCTAssertLessThanOrEqual(said.estimatedSeconds, 12)
        XCTAssertEqual(said.maxDurationSeconds, 12)
    }

    func testBriefNamesPeople() {
        XCTAssertEqual(brief([event("e", "", with: ["Maya Chen", "me@x.com", "Raj Patel"])], owner: ["Raj Patel"])?.text, "In two minutes: your next meeting, with Maya.")
        XCTAssertEqual(brief([event("e", "Sync", with: ["Maya Chen", "Maya Roy"])])?.text, "In two minutes: Sync, with Maya Chen and Maya Roy.")
        XCTAssertEqual(
            brief([event("e", "Sync", with: ["Maya Chen", "Alex Kim", "Sam Lee", "Zoe Fox", "Ben Orr"])])?.text,
            "In two minutes: Sync, with Maya, Alex and 3 others."
        )
        XCTAssertEqual(brief([event("e", "Sync", in: 45)])?.text, "In one minute: Sync, with Maya and Alex.")
    }

    func testBriefOnlyInTheTwoMinutesBefore() {
        var engine = YapPreMeetingWhisperBriefEngine()
        for wait in [-1.0, 0, 120.5, 600] {
            XCTAssertEqual(engine.nextBrief(events: [event(in: wait)], history: [], context: listening, now: now), .refuse(.nothingUpcoming))
        }
        XCTAssertEqual(engine.nextBrief(events: [event(allDay: true)], history: [], context: listening, now: now), .refuse(.nothingUpcoming))
        XCTAssertNotNil(brief([event(in: 120)]))
        XCTAssertNotNil(brief([event(in: 0.5)]))
    }

    func testBriefIsRefusedWhenAnythingIsLockedBusyOrUnknown() {
        func refusal(_ change: (inout YapWhisperBriefContext) -> Void) -> YapWhisperBriefRefusal? {
            var context = listening
            change(&context)
            var engine = YapPreMeetingWhisperBriefEngine()
            guard case .refuse(let reason) = engine.nextBrief(events: [event()], history: [], context: context, now: now) else { return nil }
            // It may still be said when that is over.
            XCTAssertEqual(engine.ledger, YapWhisperBriefLedger())
            XCTAssertEqual(YapPreMeetingWhisperBriefEngine.refusal(for: context), reason)
            return reason
        }
        for gate in closedGates { XCTAssertEqual(refusal { $0.gate = gate }, .locked) }
        for state in [true, nil] as [Bool?] {
            XCTAssertEqual(refusal { $0.isCallActive = state }, .callActive)
            XCTAssertEqual(refusal { $0.isDictationActive = state }, .dictationActive)
        }
        for state in [false, nil] as [Bool?] { XCTAssertEqual(refusal { $0.focusAllowsBrief = state }, .focusActive) }
        for route in YapAudioOutputRoute.allCases {
            XCTAssertEqual(refusal { $0.route = route }, route.isPrivateHeadphones ? nil : .requiresPrivateHeadphones)
        }
    }

    func testAMeetingIsBriefedOnce() throws {
        var engine = YapPreMeetingWhisperBriefEngine()
        guard case .speak = engine.nextBrief(events: [event()], history: [], context: listening, now: now) else { return XCTFail("not said") }
        func again(_ events: YapCalendarEventSnapshot...) -> YapWhisperBriefDecision {
            engine.preview(events: events, history: [], context: listening, now: now)
        }
        XCTAssertEqual(again(event()), .refuse(.alreadyHandled))
        // Moved by a little, and the copy in another calendar.
        XCTAssertEqual(again(event(in: 60)), .refuse(.alreadyHandled))
        XCTAssertEqual(again(event("copy", " design  REVIEW")), .refuse(.alreadyHandled))
        guard case .speak(let other) = again(event(), event("e2", "Standup")) else { return XCTFail("the other one is new") }
        XCTAssertEqual(other.eventID, "e2")

        // Kept between launches, without a title or a name in it.
        let data = try JSONEncoder().encode(engine.ledger)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Design"))
        let restored = YapPreMeetingWhisperBriefEngine(ledger: try JSONDecoder().decode(YapWhisperBriefLedger.self, from: data))
        XCTAssertEqual(restored.preview(events: [event()], history: [], context: listening, now: now), .refuse(.alreadyHandled))

        // Next week's meeting of the same series has the same ID.
        let week: TimeInterval = 7 * 86_400
        guard case .speak = engine.nextBrief(events: [event(in: week + 100)], history: [], context: listening, now: now.addingTimeInterval(week)) else {
            return XCTFail("next week")
        }
    }

    func testADismissedMeetingIsNotBriefed() {
        var engine = YapPreMeetingWhisperBriefEngine()
        engine.dismiss(event(), now: now)
        XCTAssertEqual(engine.nextBrief(events: [event()], history: [], context: listening, now: now), .refuse(.alreadyHandled))
    }

    func testTheLedgerStaysSmall() {
        var ledger = YapWhisperBriefLedger()
        for index in 0..<500 { ledger.note(event("e\(index)", "Meeting \(index)"), now: now) }
        XCTAssertEqual(ledger.entries.count, YapWhisperBriefLedger.limit)
        XCTAssertTrue(ledger.contains(event("e499", "Meeting 499")))
    }

    func testBriefUsesOnlyMeetingsWithTheSamePeople() {
        let text = brief([event()], [
            prior(1, with: ["Sam Lee"], promises: [YapWhisperPromise(text: "Buy the cake", owedBy: "Sam Lee")], summary: "The surprise party"),
            prior(300, promises: [YapWhisperPromise(text: "Ancient history")]),
            prior(-1, promises: [YapWhisperPromise(text: "From the future")])
        ])?.text
        XCTAssertEqual(text, "In two minutes: Design Review, with Maya and Alex.")
    }

    func testAMeetingAloneOrWithNothingSafeIsNotBriefed() {
        XCTAssertNil(brief([event(with: [])]))
        XCTAssertNil(brief([event(with: ["Raj Patel"])], owner: ["Raj Patel"]))
        XCTAssertNil(brief([event(with: ["password hunter2"])]))
    }

    func testNoSecretGetsIntoABrief() {
        for secret in secrets {
            let said = brief([event("e", "Review \(secret)", with: ["Maya Chen", secret])], [
                prior(1, promises: [YapWhisperPromise(text: "Send \(secret)", owedBy: secret), YapWhisperPromise(text: "Send the deck", owedBy: secret)], summary: secret)
            ])?.text
            XCTAssertEqual(said, "In two minutes: your next meeting, with Maya. Still open: Send the deck.", secret.debugDescription)
        }
        XCTAssertEqual(
            brief([event("e", "Sync https://zoom.us/j/99887?pwd=abc", with: ["Maya Chen"])], [prior(1, summary: "Join meet.google.com/abc-defg-hij to plan the offsite")])?.text,
            "In two minutes: Sync, with Maya. Last time: Join to plan the offsite."
        )
    }

    func testASecretCutInTwoIsNotSaid() {
        // Judged whole, not after it is cut to ten words.
        let text = "one two three four five six seven eight nine password hunter2 and more"
        XCTAssertEqual(
            brief([event()], [prior(1, promises: [YapWhisperPromise(text: text)])])?.text, "In two minutes: Design Review, with Maya and Alex."
        )
    }

    func testBriefNeverTakesLongerThanTwelveSeconds() throws {
        let long = "coordinate internationalization infrastructure responsibilities notwithstanding organizational considerations throughout"
        let titles = ["Design Review", long, "四半期の業績見直しと来年度の予算計画に関する全体会議", "Q3 2027 2028 2029"]
        for title in titles {
            let said = try XCTUnwrap(brief([event("e", title, with: ["Bartholomew Featherstonehaugh", "Maximiliana Wolfeschlegelstein"])], [
                prior(1, with: ["Bartholomew Featherstonehaugh"], promises: (0..<9).map { YapWhisperPromise(text: "\(long) \($0)") }, summary: long)
            ]))
            XCTAssertLessThanOrEqual(YapPreMeetingWhisperBriefEngine.seconds(toSay: said.text), 12)
        }
    }

    func testBriefTimeIsBounded() {
        let crowd = (0..<5_000).map { "Person\(String(repeating: "x", count: $0 % 7)) Number" }
        let hostile = String(repeating: "a.", count: 1_000)
        let history = (0..<2_000).map { index in
            prior(Double(index) / 100, with: crowd + ["Maya Chen"], promises: (0..<50).map { YapWhisperPromise(text: hostile + "\($0)") }, summary: hostile)
        }
        assertFast(8, "a huge history") {
            XCTAssertNotNil(brief([event("e", hostile, with: ["Maya Chen"] + crowd)], history))
        }
    }

    func testNothingPrintsWhatWasSaid() {
        let promise = YapWhisperPromise(text: "Buy the ring", owedBy: "Sam")
        let receipt = YapReceipt(capturedAt: now, merchant: "Ring Shop", currencyCode: "USD", totalMinor: 100)
        let spoken = YapReceiptSpokenSegment(speaker: "Sam", text: "Ring", startedAt: now)
        let quote = selection(1, 2, "Ring", quote: "Ring")
        for value in [promise, prior(1, promises: [promise]), receipt, spoken, quote] as [Any] {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                XCTAssertFalse(text.contains("ing Shop") || text.contains("ring") || text.contains("Ring") || text.contains("Sam"), text)
            }
        }
    }

    // MARK: - Status Light

    func testLightTable() {
        // The same table as in the Mac's `HardwareStatusLEDEngineTests`.
        let table: [(YapHardwareLEDInput, String, UInt32?, YapHardwareLEDPattern, String)] = [
            (.init(gate: .open), "idle", nil, .off, "Idle"),
            (.init(isRecording: true, gate: .open), "recording", 0xE5484D, .breathing(periodSeconds: 2.4), "Recording"),
            (.init(isAmbientListening: true, gate: .open), "ambientListening", 0x3EB4A0, .breathing(periodSeconds: 4), "Ambient listening is on"),
            (.init(isMicrophoneMuted: true, gate: .open), "microphoneMuted", 0xF5A623, .solid, "Microphone muted"),
            (.init(isRecording: true, gate: muted), "liveDuringPrivacyMute", 0xE93D82, .breathing(periodSeconds: 2.4), "Microphone is on during Privacy Mute. Recording. Privacy Mute is on"),
            (.init(gate: muted), "privacyMuted", 0xD97706, .solid, "Privacy Mute is on"),
            (.init(gate: .open, thermal: .serious), "overheating", 0xF76B15, .breathing(periodSeconds: 3), "Device is too warm"),
            (.init(gate: .open, batteryPercent: 20), "lowBattery", 0xF0D650, .breathing(periodSeconds: 3.6), "Battery is low"),
            (.init(gate: .unknown), "locked", 0xC2410C, .solid, "Locked for privacy"),
            (.init(gate: .open, isSyncing: true), "syncing", 0x3E8BF5, .breathing(periodSeconds: 2), "Syncing"),
            (.init(gate: .open, isPairedMacActive: true), "pairedMacActive", 0xDCE6F2, .solid, "Paired Mac is active")
        ]
        XCTAssertEqual(Set(table.map(\.1)), Set(YapHardwareLEDState.allCases.map(\.rawValue)))
        for (input, state, rgb, pattern, label) in table {
            let light = YapHardwareStatusLEDEngine.indicator(input)
            XCTAssertEqual(light.state.rawValue, state)
            XCTAssertEqual(light.color, rgb.map { YapHardwareLEDColor($0) })
            XCTAssertEqual(light.pattern, pattern)
            XCTAssertEqual(light.accessibilityLabel, label)
        }
        let lights = table.map { YapHardwareStatusLEDEngine.indicator($0.0) }
        XCTAssertEqual(Set(lights.map(\.symbolName)).count, lights.count)
        XCTAssertEqual(Set(lights.map(\.color)).count, lights.count)
    }

    func testALiveMicrophoneIsNeverHidden() {
        for gate in closedGates + [.open] {
            let light = YapHardwareStatusLEDEngine.indicator(.init(
                isRecording: true, isAmbientListening: true, isMicrophoneMuted: nil, gate: gate, isPairedMacActive: true, isSyncing: true,
                thermal: .critical, batteryPercent: 1
            ))
            let isMuted = gate.privacyMuted == true
            XCTAssertEqual(light.state, isMuted ? .liveDuringPrivacyMute : .recording)
            XCTAssertTrue(light.accessibilityLabel.hasPrefix(
                isMuted ? "Microphone is on during Privacy Mute. Recording. Ambient listening is on. Privacy Mute is on. Device is too warm"
                    : "Recording. Ambient listening is on. Device is too warm. Battery is low"
            ))
            XCTAssertFalse(gate != .open && (light.accessibilityLabel.contains("Mac") || light.accessibilityLabel.contains("Syncing")))
        }
        let muted = YapHardwareStatusLEDEngine.indicator(.init(isRecording: true, isMicrophoneMuted: true, gate: .open))
        XCTAssertEqual(muted.state, .microphoneMuted)
    }

    func testALockHidesTheMacAndSyncing() {
        for gate in closedGates {
            let light = YapHardwareStatusLEDEngine.indicator(.init(gate: gate, isPairedMacActive: true, isSyncing: true))
            let isLocked = gate.privacyLockEnabled != false || gate.vaultLocked != false || gate.privacyMuted == nil
            let labels = [gate.privacyMuted == true ? "Privacy Mute is on" : nil, isLocked ? "Locked for privacy" : nil]
            XCTAssertEqual(light.accessibilityLabel, labels.compactMap { $0 }.joined(separator: ". "))
        }
    }

    func testPrivacyMuteOnTheLight() {
        // Nothing but the mute, and nothing but not knowing about it.
        let unknown = YapPY2Gate(privacyLockEnabled: false, vaultLocked: false, privacyMuted: nil)
        for (gate, state) in [(muted, "privacyMuted"), (unknown, "locked")] {
            let light = YapHardwareStatusLEDEngine.indicator(.init(gate: gate, isPairedMacActive: true, isSyncing: true))
            XCTAssertEqual(light.state.rawValue, state)
            XCTAssertNotNil(light.color)
        }
        // A microphone that is live during it is named, ambient or not. One that is muted is not live.
        for input in [YapHardwareLEDInput(isRecording: true, gate: muted), .init(isAmbientListening: true, isMicrophoneMuted: nil, gate: muted)] {
            XCTAssertEqual(YapHardwareStatusLEDEngine.indicator(input).state, .liveDuringPrivacyMute)
        }
        XCTAssertEqual(YapHardwareStatusLEDEngine.indicator(.init(isRecording: true, isMicrophoneMuted: true, gate: muted)).state, .microphoneMuted)
    }

    func testBatteryAndHeatLimits() {
        func state(_ battery: Int?, charging: Bool = false, _ thermal: YapHardwareLEDInput.Thermal = .nominal) -> YapHardwareLEDState {
            YapHardwareStatusLEDEngine.indicator(.init(gate: .open, thermal: thermal, batteryPercent: battery, isCharging: charging)).state
        }
        XCTAssertEqual([state(20), state(21), state(0), state(-1), state(nil), state(5, charging: true)], [.lowBattery, .idle, .lowBattery, .idle, .idle, .idle])
        XCTAssertEqual([state(nil, .fair), state(nil, .serious), state(5, .critical)], [.idle, .overheating, .overheating])
    }

    func testReduceMotionHoldsTheLightStill() {
        let states: [YapHardwareLEDInput] = [
            .init(isRecording: true, gate: .open), .init(isAmbientListening: true, gate: .open), .init(gate: .open, isSyncing: true),
            .init(gate: .open, thermal: .critical), .init(gate: .open, batteryPercent: 3), .init(gate: .open), .init(gate: .unknown),
            .init(gate: muted), .init(isRecording: true, gate: muted)
        ]
        for input in states {
            var still = input
            still.reducesMotion = true
            let (moving, fixed) = (YapHardwareStatusLEDEngine.indicator(input), YapHardwareStatusLEDEngine.indicator(still))
            XCTAssertEqual(fixed.pattern, moving.color == nil ? .off : .solid)
            XCTAssertEqual([fixed.state.rawValue, fixed.symbolName, fixed.accessibilityLabel], [moving.state.rawValue, moving.symbolName, moving.accessibilityLabel])
            XCTAssertEqual(fixed.color, moving.color)
            XCTAssertEqual(Set((0..<50).map { fixed.level(at: Double($0) * 0.1) }).count, 1)
            for step in 0..<200 where moving.color != nil {
                XCTAssertTrue((0.449...1).contains(moving.level(at: Double(step) * 0.05)))
            }
            if case .breathing(let period) = moving.pattern {
                XCTAssertGreaterThanOrEqual(period, 2)
                XCTAssertEqual(moving.level(at: 0), 1)
                XCTAssertEqual(moving.level(at: period / 2), 0.45, accuracy: 0.001)
                XCTAssertEqual(moving.level(at: .nan), 1)
            }
        }
    }

    // MARK: - Receipt And Speech

    private func receipt(
        _ items: [(String, Int, Int)] = [("Tonkotsu Ramen", 1_650, 1), ("Green Curry", 1_425, 1), ("Gyoza", 800, 1), ("Edamame", 600, 1)],
        tax: Int? = 397, tip: Int? = 900, total: Int? = nil, currency: String? = "USD"
    ) -> YapReceipt {
        let sum = items.reduce(0) { $0 + $1.1 }
        return YapReceipt(
            capturedAt: now, merchant: "Noodle House", currencyCode: currency,
            items: items.map { .init(name: $0.0, amountMinor: $0.1, quantity: $0.2) }, subtotalMinor: sum, taxMinor: tax, tipMinor: tip,
            totalMinor: total ?? sum + (tax ?? 0) + (tip ?? 0)
        )
    }

    private func said(_ texts: [String], by speaker: String? = "You", at offset: TimeInterval = 0) -> [YapReceiptSpokenSegment] {
        texts.enumerated().map { YapReceiptSpokenSegment(speaker: speaker, text: $1, startedAt: now.addingTimeInterval(offset + Double($0))) }
    }

    private func decide(_ texts: String..., of receipt: YapReceipt? = nil, by speaker: String? = "You", trip: [String] = []) -> YapReceiptSplitDecision {
        YapReceiptSpokenSplitEngine(knownParticipants: trip).split(receipt ?? self.receipt(), segments: said(texts, by: speaker), gate: .open)
    }

    private func shares(_ decision: YapReceiptSplitDecision) -> [String: Int] {
        guard case .split(let split) = decision else { return [:] }
        XCTAssertEqual(split.shares.reduce(0) { $0 + $1.amountMinor }, split.totalMinor)
        XCTAssertFalse(split.savedToPhotos)
        return Dictionary(uniqueKeysWithValues: split.shares.map { ($0.participant, $0.amountMinor) })
    }

    private func assumptions(_ decision: YapReceiptSplitDecision) -> Set<YapReceiptSplitAssumption>? {
        guard case .split(let split) = decision else { return nil }
        return split.assumptions
    }

    func testWhoHadWhat() throws {
        let decision = decide("I got the ramen, Maya had the curry, split the appetizers.")
        // 1650 + 700 and 1425 + 700 of 4475, times the total of 5772.
        XCTAssertEqual(shares(decision), ["You": 3_031, "Maya": 2_741])
        guard case .split(let split) = decision else { return XCTFail("\(decision)") }
        XCTAssertEqual(split.shares.map(\.items), [["Tonkotsu Ramen", "Gyoza", "Edamame"], ["Green Curry", "Gyoza", "Edamame"]])
        XCTAssertEqual(split.assumptions, [.categoryGuessed])
        XCTAssertEqual(split.merchant, "Noodle House")
    }

    func testOtherWaysToSayIt() {
        let expected = ["You": 3_031, "Maya": 2_741]
        for texts in [
            ["I got the ramen and Maya had the curry and we split the rest"],
            ["I got the ramen Maya had the curry split the rest"],
            ["I'm having the ramen Maya is having the curry share the rest"],
            ["The ramen is mine the curry is Maya's split the rest"],
            ["I got the ramen; Maya got the curry; the apps are to share"],
            ["The ramen is mine.", "The curry was Maya's.", "Let's share the gyoza and the edamame."],
            ["I'll take the ramen", "Maya's having the curry", "Maya had the curry", "Maya and I shared the gyoza and edamame"],
            ["So I ordered the Tonkotsu ramen, Maya got the green curry, and split everything else between me and Maya"],
            ["I had the ramen. Maya had the curry. I split the gyoza with Maya. Split the edamame evenly."]
        ] {
            let decision = YapReceiptSpokenSplitEngine().split(receipt(), segments: said(texts), gate: .open)
            XCTAssertEqual(shares(decision), expected, "\(texts) \(decision)")
        }
    }

    func testSplitSoManyWays() {
        let ten = receipt([("Pizza", 1_000, 1)], tax: nil, tip: nil)
        XCTAssertEqual(shares(decide("split this three ways", of: ten)), ["You": 334, "Person 2": 333, "Person 3": 333])
        XCTAssertEqual(assumptions(decide("split this three ways", of: ten)), [.peopleNotNamed])
        XCTAssertEqual(shares(decide("Split this three ways", of: ten, trip: ["Maya", "Alex"])), ["You": 334, "Maya": 333, "Alex": 333])
        XCTAssertEqual(assumptions(decide("Split this three ways", of: ten, trip: ["Maya", "Alex"])), [])
        let named = ["You": 334, "Maya": 333, "Alex": 333]
        for text in [
            "split this three ways between me, Maya and Alex", "split the bill between me, Maya, and Alex", "split it with Maya and Alex",
            "can you split this evenly with Maya and Alex?"
        ] {
            XCTAssertEqual(shares(decide(text, of: ten)), named, text)
        }
        XCTAssertEqual(shares(decide("three ways", "split it with Maya and Alex", of: ten)), named)
        for text in ["split it in half", "let's split this fifty fifty", "split it 50/50", "split by two", "Maya and I split it", "me and Maya split this", "split this bill between Maya & me please", "This was amazing. Let's split it, two people."] {
            XCTAssertEqual(shares(decide(text, of: ten, trip: ["Maya"])), ["You": 500, "Maya": 500], text)
        }
        XCTAssertEqual(shares(decide("split it between everyone except Alex", of: ten, trip: ["Maya", "Alex"])), ["You": 500, "Maya": 500])
    }

    func testMoneyIsNeverDividedByAGuess() {
        let refused: [(String, YapReceiptSplitRefusal)] = [
            ("don't split this three ways", .unclear), ("Maya did not have the curry, split the rest", .unclear),
            ("split it sixty forty", .unclear), ("split it 60/40", .unclear), ("split the ramen 70 30", .unclear),
            ("you had the ramen, split the rest", .unclearPerson), ("split it between you and me", .unclearPerson),
            ("split this three, no, four ways", .unclear), ("Maya owes twenty, split this two ways", .unclear),
            ("split this but Maya pays double", .unclear), ("split this three ways between me and Maya", .headcountMismatch),
            ("I had the ramen, Maya had the ramen", .conflicting), ("split this three ways. I had the ramen", .conflicting),
            ("split this three ways. split this four ways", .conflicting), ("split this", .peopleUnknown), ("he had the ramen, split the rest", .unclearPerson),
            ("Maya had the drinks", .ambiguousItem), ("split this with him", .unclearPerson), ("nice weather today", .nothingSaid),
            ("did Maya have the curry?", .nothingSaid), ("I got this", .nothingSaid), ("split this 40 ways", .tooManyPeople)
        ]
        for (text, reason) in refused {
            XCTAssertEqual(decide(text), .refused(reason), text)
        }
        XCTAssertEqual(decide("I had the ramen, split the rest", by: nil), .refused(.unknownSpeaker))
        let two = receipt([("Shoyu Ramen", 1_500, 1), ("Miso Ramen", 1_600, 1)], tax: nil, tip: nil)
        XCTAssertEqual(decide("I had the ramen, Maya had the ramen", of: two), .refused(.ambiguousItem))
        // Once the miso ramen is gone, there is only one left.
        XCTAssertEqual(shares(decide("I had the ramen, Maya had the miso ramen", of: two)), ["You": 1_500, "Maya": 1_600])
    }

    func testTheRestIsOnSomebody() {
        // 1650 and 2825 of 4475, times 5772.
        for text in ["I had the ramen, the rest is on Maya", "I had the ramen. The rest is Maya's", "I had the ramen, the rest is for Maya"] {
            XCTAssertEqual(shares(decide(text)), ["You": 2_128, "Maya": 3_644], text)
        }
        XCTAssertEqual(decide("I had the ramen, Maya had the curry, the rest is complicated"), .refused(.unclear))
        XCTAssertEqual(decide("I had the ramen, Maya owes me for the curry"), .refused(.unclear))
        XCTAssertEqual(shares(decide("I had the ramen, the ramen was delicious, Maya had the curry, split the rest")), ["You": 3_031, "Maya": 2_741])
    }

    func testCorrections() {
        XCTAssertEqual(shares(decide("I had the curry", "I had the ramen", "Actually Maya had the curry", "split the rest")), ["You": 3_031, "Maya": 2_741])
        XCTAssertEqual(shares(decide("Split this three ways.", "No wait.", "Split it in half.", of: receipt([("Pizza", 1_000, 1)], tax: nil, tip: nil), trip: ["Maya"])), ["You": 500, "Maya": 500])
        XCTAssertEqual(decide("Split this three ways.", "Actually, four."), .refused(.unclear))
    }

    func testASplitThatIsTakenBackIsNotMade() {
        for after in [
            "No, don't.", "Scratch that.", "No.", "No", "Nope.", "Never mind.", "Nevermind.", "Cancel.", "Cancel that.", "Forget it.", "Forget about it.",
            "Don't.", "Don’t do that.", "Do not.", "Please don't.", "Let's not.", "Not now.", "Oh wait, no.", "Wait.", "Hold on.", "Actually no.",
            "Actually.", "Sorry, no.", "Undo that.", "Strike that.", "On second thought.", "I changed my mind.", "Take that back.", "No?", "No way.", "Stop.",
            "Actually I got this.", "NO!", "No thanks.", "That's wrong.", "That's not right.", "That isn't right.", "We shouldn't.", "Scrap that.",
            "I'd rather not.", "Not like that."
        ] {
            for texts in [["Split this two ways. \(after)"], ["Split this two ways.", after], ["Split this two ways.", "Nice.", after, "Good food."]] {
                let decision = YapReceiptSpokenSplitEngine(knownParticipants: ["Maya"]).split(receipt(), segments: said(texts), gate: .open)
                XCTAssertEqual(decision, .refused(.canceled), "\(texts)")
            }
            XCTAssertEqual(decide("I had the ramen, Maya had the curry, split the rest. \(after)"), .refused(.canceled), after)
        }
        // In one breath, and by somebody else.
        for text in ["Split this two ways, no, don't", "split this two ways no don't", "split this two ways, scratch that", "split this two ways scratch that",
                     "split this two ways, no", "split this two ways no", "split this two ways never mind", "split this two ways, cancel that", "split this two ways, wait"] {
            guard case .refused = decide(text, trip: ["Maya"]) else { XCTFail(text); continue }
        }
        let others = said(["Split this two ways."]) + said(["No."], by: "Maya", at: 5) + said(["No."], by: nil, at: 6)
        XCTAssertEqual(YapReceiptSpokenSplitEngine(knownParticipants: ["Maya"]).split(receipt(), segments: others, gate: .open), .refused(.canceled))
        // Something that is not on the receipt is no new split.
        XCTAssertEqual(decide("Split this two ways. Scratch that. Maya had the lasagna.", trip: ["Maya"]), .refused(.canceled))
    }

    func testASplitSaidAgainAfterItWasTakenBackCounts() {
        let half = ["You": 2_886, "Maya": 2_886]
        for text in [
            "Split this three ways. Scratch that. Split it two ways.", "Split this three ways. No. Two ways.", "I had the ramen. Never mind. Split this two ways.",
            "Split this three ways. Scratch that, split it in half.", "Split this three ways, no. Split it two ways.", "No. Split this two ways.",
            "Split this three ways. Cancel that, split it two ways."
        ] {
            XCTAssertEqual(shares(decide(text, trip: ["Maya"])), half, text)
        }
        // Agreeing, or talking about something else, takes nothing back.
        for after in ["No problem.", "No worries.", "Can't wait!", "I have no cash.", "Don't forget the tip.", "Don't worry about it.", "Did you cancel the taxi?", "Thanks."] {
            XCTAssertEqual(shares(decide("Split this two ways. \(after)", trip: ["Maya"])), half, after)
        }
        XCTAssertEqual(shares(decide("Split the rest, Maya had the curry, I had the ramen, no egg")), ["You": 3_031, "Maya": 2_741])
    }

    func testACorrectionReplacesWhatItIsAboutOrIsRefused() {
        let expected = ["You": 3_031, "Maya": 2_741]
        for text in [
            "I had the gyoza. No, I had the ramen. Maya had the curry. Split the rest.", "I had the gyoza. No wait. I had the ramen. Maya had the curry. Split the rest.",
            "I had the gyoza. Scratch that. I had the ramen, Maya had the curry, split the rest.", "I had the curry. No, Maya had the curry. I had the ramen. Split the rest.",
            "Split this two ways. No. I had the ramen, Maya had the curry, split the rest."
        ] {
            XCTAssertEqual(shares(decide(text)), expected, text)
        }
        // Which of it was wrong, or whether any was, is not said.
        for text in [
            "I had the ramen, scratch that, Maya had the curry, split the rest", "I had the ramen. No, Maya had the curry. Split the rest.",
            "I had the ramen. Maya had the curry. Scratch that. Maya had the gyoza. Split the rest.", "I had the ramen. Wait. Maya had the curry. Split the rest.",
            "I had the ramen. Maya had the curry. Actually, I had the gyoza. Split the rest."
        ] {
            XCTAssertEqual(decide(text), .refused(.unclear), text)
        }
        XCTAssertEqual(shares(decide("Maya had the curry. I had the ramen, no egg. Split the rest.")), expected)
    }

    func testNamesWithASecretInThemAreNotInASplit() throws {
        for secret in ["password: demo", "pa\tssword: demo", "pa\u{1B}ssword: demo", "O\u{1B}TP 4829", "4111 1111 1111 1111", String(repeating: "x", count: 5_000)] {
            // Still two people, so that the user does not pay for both.
            guard case .split(let split) = decide("Split this two ways", trip: [secret]) else { XCTFail(secret); continue }
            XCTAssertEqual(split.shares.map(\.participant), ["You", "Person 2"])
            XCTAssertEqual(split.shares.map(\.amountMinor), [2_886, 2_886])
            XCTAssertEqual(split.assumptions, [.peopleNotNamed])
            XCTAssertTrue(split.needsConfirmation)
            XCTAssertEqual(split.makeExpense(payer: "You", date: now).participants, ["You", "Person 2"])
            // Somebody else is called that already.
            guard case .split(let three) = decide("Split this evenly", trip: ["Person 3", secret]) else { XCTFail(secret); continue }
            XCTAssertEqual(three.shares.map(\.participant), ["You", "Person 3", "Person 4"])
            // Nor when it is the one who speaks.
            XCTAssertEqual(decide("I had the ramen, split the rest", by: secret, trip: ["Maya"]), .refused(.unknownSpeaker))
        }
        XCTAssertEqual(decide("The password is Hunter and Maya had the curry"), .refused(.unclear))
        XCTAssertEqual(decide("Split this", trip: Array(repeating: "Maya", count: 201)), .refused(.tooManyPeople))
    }

    func testIIsWhoeverSaidIt() {
        let texts = [
            YapReceiptSpokenSegment(speaker: "Maya", text: "I had the curry", startedAt: now),
            YapReceiptSpokenSegment(speaker: "You", text: "I got the ramen, split the rest", startedAt: now.addingTimeInterval(3))
        ]
        XCTAssertEqual(shares(YapReceiptSpokenSplitEngine().split(receipt(), segments: texts, gate: .open)), ["You": 3_031, "Maya": 2_741])
        let turns = ["Speaker 2", "unknown", " "].map { YapReceiptSpokenSegment(turn: YapTranscriptTurn(speaker: $0, text: "", timestamp: now)).speaker }
        XCTAssertEqual(turns, [nil, nil, nil])
        XCTAssertEqual(YapReceiptSpokenSegment(turn: YapTranscriptTurn(speaker: "Maya", text: "", timestamp: now)).speaker, "Maya")
    }

    func testQuantities() {
        let round = receipt([("Asahi Beer", 2_800, 4), ("Gyoza", 900, 1)], tax: nil, tip: nil)
        XCTAssertEqual(shares(decide("Maya had two beers, I had two beers, split the gyoza", of: round)), ["You": 1_850, "Maya": 1_850])
        XCTAssertEqual(shares(decide("Maya had a beer, I had three beers, I had the gyoza", of: round)), ["You": 3_000, "Maya": 700])
        XCTAssertEqual(shares(decide("Maya and I had a beer, Maya had two beers, I had the gyoza", of: round)), ["You": 1_600, "Maya": 2_100])
        XCTAssertEqual(decide("Maya had five beers, split the rest", of: round), .refused(.conflicting))
        let mac = receipt([("Mac & Cheese", 1_200, 1), ("Salad", 900, 1)], tax: nil, tip: nil)
        XCTAssertEqual(shares(decide("Maya had the mac and cheese, I had the salad", of: mac)), ["You": 900, "Maya": 1_200])
    }

    func testAssumptionsAreShown() {
        XCTAssertEqual(assumptions(decide("I got the ramen, Maya had the curry")), [.unclaimedItemsShared])
        XCTAssertEqual(assumptions(decide("I got the ramen, Maya had the curry, Maya had the lasagna, split the rest")), [.claimNotOnReceipt])
        XCTAssertEqual(assumptions(decide("I got the ramen, Zoe had the curry, split the rest", trip: ["Maya"])), [.newPerson])
        XCTAssertEqual(assumptions(decide("I got the ramen, Maya had the curry, split the rest", trip: ["Maya", "Alex"])), [.onlyNamedPeople])
        XCTAssertEqual(assumptions(decide("I got the volcano ramen, Maya had the curry, split the rest")), [.itemGuessed])
    }

    func testOnlyTwentySecondsAroundThePhotoCount() {
        for (offset, counts) in [(-20.0, true), (20, true), (-20.01, false), (20.01, false), (3_600, false)] {
            let decision = YapReceiptSpokenSplitEngine(knownParticipants: ["Maya"]).split(receipt(), segments: said(["split this"], at: offset), gate: .open)
            XCTAssertEqual(decision == .refused(.nothingSaid), !counts, "\(offset)")
        }
    }

    func testReceiptIsRefusedWhileLocked() {
        for gate in closedGates {
            XCTAssertEqual(YapReceiptSpokenSplitEngine(knownParticipants: ["Maya"]).split(receipt(), segments: said(["split this"]), gate: gate), .refused(.locked))
            XCTAssertNil(YapReceiptLineReader.receipt(lines: ["Total 10.00"], capturedAt: now, currencyHint: "USD", gate: gate))
        }
    }

    func testReceiptsThatCannotBeDivided() {
        let items = "I had the ramen, split the rest"
        XCTAssertEqual(decide(items, of: receipt(total: 9_999), trip: ["Maya"]), .refused(.receiptDoesNotAddUp))
        // Equal parts need only the total.
        XCTAssertEqual(shares(decide("split this two ways", of: receipt(total: 9_999), trip: ["Maya"])), ["You": 5_000, "Maya": 4_999])
        for total in [0, -5, Int.max, Int.min] { XCTAssertEqual(decide(items, of: receipt(total: total)), .refused(.invalidAmount)) }
        XCTAssertEqual(decide(items, of: receipt(currency: nil)), .refused(.unknownCurrency))
        XCTAssertEqual(decide(items, of: receipt(currency: "XXX")), .refused(.unknownCurrency))
        XCTAssertEqual(decide(items, of: YapReceipt(capturedAt: now, currencyCode: "USD", totalMinor: nil)), .refused(.noTotal))
        XCTAssertEqual(decide(items, of: YapReceipt(capturedAt: now, currencyCode: "USD", items: [.init(name: "Ramen", amountMinor: .max), .init(name: "Tea", amountMinor: .max)], totalMinor: 5), trip: ["Maya"]), .refused(.receiptDoesNotAddUp))
    }

    func testEveryCentIsAccountedFor() throws {
        // Always the same numbers, so that a failure can be repeated.
        struct Steps: RandomNumberGenerator {
            var state: UInt64 = 42
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state ^ (state >> 29)
            }
        }
        var random = Steps()
        for round in 0..<150 {
            let names = ["Ramen", "Curry", "Gyoza", "Salad", "Tofu"]
            let items = names.map { ($0, Int.random(in: 0...9_999, using: &random), Int.random(in: 1...3, using: &random)) } + [("Tea", 1, 1)]
            let bill = receipt(items, tax: .random(in: 0...999, using: &random), tip: .random(in: 0...999, using: &random))
            let engine = YapReceiptSpokenSplitEngine(knownParticipants: ["Maya", "Alex", "Sam", "Zoe", "Ben", "Kim"], roundingTurn: round)
            let spoken = said(["Maya had the ramen", "Alex and Sam shared the curry", "split the salad", "Zoe, Ben and I shared the gyoza"])
            let decision = engine.split(bill, segments: spoken, gate: .open)
            guard case .split(let split) = decision else { return XCTFail("\(decision)") }
            XCTAssertEqual(split.shares.reduce(0) { $0 + $1.amountMinor }, bill.totalMinor)
            XCTAssertTrue(split.shares.allSatisfy { $0.amountMinor >= 0 })
        }
    }

    func testSplitGoesIntoATrip() throws {
        guard case .split(let split) = decide("I got the ramen, Maya had the curry, split the rest", trip: ["Maya"]) else { return XCTFail("no split") }
        var ledger = try YapTripLedger(name: "Tokyo", baseCurrency: "USD", participants: ["You", "Maya"])
        try ledger.addExpense(split.makeExpense(payer: "You", date: now))
        XCTAssertEqual(try ledger.netBalances(), ["You": 2_741, "Maya": -2_741])
    }

    func testCardNumbersAndSecretsAreNotInASplit() {
        for bad in ["VISA 4111 1111 1111 1111", "Wi-Fi password: sunflower", "4111\u{200B}111111111111 shop", "Token ghp_abcdefghijklmnopqrstuv"] {
            var bill = receipt([(bad, 1_000, 1), ("Tea", 500, 1)], tax: nil, tip: nil)
            bill.merchant = bad
            guard case .split(let split) = decide("I had the tea, split the rest", of: bill, trip: ["Maya"]) else { XCTFail(bad); continue }
            XCTAssertNil(split.merchant)
            XCTAssertEqual(split.shares.map(\.items), [["Item 1", "Tea"], ["Item 1"]])
            XCTAssertEqual(split.makeExpense(payer: "You", date: now).title, "Receipt")
        }
        XCTAssertEqual(YapPY2SecretScrubber.label("Shop 5551234567", limit: 40), "Shop")
    }

    // MARK: - Reading A Receipt

    private func read(_ lines: [String], hint: String? = nil) -> YapReceipt? {
        YapReceiptLineReader.receipt(lines: lines, capturedAt: now, currencyHint: hint, gate: .open)
    }

    func testReadsAReceipt() throws {
        let bill = try XCTUnwrap(read([
            "NOODLE HOUSE", "12 Main Street", "Table 7", "Tonkotsu Ramen $16.50", "Green Curry   $14.25", "2 x Asahi Beer $14.00", "Subtotal $44.75",
            "Sales Tax 8.875% $3.97", "Tip $9.00", "TOTAL $57.72", "VISA **** 1234 $57.72", "Auth 482913", "Suggested tip 20% $8.95"
        ]))
        XCTAssertEqual(bill.merchant, "NOODLE HOUSE")
        XCTAssertEqual(bill.currencyCode, "USD")
        XCTAssertEqual(bill.items, [.init(name: "Tonkotsu Ramen", amountMinor: 1_650), .init(name: "Green Curry", amountMinor: 1_425), .init(name: "Asahi Beer", amountMinor: 1_400, quantity: 2)])
        XCTAssertEqual([bill.subtotalMinor, bill.taxMinor, bill.tipMinor, bill.totalMinor], [4_475, 397, 900, 5_772])
        XCTAssertFalse(bill.savedToPhotos)
        XCTAssertEqual(shares(decide("I got the ramen, Maya had the curry, split the beers", of: bill)), ["You": 3_031, "Maya": 2_741])
    }

    func testSecretsAreNotReadOffAReceipt() {
        for secret in ["pa\tssword: demo", "pa\u{1B}ssword: demo", "O\u{1B}TP 4829", "pa\u{0301}ssword: demo"] {
            let bill = read([secret, "\(secret) $3.00", "Tea $1.00", "Total $4.00"])
            XCTAssertNil(bill?.merchant)
            XCTAssertEqual(bill?.items.map(\.name), ["", "Tea"])
            XCTAssertEqual(bill?.totalMinor, 400)
        }
        XCTAssertNil(read(["Wi-Fi password:", "sunflower", "Tea $1.00", "Total $1.00"])?.merchant)
        let tabbed = read(["Noodle\tHouse", "Tonkotsu\tRamen\t$16.50", "2\tGreen\tCurry\t$28.50", "Total\t$45.00"])
        XCTAssertEqual(tabbed?.merchant, "Noodle House")
        XCTAssertEqual(tabbed?.items.map(\.name), ["Tonkotsu Ramen", "Green Curry"])
    }

    /// What is below "Wi-Fi password:" is the password, also with an amount behind it.
    func testTheLineBelowASecretHeaderIsNotRead() throws {
        let headers = [
            "Wi-Fi password:", "Password:", "Passcode:", "PIN:", "Access code:", "Door code:", "OTP:", "Token:", "API key:", "Secret:", "Code:",
            "PIN", "Wi-Fi", "Guest password", "PIN code", "PIN code:", "Card PIN:", "WiFi code:", "The Zoom PIN is", "Wi-Fi key:", "Passwort:", "密码:",
            "Wi-Fi: Guest", "PASSWORD =", "Password：",
            // Disguised.
            "pa\tssword:", "pa\u{1B}ssword:", "pa\u{0301}ssword:", "pássword:", "paßword:", "p4$$w0rd:", "P\u{200B}IN:", "P\u{0301}IN:", "P\tIN:",
            "O\u{1B}TP:", "P.I.N.:", "P I N :", "T0ken:", "to.ken:", "Рassword:", "ＰＩＮ：", "D\u{0301}oor code:",
            // With an amount of its own.
            "Wi-Fi password: $0.00", "PIN: $0.00", "PIN : $0.00", "pa\tssword:\t$0.00", "Guest password $0.00",
            // Too long to be judged.
            String(repeating: "x ", count: 300) + "password:"
        ]
        for header in headers {
            for between in [[], ["", "-----", "\u{200B}"], ["$0.00"]] {
                let lines = [header] + between + ["sunflower $3.00", "Tea $1.00", "Total $4.00"]
                let bill = try XCTUnwrap(read(lines), header.debugDescription)
                XCTAssertFalse(everything(in: bill).contains("sunflower"), header.debugDescription)
                XCTAssertNil(bill.merchant, header.debugDescription)
                XCTAssertEqual(bill.items.last?.name, "Tea", header.debugDescription)
                // It still counts, so the others do not pay for it.
                XCTAssertEqual(bill.items.map(\.amountMinor).reduce(0, +), 400, header.debugDescription)
                XCTAssertTrue(bill.addsUp(to: 400), header.debugDescription)
                for speech in ["I had the tea, split the rest", "I had the sunflower, Maya had the tea", "Split this two ways"] {
                    guard case .split(let split) = decide(speech, of: bill, trip: ["Maya"]) else { continue }
                    XCTAssertFalse(everything(in: split).contains("sunflower"), "\(header.debugDescription) \(speech)")
                    XCTAssertEqual(split.shares.map(\.amountMinor).reduce(0, +), 400)
                }
            }
            // Without an amount, it is not the name of the place.
            XCTAssertNil(read([header, "sunflower", "Tea $1.00", "Total $1.00"])?.merchant, header.debugDescription)
        }
        let bill = try XCTUnwrap(read(["Wi-Fi password:", "sunflower $3.00", "Tea $1.00", "Total $4.00"]))
        XCTAssertEqual(bill.items.map(\.name), ["", "Tea"])
        guard case .split(let split) = decide("I had the tea, split the rest", of: bill, trip: ["Maya"]) else { return XCTFail("no split") }
        XCTAssertEqual(split.shares.map(\.items), [["Item 1", "Tea"], ["Item 1"]])
        XCTAssertEqual(split.shares.map(\.amountMinor), [250, 150])
    }

    /// The same for a receipt that did not come from the line reader.
    func testAnItemBelowASecretHeaderIsNotNamed() {
        var bill = receipt([("Wi-Fi password:", 100, 1), ("sunflower", 300, 1), ("Tea", 100, 1)], tax: nil, tip: nil)
        guard case .split(let split) = decide("Split the rest", of: bill, trip: ["Maya"]) else { return XCTFail("no split") }
        XCTAssertEqual(split.shares.first?.items, ["Item 1", "Item 2", "Tea"])
        bill = receipt([("sunflower", 300, 1), ("Tea", 100, 1)], tax: nil, tip: nil)
        bill.merchant = "PIN:"
        guard case .split(let other) = decide("Split the rest", of: bill, trip: ["Maya"]) else { return XCTFail("no split") }
        XCTAssertEqual(other.shares.first?.items, ["Item 1", "Tea"])
    }

    /// Text recognition puts a header that does not fit on two lines.
    func testASecretHeaderOverTwoLinesIsOneHeader() throws {
        let headers = [
            ["Wi-Fi pass", "word:"], ["Wi-Fi pass-", "word:"], ["Wi-Fi pass", "word"], ["Guest Wi-Fi", "password:"], ["Pa", "ssword:"], ["PASS", "CODE"],
            ["Sec", "ret:"], ["To", "ken:"], ["P", "IN:"], ["O", "TP:"], ["API", "key"], ["Access", "code"], ["Door co", "de:"], ["Wi-Fi code", "for guests:"],
            ["Zoom PIN for", "guests:"], ["Zoom PIN", "for guests:"], ["Password for all", "guests:"], ["Wi-Fi: Guest pass", "word:"],
            ["pa\u{0301}", "ssword:"], ["Рa", "ssword:"], ["pa\u{1B}", "ssword:"], ["  Wi-Fi pass \t", "\tword :"],
            ["Wi-Fi pass $0.00", "word: $0.00"], ["Wi-Fi pass", "word : $0.00"], ["Pa $0.00", "ssword:"]
        ]
        for header in headers {
            for gap in [[], ["", "---"], ["$0.00"]] {
                let bill = try XCTUnwrap(read([header[0]] + gap + [header[1]] + gap + ["sunflower $3.00", "Tea $1.00", "Total $4.00"]), "\(header)")
                XCTAssertFalse(everything(in: bill).contains("sunflower"), "\(header)")
                XCTAssertEqual(bill.items.last?.name, "Tea", "\(header)")
                XCTAssertTrue(bill.addsUp(to: 400), "\(header)")
            }
            let named = read(header + ["sunflower", "Tea $1.00", "Total $1.00"])?.merchant
            XCTAssertNotEqual(named, "sunflower", "\(header)")
            // The same as items, which have not been through the line reader.
            for gap in ["", " \t", "---", "\u{200B}", "$0.00"] {
                let items = [(header[0], 0, 1), (gap, 0, 1), (header[1], 0, 1), (gap, 0, 1), ("sunflower", 300, 1), ("Tea", 100, 1)]
                let bill = receipt(items, tax: nil, tip: nil)
                guard case .split(let split) = decide("Split the rest", of: bill, trip: ["Maya"]) else { XCTFail("\(header)"); continue }
                XCTAssertFalse(everything(in: split).contains("sunflower"), "\(header) \(gap.debugDescription)")
                XCTAssertEqual(split.shares.first?.items.suffix(2), ["Item 5", "Tea"], "\(header) \(gap.debugDescription)")
            }
        }
        let bill = try XCTUnwrap(read(["Wi-Fi pass", "word:", "sunflower $3.00", "Tea $1.00", "Total $4.00"]))
        XCTAssertEqual(bill.items.map(\.name), ["", "Tea"])
        XCTAssertNil(bill.merchant)
        // The secret on the second line of the two.
        for lines in [["Wi-Fi pass", "word: sunflower $3.00"], ["Pa", "ssword: sunflower $3.00"], ["Sec", "ret: sunflower $3.00"], ["API", "key: sunflower $3.00"]] {
            XCTAssertEqual(read(lines + ["Tea $1.00", "Total $4.00"])?.items.map(\.name), ["", "Tea"], "\(lines)")
        }
    }

    /// An item with no text in it is not the one that the header is about.
    func testAnEmptyItemDoesNotEndASecretHeader() {
        for empty in ["", " ", "\t\n", "-----", "***", "\u{200B}", ":", "$0.00"] {
            for count in 1...3 {
                let gap = Array(repeating: (empty, 0, 1), count: count)
                var bill = receipt([("Wi-Fi password:", 0, 1)] + gap + [("sunflower", 300, 1), ("Tea", 100, 1)], tax: nil, tip: nil)
                guard case .split(let split) = decide("Split the rest", of: bill, trip: ["Maya"]) else { XCTFail(empty.debugDescription); continue }
                XCTAssertFalse(everything(in: split).contains("sunflower"), empty.debugDescription)
                XCTAssertEqual(split.shares.first?.items.suffix(2), ["Item \(count + 2)", "Tea"], empty.debugDescription)
                XCTAssertEqual(split.shares.map(\.amountMinor), [200, 200])
                bill = receipt(gap + [("sunflower", 300, 1), ("Tea", 100, 1)], tax: nil, tip: nil)
                bill.merchant = "Wi-Fi password:"
                guard case .split(let other) = decide("Split the rest", of: bill, trip: ["Maya"]) else { XCTFail(empty.debugDescription); continue }
                XCTAssertFalse(everything(in: other).contains("sunflower"), empty.debugDescription)
            }
        }
    }

    /// "USD 0.00" is as much of an amount as "$0.00", and is not what a header is about.
    func testAnAmountWithACurrencyCodeDoesNotEndASecretHeader() throws {
        let bill = try XCTUnwrap(read(["Wi-Fi password:", "USD 0.00", "sunflower $3.00", "Tea $1.00", "Total $4.00"], hint: "USD"))
        XCTAssertEqual(bill.items.map(\.name), ["", "Tea"])
        XCTAssertEqual(bill.items.map(\.amountMinor), [300, 100])
        XCTAssertTrue(bill.addsUp(to: 400))

        var amounts = [
            "US$ 0.00", "CA$ 0.00", "US$0.00", "HK$0.00", "US $0.00", "US $ 0.00", "U.S.$ 0.00", "Cdn$ 0.00", "USD $0.00", "USD$0.00", "$0.00 USD",
            "USD0.00", "0.00USD", "0.00 US$", "0.00 US $", "EUR 12,50", "GBP 1.50", "EUR 1.234,50", "usd 0.00", "Euro 0.00", "0.00 US dollars", "Rs. 0.00",
            "-USD 3.00", "USD -3.00", "-3.00 USD", "USD 3.00-", "(USD 3.00)", "USD (3.00)", "- USD 3.00", "-US$3.00", "USD: 0.00", "* USD 0.00 *",
            "USD", "US$", "USD 0", "¥0", "JPY 300", "KWD 0.000", "0.0", "0", "1", "2 x", "x2", "USD 0.00 A", "A USD 0.00", "A $0.00", "RON 0.00", "0.00 Kč",
            // With a tax letter.
            "USD 0.00A", "$0.00A", "0.00A", "€ 0,00 T", "EUR 0.00*", "CAD 0.00 N", "0.00 TX", "0.00TX", "$0.00 NT", "0.00 USD A", "0.00€A", "(0.00)", "0.00*",
            "0.00 USDA", "0.00EURA", "0.00 U.S. dollarsA", "0.00 kr.TX", "U.S. 0.00", "0.00P", "USD 0.00R", "$0.00 T1", "T$0.00", "T0.00", "$0.00 CR", "$0.00 TAX", "$0.00 (A)", "0.00 each",
            "USD " + String(repeating: ".", count: 90) + " 0.00", "﷼ 0.00", "د.إ 0.00", "0.00 лв", "Ft 0,00",
            "0.00 #", "$0.00 T F", "¥0A", "2 x 0.00 A", "usd 0.00a",
            // In any case, with dots, and by name.
            "ron 0.00", "Ron 0.00", "0.00ron", "0.00 U.S. dollars", "0.00 U.S.A. dollars", "0.00 U. S. dollars", "0.00 U.K. pounds", "0.00 C.A. dollars",
            "N.Z. $0.00", "H.K.$ 0.00", "A.U. dollars 0.00", "S.G. dollars 0.00", "E.U. euros 0.00", "U.S.D. 0.00", "$US 0.00", "0.00 $ CAN", "Fr. 0.00", "Kr. 0.00",
            "Sh. 0.00", "Rs.0.00", "0.00 Jamaican dollars", "0.00 Romanian Leu", "0円",
            // Other digits, points and minus signs, and an O for a zero.
            "USD ٠٫٠٠", "٠٫٠٠", "USD ۰٫۰۰", "₹ ०.००", "¥ ０.００", "¥０．００", "USD ١٬٢٣٤٫٥٠", "USD −3.00", "–USD 3.00", "USD —3.00", "$O.OO", "USD O.0O",
            "USD\t0.00", "U\u{200B}SD 0.00", "ＵＳＤ ０.００", "U\u{0301}SD 0.00"
        ]
        for code in ["USD", "EUR", "GBP", "CAD", "AUD", "CHF", "JPY", "INR", "CNY", "HKD", "SGD", "NZD", "MXN", "SEK", "NOK", "DKK", "KRW"] {
            amounts += ["\(code) 0.00", "0.00 \(code)", "\(code) -1.50"]
        }
        for sign in ["US$", "CA$", "A$", "HK$", "S$", "NZ$", "MX$", "NT$", "R$", "CN¥", "€", "£", "₩"] {
            amounts += ["\(sign) 0.00", "\(sign)0.00", "0.00 \(sign)", "-\(sign) 1.50"]
        }
        for amount in amounts {
            for lines in [["Wi-Fi password:", amount], ["Wi-Fi password:", amount, "", amount], ["Wi-Fi pass", amount, "word:", amount], ["PIN: $0.00", amount]] {
                let below = ["sunflower $3.00", "Tea $1.00", "Total $4.00"]
                for hint in ["USD", "JPY", nil] {
                    let bill = read(lines + below, hint: hint)
                    XCTAssertFalse(bill.map(everything(in:))?.contains("sunflower") ?? false, "\(lines) \(hint ?? "-")")
                }
                // The same as items, which have not been through the line reader.
                let items = lines.map { ($0, 0, 1) } + [("sunflower", 300, 1), ("Tea", 100, 1)]
                guard case .split(let split) = decide("Split the rest", of: receipt(items, tax: nil, tip: nil), trip: ["Maya"]) else { XCTFail("\(lines)"); continue }
                XCTAssertFalse(everything(in: split).contains("sunflower"), "\(lines)")
                XCTAssertEqual(split.shares.first?.items.suffix(2), ["Item \(lines.count + 1)", "Tea"], "\(lines)")
                XCTAssertEqual(split.shares.map(\.amountMinor), [200, 200])
            }
        }
    }

    func testOnlyAmountsAreAmounts() {
        for text in ["12A", "Table 12A", "7UP", "1.5L", "4829A", "٤٨٢٩", "0.00 sunflower", "0TP", "0.00 Pa", "0.00 PIN", "US", "IN: 0.00", "0.00 P4$$", "P4$$ $0.00", "Code", "Tea", "Tea USD 3.00", "Table 7", "4829", "482913", "12/21/2026", "555-1234", "P", "P4$$", "pa$$", "PIN", "OTP", "2 Beer", "Total USD 3.00", "", "---"] {
            XCTAssertFalse(YapPY2SecretScrubber.isAmountOnly(text), text)
        }
        // The PIN itself is what the header is about, so the tea keeps its name.
        XCTAssertEqual(read(["PIN:", "4829", "Tea $1.00"])?.items.map(\.name), ["Tea"])
        // The beginning of a header is not an amount because of the "$$" in it.
        XCTAssertEqual(read(["P4$$", "w0rd:", "sunflower $3.00", "Tea $1.00"])?.items.map(\.name), ["", "Tea"])
    }

    /// The letter beside an amount may be a tax letter, or the first of the header below.
    func testALetterBesideAnAmountMayBeginASecretHeader() {
        for header in [["O $0.00", "TP:"], ["USD 0.00 O", "TP:"], ["T $0.00", "oken:"], ["$0.00 S", "ecret:"], ["P $0.00", "IN:"], ["0.00 P", "", "IN:"],
                       ["P4$$ $0.00", "w0rd:"], ["$0.00 S3", "cret:"], ["$0.00P", "IN:"], ["P", "IN: $0.00"], ["PI", "N: $0.00"],
                       ["Pas", "s: $0.00"], ["Pas", "s : $0.00"], ["Pas", "S:$0.00"]] {
            XCTAssertEqual(read(header + ["sunflower $3.00", "Tea $1.00"])?.items.suffix(2).map(\.name), ["", "Tea"], "\(header)")
            let items = header.map { ($0, 0, 1) } + [("sunflower", 300, 1), ("Tea", 100, 1)]
            guard case .split(let split) = decide("Split the rest", of: receipt(items, tax: nil, tip: nil), trip: ["Maya"]) else { XCTFail("\(header)"); continue }
            XCTAssertFalse(everything(in: split).contains("sunflower"), "\(header)")
        }
        XCTAssertEqual(read(["Tea $1.00 T", "0.00 A", "Enamel pin $5.00 T", "Cake $2.00"])?.items.map(\.name), ["Tea", "Enamel pin", "Cake"])
    }

    func testReadsAmountsWithTaxLettersAndOtherDigits() {
        let taxed = read(["Noodle House", "Tea $1.00A", "Cake $2.00 TX", "Pie $3.00*", "Beer 4.00NT", "Total $10.00"])
        XCTAssertEqual(taxed?.items.map(\.name), ["Tea", "Cake", "Pie", "Beer"])
        XCTAssertEqual(taxed?.items.map(\.amountMinor), [100, 200, 300, 400])
        XCTAssertEqual(taxed?.currencyCode, "USD")
        XCTAssertEqual(read(["Tea €1,00A", "Total €1,00A"])?.currencyCode, "EUR")
        XCTAssertEqual(read(["Tea A$1.00", "Total A$1.00"])?.currencyCode, "AUD")
        let arabic = read(["Tea USD ١٬٢٣٤٫٥٠", "Coupon –٠٫٥٠", "Total USD ١٬٢٣٤٫٠٠"])
        XCTAssertEqual(arabic?.items, [.init(name: "Tea", amountMinor: 123_450)])
        XCTAssertEqual(arabic?.discountMinor, 50)
        XCTAssertEqual(arabic?.currencyCode, "USD")
        XCTAssertEqual(arabic?.addsUp(to: 123_400), true)
        // The tax in a total is not an item.
        XCTAssertEqual(read(["Tea $9.00", "Includes $2.00 VAT", "Total $9.00"])?.addsUp(to: 900), true)
        XCTAssertNil(YapReceiptLineReader.amount("12A", exponent: 0))
        XCTAssertEqual(YapReceiptLineReader.amount("¥300A", exponent: 0), 300)
    }

    func testTaxLettersAreReadInAnyCase() throws {
        // Astra's repro, and the same line in every way the letter can be written.
        for flag in ["a", " a", "A", " A", "tx", " tx", "Tx", " Tx", "nt", " nt", "NT", " NT", "g", "h", "ft", " ft", "€a"] {
            let sign = flag.hasPrefix("€") ? "" : "$"
            let receipt = try XCTUnwrap(read(["Tea \(sign)3.00\(flag)", "Total \(sign)3.00\(flag)"]), flag)
            XCTAssertEqual(receipt.items.map(\.name), ["Tea"], flag)
            XCTAssertEqual(receipt.items.map(\.amountMinor), [300], flag)
            XCTAssertEqual(receipt.totalMinor, 300, flag)
            XCTAssertEqual(receipt.currencyCode, sign.isEmpty ? "EUR" : "USD", flag)
        }
        XCTAssertEqual(read(["Tea 3.00a", "Total 3.00a"])?.totalMinor, 300)
        // Units, times and words behind a number are still not tax letters.
        for word in ["19.30h", "1.50g", "3.00ft", "1.50kg", "1.50lbs", "0.75cl", "1.50oz", "7.30pm", "5.00off", "3.00tea", "3.00axe"] {
            XCTAssertNil(YapReceiptLineReader.amount(word, exponent: 2), word)
        }
        for line in ["Tea $3.00 tea", "Tea $3.00 axe", "Tea $3.00 next", "Seat 12a"] {
            XCTAssertEqual(read([line, "Total $3.00a"])?.items.count, 0, line)
        }
        // And a small one does not end a secret header.
        for amount in ["$0.00a", "0.00 tx", "USD 0.00nt"] {
            let receipt = try XCTUnwrap(read(["Wi-Fi password:", amount, "sunflower $3.00a", "Tea $1.00a", "Total $4.00a"]), amount)
            XCTAssertEqual(receipt.items.map(\.name), ["", "Tea"], amount)
            XCTAssertEqual(receipt.totalMinor, 400, amount)
        }
    }

    func testACurrencyCodeInFrontOfAnAmountIsNotAName() {
        let bill = read(["Noodle House", "Tea USD 3.00", "Cake US$ 2.00", "Pie 1.00 USD", "Crown 4.00", "Coupon -USD 1.00", "Total USD 9.00"])
        XCTAssertEqual(bill?.items.map(\.name), ["Tea", "Cake", "Pie", "Crown"])
        XCTAssertEqual(bill?.discountMinor, 100)
        XCTAssertEqual(bill?.currencyCode, "USD")
        XCTAssertEqual(bill?.addsUp(to: 900), true)
        XCTAssertEqual(read(["Tea $1.00", "USD 0.00", "$0.00"])?.items.map(\.name), ["Tea"])
    }

    func testOrdinaryLinesNextToEachOtherAreNotSecretHeaders() {
        for lines in [
            ["NOODLE HOUSE", "12 Main Street"], ["Chef's Secret", "Items:"], ["Key Lime Cafe", "Order 12:"], ["Promo code SAVE", "Items:"],
            ["Enamel pin $5.00", "Extras:"], ["Day pass $5.00", "Drinks:"], ["Wi-Fi $5.00", "Office chair $5.00"], ["Wi-Fi password: demo", "Items:"],
            ["BAR&GRILL", "Table 7"], ["Give to", "Ken"], ["Soup P", "in a bowl $5.00"], ["Order 12:", "Hotspot Wings $5.00"]
        ] {
            let bill = read(lines + ["Sunflower Salad $3.00", "Tea $1.00"], hint: "USD")
            XCTAssertEqual(bill?.items.suffix(2).map(\.name), ["Sunflower Salad", "Tea"], "\(lines)")
        }
        XCTAssertEqual(read(["BAR&GRILL", "2 Burger $9.00"])?.items.map(\.name), ["Burger"])
        for above in ["Table 7", "Deposit 7UP", "Order 12:", "Date: 12/21/2026 19:42", "Tel 555-123-4567"] {
            XCTAssertEqual(read([above, "Enamel pin $9.00", "Tea $1.00"])?.items.map(\.name), ["Enamel pin", "Tea"], above)
        }
    }

    func testOrdinaryLinesAreNotSecretHeaders() {
        for line in [
            "NOODLE HOUSE", "Table 7", "Order 12:", "Items:", "Wi-Fi $5.00", "Enamel pin $5.00", "Arcade token $5.00", "Day pass $5.00", "Chef's Secret $5.00",
            "Wi-Fi password: demo", "Keychain $5.00", "Pineapple: $5.00"
        ] {
            let bill = read([line, "Sunflower Salad $3.00", "Tea $1.00"], hint: "USD")
            XCTAssertEqual(bill?.items.suffix(2).map(\.name), ["Sunflower Salad", "Tea"], line)
        }
    }

    /// Descriptions are private, so the fields are looked at one by one.
    private func everything(in bill: YapReceipt) -> String {
        ([bill.merchant ?? "", bill.currencyCode ?? ""] + bill.items.map(\.name)).joined(separator: "|").lowercased()
    }

    private func everything(in split: YapReceiptSpokenSplit) -> String {
        let expense = split.makeExpense(payer: "You", date: now)
        return ([split.merchant ?? "", split.currencyCode, expense.title] + expense.participants + split.shares.flatMap { [$0.participant] + $0.items })
            .joined(separator: "|").lowercased()
    }

    func testReadsOtherCurrencies() {
        let euro = read(["Café Luna", "Cappuccino 3,50 €", "Kuchen 1.204,50 €", "inkl. MwSt 19% 2,00 €", "Summe EUR 1.208,00"])
        XCTAssertEqual(euro?.currencyCode, "EUR")
        XCTAssertEqual(euro?.totalMinor, 120_800)
        XCTAssertEqual(euro?.addsUp(to: 120_800), true)
        let yen = read(["らーめん ¥1,200", "餃子 ¥450", "Total ¥1,650"])
        XCTAssertEqual(yen?.currencyCode, "JPY")
        XCTAssertEqual(yen?.totalMinor, 1_650)
        XCTAssertEqual(read(["Tea 3.00", "Total 3.00"], hint: "CAD")?.currencyCode, "CAD")
        XCTAssertNil(read(["Tea 3.00", "Total 3.00"])?.currencyCode)
        XCTAssertNil(read(["Tea €3.00", "Total £3.00"], hint: "USD")?.currencyCode)
    }

    func testTotalsThatDisagree() {
        XCTAssertEqual(read(["Tea $3.00", "Total $3.00", "Tip $1.00", "Grand Total $4.00"])?.totalMinor, 4_00)
        XCTAssertNil(read(["Tea $3.00", "Total $5.00", "Total $6.00"])?.totalMinor)
        let reduced = read(["Tea $3.00", "Coupon -$1.00", "Total $2.00"])
        XCTAssertEqual(reduced?.discountMinor, 100)
        XCTAssertEqual(reduced?.addsUp(to: 200), true)
        XCTAssertNil(read(["Tea $3.00", "Total -$3.00"]))
    }

    func testAmounts() {
        let two: [(String, Int?)] = [
            ("12.50", 1_250), ("$1,234.50", 123_450), ("1.234,50€", 123_450), ("-3.00", -300), ("3.00-", -300), ("(3.00)", -300), ("0.05", 5),
            ("12", nil), ("12.5", nil), ("1.234", nil), ("1.234.50", nil), ("12,34.50", nil), ("1/2.50", nil), ("99999999999999999999.00", nil), ("٣.٥٠", 350), ("٣٫٥٠", 350), ("३.५०", 350), ("−3.00", -300), ("3.00A", 300), ("$3.00TX", 300), ("3.00€A", 300), ("3.00Q", nil),
            ("4.00AUD", 400), ("abc3.00", nil), ("A3.00", nil)
        ]
        for (word, amount) in two { XCTAssertEqual(YapReceiptLineReader.amount(word, exponent: 2), amount, word) }
        XCTAssertEqual(YapReceiptLineReader.amount("1,200", exponent: 0), 1_200)
        XCTAssertEqual(YapReceiptLineReader.amount("1.250", exponent: 3), 1_250)
    }

    func testReceiptAndSpeechTakeBoundedTime() {
        let pieces = ["Maya, ", "Maya had ", "split ", "the ramen and ", "three ways ", "a ", "A ", "9 ", "I ", "and ", "the the "]
        let bill = receipt((0..<120).map { ("Ramen Curry Gyoza \($0)", 100, 12) }, tax: nil, tip: nil)
        assertFast(20, "hostile speech") {
            for piece in pieces {
                let text = String(repeating: piece, count: 2_000 / piece.count)
                _ = YapReceiptSpokenSplitEngine(knownParticipants: (0..<39).map { "Maya \($0)" }).split(bill, segments: said(Array(repeating: text, count: 40)), gate: .open)
            }
        }
        assertFast(0.5, "a segment that is too long") {
            XCTAssertEqual(decide(String(repeating: "split ", count: 500_000)), .refused(.unclear))
        }
        for piece in ["a ", "1", "$", "1,", "x", "- ", ".", "USD ", "U.S. ", "0.00A ", "٠٫"] {
            assertFast(5, "hostile receipt \(piece)") {
                _ = read(Array(repeating: String(repeating: piece, count: 510 / piece.utf8.count), count: 200))
                _ = read([String(repeating: piece, count: 1_000_000)])
            }
        }
        assertFast(8, "hostile item names") {
            for piece in ["a ", "x", "pa ", "word:", "- "] {
                let bill = receipt((0..<120).map { _ in (String(repeating: piece, count: 500 / piece.count), 100, 1) }, tax: nil, tip: nil)
                _ = decide("Split this two ways", of: bill)
            }
        }
        XCTAssertNil(read(Array(repeating: "Tea $1.00", count: 201)))
    }
}
