import XCTest
@testable import YapCore

/// Yap next to the rest of iOS: the calendar, whiteboard photos, Focus, Spotlight, files
/// shared to it, and a warm iPhone. Each rule is tested here without the framework it is for.
final class YapEcosystemE1Tests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let us = Locale(identifier: "en_US")
    private let utc = TimeZone(identifier: "UTC")!

    private func minutes(_ count: Double) -> Date {
        now.addingTimeInterval(count * 60)
    }

    // MARK: - Calendar: Which Event

    private let calendar = YapCalendarPrimingEngine(isEnabled: true, isPrivacyLocked: false)

    private func event(
        _ id: String = "event", _ title: String = "Design Review", from start: Double = 0, to end: Double = 30,
        with attendees: [String] = [], allDay: Bool = false
    ) -> YapCalendarEventSnapshot {
        YapCalendarEventSnapshot(
            id: id, title: title, startDate: minutes(start), endDate: minutes(end), attendeeNames: attendees, isAllDay: allDay
        )
    }

    func testAnEventCountsFromTenMinutesBeforeToFiveAfter() {
        let review = event(from: 0, to: 30)
        for (minute, matches) in [(-10.1, false), (-10, true), (0, true), (30, true), (35, true), (35.1, false)] {
            XCTAssertEqual(calendar.activeOrUpcomingEvent(in: [review], at: minutes(minute)) != nil, matches, "\(minute)")
        }
        XCTAssertNil(calendar.activeOrUpcomingEvent(in: [], at: now))
    }

    func testTheEventUnderWayWinsAndGivesWayAtItsEnd() {
        let first = event("first", from: 0, to: 30)
        let second = event("second", from: 30, to: 60)
        func pick(_ minute: Double) -> String? {
            // The order the calendar lists them in makes no difference.
            let picked = calendar.activeOrUpcomingEvent(in: [first, second], at: minutes(minute))?.id
            XCTAssertEqual(picked, calendar.activeOrUpcomingEvent(in: [second, first], at: minutes(minute))?.id)
            return picked
        }
        XCTAssertEqual(pick(22), "first")
        XCTAssertEqual(pick(26), "second", "joined four minutes early")
        XCTAssertEqual(pick(30), "second")
        XCTAssertEqual(pick(32), "second", "under way beats just over")
        // Nearly over, with nothing after it, is still that event.
        XCTAssertEqual(calendar.activeOrUpcomingEvent(in: [first], at: minutes(28))?.id, "first")
        // A call inside a long block is the call.
        XCTAssertEqual(calendar.activeOrUpcomingEvent(in: [event("block", from: -120, to: 240), first], at: minutes(3))?.id, "first")
    }

    func testAnAllDayEventIsOnlyTheLastResort() {
        let offsite = event("offsite", from: -600, to: 840, allDay: true)
        XCTAssertEqual(calendar.activeOrUpcomingEvent(in: [offsite, event("timed", from: 8, to: 30)], at: now)?.id, "timed")
        XCTAssertEqual(calendar.activeOrUpcomingEvent(in: [offsite], at: now)?.id, "offsite")
        // Its window is the day itself.
        XCTAssertNil(calendar.activeOrUpcomingEvent(in: [offsite], at: minutes(-605)))
    }

    func testAnEventThatEndsBeforeItStartsDoesNoHarm() {
        XCTAssertEqual(calendar.activeOrUpcomingEvent(in: [event(from: 0, to: -60)], at: minutes(2))?.id, "event")
        XCTAssertNil(calendar.activeOrUpcomingEvent(in: [event(from: 0, to: -60)], at: minutes(6)))
    }

    func testLockedOrSwitchedOffTheCalendarGivesNothing() {
        let review = event(with: ["Maya Chen"])
        XCTAssertNotNil(calendar.priming(in: [review], at: now))
        for engine in [
            YapCalendarPrimingEngine(isEnabled: true, isPrivacyLocked: true),
            YapCalendarPrimingEngine(isEnabled: false, isPrivacyLocked: false),
            YapCalendarPrimingEngine(isEnabled: false, isPrivacyLocked: true)
        ] {
            XCTAssertNil(engine.activeOrUpcomingEvent(in: [review], at: now))
            XCTAssertNil(engine.priming(in: [review], at: now))
            XCTAssertNil(engine.priming(for: review))
            XCTAssertNil(engine.suggestedTitle(for: review))
            XCTAssertNil(engine.vocabularyTerms(for: review))
        }
    }

    // MARK: - Calendar: Title

    func testTheTitleSaysWhatAndWithWhom() {
        let people = ["Maya Chen", "Alex Rivera", "Sam Okafor", "Priya Nair", "Leo Brandt"]
        func title(_ count: Int) -> String? {
            calendar.suggestedTitle(for: event(with: Array(people.prefix(count))))
        }
        XCTAssertEqual(title(0), "Design Review")
        XCTAssertEqual(title(1), "Design Review · Maya")
        XCTAssertEqual(title(2), "Design Review · Maya & Alex")
        XCTAssertEqual(title(3), "Design Review · Maya, Alex & Sam")
        XCTAssertEqual(title(5), "Design Review · Maya, Alex & 3 others")
        // An all-hands is not titled after two of the forty people invited.
        let crowd = ["Ana", "Ben", "Cal", "Dee", "Eli", "Fay", "Gus"].map { "\($0) Moreno" }
        XCTAssertEqual(calendar.suggestedTitle(for: event(with: crowd)), "Design Review")
        // The user is not named in their own title, and a name is not said twice.
        let mine = YapCalendarPrimingEngine(isEnabled: true, isPrivacyLocked: false, ownerNames: ["Maya Chen"])
        XCTAssertEqual(mine.suggestedTitle(for: event(with: ["maya chen", "Alex Rivera"])), "Design Review · Alex")
        XCTAssertEqual(calendar.suggestedTitle(for: event("e", "1:1 with Maya", with: ["Maya Chen"])), "1:1 with Maya")
        // Two people of one first name are told apart.
        XCTAssertEqual(
            calendar.suggestedTitle(for: event(with: ["Alex Rivera", "Alex Stone"])), "Design Review · Alex Rivera & Alex Stone"
        )
    }

    func testBoilerplateIsTakenOffTheTitle() {
        let cases = [
            "Zoom Meeting: Design Review", "Design Review - Google Meet", "Design Review | Microsoft Teams Meeting",
            "[Zoom] Design Review", "Design Review (via Zoom)", "Design Review https://zoom.us/j/99887766?pwd=abcDEF123",
            "Fwd: Invitation: Design Review", "Zoom Meeting: Zoom Call - Design Review", "Design Review meet.google.com/abc-defg-hij",
            "Design Review on Google Meet", "  Design\n Review  ", "Design Review Meeting ID: 998 877 665",
            "Design Review\nPasscode: 123456", "Design Review a-b.zoom.us/j/1"
        ]
        for raw in cases {
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject(raw), "Design Review", raw)
        }
        for empty in ["Zoom Meeting", "Google Meet", "Maya Chen's Zoom Meeting", "https://zoom.us/j/1", "", " - ", "Zoom Meeting: "] {
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject(empty), "", empty)
        }
        // What a meeting is about stays, though it names a service.
        for kept in ["Google Meet rollout", "Zoom fatigue study", "Teams restructuring", "1:1", "Maya <> Alex", "Q3 planning: budget", "C++ / Rust"] {
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject(kept), kept)
        }
        XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Sync with maya.chen@acme.com"), "Sync with Maya Chen")
        XCTAssertLessThanOrEqual(YapCalendarPrimingEngine.cleanSubject(String(repeating: "roadmap ", count: 80)).count, 60)
        // With nothing left, the people make the title; with nobody either there is none.
        XCTAssertEqual(calendar.suggestedTitle(for: event("e", "Zoom Meeting", with: ["Maya Chen", "Alex Rivera"])), "Maya & Alex")
        XCTAssertNil(calendar.suggestedTitle(for: event("e", "Zoom Meeting")))
        XCTAssertNil(calendar.priming(for: event("e", "Zoom Meeting")))
    }

    func testASecretIsNeverPartOfATitle() {
        for title in [
            "Sync API key: sunflower", "Sync\nAPI key: sunflower", "Sync\r\nPassword:\r\n\r\nsunflower fields", "Sync password: sunflower fields",
            "Sync - password: sunflower fields - Zoom", "Sync Wi-Fi: sunflower", "Sync authorization: bearer sunflowerfields", "Sync secret = sunflower",
            "Sync password sunflower", "Password: sunflower Sync", "Sync https://zoom.us/j/1?pwd=x password: sunflower fields",
            "Sync mongodb://bob:sunflower@acme.com/db", "Sync 4111 1111 1111 1111 sunflower", "Zoom Meeting: API key: sunflower",
            "Sync password: [Zoom] sunflower", "Sync token: sunflower@acme.com",
            "Sync PIN: 1234sunflower", "Sync PIN: 123 456sunflower", "Sync password: 1234,sunflower", "Sync password: 1234-sunflower fields"
        ] {
            let made = calendar.priming(for: event("e", title, with: ["Maya Chen", "Alex Rivera"]))
            let given = ([made?.title ?? ""] + (made?.vocabularyTerms ?? [])).joined(separator: " ").lowercased()
            XCTAssertNotNil(made?.title, title)
            for word in ["sunflower", "fields", "4111"] { XCTAssertFalse(given.contains(word), "\(title) → \(given)") }
        }
        // The people still make a title, and a line without a secret is kept.
        XCTAssertEqual(calendar.suggestedTitle(for: event("e", "Sync API key: sunflower", with: ["Maya Chen", "Alex Rivera"])), "Maya & Alex")
        XCTAssertNil(calendar.suggestedTitle(for: event("e", "Sync API key: sunflower")))
        XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Design Review\nAPI key: sunflower"), "Design Review")
        // A line with a passcode on it goes as a whole, whatever else it says.
        for line in ["Design Review Passcode: 123456", "Design Review (Passcode: 123456) - Zoom", "Design Review PIN 123"] {
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject(line), "", line)
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Launch plan\n" + line), "Launch plan", line)
        }
        XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject(String(repeating: "roadmap ", count: 10_000)), "")
        XCTAssertNil(YapCalendarPersonName(raw: "Password Sunflower"))
    }

    func testALineWithAPasswordOnItIsDroppedWholeFromATitle() {
        for line in [
            "Password: 1234 - 5678", "Password: 1234, 5678", "PIN: 1234 - 5678", "Password: 1234 - sunflower fields", "Passcode: 1234 | 5678",
            "Passcode 1234 / 5678", "Access code: 1234; 5678", "pwd = 1234) 5678", "PIN 1234 · 5678", "Zoom PIN: 1234 - 5678", "Meeting ID: 99 88 77 66 PIN: 1234 - 5678",
            "https://zoom.us/j/1?pwd=abc Password: 1234 - 5678"
        ] {
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Sync\n" + line), "Sync", line)
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject(line + "\r\nSync"), "Sync", line)
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Sync " + line), "", line)
        }
        // A link is taken off, but not a label at the end of one, nor from between a label
        // and its value.
        for lines in ["https://acme.com/Password:\nsunflower fields", "www.acme.com/?pwd=\nsunflower fields", "Password:\nhttps://zoom.us/j/1\nsunflower fields",
                      "https://acme.com/password sunflower fields", "zoom.us/passcode sunflower fields"] {
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Sync\n" + lines), "Sync", lines)
        }
        XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Sync\nhttps://acme.com/agenda:"), "Sync")
    }

    // MARK: - Calendar: Names

    func testAttendeesGiveFullFirstAndLastNamesOnce() {
        let terms = calendar.vocabularyTerms(for: event(with: [
            "Maya Chen", "maya.chen@acme.com", "Chen, Maya", "Dr. Maya R. Chen (Acme) <maya@acme.com>", "MAYA CHEN, PhD", "Alex Rivera"
        ]))
        XCTAssertEqual(terms, ["Maya Chen", "Maya", "Chen", "Alex Rivera", "Alex", "Rivera"])
    }

    func testNamesKeepTheirSpelling() {
        func name(_ raw: String) -> [String?] {
            let person = YapCalendarPersonName(raw: raw)
            return [person?.first, person?.last]
        }
        XCTAssertEqual(name("Vincent van Gogh"), ["Vincent", "van Gogh"])
        XCTAssertEqual(name("siobhán o'brien"), ["Siobhán", "O'Brien"])
        XCTAssertEqual(name("Ian McDonald"), ["Ian", "McDonald"])
        XCTAssertEqual(name("Anne-Marie Dupont"), ["Anne-Marie", "Dupont"])
        XCTAssertEqual(name("李 小龙"), ["李", "小龙"])
        XCTAssertEqual(name("Priya"), ["Priya", nil])
    }

    func testRoomsBotsAndHandlesAreNotNames() {
        for raw in [
            "Conference Room 4B", "Room Everest", "noreply@acme.com", "design-team@acme.com", "mchen@acme.com", "Otter.ai",
            "Fred's Notetaker", "", "   ", "+1 415 555 0100", "resource 12"
        ] {
            XCTAssertNil(YapCalendarPersonName(raw: raw), raw)
        }
    }

    func testANameThatIsAWordIsOnlyGivenInFull() {
        XCTAssertEqual(calendar.vocabularyTerms(for: event(with: ["Will Okafor"])), ["Will Okafor", "Okafor"])
        XCTAssertEqual(calendar.vocabularyTerms(for: event(with: ["Will"])), [])
    }

    func testTheNumberOfNamesIsBounded() {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        let crowd = (0..<300).map { "Q\(letters[$0 / 26 % 26])\(letters[$0 % 26])o Z\(letters[$0 % 26])\(letters[$0 / 26 % 26])u" }
        XCTAssertEqual(calendar.vocabularyTerms(for: event(with: crowd))?.count, YapCalendarPrimingEngine.maxVocabularyTerms)
    }

    // MARK: - Whiteboard

    private let captureID = UUID(uuidString: "3F2504E0-4F89-11D3-9A0C-0305E82C3301")!
    private let meetingID = UUID(uuidString: "6BA7B810-9DAD-11D1-80B4-00C04FD430C8")!
    /// 2027-01-15, 14:15 in UTC.
    private let quarterPastTwo = Date(timeIntervalSince1970: 1_800_022_500)

    private func capture(_ text: String, id: UUID? = nil, at date: Date? = nil, kind: YapVisualMomentKind = .whiteboard) -> YapWhiteboardCapture {
        YapWhiteboardCapture(
            id: id ?? captureID, ocrText: text, capturedAt: date ?? quarterPastTwo, kind: kind,
            meetingID: meetingID, meetingStartedAt: quarterPastTwo.addingTimeInterval(-754)
        )
    }

    private func knowledge(_ capture: YapWhiteboardCapture, locked: Bool = false) -> YapWhiteboardKnowledge {
        YapWhiteboardKnowledgeBridge.knowledge(from: capture, isPrivacyLocked: locked, locale: us, timeZone: utc)
    }

    private func texts(_ text: String) -> [String] {
        knowledge(capture(text)).timeline?.facts.map(\.text) ?? []
    }

    func testAWhiteboardGoesToTheMeetingAndToHeard() throws {
        let result = knowledge(capture("""
        Launch plan
        • Beta ships March 12
        • Budget $120k, 40% spent
        2) QA sign-off: Maya
        → →
        KPI: NPS above 50
        """))
        let timeline = try XCTUnwrap(result.timeline)
        XCTAssertEqual(timeline.meetingID, meetingID)
        XCTAssertEqual(timeline.offsetSeconds, 754)
        XCTAssertEqual(timeline.sourceLabel, "Whiteboard · 2:15 PM")
        XCTAssertEqual(timeline.preview, "Launch plan · Beta ships March 12 · Budget $120k, 40% spent")
        XCTAssertEqual(timeline.facts.map(\.text), [
            "Launch plan", "Beta ships March 12", "Budget $120k, 40% spent", "QA sign-off: Maya", "KPI: NPS above 50"
        ])
        XCTAssertEqual(timeline.facts[1].keywords, ["March 12", "Beta", "ships"])
        XCTAssertEqual(timeline.facts[2].keywords, ["$120k", "40%", "Budget", "spent"])
        XCTAssertTrue(timeline.facts[4].keywords.contains("NPS"))

        XCTAssertEqual(result.heard.map(\.text), timeline.facts.map(\.text))
        XCTAssertTrue(result.heard.allSatisfy { $0.sourceLabel == "Whiteboard · 2:15 PM" && $0.capturedAt == quarterPastTwo })
        XCTAssertEqual(Set(result.heard.map(\.id)).count, result.heard.count)
        XCTAssertTrue(result.heard[1].matches("mar beta"))
        XCTAssertFalse(result.heard[1].matches("budget"))
        XCTAssertFalse(result.heard[1].matches(""))
    }

    func testAPhotoOutsideAMeetingHasNoPlaceInOne() throws {
        let ambient = YapWhiteboardCapture(id: captureID, ocrText: "Ship Friday", capturedAt: quarterPastTwo, kind: .slide)
        let timeline = try XCTUnwrap(knowledge(ambient).timeline)
        XCTAssertNil(timeline.meetingID)
        XCTAssertNil(timeline.offsetSeconds)
        XCTAssertEqual(timeline.sourceLabel, "Slide · 2:15 PM")
        XCTAssertEqual(knowledge(capture("Ship Friday", kind: .dayCover)), .nothing)
    }

    func testPrivacyLockGivesNothingAndClearsHeard() {
        let board = capture("Beta ships March 12")
        XCTAssertEqual(knowledge(board, locked: true), .nothing)
        XCTAssertTrue(YapWhiteboardKnowledgeBridge.facts(from: board, isPrivacyLocked: true).isEmpty)
        let earlier = knowledge(board).heard
        XCTAssertFalse(earlier.isEmpty)
        XCTAssertEqual(YapWhiteboardKnowledgeBridge.mergedHeard(earlier, adding: earlier, isPrivacyLocked: true), [])
    }

    func testSecretsOnAWhiteboardAreLeftOut() {
        for secret in [
            "Password: hunter2", "pw = sunshine", "PASSCODE 4471", "Wi-Fi: AcmeGuest / Welcome2024", "WiFi key Welcome2024",
            "P@ssw0rd: letmein", "API key: abc", "api_key=abcdef", "Bearer abcdefgh12345678", "sk-proj-abcdEFGH1234ijkl",
            "ghp_abcdefghijklmnop1234", "AKIAIOSFODNN7EXAMPLE", "xoxb-1234-abcdefgh", "eyJhbGciOiJIUzI1NiJ9.e30.abc",
            "4111 1111 1111 1111", "4111111111111111", "Amex 3782 822463 10005", "4O12 8888 8888 1881", "CVV 123", "SSN 078-05-1120",
            "PIN: 4471", "Door code 9921", "token = f00", "https://bob:s3cret@host.com", "https://zoom.us/j/1?pwd=a8Xk",
            "WIFI:T:WPA;S:Guest;P:abc;;", "Tr0ub4dor&3", "ABCD-1234-EFGH-5678", "550e8400-e29b-41d4-a716-446655440000",
            "IBAN DE89 3704 0044 0532 0130 00", "GB29NWBK60161331926819", "密码：abc123", "Contraseña: sol", "Mot de passe : soleil",
            "username: admin", "recovery phrase: apple river stone",
            "pass: hunter2", "Pass - sunflower", "WiFi Pass sunflower", "Wi\u{2011}Fi: Guest", "Pa55word: blue", "SSID Acme",
            "DB_PASSWORD=abc", "MY_API_KEY=abc", "Password：blue", "u: admin p: abc", "4111.1111.1111.1111", "4111  1111  1111  1111",
            "Visa 4111111111111111 12/27", "４１１１ １１１１ １１１１ １１１１", "2FA 482 913", "Acct # 12345678", "Alarm: 4471",
            "Safe combo 12-34-56", "Summer2024!", "kJ8$mPq2",
            "Pz8!vR2#xJ4%", "$Pz8vR2xJ4", "Pz!vRx#xJq", "Pz8.vR2:xJ4;q", "hunter22%!", "$ecret99pass",
            "authorization: bearer sunflowerfields", "Authorization: Bearer sunflowerfields", "AUTHORIZATION: BEARER SUNFLOWERFIELDS",
            "authorization=bearer abc", "\"authorization\": \"bearer abc\"", "Authorization: Basic abc", "bearer sunflowerfields", "bearer: sunflowerfields"
        ] {
            XCTAssertTrue(YapSensitiveText.containsSecret(secret), secret)
            XCTAssertEqual(texts("Launch plan\n\(secret)"), ["Launch plan"], secret)
        }
    }

    func testASecretIsFoundNextToItsLabel() {
        for (board, kept) in [
            ("Wi-Fi\nAcmeGuest\nsunflower\nShip on Friday", ["Ship on Friday"]),
            ("Password\nsunflower fields\nShip on Friday", ["Ship on Friday"]),
            ("Wi-Fi: AcmeGuest\nsunflower\nShip on Friday", ["Ship on Friday"]),
            ("Guest Wi-Fi password:\n• sunflower\nShip on Friday", ["Ship on Friday"]),
            ("Ship on Friday\n4111 1111\n1111 1111\n12/27\n123\nLaunch plan", ["Ship on Friday", "Launch plan"]),
            ("4111\n1111\n1111\n1111\nLaunch plan", ["Launch plan"]),
            ("Password:\r\nsunflower fields\r\nShip on Friday", ["Ship on Friday"]),
            ("Password:\rsunflower fields\rShip on Friday", ["Ship on Friday"]),
            ("Password:\n\nsunflower fields\nShip on Friday", ["Ship on Friday"]),
            ("Password:\r\n\r\n  \t\r\n---\r\n•\r\nsunflower fields\r\nShip on Friday", ["Ship on Friday"]),
            ("Wi-Fi\n\nAcmeGuest\n\nsunflower\n\nShip on Friday", ["Ship on Friday"]),
            ("Authorization: Bearer\n\nsunflower fields\nShip on Friday", ["Ship on Friday"]),
            ("4111 1111\r\n\r\n1111 1111\r\nLaunch plan", ["Launch plan"])
        ] {
            XCTAssertEqual(texts(board), kept, board)
            // The filter by itself, as Spotlight uses it.
            XCTAssertEqual(YapSensitiveText.redacted(board), kept.joined(separator: "\n"), board)
        }
        XCTAssertNil(YapSensitiveText.redacted("Password:\r\nsunflower fields"))
        XCTAssertNil(YapSensitiveText.redacted("Password:\n\nsunflower fields"))
        XCTAssertEqual(YapSensitiveText.safeLines(["Launch plan", "", "Ship on Friday"]), ["Launch plan", "", "Ship on Friday"])
    }

    func testALabelWithAnythingInFrontOfItTakesTheLineBelow() throws {
        for label in [
            "Zoom password:", "DB_PASSWORD=", "Zoom passcode :", "Acme passphrase:", "Zoom PIN:", "client.secret=", "GITHUB_TOKEN=", "OpenAI API key:",
            "STRIPE-API-KEY =", "AWS access key:", "Deploy private_key:", "dbPassword:", "githubToken:", "MYSQLPASSWORD=", "ZOOM P@ssw0rd:", "Password for Zoom:",
            "Zoom password", "Zoom password is", "Zoom password: \"", "Zoom password:-", "The new one for the Acme office Zoom password:", "Acme Wi-Fi:", "Zoom：password：",
            String(repeating: "roadmap ", count: 600) + "password:"
        ] {
            for gap in ["\n", "\r\n", "\r", "\n\n", "\r\n\r\n", "\r\n \t\r\n---\r\n"] {
                let text = "Launch plan\r\n" + label + gap + "sunflower fields\r\nShip on Friday"
                XCTAssertEqual(YapSensitiveText.redacted(text), "Launch plan\nShip on Friday", "\(label.suffix(60)) \(gap.debugDescription)")
            }
            let board = "Launch plan\n\(label)\n\nsunflower fields"
            let found = knowledge(capture(board))
            XCTAssertEqual(found.timeline?.facts.map(\.text), ["Launch plan"], label)
            XCTAssertFalse(found.heard.contains { $0.matches("sunflower") }, label)
            var one = meeting(summary: board)
            one.title = board
            for item in spotlight(meetings: [one]).items {
                XCTAssertEqual([item.title, item.contentDescription], ["Launch plan", "Launch plan"], label)
            }
            XCTAssertFalse(calendar.suggestedTitle(for: event("e", "Sync\r\n\(label)\r\n\r\nsunflower fields"))?.contains("sunflower") ?? false, label)
        }
        // A heading about something else takes nothing with it.
        for heading in ["Agenda:", "Launch checklist =", "Login page redesign", "Token budget review", "Compass:", "Spinning:"] {
            XCTAssertEqual(YapSensitiveText.redacted(heading + "\nShip on Friday"), heading + "\nShip on Friday")
        }
    }

    func testAShortBearerTokenIsASecret() {
        for line in [
            "bearer abcdefg", "bearer abc", "Bearer abc", "BEARER ABC", "bEaReR abc", "bearer  abc", "bearer\tabc", "bearer: ab", "bearer=ab", "curl bearer abc",
            "bearer_abc", "bearer \"abc\""
        ] {
            XCTAssertTrue(YapSensitiveText.containsSecret(line), line)
            XCTAssertEqual(YapSensitiveText.redacted("Sync\n" + line), "Sync", line)
            XCTAssertEqual(YapCalendarPrimingEngine.cleanSubject("Sync\n" + line), "Sync", line)
        }
        XCTAssertFalse(YapSensitiveText.containsSecret("Forbearer study"))
    }

    func testOnlyABoundedPartOfATextIsRead() {
        // The line the limit cuts through goes as a whole: half a card number is not
        // recognized as one.
        let filler = String(repeating: "Ship on Friday\n", count: 20)
        let card = "4111 1111 1111 1111"
        for cut in 1..<card.utf8.count {
            let kept = YapSensitiveText.redacted(filler + card, maxBytes: filler.utf8.count + cut)
            XCTAssertEqual(kept, filler.trimmingCharacters(in: .newlines), "\(cut)")
        }
        // Also where it cuts through a character.
        XCTAssertEqual(YapSensitiveText.redacted("Plan\n🚀🚀", maxBytes: 7), "Plan")
        XCTAssertNil(YapSensitiveText.redacted("Launch plan", maxBytes: 0))
        XCTAssertNil(YapSensitiveText.redacted("Launch plan", maxBytes: -1))

        let many = Array(repeating: "Ship on Friday", count: 5_000)
        XCTAssertEqual(YapSensitiveText.safeLines(many).count, YapSensitiveText.maxLines)
        XCTAssertEqual(YapSensitiveText.redacted(many.joined(separator: "\n"))?.components(separatedBy: "\n").count, YapSensitiveText.maxLines)
        let long = Array(repeating: String(repeating: "roadmap ", count: 400), count: 100)
        XCTAssertLessThanOrEqual(YapSensitiveText.redacted(long.joined(separator: "\n"))?.utf8.count ?? 0, YapSensitiveText.maxBytes)
        // A line that is too long to be judged is not let through unjudged.
        XCTAssertNil(YapSensitiveText.redacted(String(repeating: "roadmap ", count: 2_000)))
        XCTAssertTrue(YapSensitiveText.containsSecret(String(repeating: "roadmap ", count: 2_000)))
    }

    /// Processor time, not time on the clock: the Mac may be busy with something else.
    private func processorSeconds(_ work: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        work()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
    }

    func testAHugeTextTakesNoLongerThanABigOne() {
        // 20 MB of card numbers. Unbounded, this would take minutes.
        let cards = String(repeating: "4111 1111 1111 1111\n", count: 1_000_000)
        XCTAssertLessThan(processorSeconds { XCTAssertNil(YapSensitiveText.redacted(cards)) }, 5)
        XCTAssertLessThan(processorSeconds {
            var one = meeting(summary: cards)
            one.title = cards
            one.participants = Array(repeating: cards, count: 20)
            XCTAssertEqual(spotlight(meetings: [one]).items.first?.title, "Meeting")
        }, 5)
        for unit in ["1 ", "a.", "u: ", "a-", "x@", "A1 ", "4111\n"] {
            let hostile = String(repeating: unit, count: 200_000)
            XCTAssertLessThan(processorSeconds { _ = YapSensitiveText.redacted(hostile) }, 5, unit)
        }
    }

    func testNoLineTakesLongToJudge() {
        let long = "a" + String(repeating: "A", count: 3_990) + "!/a"
        let six = Array(repeating: long, count: 6).joined(separator: "\n")
        XCTAssertLessThan(processorSeconds { _ = YapSensitiveText.redacted(six) }, 0.05)
        // Also as short enough lines to be judged.
        let short = "a" + String(repeating: "A", count: 250) + "!/a"
        XCTAssertLessThan(processorSeconds { _ = YapSensitiveText.redacted(Array(repeating: short, count: 6).joined(separator: "\n")) }, 0.05)

        // The most of it that is ever read, and other lines that made a pattern start over
        // at every letter.
        var lines = [String(repeating: long + "\n", count: 1_000)]
        for (start, unit, end) in [
            ("a", "Aa", "!/a"), ("A", "a", "!/a"), ("", "a/", "!"), ("a", "-", "1!x"), ("$1", "1,", "!x"), ("safe", "=", "!"), ("account", " :", "!"), ("combo", "#", "!"),
            ("", "p: ", ""), ("", "aAAAAAAAAAAAAAAA!/a ", ""), ("", "1 ", "!"), ("", "p:", ""), ("", "password ", ""), ("password", ":", "x"), ("", "4111 ", "x"), ("", "a.", "!"), ("", "bearer ", "")
        ] {
            let line = start + String(repeating: unit, count: (3_990 - start.count) / unit.count) + end
            lines.append(String(repeating: line + "\n", count: 16))
        }
        for text in lines {
            XCTAssertLessThan(processorSeconds { _ = YapSensitiveText.redacted(text) }, 0.8, "\(text.prefix(12))…")
            XCTAssertLessThan(processorSeconds { _ = knowledge(capture(text)) }, 0.8, "\(text.prefix(12))…")
        }
        for unit in ["a.", "|", "a@", "-", "x-", "safe=", "zoom ", "a'", "www.", "("] {
            let title = String(repeating: unit, count: 1_990 / unit.count)
            XCTAssertLessThan(processorSeconds { _ = YapCalendarPrimingEngine.cleanSubject(title) }, 0.25, unit)
        }
    }

    func testALongRowWithoutASpaceIsNotKept() {
        XCTAssertFalse(YapSensitiveText.containsSecret("Plan " + String(repeating: "a", count: 256)))
        XCTAssertTrue(YapSensitiveText.containsSecret("Plan " + String(repeating: "a", count: 257)))
        // Not every script puts spaces between words.
        XCTAssertFalse(YapSensitiveText.containsSecret(String(repeating: "会議の計画", count: 100)))
        // It still says what the line below is.
        XCTAssertNil(YapSensitiveText.redacted(String(repeating: "a", count: 600) + " password:\nsunflower fields"))
    }

    func testAProductNameIsReadLikeOne() {
        for name in ["SwiftUI", "UIKit", "iPhone16", "TikTok", "YouTube", "LinkedIn", "iOS18", "ios", "Yap", "Éclair", "iCloudKit", "SWift"] {
            XCTAssertTrue(YapSensitiveText.isProductName(name), name)
        }
        for other in ["", "A", "API", "16", "iPhone160", "i16Phone", "aBcDeFg", "SWiftUI", "Swift-UI", "Swift!", "名前", "a1b"] {
            XCTAssertFalse(YapSensitiveText.isProductName(other), other)
        }
    }

    func testOrdinaryNotesAreNotTakenForSecrets() {
        for line in [
            "Ship v2.4.1 by Friday", "Q3 revenue $1.2M", "Redesign the PIN flow", "Token budget review", "Wi-Fi rollout in May",
            "Call 415-555-0100", "2026-12-21 launch", "OAuth2 migration", "iPhone16 launch", "500 users by 2027",
            "Internationalization", "Growth 40% YoY!", "A/B test #3", "Secret santa on Friday", "Budget $120k/month",
            "1200 1500 1800", "Login page redesign", "Compass redesign", "Hire 3 engineers", "p95 < 200ms",
            "Q1/Q2/Q3/Q4", "MP3/MP4/WAV", "iOS18/iOS26", "Launch@2pm", "Pass rate 98%", "Code freeze: Friday", "Security review",
            "2024 2025 2026 2027", "10 20 30 40 50 60 70 80", "Account managers", "$1.2M-$1.5M", "margin=40.5%", "SwiftUI/UIKit/AppKit", "iPhone16/iPad13", "YouTube/TikTok/LinkedIn", "Key: ship Friday", "GPT-4o vs Claude", "COVID-19 plan"
        ] {
            XCTAssertFalse(YapSensitiveText.containsSecret(line), line)
            XCTAssertEqual(texts(line).count, 1, line)
        }
    }

    func testAPhotoAndHeardAreBounded() {
        let lines = (1...50).map { "Milestone \($0) due March \($0 % 28 + 1)" }.joined(separator: "\n")
        let result = knowledge(capture(lines))
        XCTAssertEqual(result.timeline?.facts.count, YapWhiteboardKnowledgeBridge.maxFacts)
        XCTAssertEqual(result.heard.count, YapWhiteboardKnowledgeBridge.maxHeardPerCapture)
        XCTAssertLessThanOrEqual(texts(String(repeating: "roadmap ", count: 60))[0].count, 120)
        XCTAssertLessThanOrEqual(YapWhiteboardKnowledgeBridge.keywords(in: "one1 two2 " + String(repeating: "word", count: 3) + lines).keywords.count, 8)

        var heard: [YapWhiteboardHeardEntry] = []
        for index in 0..<20 {
            let board = capture(
                (1...6).map { "Item \(index)-\($0) due March \($0)" }.joined(separator: "\n"),
                id: UUID(), at: quarterPastTwo.addingTimeInterval(Double(index))
            )
            heard = YapWhiteboardKnowledgeBridge.mergedHeard(heard, adding: knowledge(board).heard, isPrivacyLocked: false)
        }
        XCTAssertEqual(heard.count, YapWhiteboardKnowledgeBridge.maxHeardEntries)
        XCTAssertEqual(heard.first?.text, "Item 19-1 due March 1", "newest photo first, in the order it was written")

        // However much is asked for, or handed in.
        func entries(_ count: Int) -> [YapWhiteboardHeardEntry] {
            (0..<count).map {
                YapWhiteboardHeardEntry(
                    id: "\($0)", captureID: UUID(), text: "Line \($0)", keywords: [], capturedAt: quarterPastTwo.addingTimeInterval(-Double($0)), sourceLabel: ""
                )
            }
        }
        let flood = entries(200_000)
        for (limit, count) in [(99, 40), (.max, 40), (41, 40), (40, 40), (3, 3), (0, 0), (-1, 0), (.min, 0)] {
            XCTAssertEqual(YapWhiteboardKnowledgeBridge.mergedHeard(heard, adding: entries(60), isPrivacyLocked: false, limit: limit).count, count)
        }
        XCTAssertLessThan(processorSeconds {
            let merged = YapWhiteboardKnowledgeBridge.mergedHeard(flood, adding: flood, isPrivacyLocked: false, limit: 99)
            XCTAssertEqual(merged.map(\.text), flood.prefix(40).map(\.text))
        }, 1)
    }

    func testReadingAPhotoAgainReplacesItsLines() {
        let first = knowledge(capture("Beta ships March 12\nBudget $120k")).heard
        XCTAssertEqual(first, knowledge(capture("Beta ships March 12\nBudget $120k")).heard, "the same ids each time")
        let second = knowledge(capture("Beta ships March 13")).heard
        XCTAssertEqual(
            YapWhiteboardKnowledgeBridge.mergedHeard(first, adding: second, isPrivacyLocked: false).map(\.text), ["Beta ships March 13"]
        )
    }

    // MARK: - Focus

    private func base(
        ambient: Bool = true, mode: YapComputeMode = .automatic, streaming: Bool = true, glow: Bool = true, titles: Bool = false
    ) -> YapFocusBasePreferences {
        YapFocusBasePreferences(
            ambientListeningEnabled: ambient,
            compute: YapComputePreference(mode: mode, thinClientStreamingEnabled: streaming),
            keyboardGlowEnabled: glow, autoTitleFromCalendar: titles
        )
    }

    func testLeavingAFocusGivesTheSettingsBack() {
        let mine = base(mode: .specificMac(meetingID), streaming: false)
        let before = YapFocusFilterState().effective(base: mine)
        for preset in YapFocusFilterPreset.allCases {
            var state = YapFocusFilterState()
            state.enter(preset.profile)
            _ = state.effective(base: mine)
            state.exit()
            XCTAssertEqual(state.effective(base: mine), before, preset.title)
        }
        XCTAssertEqual(before.compute, mine.compute)
        XCTAssertTrue(before.ambientListeningEnabled)
        XCTAssertEqual(mine, base(mode: .specificMac(meetingID), streaming: false))
    }

    func testASettingChangedDuringAFocusIsKept() {
        var mine = base()
        var state = YapFocusFilterState()
        state.enter(YapFocusFilterPreset.sleep.profile)
        mine.ambientListeningEnabled = false
        mine.keyboardGlowEnabled = false
        state.enter(YapFocusFilterPreset.work.profile)
        state.exit()
        XCTAssertFalse(state.effective(base: mine).ambientListeningEnabled)
        XCTAssertFalse(state.effective(base: mine).keyboardGlowEnabled)
    }

    func testWhatThePresetsDo() {
        func during(_ preset: YapFocusFilterPreset, _ base: YapFocusBasePreferences) -> YapFocusEffectivePreferences {
            YapFocusFilterPolicy.effective(base: base, profile: preset.profile)
        }
        let sleep = during(.sleep, base())
        XCTAssertFalse(sleep.ambientListeningEnabled)
        XCTAssertTrue(sleep.isAmbientSnoozedByFocus)
        XCTAssertTrue(sleep.isKeyboardGlowDimmed)
        XCTAssertEqual(sleep.compute.mode, .thisDeviceOnly)

        let work = during(.work, base(streaming: false))
        XCTAssertTrue(work.ambientListeningEnabled)
        XCTAssertFalse(work.compute.allowsThinClientStreaming, "off in Settings")
        XCTAssertFalse(work.prefersMac)
        XCTAssertFalse(work.autoTitleFromCalendar, "off in Settings")
        XCTAssertTrue(during(.work, base()).prefersMac)
        XCTAssertTrue(during(.work, base(titles: true)).autoTitleFromCalendar)

        let personal = during(.personal, base())
        XCTAssertTrue(personal.ambientListeningEnabled)
        XCTAssertFalse(personal.ambientMayLeaveDevice)
        XCTAssertFalse(personal.compute.allowsThinClientStreaming)

        XCTAssertEqual(during(.custom, base()), YapFocusFilterPolicy.effective(base: base(), profile: nil))
        for preset in YapFocusFilterPreset.allCases {
            XCTAssertEqual(YapFocusFilterPreset(matching: preset.profile), preset)
        }
        XCTAssertEqual(YapFocusFilterPreset(matching: YapFocusFilterProfile(keyboardDimGlow: true)), .custom)
    }

    func testAFocusNeverWidensWhatSettingsAllow() {
        let strict = base(ambient: false, mode: .thisDeviceOnly, glow: false)
        for ambient in YapFocusFilterProfile.AmbientPolicy.allCases {
            for offload in YapFocusFilterProfile.ComputeOffload.allCases {
                let result = YapFocusFilterPolicy.effective(
                    base: strict,
                    profile: YapFocusFilterProfile(ambientPolicy: ambient, computeOffload: offload, keyboardDimGlow: true)
                )
                XCTAssertFalse(result.ambientListeningEnabled)
                XCTAssertFalse(result.isAmbientSnoozedByFocus)
                XCTAssertFalse(result.ambientMayLeaveDevice)
                XCTAssertEqual(result.compute, strict.compute)
                XCTAssertFalse(result.keyboardGlowEnabled)
            }
        }
    }

    func testEveryFocusOnEverySettingOnlyRestricts() {
        let switches = [true, false]
        for mode in [YapComputeMode.automatic, .specificMac(meetingID), .thisDeviceOnly] {
            for bits in 0..<16 {
                let mine = base(ambient: bits & 1 != 0, mode: mode, streaming: bits & 2 != 0, glow: bits & 4 != 0, titles: bits & 8 != 0)
                let without = YapFocusFilterPolicy.effective(base: mine, profile: nil)
                for ambient in YapFocusFilterProfile.AmbientPolicy.allCases {
                    for offload in YapFocusFilterProfile.ComputeOffload.allCases {
                        for dim in switches {
                            for titles in switches {
                                let result = YapFocusFilterPolicy.effective(base: mine, profile: YapFocusFilterProfile(
                                    ambientPolicy: ambient, computeOffload: offload, keyboardDimGlow: dim, autoTitleFromCalendar: titles
                                ))
                                func narrows(_ now: Bool, _ before: Bool) -> Bool { !now || before }
                                XCTAssertTrue(narrows(result.ambientListeningEnabled, without.ambientListeningEnabled))
                                XCTAssertTrue(narrows(result.ambientMayLeaveDevice, without.ambientMayLeaveDevice))
                                XCTAssertTrue(narrows(result.compute.thinClientStreamingEnabled, mine.compute.thinClientStreamingEnabled))
                                XCTAssertTrue(narrows(result.compute.allowsThinClientStreaming, mine.compute.allowsThinClientStreaming))
                                XCTAssertTrue(narrows(result.prefersMac, mine.compute.allowsThinClientStreaming))
                                XCTAssertTrue(narrows(result.keyboardGlowEnabled, mine.keyboardGlowEnabled))
                                XCTAssertTrue(narrows(result.autoTitleFromCalendar, mine.autoTitleFromCalendar))
                                XCTAssertTrue(result.compute.mode == mine.compute.mode || result.compute.mode == .thisDeviceOnly)
                            }
                        }
                    }
                }
            }
        }
    }

    func testTwoFocusFiltersGiveTheMoreCarefulOfEach() {
        let profiles = YapFocusFilterPreset.allCases.map(\.profile)
        for a in profiles {
            XCTAssertEqual(a.combined(with: a), a)
            XCTAssertEqual(a.combined(with: .unchanged), a)
            for b in profiles { XCTAssertEqual(a.combined(with: b), b.combined(with: a)) }
        }
        let both = YapFocusFilterPreset.sleep.profile.combined(with: YapFocusFilterPreset.work.profile)
        XCTAssertEqual(both.ambientPolicy, .snooze)
        XCTAssertEqual(both.computeOffload, .onDeviceOnly)
    }

    func testTwoFocusFiltersAllowNoMoreThanEitherDoes() {
        let base = base(titles: true)
        let local = YapFocusFilterProfile(ambientPolicy: .localOnly), snooze = YapFocusFilterProfile(ambientPolicy: .snooze)
        for both in [local.combined(with: snooze), snooze.combined(with: local)] {
            let result = YapFocusFilterPolicy.effective(base: base, profile: both)
            XCTAssertFalse(result.ambientMayLeaveDevice)
            XCTAssertFalse(result.ambientListeningEnabled)
        }
        var profiles: [YapFocusFilterProfile] = []
        for ambient in YapFocusFilterProfile.AmbientPolicy.allCases {
            for offload in YapFocusFilterProfile.ComputeOffload.allCases {
                for dim in [true, false] { profiles.append(YapFocusFilterProfile(ambientPolicy: ambient, computeOffload: offload, keyboardDimGlow: dim)) }
            }
        }
        for a in profiles {
            for b in profiles {
                let both = YapFocusFilterPolicy.effective(base: base, profile: a.combined(with: b))
                for one in [a, b].map({ YapFocusFilterPolicy.effective(base: base, profile: $0) }) {
                    XCTAssertTrue(!both.ambientListeningEnabled || one.ambientListeningEnabled)
                    XCTAssertTrue(!both.ambientMayLeaveDevice || one.ambientMayLeaveDevice)
                    XCTAssertTrue(!both.compute.allowsThinClientStreaming || one.compute.allowsThinClientStreaming)
                    XCTAssertTrue(both.isKeyboardGlowDimmed || !one.isKeyboardGlowDimmed)
                }
            }
        }
    }

    func testAProfileSurvivesBeingSavedAndOtherBuilds() throws {
        var state = YapFocusFilterState()
        state.enter(YapFocusFilterPreset.sleep.profile)
        XCTAssertEqual(try JSONDecoder().decode(YapFocusFilterState.self, from: JSONEncoder().encode(state)), state)

        func decode(_ json: String) throws -> YapFocusFilterProfile {
            try JSONDecoder().decode(YapFocusFilterProfile.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode("{}"), .unchanged)
        let newer = try decode(#"{"ambientPolicy":"whisper","computeOffload":"cloud"}"#)
        XCTAssertEqual(newer.ambientPolicy, .localOnly)
        XCTAssertEqual(newer.computeOffload, .onDeviceOnly)
    }

    // MARK: - Spotlight

    private func spotlight(
        meetings: [YapSpotlightMeeting]? = nil, moments: [YapSpotlightMoment] = [], boards: [YapSpotlightWhiteboard] = [],
        indexed: Set<String> = [], locked: Bool = false, vaultLocked: Bool = false, enabled: Bool = true
    ) -> YapSpotlightDirective {
        YapSpotlightIndexPolicy.directive(
            meetings: meetings ?? [meeting()], moments: moments, whiteboards: boards, indexed: indexed,
            isPrivacyLocked: locked, isVaultLocked: vaultLocked, spotlightIndexingEnabled: enabled
        )
    }

    private func meeting(_ id: UUID? = nil, locked: Bool = false, summary: String? = "Beta ships in March.") -> YapSpotlightMeeting {
        YapSpotlightMeeting(
            id: id ?? meetingID, title: "Design Review", startedAt: now, durationSeconds: 1_920,
            summary: summary, participants: ["You", "Maya Chen"], isLocked: locked
        )
    }

    private var moment: YapSpotlightMoment {
        YapSpotlightMoment(id: captureID, meetingID: meetingID, timestamp: minutes(2), offsetSeconds: 125.9)
    }

    private var board: YapSpotlightWhiteboard {
        YapSpotlightWhiteboard(id: captureID, meetingID: meetingID, capturedAt: minutes(5), caption: "Launch plan", keywords: ["March 12"])
    }

    func testLockedOrSwitchedOffSpotlightIsEmptied() {
        for state in 0..<8 {
            let locked = state & 1 != 0, vaultLocked = state & 2 != 0, enabled = state & 4 != 0
            let directive = spotlight(
                moments: [moment], boards: [board], indexed: ["meeting:old"], locked: locked, vaultLocked: vaultLocked, enabled: enabled
            )
            if enabled, !locked, !vaultLocked {
                XCTAssertEqual(directive.items.count, 3)
                continue
            }
            XCTAssertEqual(directive, .purgeAll, "\(locked) \(vaultLocked) \(enabled)")
            XCTAssertTrue(directive.items.isEmpty)
            XCTAssertTrue(directive.indexedIdentifiers.isEmpty)
        }
        // Also with nothing to index: what is there from before still has to go.
        XCTAssertEqual(spotlight(meetings: [], locked: true), .purgeAll)
        XCTAssertEqual(spotlight(meetings: [], vaultLocked: true), .purgeAll)
    }

    func testMeetingsMomentsAndWhiteboardsAreProjected() throws {
        let items = spotlight(moments: [moment], boards: [board]).items
        XCTAssertEqual(items.map(\.domainIdentifier), ["yap.whiteboards", "yap.moments", "yap.meetings"], "newest first")
        let id = "6ba7b810-9dad-11d1-80b4-00c04fd430c8"
        XCTAssertEqual(items.map(\.deepLinkURL.absoluteString), [
            "yap://meeting/\(id)?t=300", "yap://meeting/\(id)?t=125", "yap://meeting/\(id)"
        ])
        XCTAssertEqual(items.map(\.title), ["Whiteboard · Design Review", "Marked at 2:05 in Design Review", "Design Review"])
        XCTAssertEqual(items[2].contentDescription, "Beta ships in March.")
        XCTAssertEqual(items[2].keywords, ["meeting", "Maya Chen"])
        XCTAssertEqual(spotlight(meetings: [meeting(summary: nil)]).items.first?.contentDescription, "32 min · Maya Chen")
        // The identifier alone leads to the same place.
        for item in items {
            XCTAssertEqual(YapSpotlightLink.url(forItemIdentifier: item.uniqueIdentifier), item.deepLinkURL)
        }
    }

    func testALockedOrDeletedMeetingTakesEverythingOfItsOwnAlong() {
        let before = spotlight(moments: [moment], boards: [board])
        for meetings in [[meeting(locked: true)], [], [meeting(), meeting(locked: true)]] {
            let after = spotlight(meetings: meetings, moments: [moment], boards: [board], indexed: before.indexedIdentifiers)
            XCTAssertEqual(after, .update(items: [], removing: before.indexedIdentifiers.sorted()))
        }
        XCTAssertEqual(spotlight(indexed: spotlight().indexedIdentifiers), .update(items: spotlight().items, removing: []))
    }

    func testAnAmbientWhiteboardLeadsToItsPhoto() throws {
        let ambient = YapSpotlightWhiteboard(id: captureID, capturedAt: now, caption: "Launch plan")
        let item = try XCTUnwrap(spotlight(meetings: [], boards: [ambient]).items.first)
        XCTAssertEqual(item.deepLinkURL, YapWidgetLink.visualNote(id: captureID))
        XCTAssertEqual(YapSpotlightLink.url(forItemIdentifier: item.uniqueIdentifier), item.deepLinkURL)
    }

    func testSecretsDoNotReachSpotlight() throws {
        var secret = board
        secret.caption = "Password: hunter2"
        XCTAssertEqual(spotlight(boards: [secret]).items.map(\.domainIdentifier), ["yap.meetings"])
        secret.caption = "Launch plan\nWi-Fi\nsunflower"
        secret.keywords = ["Password: hunter2", "March 12"]
        let item = try XCTUnwrap(spotlight(boards: [secret]).items.first)
        XCTAssertEqual(item.contentDescription, "Launch plan")
        XCTAssertEqual(item.keywords, ["whiteboard", "March 12"])
        XCTAssertEqual(spotlight(meetings: [meeting(summary: "API key: abc")]).items.first?.contentDescription, "32 min · Maya Chen")
    }

    func testSpotlightIsBounded() {
        let many = (0..<600).map { index -> YapSpotlightMeeting in
            var one = meeting(UUID())
            one.startedAt = minutes(Double(index))
            one.title = String(repeating: "roadmap ", count: 40)
            return one
        }
        let items = spotlight(meetings: many).items
        XCTAssertEqual(items.count, YapSpotlightIndexPolicy.maxItems)
        XCTAssertEqual(items.first?.timestamp, minutes(599))
        XCTAssertLessThanOrEqual(items[0].title.count, 80)
    }

    func testMeetingLinksAreReadBack() throws {
        for seconds in [nil, 0, 125] as [Int?] {
            let url = YapSpotlightLink.meeting(meetingID, at: seconds.map(Double.init))
            XCTAssertEqual(YapSpotlightLink.destination(for: url), .init(meetingID: meetingID, seconds: seconds))
        }
        for odd in [Double.nan, .infinity, -.infinity, -5, 86_401, 1e300] {
            XCTAssertEqual(YapSpotlightLink.meeting(meetingID, at: odd), YapSpotlightLink.meeting(meetingID), "\(odd)")
        }
        for other in ["yap://meeting/live", "yap://meeting", "yap://ambient/\(meetingID)", "https://meeting/\(meetingID)"] {
            XCTAssertNil(YapSpotlightLink.destination(for: try XCTUnwrap(URL(string: other))), other)
        }
        for bad in ["", "meeting", "meeting:x", "moment:\(captureID)", "dictation:\(captureID)"] {
            XCTAssertNil(YapSpotlightLink.url(forItemIdentifier: bad), bad)
        }
    }

    func testOnlyAWellFormedMeetingLinkIsFollowed() throws {
        let page = "yap://meeting/\(meetingID)"
        XCTAssertEqual(YapSpotlightLink.destination(for: try XCTUnwrap(URL(string: page + "?t=86400")))?.seconds, 86_400)
        for bad in [
            "?t=nan", "?t=NaN", "?t=inf", "?t=-inf", "?t=infinity", "?t=-1", "?t=-0", "?t=+5", "?t=86401", "?t=1e3", "?t=0x10", "?t=1e999",
            "?foo=bar", "?T=4", "?t=4&foo=bar", "?foo=bar&t=4", "?t=1#frag", "?t=1#", "#frag", "#", "?t=1&", "?&t=1", "?%74=1", "?t=%31", "?t=1%26", "?", "?&", "?t=1?t=1",
            "?t=1;x", "?t==1", "?t=1/",
            "?t=99999999999999999999", "?t=", "?t", "?t=abc", "?t=12abc", "?t=1.5", "?t=%201", "?t=١٢", "?t=1&t=2",
            "/extra?t=1", "/extra", "/?t=1", "//?t=1", "/../\(meetingID)", "%2Fextra?t=1", "x"
        ] {
            guard let url = URL(string: page + bad) else { continue }
            XCTAssertNil(YapSpotlightLink.destination(for: url), bad)
        }
        for bad in ["yap://user@meeting/\(meetingID)", "yap://meeting:80/\(meetingID)", "yap://meeting//\(meetingID)", "yap:/meeting/\(meetingID)",
                    "yap://@meeting/\(meetingID)", "yap://meeting:/\(meetingID)", "yap://m%65eting/\(meetingID)"] {
            XCTAssertNil(YapSpotlightLink.destination(for: try XCTUnwrap(URL(string: bad))), bad)
        }
        for offset in ["-5", "+5", "86401", "nan", "1e3", "x"] {
            XCTAssertNil(YapSpotlightLink.url(forItemIdentifier: "moment:\(captureID):\(meetingID):\(offset)"), offset)
        }
    }

    func testAMomentWithoutAPlaceStillLeadsToItsMeeting() throws {
        var lost = moment
        lost.offsetSeconds = .nan
        var broken = meeting()
        broken.durationSeconds = -1e300
        let item = try XCTUnwrap(spotlight(meetings: [broken], moments: [lost]).items.first)
        XCTAssertEqual(item.title, "Marked in Design Review")
        XCTAssertEqual(item.deepLinkURL, YapSpotlightLink.meeting(meetingID))
        XCTAssertEqual(YapSpotlightLink.url(forItemIdentifier: item.uniqueIdentifier), item.deepLinkURL)
    }

    // MARK: - Audio Import

    private func importing(
        _ name: String, type: String? = nil, bytes: Int64 = 1_000_000, seconds: Double? = 60
    ) -> Result<YapAudioImportDescriptor, YapAudioImportRejection> {
        YapAudioImportValidator.validate(
            YapAudioImportCandidate(filename: name, typeIdentifier: type, byteCount: bytes, durationSeconds: seconds), id: captureID
        )
    }

    private func rejection(_ result: Result<YapAudioImportDescriptor, YapAudioImportRejection>) -> YapAudioImportRejection? {
        if case .failure(let reason) = result { return reason }
        return nil
    }

    func testEveryFormatIsTakenByNameAndByType() throws {
        for format in YapAudioImportFormat.allCases {
            XCTAssertEqual(try importing("Standup.\(format.rawValue.uppercased())").get().format, format)
        }
        for (type, format) in [
            ("com.apple.m4a-audio", YapAudioImportFormat.m4a), ("public.mp3", .mp3), ("com.microsoft.waveform-audio", .wav),
            ("public.aac-audio", .aac), ("com.apple.coreaudio-format", .caf), ("public.mpeg-4", .mp4),
            ("com.apple.quicktime-movie", .mov), ("org.xiph.opus", .opus), ("org.xiph.ogg-audio", .ogg)
        ] {
            XCTAssertEqual(try importing("Standup", type: type).get().format, format, type)
        }
        XCTAssertEqual(try importing("Standup.m4a", type: "public.audio").get().format, .m4a)
        XCTAssertTrue(YapAudioImportFormat.opus.needsOggDecoder)
        XCTAssertFalse(YapAudioImportFormat.m4a.needsOggDecoder)
    }

    func testOtherFilesAreNotTaken() {
        for (name, type) in [
            ("notes.pdf", nil), ("notes", nil), ("notes.pdf", "public.mp3"), ("song.mp3", "com.adobe.pdf"), ("memo", "public.audio"),
            ("evil.m4a.exe", nil), (".m4a", nil), ("", nil)
        ] as [(String, String?)] {
            XCTAssertEqual(rejection(importing(name, type: type)), .unsupportedType, name)
        }
        XCTAssertEqual(rejection(importing("song.m4p")), .protectedMedia)
        XCTAssertEqual(rejection(importing("song.m4p", type: "public.mpeg-4-audio")), .protectedMedia)
        XCTAssertEqual(rejection(importing("song.m4a", type: "com.apple.protected-mpeg-4-audio")), .protectedMedia)
    }

    func testANameAndATypeThatDisagreeAreNotTaken() throws {
        for (name, type) in [
            ("file.mobileconfig", "public.mpeg-4"), ("file.webarchive", "public.mp3"), ("notes.pdf.", "public.mpeg-4"), ("notes.pdf.", nil),
            ("memo.m4a.", "public.mpeg-4-audio"), ("memo.m4a..", nil), ("notes.pdf. ", "public.mp3"), ("notes.pdf\u{0}", "public.mp3"),
            ("notes.pdf (1)", "public.mp3"), ("memo.m4a\u{202E}.exe", "public.mp3"), ("notes.p-d-f", "public.mp3"), (".mobileconfig", "public.mp3"),
            ("notes%2Epdf", "public.mp3"), ("file.m4a", "public.mpeg-4"), ("file.mp4", "public.mpeg-4-audio"), ("file.mp3", "public.aac-audio"),
            ("file.mov", "public.mpeg-4"), ("file.wav", "org.xiph.opus"), ("file.m4a", "public.movie"), ("file.mov", "public.audio")
        ] as [(String, String?)] {
            XCTAssertEqual(rejection(importing(name, type: type)), .unsupportedType, "\(name) \(type ?? "")")
        }
        for (name, type, format) in [
            ("file.m4a", "public.mpeg-4-audio", YapAudioImportFormat.m4a), ("file.M4V", "public.mpeg-4", .mp4), ("file.wave", "com.microsoft.waveform-audio", .wav),
            ("file.mov", "public.movie", .mov), ("file.mp3", "dyn.ah62d4rv4ge8043a", .mp3), ("PTT.opus", "org.xiph.ogg-audio", .opus),
            ("Call at 12.30", "public.mpeg-4-audio", .m4a), ("Dr. Chen", "public.mp3", .mp3)
        ] {
            XCTAssertEqual(try importing(name, type: type).get().format, format, name)
        }
    }

    func testSizeAndLengthAreCapped() throws {
        let audio = YapAudioImportValidator.maxAudioBytes, video = YapAudioImportValidator.maxVideoBytes
        XCTAssertNil(rejection(importing("a.m4a", bytes: audio)))
        XCTAssertEqual(rejection(importing("a.m4a", bytes: audio + 1)), .tooLarge(limitBytes: audio))
        XCTAssertNil(rejection(importing("a.mov", bytes: audio + 1)))
        XCTAssertEqual(rejection(importing("a.mov", bytes: video + 1)), .tooLarge(limitBytes: video))
        XCTAssertEqual(rejection(importing("a.m4a", bytes: 0)), .empty)
        XCTAssertEqual(rejection(importing("a.m4a", bytes: -1)), .empty)

        let longest = YapAudioImportValidator.maxDurationSeconds
        XCTAssertNil(rejection(importing("a.m4a", seconds: longest)))
        XCTAssertEqual(rejection(importing("a.m4a", seconds: longest + 1)), .tooLong(limitSeconds: longest))
        XCTAssertEqual(rejection(importing("a.m4a", seconds: 0.1)), .tooShort)
        XCTAssertEqual(rejection(importing("a.m4a", seconds: 0)), .tooShort)
        // Only a length nobody looked for is left for later. A bad one is not.
        XCTAssertTrue(try importing("a.m4a", seconds: nil).get().needsDurationCheck)
        XCTAssertFalse(try importing("a.m4a", seconds: 60).get().needsDurationCheck)
        for bad in [Double.nan, .signalingNaN, .infinity, -.infinity, -1, -0.001] {
            XCTAssertEqual(rejection(importing("a.m4a", seconds: bad)), .invalidDuration, "\(bad)")
            XCTAssertEqual(YapAudioImportValidator.rejection(forDuration: bad), .invalidDuration, "\(bad)")
        }
        XCTAssertEqual(YapAudioImportRejection.tooLong(limitSeconds: longest).message, "This recording is over 6 hours.")
        XCTAssertEqual(YapAudioImportRejection.tooLarge(limitBytes: audio).message, "This file is over 1 GB.")
    }

    func testAnImportIsStoredUnderItsIdAndProtected() throws {
        let storage = try importing("../../etc/pass wd.m4a").get().storage
        XCTAssertEqual(storage.filename, "3f2504e0-4f89-11d3-9a0c-0305e82c3301.m4a")
        XCTAssertEqual(storage.protection, .completeUntilFirstUserAuthentication)
        XCTAssertTrue(storage.writingOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        let container = try temporaryFolder()
        // "/var" is a link of the system's own: the path given back has none in it.
        XCTAssertTrue(container.path.hasPrefix("/var/"), container.path)
        XCTAssertEqual(try storage.url(in: container).path, "/private" + container.path + "/ImportedAudio/3f2504e0-4f89-11d3-9a0c-0305e82c3301.m4a")
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-e1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testAnImportDoesNotFollowALinkOutOfItsContainer() throws {
        let files = FileManager.default
        let storage = try importing("a.m4a").get().storage
        func assertUnsafe(_ container: URL, _ what: String, line: UInt = #line) {
            XCTAssertThrowsError(try storage.url(in: container), what, line: line) {
                XCTAssertEqual($0 as? YapAudioImportStorageError, .unsafeLocation, what, line: line)
            }
            XCTAssertThrowsError(try YapAudioImportStorageTarget.prepareDirectory(in: container), what, line: line)
        }
        let outside = try temporaryFolder()

        // The way it should be, twice over.
        let good = try temporaryFolder()
        XCTAssertEqual(try YapAudioImportStorageTarget.prepareDirectory(in: good).lastPathComponent, "ImportedAudio")
        try YapAudioImportStorageTarget.prepareDirectory(in: good)
        let file = try storage.url(in: good)
        try Data([1]).write(to: file)
        XCTAssertEqual(try storage.url(in: good), file)

        // A link where the file goes.
        try files.removeItem(at: file)
        try files.createSymbolicLink(at: file, withDestinationURL: outside.appendingPathComponent("a"))
        XCTAssertThrowsError(try storage.url(in: good))

        // A link where the folder goes, leading somewhere or nowhere, and a file there.
        for target in [outside, outside.appendingPathComponent("missing")] {
            let container = try temporaryFolder()
            try files.createSymbolicLink(at: container.appendingPathComponent("ImportedAudio"), withDestinationURL: target)
            assertUnsafe(container, target.lastPathComponent)
        }
        let occupied = try temporaryFolder()
        try Data([1]).write(to: occupied.appendingPathComponent("ImportedAudio"))
        assertUnsafe(occupied, "a file")

        // The container itself.
        let link = try temporaryFolder().appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        assertUnsafe(link, "link")
        assertUnsafe(URL(fileURLWithPath: link.path + "/", isDirectory: true), "link/")
        assertUnsafe(outside.appendingPathComponent("missing"), "no container")
        assertUnsafe(try XCTUnwrap(URL(string: "https://example.com/tmp")), "not a file")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [], "nothing was written outside")
    }

    func testALinkAnywhereAboveTheContainerIsRefused() throws {
        let files = FileManager.default
        let storage = try importing("a.m4a").get().storage
        let outside = try temporaryFolder()
        let real = outside.appendingPathComponent("a/b/container", isDirectory: true)
        try files.createDirectory(at: real, withIntermediateDirectories: true)

        let links = try temporaryFolder()
        for (name, target) in [("top", outside.path), ("middle", outside.path + "/a"), ("near", outside.path + "/a/b"), ("relative", "../\(outside.lastPathComponent)")] {
            try files.createSymbolicLink(atPath: links.path + "/" + name, withDestinationPath: target)
        }
        try files.createSymbolicLink(atPath: links.path + "/dangling", withDestinationPath: outside.path + "/missing")
        try files.createSymbolicLink(atPath: links.path + "/loop", withDestinationPath: links.path + "/loop")
        for path in ["top/a/b/container", "middle/b/container", "near/container", "relative/a/b/container", "dangling/container", "loop/container"] {
            for prefix in [links.path, "/private" + links.path] {
                let container = URL(fileURLWithPath: prefix + "/" + path, isDirectory: true)
                XCTAssertThrowsError(try storage.url(in: container), path) {
                    XCTAssertEqual($0 as? YapAudioImportStorageError, .unsafeLocation, path)
                }
                XCTAssertThrowsError(try YapAudioImportStorageTarget.prepareDirectory(in: container), path) {
                    XCTAssertEqual($0 as? YapAudioImportStorageError, .unsafeLocation, path)
                }
            }
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: real.path), [], "nothing was made outside")
        XCTAssertFalse(files.fileExists(atPath: outside.path + "/missing"))

        // The same folder by its own path is fine, spelled either way.
        for path in [real.path, "/private" + real.path] {
            let made = try YapAudioImportStorageTarget.prepareDirectory(in: URL(fileURLWithPath: path, isDirectory: true))
            XCTAssertEqual(made.path, "/private" + real.path + "/ImportedAudio")
        }
        // Only the system's own two links are known by name.
        XCTAssertThrowsError(try storage.url(in: URL(fileURLWithPath: "/etc/ssl", isDirectory: true)))
        XCTAssertThrowsError(try storage.url(in: URL(fileURLWithPath: "/var", isDirectory: true)))
    }

    /// The system reads a path byte by byte. Swift reads it letter by letter, and takes a
    /// slash and the accent behind it for one letter that is not a slash.
    func testAContainerPathIsReadByteByByte() throws {
        let files = FileManager.default
        let storage = try importing("a.m4a").get().storage
        let root = "/private" + (try temporaryFolder().path)
        // Everything a path below could lead to is there, so that only the check can refuse it.
        // The ones with a "%" are what `URL.path` makes of a NUL and of a "/" that is spelled out.
        let folders = [
            "inside", "\u{301}escape", "\u{301}..", "\u{301}../x", "\u{600}", "escape", "%00foo", "foo", "a", "b", "a%2F..%2Fb", "a%2fb", "a/b", "\u{FFFD}foo"
        ]
        for folder in folders {
            try files.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        let before = try files.subpathsOfDirectory(atPath: root).sorted()

        func byPath(_ path: String) -> URL { URL(fileURLWithPath: root + "/" + path, isDirectory: true) }
        func byText(_ path: String) throws -> URL { try XCTUnwrap(URL(string: "file://" + root + "/" + path), path) }
        var unsafe: [(String, URL)] = [
            ("accent behind ../", byPath("inside/../\u{301}escape")), ("accent behind ../ and more", byPath("inside/../\u{301}../x")),
            ("sign that joins the slash behind it", byPath("\u{600}/../escape")), ("..", byPath("inside/../escape")), (".", byPath("inside/.")),
            ("NUL", byPath("\0foo")), ("NUL at the end of a name", byPath("foo\0/")),
            (".. in the base", URL(fileURLWithPath: "escape", isDirectory: true, relativeTo: byPath("inside/../"))),
            (".. on a base", URL(fileURLWithPath: "../escape", isDirectory: true, relativeTo: byPath("inside"))),
            ("accent behind ../ in the base", URL(fileURLWithPath: "x", isDirectory: true, relativeTo: byPath("inside/../\u{301}..")))
        ]
        for text in [
            "%00foo", "foo%00", "%FFfoo", "%C3foo", "%ED%A0%80foo", "a%2F..%2Fb", "a%2f..%2fb", "a%2fb", "inside/%2E%2e/escape", "inside/.%2E/escape", "inside/%2E",
            "inside/../%CC%81escape", "inside/%2E%2E/%CC%81escape", "%CC%81../x", "%D8%80/../escape", "foo?a", "foo#a"
        ] {
            unsafe.append((text, try byText(text)))
        }
        for base in ["inside/../", "%00foo/", "%FFfoo/", "a%2F..%2Fb/", "inside/%2E%2E/"] {
            unsafe.append(("on " + base, try XCTUnwrap(URL(string: "b", relativeTo: byText(base)))))
        }
        unsafe.append(("another computer", try XCTUnwrap(URL(string: "file://server" + root + "/foo"))))
        for (what, container) in unsafe {
            XCTAssertThrowsError(try storage.url(in: container), what) {
                XCTAssertEqual($0 as? YapAudioImportStorageError, .unsafeLocation, what)
            }
            XCTAssertThrowsError(try YapAudioImportStorageTarget.prepareDirectory(in: container), what) {
                XCTAssertEqual($0 as? YapAudioImportStorageError, .unsafeLocation, what)
            }
        }
        for name in ["a/\u{301}b", "a\u{D4E}/b", "a\0b", "..", ""] {
            XCTAssertThrowsError(try YapAudioImportStorageTarget(filename: name).url(in: byPath("foo")), name)
        }
        XCTAssertEqual(try files.subpathsOfDirectory(atPath: root).sorted(), before, "nothing was made anywhere")
        // As they were reported, with nothing prepared for them.
        for container in [
            URL(fileURLWithPath: "/tmp/\0foo"), try XCTUnwrap(URL(string: "file:///tmp/%00foo")), try XCTUnwrap(URL(string: "file:///tmp/%FFfoo")),
            try XCTUnwrap(URL(string: "file:tmp/foo")), try XCTUnwrap(URL(string: "file:../foo", relativeTo: byPath("inside")))
        ] {
            XCTAssertThrowsError(try storage.url(in: container), container.absoluteString)
            XCTAssertThrowsError(try YapAudioImportStorageTarget.prepareDirectory(in: container), container.absoluteString)
        }
    }

    func testUnusualContainerNamesAreStillTaken() throws {
        let files = FileManager.default
        let storage = try importing("a.m4a").get().storage
        let root = "/private" + (try temporaryFolder().path)
        for name in ["%00foo", "%2F", "%2E%2E", "100%", "...", "..a", "a..", ".hidden", "Müller Gespräch", "cafe\u{301}", "录音", "👩‍👩‍👧", "a b;c?d#e"] {
            let path = root + "/" + name
            try files.createDirectory(atPath: path, withIntermediateDirectories: false)
            for container in [URL(fileURLWithPath: path, isDirectory: true), URL(fileURLWithPath: name, isDirectory: true, relativeTo: URL(fileURLWithPath: root, isDirectory: true))] {
                let made = try YapAudioImportStorageTarget.prepareDirectory(in: container)
                XCTAssertEqual(made.path, path + "/ImportedAudio", name)
                XCTAssertEqual(try storage.url(in: container).deletingLastPathComponent().path, made.path, name)
            }
            XCTAssertEqual(try files.contentsOfDirectory(atPath: path), ["ImportedAudio"], name)
        }
        // "%2500" is how a link spells a name that has "%00" in it.
        let spelled = try XCTUnwrap(URL(string: "file://" + root + "/%2500foo/"))
        XCTAssertEqual(try YapAudioImportStorageTarget.prepareDirectory(in: spelled).path, root + "/%00foo/ImportedAudio")
        XCTAssertNoThrow(try storage.url(in: XCTUnwrap(URL(string: "file://localhost" + root + "/%2500foo"))))
    }

    func testAnAccentDoesNotHideADotOrASlashInAFilename() {
        for name in ["notes.\u{301}pdf", "notes%2E%CC%81pdf", "memo.m4a.\u{301}exe", "memo.\u{301}m4a", "notes.pdf/\u{301}.exe"] {
            XCTAssertEqual(rejection(importing(name, type: "public.mp3")), .unsupportedType, name)
        }
        XCTAssertEqual(YapAudioImportValidator.title(fromFilename: "private/secret/\u{301}Team Sync.m4a"), "\u{301}Team Sync")
        XCTAssertFalse(YapAudioImportValidator.title(fromFilename: "secret\u{D4E}/Team Sync.m4a").contains("secret"))
    }

    func testTheTitleIsMadeFromTheFilename() {
        for (name, title) in [
            ("Team_Sync 2026-12-21.m4a", "Team Sync"), ("Interview with Maya.m4a", "Interview with Maya"),
            ("Standup 2026-12-21 at 10.30.15 AM.m4a", "Standup"), ("20261221_141500 Board call.mp3", "Board call"),
            ("Board call (1).mp3", "Board call"), ("Board call copy 2.mp3", "Board call"), ("launch-plan-review.wav", "launch plan review"),
            ("Q3 review.m4a", "Q3 review"), ("Chapter 12.mp3", "Chapter 12"), ("Budget v2.final.m4a", "Budget v2.final"),
            ("Team%20Sync.m4a", "Team Sync"), ("/private/tmp/Team Sync.m4a", "Team Sync"), ("Müller Gespräch.m4a", "Müller Gespräch"),
            ("Recording strategy.m4a", "Recording strategy"), ("Memo to Alex.m4a", "Memo to Alex")
        ] {
            XCTAssertEqual(YapAudioImportValidator.title(fromFilename: name), title, name)
        }
        for name in [
            "New Recording 42.m4a", "New Recording.m4a", "Recording (3).m4a", "Voice 001.m4a", "AUD-20261221-WA0004.opus",
            "PTT-20261221-WA0004.opus", "audio_2026-12-21_14-15-00.ogg", "20261221 141500-1A2B3C4D.m4a", "1766326500.m4a",
            "WhatsApp Audio 2026-12-21 at 14.15.00.opus", "550E8400-E29B-41D4-A716-446655440000.m4a", "Untitled.wav", "12.m4a", ".m4a", ""
        ] {
            XCTAssertEqual(YapAudioImportValidator.title(fromFilename: name), "Imported Recording", name)
        }
        XCTAssertEqual(YapAudioImportValidator.title(fromFilename: "IMG_1234.MOV", isVideo: true), "Imported Video")
        XCTAssertLessThanOrEqual(YapAudioImportValidator.title(fromFilename: String(repeating: "long ", count: 60) + ".m4a").count, 80)
    }

    // MARK: - Thermal & Power

    private func reading(
        _ level: YapThermalLevel, lowPower: Bool = false, battery: Double? = 0.8, charging: Bool = false, mac: Bool = false
    ) -> YapPowerReading {
        YapPowerReading(thermalState: level, isLowPowerMode: lowPower, batteryLevel: battery, isCharging: charging, isMacPaired: mac)
    }

    private func seconds(_ count: Double) -> Date { now.addingTimeInterval(count) }

    func testEachLevelHasItsProfile() {
        func profile(_ level: YapThermalLevel, lowPower: Bool = false) -> YapChoreographyProfile {
            var choreographer = YapThermalPowerChoreographer()
            return choreographer.update(reading(level, lowPower: lowPower, mac: true), at: now)
        }
        func expected(_ fps: Int, _ hz: Int, _ specular: Bool, _ cadence: Double, _ mac: Bool) -> YapChoreographyProfile {
            YapChoreographyProfile(
                cameraMaxFPS: fps, keyboardTrailMaxHz: hz, keyboardSpecularEnabled: specular,
                ambientCadenceMultiplier: cadence, preferMacOffload: mac
            )
        }
        XCTAssertEqual(profile(.nominal), .full)
        XCTAssertEqual(profile(.fair), expected(60, 120, true, 1, true))
        XCTAssertEqual(profile(.serious), expected(30, 60, false, 1.5, true))
        XCTAssertEqual(profile(.critical), expected(24, 60, false, 2, true))
        XCTAssertEqual(profile(.nominal, lowPower: true), expected(30, 60, false, 1.5, true))
        XCTAssertEqual(profile(.critical, lowPower: true), expected(24, 60, false, 2, true))
    }

    func testWarmingCountsAtOnceAndCoolingOneLevelAtATime() {
        var choreographer = YapThermalPowerChoreographer()
        choreographer.update(reading(.critical), at: seconds(0))
        XCTAssertNil(choreographer.nextReviewAt)
        let frames = [(10, 24), (39, 24), (40, 30), (69, 30), (70, 60), (100, 60)].map { time, fps -> Bool in
            choreographer.update(reading(.nominal), at: seconds(Double(time))).cameraMaxFPS == fps
        }
        XCTAssertEqual(frames, Array(repeating: true, count: 6))
        XCTAssertEqual(choreographer.heldThermalLevel, .nominal)
        XCTAssertEqual(choreographer.profile, .full)
        XCTAssertNil(choreographer.nextReviewAt)
    }

    func testGoingBackAndForthChangesNothing() {
        var choreographer = YapThermalPowerChoreographer()
        choreographer.update(reading(.serious), at: now)
        let held = choreographer.profile
        for tick in 1...100 {
            choreographer.update(reading(tick.isMultiple(of: 2) ? .serious : .fair), at: seconds(Double(tick) * 5))
            XCTAssertEqual(choreographer.profile, held)
        }
    }

    func testRecoveryIsDueWhenItSaysAndALateCallCatchesUp() throws {
        var choreographer = YapThermalPowerChoreographer()
        choreographer.update(reading(.serious), at: now)
        choreographer.update(reading(.fair), at: seconds(5))
        XCTAssertEqual(choreographer.nextReviewAt, seconds(35))
        choreographer.update(reading(.fair), at: try XCTUnwrap(choreographer.nextReviewAt))
        XCTAssertEqual(choreographer.heldThermalLevel, .fair)

        choreographer.update(reading(.critical), at: seconds(40))
        choreographer.update(reading(.nominal), at: seconds(50))
        choreographer.update(reading(.nominal), at: seconds(5_000))
        XCTAssertEqual(choreographer.profile, .full)

        // A clock that was set back starts the wait again and does not end it.
        choreographer.update(reading(.serious), at: seconds(6_000))
        choreographer.update(reading(.nominal), at: seconds(6_010))
        choreographer.update(reading(.nominal), at: seconds(100))
        XCTAssertEqual(choreographer.heldThermalLevel, .serious)
        XCTAssertEqual(choreographer.nextReviewAt, seconds(130))
    }

    func testADateOrAWaitThatIsNoneDoesNotStopRecovery() throws {
        for (asked, given) in [
            (Double.infinity, 30.0), (-.infinity, 30), (.nan, 30), (1e300, 3_600), (3_601, 3_600), (3_600, 3_600), (0, 1), (-5, 1), (10, 10)
        ] {
            var choreographer = YapThermalPowerChoreographer(recoveryDwell: asked)
            XCTAssertEqual(choreographer.recoveryDwell, given, "\(asked)")
            choreographer.update(reading(.serious), at: now)
            choreographer.update(reading(.nominal), at: now)
            choreographer.update(reading(.nominal), at: now)
            choreographer.update(reading(.nominal), at: try XCTUnwrap(choreographer.nextReviewAt))
            choreographer.update(reading(.nominal), at: try XCTUnwrap(choreographer.nextReviewAt))
            XCTAssertEqual(choreographer.profile, .full, "\(asked)")
        }
        for odd in [Double.nan, .infinity, -.infinity].map(Date.init(timeIntervalSince1970:)) {
            var choreographer = YapThermalPowerChoreographer()
            // Getting warmer needs no clock.
            XCTAssertEqual(choreographer.update(reading(.critical), at: odd).cameraMaxFPS, 24)
            choreographer.update(reading(.nominal), at: odd)
            XCTAssertNil(choreographer.nextReviewAt)
            choreographer.update(reading(.nominal), at: now)
            choreographer.update(reading(.nominal), at: odd)
            XCTAssertEqual(choreographer.nextReviewAt, seconds(30), "the wait goes on")
            XCTAssertEqual(choreographer.heldThermalLevel, .critical)
            choreographer.update(reading(.nominal), at: seconds(90))
            XCTAssertEqual(choreographer.profile, .full)
        }
    }

    func testLowPowerModeIsFollowedAtOnce() {
        var choreographer = YapThermalPowerChoreographer()
        XCTAssertFalse(choreographer.update(reading(.nominal, lowPower: true), at: now).keyboardSpecularEnabled)
        XCTAssertEqual(choreographer.update(reading(.nominal), at: seconds(1)), .full)
    }

    func testALowBatteryPrefersTheMacAndDoesNotFlicker() {
        var choreographer = YapThermalPowerChoreographer()
        func prefersMac(_ battery: Double?, charging: Bool = false, mac: Bool = true) -> Bool {
            choreographer.update(reading(.nominal, battery: battery, charging: charging, mac: mac), at: now).preferMacOffload
        }
        XCTAssertFalse(prefersMac(0.21))
        XCTAssertTrue(prefersMac(0.20))
        XCTAssertTrue(prefersMac(0.22))
        XCTAssertFalse(prefersMac(0.20, mac: false), "there is no Mac to prefer")
        XCTAssertFalse(prefersMac(0.25))
        XCTAssertFalse(prefersMac(0.22))
        XCTAssertTrue(prefersMac(0.05))
        XCTAssertFalse(prefersMac(0.05, charging: true))
        for unknown in [nil, -1, Double.nan] { XCTAssertFalse(prefersMac(unknown)) }
        // It costs nothing that can be seen.
        _ = prefersMac(0.05)
        XCTAssertEqual(choreographer.profile.cameraMaxFPS, 60)
    }

    // MARK: - Frameworks

    func testTheEcosystemFilesImportFoundationAlone() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Ecosystem")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.count, 7)
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            let imports = lines.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("import ") || $0.hasPrefix("@") && $0.contains(" import ") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
        }
    }
}
