import XCTest
@testable import YapCore

/// The bridges to other apps: Reminders, Contacts, what is playing, Shortcuts and its texts,
/// Maps links and saved places, and passages clipped while reading.
final class YapAppBridgesTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()
    private let momentID = UUID(uuidString: "6F9619FF-8B86-4D11-B42D-00C04FC964FF")!
    private var folder: URL!

    /// Wednesday, December 16, 2026, 10:00.
    private var wednesday: Date { date(2026, 12, 16, 10) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-bridges-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func draft(_ text: String, at spokenAt: Date? = nil) -> YapReminderDraft? {
        YapReminderBridgePlanner.draft(
            openLoop: text, spokenAt: spokenAt ?? wednesday, momentID: momentID, isPrivacyLocked: false, calendar: calendar
        )
    }

    private func turn(
        _ text: String, speaker: String = "You", at time: Date? = nil, source: YapTurnSource = .ambient, session: UUID? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(speaker: speaker, text: text, timestamp: time ?? wednesday, source: source, sessionId: session)
    }

    // MARK: - Reminders

    func testAnOpenLoopBecomesAReminder() throws {
        let dentist = try XCTUnwrap(draft("call dentist tomorrow at 2pm"))
        XCTAssertEqual(dentist.title, "Call dentist")
        XCTAssertEqual(dentist.dueDate, date(2026, 12, 17, 14))
        XCTAssertTrue(dentist.hasDueTime)

        let milk = try XCTUnwrap(draft("buy oat milk"))
        XCTAssertEqual(milk.title, "Buy oat milk")
        XCTAssertNil(milk.dueDate)
        XCTAssertFalse(milk.hasDueTime)
        XCTAssertNil(milk.dueDateComponents(calendar: calendar))
    }

    func testTitlesAreInstructions() {
        let expected = [
            "I'll send Maya the deck.": "Send Maya the deck",
            "I’ll send Maya the deck": "Send Maya the deck",
            "Okay, so I need to book the flights": "Book the flights",
            "remind me to water the plants": "Water the plants",
            "Remind me tomorrow to call Mom": "Call Mom",
            "Hey Yap, can you remind me to take out the trash please?": "Take out the trash",
            "Tomorrow at 9am, I have to renew the lease": "Renew the lease",
            "Don't forget to email Dr. Shah": "Email Dr. Shah",
            "Next step: ship the beta": "Ship the beta",
            "We need to fix the login page": "Fix the login page",
            "We've got to talk to legal": "Talk to legal",
            "I'm going to update iPhone settings": "Update iPhone settings",
            "iPhone case needs returning": "iPhone case needs returning",
            "Let me know when it lands": "Let me know when it lands",
            "Will Smith needs the contract": "Will Smith needs the contract",
            "Did we pay the invoice?": "Did we pay the invoice?",
            "Send the deck by Friday to Maya": "Send the deck to Maya",
            "Remind me that rent is due Friday": "Rent is due",
            "Text Sam at 5 about Friday's game": "Text Sam about Friday's game",
            "Make sure the door is locked": "Make sure the door is locked",
            "Yeah that was great. I'll call Dr. Shah tomorrow. Anyway.": "Call Dr. Shah",
            "Buy milk. And eggs": "Buy milk. And eggs",
        ]
        for (said, title) in expected {
            XCTAssertEqual(draft(said)?.title, title, said)
        }
        XCTAssertNil(draft("Remind me tomorrow at 2"))
        XCTAssertNil(draft("  "))
        XCTAssertNil(draft("I need to"))
        let long = draft("I need to " + String(repeating: "review everything ", count: 30))
        XCTAssertLessThanOrEqual(long?.title.count ?? .max, YapReminderBridgePlanner.titleLimit)
        XCTAssertEqual(long?.title.last, "…")
    }

    func testDaysAndTimesAreWorkedOutFromWhenItWasSaid() {
        let expected: [(String, Date, Bool)] = [
            ("call tonight", date(2026, 12, 16, 20), true),
            ("call tonight at 9", date(2026, 12, 16, 21), true),
            ("call tonight at 1am", date(2026, 12, 17, 1), true),
            ("call tomorrow", date(2026, 12, 17), false),
            ("call tomorrow morning", date(2026, 12, 17, 9), true),
            ("call tomorrow evening at 7:30", date(2026, 12, 17, 19, 30), true),
            ("call the day after tomorrow", date(2026, 12, 18), false),
            ("call on Friday", date(2026, 12, 18), false),
            ("call next Monday", date(2026, 12, 21), false),
            ("call next Friday at noon", date(2026, 12, 25, 12), true),
            ("call Wednesday", date(2026, 12, 23), false),
            ("call this Wednesday at 5", date(2026, 12, 16, 17), true),
            ("call Monday afternoon", date(2026, 12, 21, 15), true),
            ("call next week", date(2026, 12, 21), false),
            ("call next month", date(2027, 1, 1), false),
            ("call this weekend", date(2026, 12, 19), false),
            ("call by the end of the week", date(2026, 12, 18), false),
            ("call by end of day", date(2026, 12, 16, 17), true),
            ("call by EOD tomorrow", date(2026, 12, 17, 17), true),
            ("call at 2pm", date(2026, 12, 16, 14), true),
            ("call at 2:15 p.m.", date(2026, 12, 16, 14, 15), true),
            ("call at two thirty pm", date(2026, 12, 16, 14, 30), true),
            ("call at 9am", date(2026, 12, 17, 9), true),
            ("call at 2", date(2026, 12, 16, 14), true),
            ("call at 9", date(2026, 12, 16, 21), true),
            ("call at 11", date(2026, 12, 16, 11), true),
            ("call at five o'clock", date(2026, 12, 16, 17), true),
            ("call at 14:30", date(2026, 12, 16, 14, 30), true),
            ("call tomorrow 08:15", date(2026, 12, 17, 8, 15), true),
            ("call at midnight", date(2026, 12, 17), true),
            ("call tomorrow at midnight", date(2026, 12, 17), true),
            ("call at midnight tomorrow", date(2026, 12, 17), true),
            ("call Monday at midnight", date(2026, 12, 21), true),
            ("call today at midnight", date(2026, 12, 17), true),
            ("call tonight at midnight", date(2026, 12, 17), true),
            ("call Friday night at midnight", date(2026, 12, 19), true),
            ("call at 5 tomorrow", date(2026, 12, 17, 17), true),
            ("call in the morning", date(2026, 12, 17, 9), true),
            ("call in 20 minutes", wednesday.addingTimeInterval(1_200), true),
            ("call in half an hour", wednesday.addingTimeInterval(1_800), true),
            ("call in an hour and a half", wednesday.addingTimeInterval(5_400), true),
            ("call in 3 days", date(2026, 12, 19), false),
            ("call in two weeks at 4pm", date(2026, 12, 30, 16), true),
            ("call on March 3rd", date(2027, 3, 3), false),
            ("call on the 3rd of March at 10am", date(2027, 3, 3, 10), true),
            ("call December 24", date(2026, 12, 24), false),
            ("call February 29", date(2028, 2, 29), false),
            ("call first thing tomorrow", date(2026, 12, 17), false),
        ]
        for (said, due, hasTime) in expected {
            let found = draft(said)
            XCTAssertEqual(found?.title, "Call", said)
            XCTAssertEqual(found?.dueDate, due, said)
            XCTAssertEqual(found?.hasDueTime, hasTime, said)
        }
    }

    func testAPartOfTheDayThatHasPassedLeavesTheDay() {
        let late = date(2026, 12, 16, 22)
        XCTAssertEqual(draft("call tonight", at: late)?.dueDate, date(2026, 12, 16))
        XCTAssertEqual(draft("call tonight", at: late)?.hasDueTime, false)
        XCTAssertEqual(draft("send it by EOD", at: late)?.hasDueTime, false)
        // A time alone is the next one there is.
        XCTAssertEqual(draft("call at 9", at: late)?.dueDate, date(2026, 12, 17, 9))
    }

    func testDinnerAtSevenIsInTheEvening() {
        XCTAssertEqual(draft("Dinner at seven with Alex on Friday")?.title, "Dinner with Alex")
        XCTAssertEqual(draft("Dinner at seven with Alex on Friday")?.dueDate, date(2026, 12, 18, 19))
        XCTAssertEqual(draft("Drop the kids at seven on Friday")?.dueDate, date(2026, 12, 18, 7))
    }

    func testNextWeekdayAcrossAWeekend() {
        XCTAssertEqual(draft("call next Monday", at: date(2026, 12, 21, 10))?.dueDate, date(2026, 12, 28))
        XCTAssertEqual(draft("call next Monday", at: date(2026, 12, 19, 10))?.dueDate, date(2026, 12, 21))
        XCTAssertEqual(draft("call this weekend", at: date(2026, 12, 20, 10))?.dueDate, date(2026, 12, 20))
    }

    func testAnHourIsKeptWhenTheClocksChange() {
        // Clocks go forward in the night to Sunday, March 14, 2027.
        XCTAssertEqual(draft("call tomorrow at 9am", at: date(2027, 3, 13, 12))?.dueDate, date(2027, 3, 14, 9))
    }

    func testWhatOnlySoundsLikeADateStaysInTheTitle() {
        for said in [
            "Review Monday's slides", "Take vitamins every Monday", "Prepare the 2pm meeting", "Look at 2 apartments",
            "Reply to the Tuesday thread", "Meet Sam at 2 Main Street", "Ask if I may 3 times",
            "Fix the 3:45 ratio", "Find out what broke since Friday", "Read tomorrow's agenda",
        ] {
            XCTAssertEqual(draft(said)?.title, said)
            XCTAssertNil(draft(said)?.dueDate, said)
        }
    }

    func testDueDateComponentsHaveATimeOnlyWhenOneWasSaid() {
        let day = draft("call tomorrow")?.dueDateComponents(calendar: calendar)
        XCTAssertEqual(day, DateComponents(year: 2026, month: 12, day: 17))
        let time = draft("call tomorrow at 2pm")?.dueDateComponents(calendar: calendar)
        XCTAssertEqual(time?.hour, 14)
        XCTAssertEqual(time?.minute, 0)
        XCTAssertEqual(time?.timeZone, calendar.timeZone)
    }

    func testTheLinkIsTheIdAndNothingElse() throws {
        let link = try XCTUnwrap(draft("call Maya about the merger tomorrow")).deepLinkURL
        XCTAssertEqual(link.absoluteString, "yap://moment/6F9619FF-8B86-4D11-B42D-00C04FC964FF")
        XCTAssertEqual(YapMomentDeepLink.momentID(from: link), momentID)
        for other in [
            "yap://moment/\(momentID)?title=Merger", "yap://moment/\(momentID)#merger", "yap://moment/\(momentID)/merger",
            "yap://moment/merger", "yap://moment", "yap://ambient/\(momentID)", "https://moment/\(momentID)",
        ] {
            XCTAssertNil(YapMomentDeepLink.momentID(from: URL(string: other)!), other)
        }
    }

    func testAnOpenLoopIsExportedOnce() throws {
        let store = YapReminderExportStore(directory: folder)
        let dentist = try XCTUnwrap(draft("call dentist tomorrow at 2pm"))
        let again = try XCTUnwrap(draft("I need to call dentist", at: wednesday.addingTimeInterval(60)))
        let milk = try XCTUnwrap(draft("buy oat milk"))

        XCTAssertTrue(try store.claim(dentist))
        XCTAssertFalse(try store.claim(dentist))
        XCTAssertFalse(try store.claim(again))
        // Another open loop of the same moment is one of its own.
        XCTAssertTrue(try store.claim(milk))

        let reopened = YapReminderExportStore(directory: folder)
        XCTAssertFalse(try reopened.claim(dentist))
        XCTAssertEqual(try reopened.ledger().exportedMomentIDs, [momentID])
        let written = try String(contentsOf: folder.appendingPathComponent("reminder-exports.json"), encoding: .utf8)
        XCTAssertFalse(written.lowercased().contains("dentist"))

        try reopened.release(dentist)
        XCTAssertTrue(try reopened.claim(dentist))
    }

    func testTheExportLedgerIsBounded() {
        var ledger = YapReminderExportLedger()
        let drafts = (0...YapReminderExportLedger.limit).map { YapReminderDraft(momentID: UUID(), title: "Task \($0)") }
        drafts.forEach { ledger.claim($0) }
        XCTAssertEqual(ledger.entries.count, YapReminderExportLedger.limit)
        XCTAssertFalse(ledger.contains(drafts[0]))
        XCTAssertTrue(ledger.contains(drafts.last!))
    }

    func testNoReminderIsPlannedUnderPrivacyLock() {
        XCTAssertNil(YapReminderBridgePlanner.draft(
            openLoop: "buy oat milk", spokenAt: wednesday, momentID: momentID, isPrivacyLocked: true, calendar: calendar
        ))
    }

    // MARK: - Contacts

    private func vocabulary(_ records: [YapContactNameRecord], maxTerms: Int = 1_500) -> YapContactsVocabulary {
        YapContactsVocabularyPrimer.vocabulary(from: records, enabled: true, isPrivacyLocked: false, maxTerms: maxTerms)
    }

    func testContactsAreNotReadWhenOffOrLocked() {
        var reads = 0
        func records() -> [YapContactNameRecord] {
            reads += 1
            return [YapContactNameRecord(givenName: "Siobhan")]
        }
        for (enabled, locked) in [(false, false), (true, true), (false, true)] {
            XCTAssertEqual(
                YapContactsVocabularyPrimer.vocabulary(from: records(), enabled: enabled, isPrivacyLocked: locked), .empty
            )
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(
            YapContactsVocabularyPrimer.vocabulary(from: records(), enabled: true, isPrivacyLocked: false).terms, ["Siobhan"]
        )
    }

    func testNamesComeBeforeEverythingElse() {
        let found = vocabulary([
            YapContactNameRecord(
                givenName: "Siobhan", familyName: "Nguyen", nickname: "Shiv", organizationName: "Acme Robotics, Inc.",
                phoneticGivenName: "Shivawn", phoneticFamilyName: "Win"
            ),
            YapContactNameRecord(givenName: "Will", familyName: "Okonkwo"),
        ])
        XCTAssertEqual(found.terms, [
            "Siobhan", "Nguyen", "Okonkwo", "Shivawn", "Win", "Shiv", "Siobhan Nguyen", "Will Okonkwo", "Acme Robotics", "Will",
        ])
        XCTAssertEqual(found.written("shivawn"), "Siobhan")
        XCTAssertEqual(found.written("Maya"), "Maya")
    }

    func testNoiseIsLeftOut() {
        let found = vocabulary([
            YapContactNameRecord(givenName: "J", familyName: "5"),
            YapContactNameRecord(givenName: "+1 (415) 555-0100"),
            YapContactNameRecord(givenName: "maya@example.com"),
            YapContactNameRecord(givenName: "Unknown", organizationName: "www.example.com"),
            YapContactNameRecord(givenName: "Dr. MAYA 🌸", familyName: "o’neil-smith Jr."),
            YapContactNameRecord(givenName: "maya", organizationName: "24/7"),
        ])
        XCTAssertEqual(found.terms, ["Maya", "O'Neil-Smith", "Maya O'Neil-Smith"])
    }

    func testAddressesAreNotNames() {
        for address in [
            "123 Market Street", "450 Mission Ave Apt 4B", "221B Baker St.", "350 5th Ave", "1515 Broadway", "12-14 King's Rd",
            "1 Dr. Carlton B. Goodlett Pl", "9 N. Main Blvd, Suite 500", "77 Sunset Pkwy", "8 Elm Ln", "5 Oak Ct", "6 Bay Way",
            "10 Pine Drive", "PO Box 9", "P.O. Box 12, Reno", "Suite 500", "Unit 12", "450 Mission #4", "Highway 1", "Hauptstraße 5",
            "100 Avenue B", "42nd Street", "San Francisco, CA 94103", "Reno 89501-1234", "London SW1A 1AA", "Ottawa K1A 0B1",
            "Home, 123 Market Street", "123 Market Street\nSan Francisco",
        ] {
            for record in [
                YapContactNameRecord(givenName: address), YapContactNameRecord(familyName: address),
                YapContactNameRecord(nickname: address), YapContactNameRecord(organizationName: address),
                YapContactNameRecord(phoneticGivenName: address),
            ] {
                XCTAssertEqual(vocabulary([record]).terms, [], address)
            }
        }
        // Split into a first and a last name, as Contacts does with what is typed in one line.
        XCTAssertEqual(vocabulary([YapContactNameRecord(givenName: "123", familyName: "Market Street")]).terms, [])
        XCTAssertEqual(vocabulary([YapContactNameRecord(givenName: "123 Market", familyName: "Street")]).terms, [])
        // The name next to an address is still one, and so is one that only looks like it.
        let kept = vocabulary([
            YapContactNameRecord(givenName: "Siobhan", organizationName: "123 Market Street"),
            YapContactNameRecord(givenName: "Maya #2"), YapContactNameRecord(givenName: "Della", familyName: "Street"),
            YapContactNameRecord(organizationName: "24 Hour Fitness"), YapContactNameRecord(organizationName: "Studio 54"),
        ])
        XCTAssertEqual(kept.terms, ["Siobhan", "Maya", "Della", "Della Street", "24 Hour Fitness", "Studio 54", "Street"])
        XCTAssertEqual(vocabulary([YapContactNameRecord(givenName: String(repeating: "Maya ", count: 100_000))]).terms, [])
    }

    func testAccentsAndScriptsAreKept() {
        let found = vocabulary([
            YapContactNameRecord(givenName: "Jose\u{301}"), YapContactNameRecord(givenName: "José"),
            YapContactNameRecord(givenName: "Jose"), YapContactNameRecord(givenName: "小明", familyName: "王"),
            YapContactNameRecord(givenName: "小明", familyName: "欧阳"),
        ])
        XCTAssertEqual(found.terms, ["José", "Jose", "小明", "欧阳", "欧阳小明"])
    }

    func testAPronunciationNeverReplacesARealName() {
        let found = vocabulary([
            YapContactNameRecord(givenName: "Caoimhe", phoneticGivenName: "Keeva"), YapContactNameRecord(givenName: "Keeva"),
        ])
        XCTAssertEqual(found.terms, ["Caoimhe", "Keeva"])
        XCTAssertEqual(found.written("Keeva"), "Keeva")
    }

    func testTheVocabularyIsBounded() {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        let records = (0..<4_000).map { index in
            YapContactNameRecord(givenName: "Zo" + String([letters[index % 26], letters[index / 26 % 26], letters[index / 676]]))
        }
        XCTAssertEqual(vocabulary(records).count, 1_500)
        XCTAssertEqual(vocabulary(records, maxTerms: 9_999).count, 1_500)
        XCTAssertEqual(vocabulary(records, maxTerms: 10).count, 10)
        XCTAssertTrue(vocabulary(records, maxTerms: -1).isEmpty)
    }

    func testPrintingContactsShowsNoNames() {
        let record = YapContactNameRecord(givenName: "Siobhan", familyName: "Nguyen")
        let found = vocabulary([record])
        var dumped = ""
        dump(record, to: &dumped)
        dump(found, to: &dumped)
        for text in ["\(record)", "\(found)", "\([record])", String(reflecting: found), dumped] {
            XCTAssertFalse(text.contains("Siobhan") || text.contains("Nguyen"), text)
        }
        XCTAssertFalse((found as Any) is Encodable)
    }

    // MARK: - Now Playing

    private func snapshot(
        _ kind: YapNowPlayingMediaKind = .podcast, elapsed: Double = 2_538, duration: Double? = 7_200, rate: Double = 1,
        show: String = "Huberman Lab"
    ) -> YapNowPlayingSnapshot {
        YapNowPlayingSnapshot(
            title: "Sleep Toolkit", artistOrShow: show, mediaKind: kind, elapsedSeconds: elapsed, durationSeconds: duration,
            capturedAt: wednesday, playbackRate: rate
        )
    }

    func testLabelsAreShortAndQuiet() {
        XCTAssertEqual(snapshot().label(isPrivacyLocked: false), "Huberman Lab · 42:18")
        XCTAssertEqual(snapshot(elapsed: 3_729).label(isPrivacyLocked: false), "Huberman Lab · 1:02:09")
        XCTAssertEqual(snapshot(show: "").label(isPrivacyLocked: false), "Sleep Toolkit · 42:18")
        XCTAssertEqual(snapshot(.music).label(isPrivacyLocked: false), "Sleep Toolkit · 42:18")
        XCTAssertEqual(snapshot().label(isPrivacyLocked: true), "Podcast · 42:18")
        XCTAssertLessThanOrEqual(snapshot(show: String(repeating: "Long ", count: 40)).label(isPrivacyLocked: false).count, 48)
    }

    func testBrokenPositionsAreHarmless() throws {
        for elapsed in [Double.nan, -Double.infinity, -5] {
            XCTAssertEqual(snapshot(elapsed: elapsed).elapsedSeconds, 0)
        }
        XCTAssertEqual(snapshot(elapsed: 9_000).elapsedSeconds, 7_200)
        XCTAssertNil(snapshot(duration: .nan).durationSeconds)
        XCTAssertNil(snapshot(duration: 0).durationSeconds)
        XCTAssertFalse(snapshot(elapsed: 1e300, duration: nil).label(isPrivacyLocked: false).isEmpty)

        let saved = try JSONDecoder().decode(YapNowPlayingSnapshot.self, from: JSONEncoder().encode(snapshot()))
        XCTAssertEqual(saved, snapshot())
        let newer = #"{"title":"A","mediaKind":"radio","elapsedSeconds":-3,"capturedAt":0}"#
        let decoded = try JSONDecoder().decode(YapNowPlayingSnapshot.self, from: Data(newer.utf8))
        XCTAssertEqual(decoded.mediaKind, .unknown)
        XCTAssertEqual(decoded.elapsedSeconds, 0)
    }

    func testTheQuoteIsTheLastHalfMinute() {
        XCTAssertEqual(snapshot().quoteClip?.start, 2_508)
        XCTAssertEqual(snapshot().quoteClip?.end, 2_538)
        XCTAssertEqual(snapshot().quoteClip?.label, "41:48–42:18")
        XCTAssertEqual(snapshot(elapsed: 12).quoteClip, YapQuoteClipWindow(endingAt: 12))
        XCTAssertEqual(snapshot(elapsed: 12).quoteClip?.start, 0)
        XCTAssertEqual(snapshot(elapsed: 12).quoteClip?.duration, 12)
        XCTAssertNil(snapshot(elapsed: 0).quoteClip)
        XCTAssertNil(snapshot(.music).quoteClip)
        XCTAssertNotNil(snapshot(.audiobook).quoteClip)
        let past = YapQuoteClipWindow(endingAt: 500, durationSeconds: 100)
        XCTAssertEqual([past.start, past.end], [70, 100])
        XCTAssertEqual(YapQuoteClipWindow(endingAt: .nan).duration, 0)
    }

    func testWhatWasPlayingIsPinnedAtTheMark() throws {
        let mark = YapMomentBookmark(timestamp: wednesday.addingTimeInterval(20))
        let anchor = try XCTUnwrap(YapNowPlayingContextAnchor(bookmark: mark, snapshot: snapshot(rate: 1.5)))
        XCTAssertEqual(anchor.momentID, mark.id)
        XCTAssertEqual(anchor.snapshot.elapsedSeconds, 2_568)
        XCTAssertEqual(anchor.deepLinkURL.absoluteString, "yap://moment/\(mark.id.uuidString)")
        XCTAssertEqual(YapNowPlayingContextAnchor(bookmark: mark, snapshot: snapshot(rate: 0))?.snapshot.elapsedSeconds, 2_538)
        let later = YapMomentBookmark(timestamp: wednesday.addingTimeInterval(600))
        XCTAssertNil(YapNowPlayingContextAnchor(bookmark: later, snapshot: snapshot()))
    }

    func testWhatWasPlayingIsPinnedToAnAmbientCard() throws {
        let first = turn("That bit about sleep was good")
        let card = YapAmbientTimeline.episode(of: [first])
        let anchor = try XCTUnwrap(YapNowPlayingContextAnchor(episode: card, snapshot: snapshot()))
        XCTAssertEqual(anchor.momentID, first.id)
        XCTAssertEqual(anchor.surface, .ambientCard)
        XCTAssertEqual(anchor.label(isPrivacyLocked: false), "Huberman Lab · 42:18")
        let early = YapAmbientTimeline.episode(of: [turn("Good morning", at: wednesday.addingTimeInterval(-3_600))])
        XCTAssertNil(YapNowPlayingContextAnchor(episode: early, snapshot: snapshot()))
    }

    func testSpeechPausesForADictationAndMusicWhenAsked() {
        let usual = YapNowPlayingDictationPolicy()
        XCTAssertEqual(YapNowPlayingMediaKind.allCases.filter(usual.shouldPauseForDictation), [.podcast, .audiobook])
        let quiet = YapNowPlayingDictationPolicy(pausesMusic: true)
        XCTAssertTrue(quiet.shouldPauseForDictation(.music))
    }

    func testOnlyWhatYapPausedIsResumed() {
        var playback = YapNowPlayingDictationCoordinator()
        XCTAssertEqual(playback.dictationBegan(playing: .podcast, at: wednesday), .pause)
        XCTAssertEqual(playback.dictationBegan(playing: nil, at: wednesday), .none)
        XCTAssertEqual(playback.dictationEnded(isPlaying: false, at: wednesday.addingTimeInterval(30)), .resume)
        XCTAssertEqual(playback.dictationEnded(isPlaying: false, at: wednesday.addingTimeInterval(31)), .none)

        XCTAssertEqual(playback.dictationBegan(playing: .music, at: wednesday), .none)
        XCTAssertEqual(playback.dictationEnded(isPlaying: true, at: wednesday), .none)

        _ = playback.dictationBegan(playing: .podcast, at: wednesday)
        XCTAssertEqual(playback.dictationEnded(isPlaying: true, at: wednesday), .none)
        _ = playback.dictationBegan(playing: .podcast, at: wednesday)
        XCTAssertEqual(playback.dictationEnded(isPlaying: false, at: wednesday.addingTimeInterval(3_600)), .none)
        _ = playback.dictationBegan(playing: .podcast, at: wednesday)
        playback.userTookOver()
        XCTAssertEqual(playback.dictationEnded(isPlaying: false, at: wednesday), .none)
    }

    func testASecondDictationDoesNotPauseAgain() {
        var playback = YapNowPlayingDictationCoordinator()
        XCTAssertEqual(playback.dictationBegan(playing: .podcast, at: wednesday), .pause)
        let later = wednesday.addingTimeInterval(400)
        XCTAssertEqual(playback.dictationBegan(playing: .podcast, at: later), .none)
        XCTAssertEqual(playback.pausedAt, wednesday)
        // Counted from the first: ten minutes have gone by.
        XCTAssertEqual(playback.dictationEnded(isPlaying: false, at: wednesday.addingTimeInterval(700)), .none)
        XCTAssertEqual(playback.dictationBegan(playing: .podcast, at: later), .pause)
    }

    // MARK: - Shortcuts

    private func assertRefusedWhenLocked<Action: YapShortcutsAction>(
        _ action: Action, line: UInt = #line, answer: Action.Response
    ) {
        var ran = false
        let outcome = YapShortcutsGate.perform(action, isPrivacyLocked: { true }) { _ in
            ran = true
            return answer
        }
        XCTAssertEqual(outcome, .refused(.privacyLocked), line: line)
        XCTAssertFalse(ran, line: line)
    }

    func testEveryQueryIsRefusedUnderPrivacyLock() throws {
        let note = YapMeetingNote(title: "Merger", date: wednesday)
        assertRefusedWhenLocked(YapGetLatestMeetingSummary(), answer: note)
        assertRefusedWhenLocked(YapSearchAmbientTimeline(query: "merger"), answer: .init(hits: []))
        assertRefusedWhenLocked(YapAskMemory(question: "What about the merger?"), answer: .init(answer: "Off", sources: []))
        assertRefusedWhenLocked(YapDraftIssueFromVoice(note: "file a bug"), answer: .init(title: "", summary: ""))
        for refusal in YapShortcutsRefusal.allCases { XCTAssertFalse(refusal.message.isEmpty) }
        XCTAssertThrowsError(try YapMarkdownNoteExporter.markdown(for: note, isPrivacyLocked: true)) {
            XCTAssertEqual($0 as? YapShortcutsRefusal, .privacyLocked)
        }

        // These say nothing back, and work.
        let moment = YapShortcutsMoment(momentID: momentID, date: wednesday)
        XCTAssertEqual(YapShortcutsGate.perform(YapMarkMoment(), isPrivacyLocked: { true }) { _ in moment }.response, moment)
        XCTAssertFalse(YapSaveToAmbient.returnsWords)
        XCTAssertFalse(YapControlMacAmbient.returnsWords)
    }

    func testAnAnswerIsHeldBackWhenTheLockComesOnMeanwhile() async {
        var isLocked = false
        let outcome = YapShortcutsGate.perform(YapAskMemory(question: "When?"), isPrivacyLocked: { isLocked }) { _ in
            isLocked = true
            return .init(answer: "Friday", sources: [])
        }
        XCTAssertEqual(outcome, .refused(.privacyLocked))

        actor Lock {
            var isOn = false
            func turnOn() { isOn = true }
        }
        let lock = Lock()
        let slow = await YapShortcutsGate.perform(YapAskMemory(question: "When?"), isPrivacyLocked: { await lock.isOn }) { _ in
            await lock.turnOn()
            return YapAskMemory.Response(answer: "Friday", sources: [])
        }
        XCTAssertEqual(slow, .refused(.privacyLocked))
    }

    func testAnErrorSaysNothingAboutWhatFailed() {
        struct Leaky: Error { var text = "merger" }
        let outcome = YapShortcutsGate.perform(YapAskMemory(question: "When?"), isPrivacyLocked: { false }) { _ in throw Leaky() }
        XCTAssertEqual(outcome, .refused(.failed))
    }

    func testActionsSurviveJSON() throws {
        func roundTrip<Value: Codable & Equatable>(_ value: Value, line: UInt = #line) throws {
            XCTAssertEqual(try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value)), value, line: line)
        }
        try roundTrip(YapGetLatestMeetingSummary())
        try roundTrip(YapSearchAmbientTimeline(query: "merger", since: wednesday, limit: 5))
        try roundTrip(YapSaveToAmbient(text: "Buy milk"))
        try roundTrip(YapMarkMoment())
        try roundTrip(YapControlMacAmbient(command: .togglePause, macID: momentID))
        try roundTrip(YapAskMemory(question: "When?"))
        try roundTrip(YapDraftIssueFromVoice(note: "file a bug"))
        try roundTrip(YapShortcutsOutcome<YapAskMemory.Response>.refused(.privacyLocked))
        try roundTrip(YapShortcutsOutcome.success(YapShortcutsMoment(momentID: momentID, date: wednesday)))
    }

    func testSearchFindsAmbientTurnsNewestFirst() throws {
        let turns = [
            turn("The café on Valencia is great", speaker: "Maya", at: wednesday.addingTimeInterval(-7_200)),
            turn("Meet at the cafe", at: wednesday),
            turn("The cafe budget", source: .meeting, session: UUID()),
            turn("Something else"),
        ]
        let hits = try YapSearchAmbientTimeline(query: "Cafe").run(on: turns).hits
        XCTAssertEqual(hits.map(\.moment.momentID), [turns[1].id, turns[0].id])
        XCTAssertEqual(try YapSearchAmbientTimeline(query: "maya cafe").run(on: turns).hits.map(\.speaker), ["Maya"])
        XCTAssertEqual(try YapSearchAmbientTimeline(query: "cafe", limit: 1).run(on: turns).hits.count, 1)
        let recent = YapSearchAmbientTimeline(query: "cafe", since: wednesday.addingTimeInterval(-60))
        XCTAssertEqual(try recent.run(on: turns).hits.count, 1)
        XCTAssertThrowsError(try YapSearchAmbientTimeline(query: " ?! ").run(on: turns)) {
            XCTAssertEqual($0 as? YapShortcutsRefusal, .emptyInput)
        }
        XCTAssertThrowsError(try YapSearchAmbientTimeline(query: "zebra").run(on: turns)) {
            XCTAssertEqual($0 as? YapShortcutsRefusal, .nothingFound)
        }
    }

    func testWhatComesInIsCutAtOnce() throws {
        let huge = "merger " + String(repeating: "plan ", count: 1_000_000)
        // One letter with a million accents.
        let stacked = "e" + String(repeating: "\u{301}", count: 1_000_000)

        func json<Action: Encodable>(_ action: Action, _ key: String, _ text: String) throws -> Data {
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(action)) as? [String: Any])
            fields[key] = text
            return try JSONSerialization.data(withJSONObject: fields)
        }
        for text in [huge, stacked] {
            func check(_ kept: [String], _ limit: Int, line: UInt = #line) {
                for kept in kept {
                    XCTAssertLessThanOrEqual(kept.count, limit, line: line)
                    XCTAssertLessThanOrEqual(kept.utf8.count, limit * 32, line: line)
                    XCTAssertFalse(kept.isEmpty, line: line)
                }
            }
            // Made here, and read from what Shortcuts kept.
            let search = YapSearchAmbientTimeline(query: text, limit: 9_999)
            let readSearch = try JSONDecoder().decode(YapSearchAmbientTimeline.self, from: json(search, "query", text))
            check([search.query, readSearch.query], YapSearchAmbientTimeline.queryLimit)
            XCTAssertEqual(search.limit, YapSearchAmbientTimeline.maxResults)
            let ask = YapAskMemory(question: text)
            let readAsk = try JSONDecoder().decode(YapAskMemory.self, from: json(ask, "question", text))
            check([ask.question, readAsk.question], YapAskMemory.questionLimit)
            let issue = YapDraftIssueFromVoice(note: text)
            let readIssue = try JSONDecoder().decode(YapDraftIssueFromVoice.self, from: json(issue, "note", text))
            check([issue.note, readIssue.note], YapVoiceIssueDrafter.noteLimit)
            let save = YapSaveToAmbient(text: text)
            let readSave = try JSONDecoder().decode(YapSaveToAmbient.self, from: json(save, "text", text))
            check([save.text, readSave.text], YapSaveToAmbient.inputLimit)
            check([try save.validatedText()], YapSaveToAmbient.textLimit)

            check([YapReminderDraft(momentID: momentID, title: text).title], YapReminderBridgePlanner.titleLimit)
            check([try XCTUnwrap(draft("I need to call " + text)).title], YapReminderBridgePlanner.titleLimit)
        }
        XCTAssertEqual(YapReminderDraft(momentID: momentID, title: " Call\nMom ").title, "Call Mom")
        XCTAssertEqual(try YapSearchAmbientTimeline(query: "cafe " + String(repeating: " ", count: 100_000)).run(on: [
            turn("Meet at the cafe"),
        ]).hits.count, 1)

        let long = "https://maps.apple.com/?q=" + String(repeating: "a", count: 100_000)
        XCTAssertNil(place(long))
        XCTAssertThrowsError(try clip("Hi", long)) {
            XCTAssertEqual($0 as? YapReadingHighlightClip.Invalid, .unsupportedURL)
        }
    }

    func testStoppingAmbientDoesNotEndAMeeting() throws {
        XCTAssertEqual(try YapControlMacAmbient(command: .start).remoteActionName(isMacInMeeting: true), "startAmbient")
        XCTAssertEqual(try YapControlMacAmbient(command: .stop).remoteActionName(isMacInMeeting: false), "stopSession")
        XCTAssertThrowsError(try YapControlMacAmbient(command: .stop).remoteActionName(isMacInMeeting: true)) {
            XCTAssertEqual($0 as? YapShortcutsRefusal, .meetingInProgress)
        }
        XCTAssertEqual(try YapSaveToAmbient(text: " Buy\nmilk ").validatedText(), "Buy milk")
        XCTAssertThrowsError(try YapSaveToAmbient(text: " \n ").validatedText())
    }

    // MARK: - Notes

    func testANoteIsTheSameMarkdownEveryTime() throws {
        let note = YapMeetingNote(
            title: "Launch \"Sync\"", date: wednesday, attendees: ["Maya", "You"],
            summary: ["Ship Friday", " ", "Beta is stable", "Docs are late", "A fourth"],
            decisions: ["Go with the small launch"],
            actionItems: [.init(text: "Send the deck", owner: "Maya"), .init(text: "Book the room", isDone: true)],
            moments: [
                .init(momentID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, offsetSeconds: 725, text: "Pricing"),
                .init(momentID: momentID, offsetSeconds: 42, text: "Kickoff"),
            ]
        )
        let expected = """
        ---
        title: "Launch \\"Sync\\""
        date: 2026-12-16T10:00:00-08:00
        attendees: ["Maya", "You"]
        tags: ["yap"]
        ---

        # Launch "Sync"

        2026-12-16 10:00

        ## Summary

        - Ship Friday
        - Beta is stable
        - Docs are late

        ## Decisions

        - Go with the small launch

        ## Action Items

        - [ ] Send the deck (Maya)
        - [x] Book the room

        ## Moments

        - [0:42](yap://moment/6F9619FF-8B86-4D11-B42D-00C04FC964FF) Kickoff
        - [12:05](yap://moment/00000000-0000-0000-0000-000000000002) Pricing

        """
        func markdown(_ options: YapMarkdownNoteExporter.Options) throws -> String {
            try YapMarkdownNoteExporter.markdown(for: note, options: options, isPrivacyLocked: false, calendar: calendar)
        }
        XCTAssertEqual(try markdown(.obsidian), expected)
        XCTAssertEqual(try markdown(.obsidian), expected)
        XCTAssertTrue(try markdown(.appleNotes).hasPrefix("# Launch"))
        XCTAssertEqual(
            try YapMarkdownNoteExporter.markdown(
                for: YapMeetingNote(title: " ", date: wednesday), isPrivacyLocked: false, calendar: calendar
            ),
            "# Meeting\n\n2026-12-16 10:00\n"
        )
    }

    func testWhatWasSaidIsNotReadAsMarkdown() {
        let expected = [
            "# not a heading": ##"\# not a heading"##,
            "see [[Secret]] <b>": #"see \[\[Secret\]\] \<b\>"#,
            "- [ ] fake": #"\- \[ \] fake"#,
            "1. first": #"1\. first"#,
            "--- break": #"\--- break"#,
            "C# and 2.5 are fine": "C# and 2.5 are fine",
        ]
        for (said, shown) in expected { XCTAssertEqual(YapMarkdownNoteExporter.escaped(said), shown) }
    }

    func testANoteIsMadeFromAMeeting() {
        let session = YapMeetingSession(title: "Standup", startedAt: wednesday, participants: ["You", "Maya"])
        let turns = [
            turn("We decided to ship on Friday", at: wednesday.addingTimeInterval(10), source: .meeting, session: session.id),
            turn("I'll send the deck", at: wednesday.addingTimeInterval(60), source: .meeting, session: session.id),
            turn("I'll buy milk", at: wednesday.addingTimeInterval(61)),
        ]
        let mark = YapMomentBookmark(
            timestamp: wednesday.addingTimeInterval(12), source: .meeting, sessionId: session.id, offsetSeconds: 12
        )
        let note = YapMeetingNote(session: session, turns: turns, bookmarks: [mark], summary: ["Shipping"])
        XCTAssertEqual(note.decisions, ["We decided to ship on Friday"])
        XCTAssertEqual(note.actionItems.map(\.text), ["I'll send the deck"])
        XCTAssertEqual(note.moments, [.init(momentID: mark.id, offsetSeconds: 12, text: "We decided to ship on Friday")])
    }

    // MARK: - Issues

    func testASpokenBugBecomesAnIssue() throws {
        let draft = try XCTUnwrap(YapVoiceIssueDrafter.draft(from: """
        Hey Yap, file a bug for the keyboard top bar offset, it jumps when I rotate the iPhone. \
        Steps to reproduce: open Notes, then rotate the phone, tap the mic and then rotate back. \
        Expected the bar to stay put. Label it UI and urgent.
        """))
        XCTAssertEqual(draft.title, "Keyboard top bar offset")
        XCTAssertEqual(draft.stepsToReproduce, ["Open Notes", "Rotate the phone", "Tap the mic", "Rotate back"])
        XCTAssertEqual(
            draft.summary,
            "The keyboard top bar offset, it jumps when I rotate the iPhone. Expected the bar to stay put."
        )
        XCTAssertEqual(draft.labels, ["bug", "ui", "urgent", "keyboard", "ios"])
    }

    func testIssuesOfOtherKinds() {
        let task = YapVoiceIssueDrafter.draft(from: "Create a task to update the privacy page")
        XCTAssertEqual(task?.title, "Update the privacy page")
        XCTAssertEqual(task?.labels, ["task"])
        XCTAssertEqual(task?.stepsToReproduce, [])
        let feature = YapVoiceIssueDrafter.draft(from: "open a GitHub feature request for exporting ambient days")
        XCTAssertEqual(feature?.title, "Exporting ambient days")
        XCTAssertEqual(feature?.labels, ["enhancement", "ambient"])
        let plain = YapVoiceIssueDrafter.draft(from: "The app crashes when pairing a Mac")
        XCTAssertEqual(plain?.title, "App crashes when pairing a Mac")
        XCTAssertEqual(plain?.labels, ["bug", "crash", "sync", "macos"])
        let numbered = YapVoiceIssueDrafter.draft(from: "Bug: sync stalls\nSteps:\n1. Open Yap\n2. Lock the phone")
        XCTAssertEqual(numbered?.title, "Sync stalls")
        XCTAssertEqual(numbered?.stepsToReproduce, ["Open Yap", "Lock the phone"])
        let ordered = YapVoiceIssueDrafter.draft(from: """
        There's a bug where audio doesn't play after sync. The steps are: first record a meeting, second sync, \
        third press play. It should play right away.
        """)
        XCTAssertEqual(ordered?.title, "Audio doesn't play after sync")
        XCTAssertEqual(ordered?.stepsToReproduce, ["Record a meeting", "Sync", "Press play"])
        XCTAssertEqual(ordered?.summary, "Audio doesn't play after sync. It should play right away.")
        XCTAssertEqual(ordered?.labels, ["bug", "sync"])
        // About labels and steps, not a list of them.
        XCTAssertEqual(YapVoiceIssueDrafter.draft(from: "Report a bug: tags are lost when I add a label")?.title,
                       "Tags are lost when I add a label")
        XCTAssertEqual(YapVoiceIssueDrafter.draft(from: "File a bug: steps are counted twice")?.title, "Steps are counted twice")
        for nothing in ["", "file a bug", "File a bug report.", "?!"] {
            XCTAssertNil(YapVoiceIssueDrafter.draft(from: nothing), nothing)
        }
        XCTAssertThrowsError(try YapDraftIssueFromVoice(note: " ").run())
        let long = YapVoiceIssueDrafter.draft(from: "file a bug for " + String(repeating: "scrolling ", count: 40))
        XCTAssertLessThanOrEqual(long?.title.count ?? .max, YapVoiceIssueDrafter.titleLimit)
    }

    func testAnIssueHasTheFieldsOfItsTracker() throws {
        let draft = YapVoiceIssueDraft(title: "Offset", summary: "It jumps", stepsToReproduce: ["Rotate"], labels: ["top bar"])
        XCTAssertEqual(draft.body, "## Summary\n\nIt jumps\n\n## Steps to Reproduce\n\n1. Rotate")
        func json(_ tracker: YapVoiceIssueDraft.Tracker) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: draft.webhookBody(for: tracker)) as? [String: Any])
        }
        XCTAssertEqual(try json(.github)["body"] as? String, draft.body)
        XCTAssertEqual(try json(.linear)["description"] as? String, draft.body)
        let fields = try XCTUnwrap(json(.jira)["fields"] as? [String: Any])
        XCTAssertEqual(fields["summary"] as? String, "Offset")
        XCTAssertEqual(fields["labels"] as? [String], ["top-bar"])
    }

    // MARK: - Maps Links

    private func place(_ link: String) -> YapPlaceCandidate? {
        YapMapsLinkParser.place(from: URL(string: link)!)
    }

    func testMapsLinksAreRead() {
        let expected: [(String, String, Double?, Double?, String?)] = [
            ("https://maps.apple.com/?q=Blue+Bottle%20Coffee&ll=37.7823,-122.4078", "Blue Bottle Coffee", 37.7823, -122.4078, nil),
            ("https://maps.apple.com/?address=66%20Mint%20St&ll=37.7823,-122.4078&q=Blue%20Bottle", "Blue Bottle", 37.7823,
             -122.4078, "66 Mint St"),
            ("https://maps.apple.com/place?coordinate=37.7823,-122.4078&name=Mint%20Plaza", "Mint Plaza", 37.7823, -122.4078, nil),
            ("http://maps.apple.com/?q=Tartine&sll=37.76,-122.42", "Tartine", nil, nil, nil),
            ("https://maps.apple.com/?ll=37.7823,-122.4078", "37.78230,-122.40780", 37.7823, -122.4078, nil),
            ("https://maps.google.com/?q=Tartine+Bakery", "Tartine Bakery", nil, nil, nil),
            ("https://maps.google.com/?q=37.7614,-122.4241", "37.76140,-122.42410", 37.7614, -122.4241, nil),
            ("https://www.google.com/maps/place/Tartine+Bakery/@37.76,-122.42,17z", "Tartine Bakery", 37.76, -122.42, nil),
            ("https://www.google.com/maps/place/Caf%C3%A9+A%2BB/@37.76,-122.42,17z/data=!3m1!4b1!3d37.7614!4d-122.4241", "Café A+B",
             37.7614, -122.4241, nil),
            ("https://www.google.co.uk/maps/search/?api=1&query=Dishoom", "Dishoom", nil, nil, nil),
            ("https://www.google.com/maps/dir/?api=1&destination=Dishoom", "Dishoom", nil, nil, nil),
            ("https://www.google.com/maps/@37.76,-122.42,15z", "37.76000,-122.42000", 37.76, -122.42, nil),
        ]
        for (link, name, latitude, longitude, address) in expected {
            let found = place(link)
            XCTAssertEqual(found?.name, name, link)
            XCTAssertEqual(found?.latitude, latitude, link)
            XCTAssertEqual(found?.longitude, longitude, link)
            XCTAssertEqual(found?.addressHint, address, link)
        }
    }

    func testOtherLinksAreNotPlaces() {
        for link in [
            "https://maps.google.com.evil.example/?q=Tartine", "https://evil.example/maps/place/Tartine", "https://maps.apple.com/",
            "https://www.google.com/search?q=Tartine", "ftp://maps.google.com/?q=Tartine", "javascript:alert(1)",
            "https://notgoogle.com/maps/place/Tartine", "https://maps.apple.com/?ll=95,200",
        ] {
            XCTAssertNil(place(link), link)
        }
        XCTAssertNil(place("https://maps.apple.com/?q=Tartine&ll=0,0")?.latitude)
        XCTAssertTrue(YapMapsLinkParser.isShortLink(URL(string: "https://maps.app.goo.gl/abc")!))
        XCTAssertFalse(YapMapsLinkParser.isShortLink(URL(string: "https://maps.apple.com/?q=Tartine")!))
    }

    // MARK: - Saved Places

    private func saved(
        _ name: String, _ latitude: Double? = nil, _ longitude: Double? = nil, address: String? = nil, by speaker: String? = nil,
        after seconds: Double = 0
    ) -> YapSavedPlace {
        YapSavedPlace(
            candidate: YapPlaceCandidate(name: name, latitude: latitude, longitude: longitude, addressHint: address)!,
            recommendedBySpeaker: speaker, savedAt: wednesday.addingTimeInterval(seconds)
        )
    }

    func testTheSamePlaceIsSavedOnce() {
        var shelf = YapSavedPlacesIndex()
        let first = shelf.save(saved("Café Réveille"))
        let again = shelf.save(saved("the cafe reveille", 37.7614, -122.4241, address: "4076 18th St", by: "Maya", after: 60))
        XCTAssertEqual(shelf.count, 1)
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(again.name, "Café Réveille")
        XCTAssertEqual(again.latitude, 37.7614)
        XCTAssertEqual(again.addressHint, "4076 18th St")
        XCTAssertEqual(again.recommendedBySpeaker, "Maya")
        XCTAssertEqual(again.savedAt, wednesday)

        // About 100 m away: the same. A mile away: another branch.
        shelf.save(saved("Cafe Reveille", 37.7623, -122.4241))
        XCTAssertEqual(shelf.count, 1)
        shelf.save(saved("Cafe Reveille", 37.7823, -122.4078))
        XCTAssertEqual(shelf.count, 2)
        // Next door is not the same place. A pin without a name is the one it is on.
        shelf.save(saved("Tartine", 37.7614, -122.4241))
        XCTAssertEqual(shelf.count, 3)
        shelf.save(saved("37.78230,-122.40780", 37.7823, -122.4078))
        XCTAssertEqual(shelf.count, 3)
    }

    func testBranchesWithDifferentAddressesAreTwoPlaces() {
        let shelf = YapSavedPlacesIndex(places: [
            saved("Dishoom", address: "Shoreditch"), saved("Dishoom", address: "King's Cross"), saved("Dishoom", address: "shoreditch"),
        ])
        XCTAssertEqual(shelf.count, 2)
    }

    func testTheShelfIsNewestFirstAndBounded() {
        var shelf = YapSavedPlacesIndex(places: [saved("B", after: 2), saved("C", after: 3), saved("A", after: 1)])
        XCTAssertEqual(shelf.places(isPrivacyLocked: false).map(\.name), ["C", "B", "A"])
        XCTAssertEqual(shelf.places(isPrivacyLocked: true), [])
        for index in 0..<YapSavedPlacesIndex.limit {
            shelf.save(saved("Place \(index)", 10 + Double(index) / 50, 20, after: Double(10 + index)))
        }
        XCTAssertEqual(shelf.count, YapSavedPlacesIndex.limit)
        XCTAssertFalse(shelf.places(isPrivacyLocked: false).contains { $0.name == "C" })
    }

    func testPlacesAreKeptOnDisk() throws {
        let store = YapSavedPlacesStore(directory: folder)
        XCTAssertEqual(try store.places(isPrivacyLocked: false), [])
        let tartine = try store.save(saved("Tartine", 37.7614, -122.4241, by: "Maya"))
        try store.save(saved("Dishoom", after: 5))
        let reopened = YapSavedPlacesStore(directory: folder)
        XCTAssertEqual(try reopened.places(isPrivacyLocked: false).map(\.name), ["Dishoom", "Tartine"])
        XCTAssertEqual(try reopened.places(isPrivacyLocked: false).last, tartine)
        XCTAssertEqual(try reopened.places(isPrivacyLocked: true), [])
        let file = folder.appendingPathComponent("saved-places.json")
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertTrue(try reopened.remove(id: tartine.id))
        XCTAssertEqual(try store.places(isPrivacyLocked: false).map(\.name), ["Dishoom"])
        try store.removeAll()
        XCTAssertEqual(try reopened.places(isPrivacyLocked: false), [])
    }

    func testADamagedFileCostsNoMoreThanItMust() throws {
        let store = YapSavedPlacesStore(directory: folder)
        try store.save(saved("Tartine"))
        let file = folder.appendingPathComponent("saved-places.json")
        // One entry that cannot be read.
        let written = try String(contentsOf: file, encoding: .utf8)
        try Data(("[{\"name\":5}," + written.dropFirst()).utf8).write(to: file)
        XCTAssertEqual(try store.places(isPrivacyLocked: false).map(\.name), ["Tartine"])
        // Not JSON at all: set aside, not written over.
        try Data("not json".utf8).write(to: file)
        try store.save(saved("Dishoom"))
        XCTAssertEqual(try store.places(isPrivacyLocked: false).map(\.name), ["Dishoom"])
        XCTAssertEqual(try String(contentsOf: file.appendingPathExtension("damaged"), encoding: .utf8), "not json")
    }

    func testAPlaceThatCouldNotBeWrittenIsNotCalledSaved() throws {
        // A file where the folder should be.
        try Data().write(to: folder)
        XCTAssertThrowsError(try YapSavedPlacesStore(directory: folder).save(saved("Tartine")))
    }

    func testDirectionsLeadToThePlace() {
        let pinned = saved("Tartine", 37.7614, -122.4241, by: "Maya")
        XCTAssertEqual(pinned.appleMapsDirectionsURL.absoluteString, "https://maps.apple.com/?daddr=37.76140,-122.42410")
        XCTAssertEqual(
            pinned.googleMapsDirectionsURL.absoluteString,
            "https://www.google.com/maps/dir/?api=1&destination=37.76140,-122.42410"
        )
        let named = saved("A+B & Co", address: "Köln")
        XCTAssertEqual(named.appleMapsDirectionsURL.absoluteString, "https://maps.apple.com/?daddr=A%2BB%20%26%20Co,%20K%C3%B6ln")
        XCTAssertEqual(YapMapsLinkParser.place(from: named.googleMapsDirectionsURL)?.name, "A+B & Co, Köln")
    }

    // MARK: - Reading

    private func clip(
        _ quote: String, _ link: String? = "https://example.com/post", at time: Date? = nil, heardIn turns: [YapTranscriptTurn] = [],
        locked: Bool = false
    ) throws -> YapReadingHighlightClip {
        try YapReadingHighlightClip(
            quoteText: quote, sourceURL: link.map { URL(string: $0)! }, clippedAt: time ?? wednesday, heardIn: turns,
            isPrivacyLocked: locked
        )
    }

    func testOnlyWebPagesAreSources() throws {
        XCTAssertEqual(try clip("Hi", "HTTP://example.com/a").sourceURL?.host, "example.com")
        XCTAssertNil(try clip("From Mail", nil).sourceURL)
        for link in ["file:///etc/passwd", "javascript:alert(1)", "ftp://example.com/a", "https:///a", "/relative", "message:abc"] {
            XCTAssertThrowsError(try clip("Hi", link), link) {
                XCTAssertEqual($0 as? YapReadingHighlightClip.Invalid, .unsupportedURL)
            }
        }
        XCTAssertThrowsError(try clip(" \n ")) { XCTAssertEqual($0 as? YapReadingHighlightClip.Invalid, .emptyQuote) }
        XCTAssertEqual(
            try clip("Hi", "https://me:secret@example.com/a?b=1#part:~:text=Hi").sourceURL?.absoluteString,
            "https://example.com/a?b=1#part"
        )
    }

    func testQuotesAreTidiedAndCapped() throws {
        let short = try clip("  First   line \r\n\r\n second\tline ")
        XCTAssertEqual(short.quoteText, "First line\nsecond line")
        XCTAssertFalse(short.isShortened)
        let long = try clip(String(repeating: "word ", count: 5_000))
        XCTAssertLessThanOrEqual(long.quoteText.count, YapReadingHighlightClip.quoteLimit)
        XCTAssertTrue(long.isShortened)
        XCTAssertTrue(long.quoteText.hasSuffix("word…"))
        // One letter with a hundred thousand accents.
        let stacked = try clip("e" + String(repeating: "\u{301}", count: 100_000))
        XCTAssertLessThan(stacked.quoteText.utf8.count, 40_000)
        XCTAssertTrue(stacked.isShortened)
        XCTAssertEqual(try JSONDecoder().decode(YapReadingHighlightClip.self, from: JSONEncoder().encode(long)), long)
    }

    func testTheSourceIsNamed() throws {
        XCTAssertEqual(try clip("Hi", "https://www.example.com/a").sourceLabel, "example.com")
        let article = try YapReadingHighlightClip(
            quoteText: "Hi", articleTitle: "On Sleep", author: "Maya Shah", clippedAt: wednesday, isPrivacyLocked: false
        )
        XCTAssertEqual(article.sourceLabel, "On Sleep · Maya Shah")
    }

    func testHeardWordsAreFoundAndHiddenUnderPrivacyLock() throws {
        let turns = [turn("We should try Parakeet, and maybe that GPU thing, before the merger's announced")]
        let passage = "The merger gives Parakeet a faster GPU, before anything else. Parakeet wins."
        let found = try clip(passage, heardIn: turns)
        XCTAssertEqual(found.heardTerms(isPrivacyLocked: false), ["merger", "Parakeet", "GPU"])
        XCTAssertEqual(found.heardTerms(isPrivacyLocked: true), [])
        // Clipped under the lock, nothing that was said is looked at, and none turns up later.
        XCTAssertEqual(try clip(passage, heardIn: turns, locked: true).heardTerms(isPrivacyLocked: false), [])
    }

    func testClipsAreKeptOnce() throws {
        let store = YapReadingHighlightStore(directory: folder)
        let first = try clip("One")
        XCTAssertTrue(try store.save(first))
        XCTAssertFalse(try store.save(try clip("One", at: wednesday.addingTimeInterval(5))))
        XCTAssertTrue(try store.save(try clip("Two", at: wednesday.addingTimeInterval(9))))
        XCTAssertEqual(try YapReadingHighlightStore(directory: folder).clips(isPrivacyLocked: false).map(\.quoteText), ["Two", "One"])
        XCTAssertEqual(try store.clips(isPrivacyLocked: true), [])
        try store.remove(id: first.id)
        XCTAssertEqual(try store.clips(isPrivacyLocked: false).map(\.quoteText), ["Two"])
    }

    func testClipsAndPlacesSitBetweenWhatWasSaid() throws {
        let turns = [turn("Good morning to all of you"), turn("Back from lunch, everyone", at: wednesday.addingTimeInterval(7_200))]
        let days = YapAmbientTimeline.days(turns: turns, calendar: calendar)
        let read = try clip("A passage", at: wednesday.addingTimeInterval(3_600))
        let older = try clip("Yesterday's", at: wednesday.addingTimeInterval(-86_400))
        let cafe = saved("Tartine", after: 7_300)

        let merged = YapAmbientBridgeTimeline.days(
            days, highlights: [read, older], places: [cafe], isPrivacyLocked: false, calendar: calendar
        )
        XCTAssertEqual(merged.map(\.key), ["2026-12-16", "2026-12-15"])
        let rows = merged[0].rows
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows[0], .place(cafe))
        XCTAssertEqual(rows[3], .highlight(read))
        // The two hours of quiet are now two stretches, one on each side of the clip.
        for index in [2, 4] {
            guard case .ambient(.quiet) = rows[index] else { return XCTFail("Row \(index) is not quiet") }
        }
        XCTAssertEqual(rows[2].start, read.clippedAt)
        XCTAssertEqual(rows[4].end, read.clippedAt)
        XCTAssertEqual(merged[1].rows, [.highlight(older)])

        let locked = YapAmbientBridgeTimeline.days(
            days, highlights: [read, older], places: [cafe], isPrivacyLocked: true, calendar: calendar
        )
        XCTAssertEqual(locked.map(\.key), ["2026-12-16"])
        XCTAssertEqual(locked[0].rows, days[0].items.map(YapAmbientBridgeRow.ambient))
    }

    // MARK: - The Files

    private var ledgerFile: URL { folder.appendingPathComponent("reminder-exports.json") }

    private func task(_ name: String) -> YapReminderDraft {
        YapReminderDraft(momentID: YapSyncID.uuid(from: name), title: name)
    }

    func testFilesAreClosedWhileTheIPhoneIsLocked() throws {
        let store = YapReminderExportStore(directory: folder)
        // The second time, the file takes the place of another.
        for name in ["One", "Two"] {
            _ = try store.claim(task(name))
            let found = try FileManager.default.attributesOfItem(atPath: ledgerFile.path)[.protectionKey] as? FileProtectionType
            try XCTSkipIf(found == nil, "This disk has no protection classes")
            XCTAssertEqual(found, .completeUnlessOpen)
        }
        // Nothing is left of the writing.
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
            ["reminder-exports.json", "reminder-exports.json.lock"]
        )
    }

    func testStoresOnOneFileDoNotWriteOverEachOther() throws {
        let folder = folder!, moment = momentID
        let failures = NSLock()
        var failed = 0
        DispatchQueue.concurrentPerform(iterations: 60) { index in
            do {
                // A store of its own each time, as the app and an intent have.
                let draft = YapReminderDraft(momentID: moment, title: "Task \(index / 2)")
                _ = try YapReminderExportStore(directory: folder).claim(draft)
                let quote = try YapReadingHighlightClip(quoteText: "Quote \(index)", clippedAt: Date(), isPrivacyLocked: false)
                try YapReadingHighlightStore(directory: folder).save(quote)
            } catch {
                failures.lock()
                failed += 1
                failures.unlock()
            }
        }
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(try YapReminderExportStore(directory: folder).ledger().entries.count, 30)
        XCTAssertEqual(try YapReadingHighlightStore(directory: folder).clips(isPrivacyLocked: false).count, 60)
    }

    /// Without the lock between threads, which would let them in one at a time: as processes.
    func testAFolderAndItsLockCanBeMadeByManyAtOnce() throws {
        let folder = folder!, failures = NSLock()
        var failed: [String] = []
        for round in 0..<200 {
            let new = folder.appendingPathComponent("\(round)/a/b")
            DispatchQueue.concurrentPerform(iterations: 6) { _ in
                do {
                    let opened = try XCTUnwrap(YapAppBridgeStorage.openFolder(new, creating: true))
                    defer { close(opened) }
                    close(try XCTUnwrap(YapAppBridgeStorage.openLock("x.lock", in: opened)))
                } catch {
                    failures.lock()
                    failed.append("\(error)")
                    failures.unlock()
                }
            }
        }
        XCTAssertEqual(failed, [])
    }

    #if os(macOS)
    /// Runs this very test in processes of its own, which all claim at the same time.
    func testProcessesDoNotWriteOverEachOther() throws {
        let environment = ProcessInfo.processInfo.environment
        let each = 40, rounds = 20
        let names = ["A", "B", "C"]
        if let shared = environment["YAP_BRIDGE_FOLDER"], let name = environment["YAP_BRIDGE_CHILD"] {
            let shared = URL(fileURLWithPath: shared)
            /// Goes on when every process has come this far.
            func meet(_ point: String) throws {
                try Data().write(to: shared.appendingPathComponent("\(point)-\(name)"))
                let deadline = Date().addingTimeInterval(120)
                while !names.allSatisfy({ access(shared.appendingPathComponent("\(point)-\($0)").path, F_OK) == 0 }) {
                    guard Date() < deadline else { throw POSIXError(.ETIMEDOUT) }
                    usleep(200)
                }
            }
            // Folders that none of them has made yet.
            for round in 0..<rounds {
                try meet("round\(round)")
                let new = shared.appendingPathComponent("new/\(round)/deep")
                XCTAssertTrue(try YapReminderExportStore(directory: new).claim(task(name)))
            }
            try meet("ready")
            let store = YapReminderExportStore(directory: shared.appendingPathComponent("new/shared"))
            var won = 0
            for index in 0..<each {
                XCTAssertTrue(try store.claim(task("\(name) \(index)")))
                // Every process wants this one as well.
                if try store.claim(task("Shared \(index)")) { won += 1 }
            }
            try Data("\(won)".utf8).write(to: shared.appendingPathComponent("won-" + name))
            return
        }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func output(_ name: String) -> URL { folder.appendingPathComponent("output-" + name) }
        let children = try names.map { name in
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = [
                "-XCTest", "YapCoreTests.YapAppBridgesTests/testProcessesDoNotWriteOverEachOther",
                Bundle(for: Self.self).bundlePath,
            ]
            child.environment = environment.merging(["YAP_BRIDGE_FOLDER": folder.path, "YAP_BRIDGE_CHILD": name]) { $1 }
            try Data().write(to: output(name))
            let log = try FileHandle(forWritingTo: output(name))
            child.standardOutput = log
            child.standardError = log
            try child.run()
            return child
        }
        defer { for child in children where child.isRunning { child.terminate() } }
        for (name, child) in zip(names, children) {
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0, (try? String(contentsOf: output(name), encoding: .utf8)) ?? "")
        }
        for round in 0..<rounds {
            let new = folder.appendingPathComponent("new/\(round)/deep")
            XCTAssertEqual(try YapReminderExportStore(directory: new).ledger().entries.count, names.count)
        }
        let ledger = try YapReminderExportStore(directory: folder.appendingPathComponent("new/shared")).ledger()
        XCTAssertEqual(ledger.entries.count, (names.count + 1) * each)
        let won = try names.map { name in
            Int(try String(contentsOf: folder.appendingPathComponent("won-" + name), encoding: .utf8)) ?? 0
        }
        XCTAssertEqual(won.reduce(0, +), each, "Each shared reminder is made by one process")
    }
    #endif

    func testAStoreWaitsForTheLockOfAnother() throws {
        let store = YapReminderExportStore(directory: folder)
        XCTAssertTrue(try store.claim(task("One")))
        // Opened anew, so it is as foreign to the store as another process's.
        let lock = open(ledgerFile.path + ".lock", O_RDWR)
        XCTAssertGreaterThanOrEqual(lock, 0)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX), 0)
        let done = expectation(description: "claimed"), early = expectation(description: "claimed under the lock")
        early.isInverted = true
        let two = task("Two")
        DispatchQueue.global().async {
            XCTAssertEqual(try? store.claim(two), true)
            early.fulfill()
            done.fulfill()
        }
        wait(for: [early], timeout: 0.3)
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        wait(for: [done], timeout: 60)
    }

    func testLinksAreNotFollowed() throws {
        let files = FileManager.default
        let real = folder.appendingPathComponent("real"), linked = folder.appendingPathComponent("linked")
        try files.createDirectory(at: real, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: linked, withDestinationURL: real)
        let victim = folder.appendingPathComponent("victim")
        try Data("[]".utf8).write(to: victim)

        func assertRefused(_ directory: URL, line: UInt = #line) {
            let store = YapSavedPlacesStore(directory: directory)
            for attempt in [
                { _ = try store.save(self.saved("Tartine")) }, { _ = try store.places(isPrivacyLocked: false) },
            ] {
                XCTAssertThrowsError(try attempt(), line: line) {
                    XCTAssertEqual($0 as? YapAppBridgeStoreError, .notAPlainFile, line: line)
                }
            }
        }
        assertRefused(linked)
        XCTAssertThrowsError(try YapSavedPlacesStore(directory: linked).removeAll())
        XCTAssertEqual(try files.contentsOfDirectory(atPath: real.path), [])

        for name in ["saved-places.json.lock", "saved-places.json"] {
            let link = real.appendingPathComponent(name)
            try? files.removeItem(at: link)
            try files.createSymbolicLink(at: link, withDestinationURL: victim)
            assertRefused(real)
            try files.removeItem(at: link)
        }
        XCTAssertEqual(try Data(contentsOf: victim), Data("[]".utf8))
    }

    func testNoLinkOnTheWayIsFollowed() throws {
        let files = FileManager.default
        let root = folder.appendingPathComponent("root"), destination = folder.appendingPathComponent("destination")
        for folder in [root, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        try files.createSymbolicLink(at: root.appendingPathComponent("parent"), withDestinationURL: destination)
        try files.createSymbolicLink(at: root.appendingPathComponent("nowhere"), withDestinationURL: folder.appendingPathComponent("none"))

        func assertRefused(_ directory: URL, line: UInt = #line) throws {
            let places = YapSavedPlacesStore(directory: directory), quotes = YapReadingHighlightStore(directory: directory)
            let ledger = YapReminderExportStore(directory: directory)
            let quote = try clip("One")
            for attempt in [
                { try places.save(self.saved("Tartine")) }, { _ = try places.places(isPrivacyLocked: false) }, places.removeAll,
                { try quotes.save(quote) }, { _ = try quotes.clips(isPrivacyLocked: false) }, quotes.removeAll,
                { _ = try ledger.claim(self.task("One")) }, { _ = try ledger.ledger() }, ledger.recover,
            ] as [() throws -> Void] {
                XCTAssertThrowsError(try attempt(), line: line) {
                    XCTAssertEqual($0 as? YapAppBridgeStoreError, .notAPlainFile, line: line)
                }
            }
        }
        for path in ["parent/nested", "parent/nested/deeper", "parent", "nowhere", "nowhere/nested"] {
            try assertRefused(root.appendingPathComponent(path))
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("none").path))

        // Nor when what it leads to is a store already.
        let nested = destination.appendingPathComponent("nested")
        try YapSavedPlacesStore(directory: nested).save(saved("Tartine"))
        let before = try files.contentsOfDirectory(atPath: nested.path).sorted()
        try assertRefused(root.appendingPathComponent("parent/nested"))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: nested.path).sorted(), before)
        XCTAssertEqual(try YapSavedPlacesStore(directory: nested).places(isPrivacyLocked: false).count, 1)
    }

    func testAFolderThatIsReplacedMeanwhileIsNotWrittenThrough() throws {
        let files = FileManager.default
        let own = folder.appendingPathComponent("own"), moved = folder.appendingPathComponent("moved")
        let destination = folder.appendingPathComponent("destination")
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = YapAppBridgeFile<YapReminderExportLedger>(url: own.appendingPathComponent("list.json"))
        try file.update(default: YapReminderExportLedger()) { ledger in
            // Read already, not yet written: its path now leads elsewhere.
            try files.moveItem(at: own, to: moved)
            try files.createSymbolicLink(at: own, withDestinationURL: destination)
            ledger.claim(task("One"))
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: moved.path).sorted(), ["list.json", "list.json.lock"])
    }

    func testAnUnreadableEntryCountsWhereverItIs() throws {
        let store = YapReminderExportStore(directory: folder)
        XCTAssertTrue(try store.claim(task("First")))
        let limit = YapReminderExportLedger.limit
        let valid: [Any] = (0..<limit).map { _ in ["momentID": UUID().uuidString, "loopID": UUID().uuidString] }
        let known = task("Known")
        let last: Any = ["momentID": known.momentID.uuidString, "loopID": known.id.uuidString]
        func assertRefused(_ entries: [Any], line: UInt = #line) throws {
            let data = try JSONSerialization.data(withJSONObject: ["entries": entries])
            try data.write(to: ledgerFile)
            XCTAssertThrowsError(try store.claim(task("New")), line: line) {
                XCTAssertEqual($0 as? YapAppBridgeStoreError, .needsRecovery, line: line)
            }
            XCTAssertEqual(try Data(contentsOf: ledgerFile), data, line: line)
        }
        // Older than the newest `limit`, among them, and the newest of all.
        for entries in [[5] + valid, valid + [5], valid.dropLast() + [5] + valid.suffix(1), [5] + valid + valid + [last]] {
            try assertRefused(entries)
            XCTAssertTrue(try store.ledger().hasUnreadableEntries)
        }
        // One that is in there is still known to be.
        XCTAssertFalse(try store.claim(known))
        // Many times too long: none of it is trusted.
        try assertRefused(Array(repeating: 5, count: limit * 4 + 1))
        XCTAssertThrowsError(try store.ledger())

        // A little too long with nothing wrong: the oldest is known as well.
        try JSONSerialization.data(withJSONObject: ["entries": [last] + valid]).write(to: ledgerFile)
        XCTAssertFalse(try store.ledger().hasUnreadableEntries)
        XCTAssertFalse(try store.claim(known))
    }

    func testADamagedLedgerNeverExportsTwice() throws {
        let store = YapReminderExportStore(directory: folder)
        let one = task("One"), two = task("Two"), three = task("Three")
        XCTAssertTrue(try store.claim(one))
        XCTAssertTrue(try store.claim(two))
        let whole = try String(contentsOf: ledgerFile, encoding: .utf8)
        func damage(_ change: (String) -> String) throws { try Data(change(whole).utf8).write(to: ledgerFile) }
        func assertNeedsRecovery(_ draft: YapReminderDraft, line: UInt = #line) {
            XCTAssertThrowsError(try store.claim(draft), line: line) {
                XCTAssertEqual($0 as? YapAppBridgeStoreError, .needsRecovery, line: line)
            }
        }

        // One id lost: the other still says which it was, and the rest works as ever.
        for id in [two.id, two.momentID] {
            try damage { $0.replacingOccurrences(of: id.uuidString, with: "?") }
            XCTAssertFalse(try store.claim(one))
            XCTAssertFalse(try store.claim(two))
            XCTAssertTrue(try store.claim(three))
            XCTAssertFalse(try store.claim(two))
        }

        // Both lost: what is left is known, and nothing new is claimed, for it could be the lost one.
        let written = try JSONSerialization.jsonObject(with: Data(whole.utf8)) as? [String: Any]
        let entries = try XCTUnwrap(written?["entries"] as? [Any])
        for bad in [5, "x", NSNull(), [String: Any](), ["loopID": 7]] as [Any] {
            let data = try JSONSerialization.data(withJSONObject: ["entries": [bad, entries[0]]])
            try data.write(to: ledgerFile)
            XCTAssertFalse(try store.claim(one))
            assertNeedsRecovery(two)
            XCTAssertEqual(try Data(contentsOf: ledgerFile), data)
        }
        // Still so after the file was written again without it.
        try store.release(one)
        assertNeedsRecovery(two)
        assertNeedsRecovery(one)

        // The user says to go on: the entries that could be read are kept.
        try JSONSerialization.data(withJSONObject: ["entries": [5, entries[0]]]).write(to: ledgerFile)
        try store.recover()
        XCTAssertFalse(try store.claim(one))
        XCTAssertTrue(try store.claim(three))

        // Not a ledger at all: refused and left as it is, however often it is tried.
        for broken in ["", "not json", "[]", "{}", #"{"entries":5}"#, #"{"entries":null}"#, String(whole.dropLast(9))] {
            try damage { _ in broken }
            assertNeedsRecovery(one)
            assertNeedsRecovery(one)
            XCTAssertThrowsError(try store.ledger())
            XCTAssertThrowsError(try store.release(one))
            XCTAssertEqual(try String(contentsOf: ledgerFile, encoding: .utf8), broken)
        }
        try store.recover()
        XCTAssertTrue(try store.claim(one))
        XCTAssertEqual(
            try String(contentsOf: ledgerFile.appendingPathExtension("damaged"), encoding: .utf8), String(whole.dropLast(9))
        )
        // Nothing is wrong now, so there is nothing to recover.
        try store.recover()
        XCTAssertFalse(try store.claim(one))
    }

    func testAFileThatIsTooLargeIsNotRead() throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // Valid but for its size, so only the size can be what it is refused for.
        func grow(_ name: String, _ start: String) throws -> URL {
            let file = folder.appendingPathComponent(name)
            var data = Data(start.utf8)
            data.append(Data(repeating: UInt8(ascii: " "), count: YapAppBridgeStorage.maxBytes + 1 - data.count))
            try data.write(to: file)
            return file
        }
        let place = String(decoding: try JSONEncoder().encode([saved("Tartine")]), as: UTF8.self)
        let quote = String(decoding: try JSONEncoder().encode([clip("One")]), as: UTF8.self)

        let places = YapSavedPlacesStore(directory: folder)
        let shelf = try grow("saved-places.json", place)
        XCTAssertEqual(try places.places(isPrivacyLocked: false), [])
        XCTAssertTrue(files.fileExists(atPath: shelf.appendingPathExtension("damaged").path))
        // One byte less, and it is read.
        try Data(contentsOf: shelf.appendingPathExtension("damaged")).dropLast().write(to: shelf)
        XCTAssertEqual(try places.places(isPrivacyLocked: false).map(\.name), ["Tartine"])

        _ = try grow("reading-highlights.json", quote)
        XCTAssertEqual(try YapReadingHighlightStore(directory: folder).clips(isPrivacyLocked: false), [])
        _ = try grow("reminder-exports.json", #"{"entries":[]}"#)
        XCTAssertThrowsError(try YapReminderExportStore(directory: folder).claim(task("One"))) {
            XCTAssertEqual($0 as? YapAppBridgeStoreError, .needsRecovery)
        }
    }

    func testAListThatIsTooLongIsNotRead() throws {
        struct Counted: Decodable {
            nonisolated(unsafe) static var made = 0
            init(from decoder: Decoder) throws { Self.made += 1 }
        }
        struct List: Decodable {
            var count: Int
            init(from decoder: Decoder) throws {
                count = try YapBoundedList.read(Counted.self, from: decoder, longest: 40).elements.count
            }
        }
        func read(_ count: Int) throws -> Int {
            Counted.made = 0
            let json = "[" + Array(repeating: "1", count: count).joined(separator: ",") + "]"
            return try JSONDecoder().decode(List.self, from: Data(json.utf8)).count
        }
        XCTAssertEqual(try read(10), 10)
        XCTAssertEqual(try read(40), 40)
        XCTAssertEqual(Counted.made, 40)
        XCTAssertThrowsError(try read(41))
        XCTAssertThrowsError(try read(900_000))
        XCTAssertEqual(Counted.made, 0)
        // A list that is a little too long keeps its newest.
        let limit = YapSavedPlacesIndex.limit
        let many = (0...limit).map { saved("Place \($0)", after: Double($0)) }
        let shelf = try JSONDecoder().decode(YapSavedPlacesIndex.self, from: JSONEncoder().encode(many))
        XCTAssertEqual(shelf.count, limit)
        XCTAssertEqual(shelf.places(isPrivacyLocked: false).first?.name, "Place \(limit)")
    }

    func testYapCanReadWhatItWrites() throws {
        // Fewer clips than there may be, and more than fits in a file.
        let long = String(repeating: "読", count: YapReadingHighlightClip.quoteLimit - 10)
        let clips = try (0..<348).map { try clip("\(1_000 + $0) \(long)", at: wednesday.addingTimeInterval(Double($0))) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("reading-highlights.json")
        let store = YapReadingHighlightStore(directory: folder)
        try JSONEncoder().encode(Array(clips[..<340])).write(to: file)
        XCTAssertEqual(try store.clips(isPrivacyLocked: false).count, 340)
        for clip in clips[340..<348] { XCTAssertTrue(try store.save(clip)) }
        let kept = try store.clips(isPrivacyLocked: false)
        XCTAssertEqual(kept.first, clips[347])
        XCTAssertGreaterThan(kept.count, 300)
        XCTAssertLessThan(kept.count, 348)
        XCTAssertEqual(kept, Array(clips[..<348].suffix(kept.count).reversed()))
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, YapAppBridgeStorage.maxBytes)
    }

    // MARK: - The Rules of the Folder

    func testTheBridgesImportFoundationAlone() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/YapCore/AppBridges")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 6)
        for file in files {
            let imports = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { $0.range(of: #"^\s*(@\w+\s+)?import\s"#, options: .regularExpression) != nil }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
        }
    }
}
