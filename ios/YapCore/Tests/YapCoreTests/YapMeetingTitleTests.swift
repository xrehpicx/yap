import Foundation
import XCTest
@testable import YapCore

final class YapMeetingTitleTests: XCTestCase {
    private let meetingID = UUID()

    private func turns(_ texts: String...) -> [YapTranscriptTurn] {
        texts.enumerated().map { index, text in
            YapTranscriptTurn(
                speaker: "Speaker \(index % 2 + 1)", text: text,
                timestamp: Date(timeIntervalSince1970: 1_000 + Double(index)), source: .meeting, sessionId: meetingID
            )
        }
    }

    private func meeting(_ title: String, origin: YapMeetingTitleOrigin? = nil) -> YapMeetingSession {
        YapMeetingSession(id: meetingID, title: title, startedAt: Date(timeIntervalSince1970: 1_000), isActive: false, titleOrigin: origin)
    }

    // MARK: - Placeholder

    func testThePlaceholderIsKnownInEveryWayIOSWritesATime() {
        for title in [
            "", "  ", "Meeting", "meeting", "Meeting ·", "Meeting · 6:35 AM", "Meeting · 6:35\u{202F}AM", "Meeting · 2:42\u{00A0}PM",
            "Meeting · 14:05", "Meeting · 14.05", "Meeting · 6:35 p. m.", "Meeting · 上午6:35", "Meeting · 오후 6:35", "Meeting · ٦:٣٥ ص",
        ] {
            XCTAssertTrue(YapMeetingTitle.isPlaceholder(title), title)
        }
        for title in [
            "Meeting · Budget", "Meeting · 3:00 Sync", "Meeting · Sync 3:00 PM", "Meeting · Q3", "Meeting with Sarah", "Meetings",
            "Budget Review", "6:35 AM", "Meeting · 3:00 PM with Sarah", "Meeting - 3:00 PM",
        ] {
            XCTAssertFalse(YapMeetingTitle.isPlaceholder(title), title)
        }
        for locale in ["en_US", "en_GB", "de_DE", "fr_FR", "ja_JP", "zh_CN", "zh_TW", "ko_KR", "ar_EG", "hi_IN", "es_MX", "fi_FI"] {
            let locale = Locale(identifier: locale)
            for hour in [3, 9, 12, 15, 22] {
                let title = YapMeetingTitle.placeholder(for: Date(timeIntervalSince1970: Double(hour) * 3_600), locale: locale)
                XCTAssertTrue(YapMeetingTitle.isPlaceholder(title, locale: locale), "\(locale.identifier): \(title)")
            }
        }
    }

    /// `apply` with nothing having happened to the meeting since the work on `title` began.
    private func apply(_ title: String, to meetings: inout [YapMeetingSession], isAsked: Bool = false) -> Bool {
        YapMeetingTitle.apply(title, to: meetingID, in: &meetings, replacing: meetings[0].titleVersion, isAsked: isAsked)
    }

    func testATitleSomebodyGaveIsNeverReplaced() {
        var named = [meeting("Budget Review")]
        XCTAssertFalse(apply("Bleed Gate Fix", to: &named))
        XCTAssertFalse(apply("Bleed Gate Fix", to: &named, isAsked: true))
        XCTAssertEqual(named[0].title, "Budget Review")

        // Somebody who typed "Meeting" meant it, until they ask for another.
        var typed = [meeting("Meeting", origin: .user)]
        XCTAssertFalse(apply("Bleed Gate Fix", to: &typed))
        XCTAssertEqual(typed[0].title, "Meeting")
        XCTAssertTrue(apply("Bleed Gate Fix", to: &typed, isAsked: true))
        XCTAssertEqual(typed[0].title, "Bleed Gate Fix")

        var waiting = [meeting("Meeting · 6:35 AM")]
        XCTAssertFalse(
            YapMeetingTitle.apply("Bleed Gate Fix", to: UUID(), in: &waiting, replacing: waiting[0].titleVersion), "deleted meanwhile"
        )
        XCTAssertFalse(apply("Meeting", to: &waiting))
        XCTAssertTrue(apply("Bleed Gate Fix", to: &waiting))
        XCTAssertEqual(waiting[0].title, "Bleed Gate Fix")
        XCTAssertEqual(waiting[0].titleOrigin, .generated)
        XCTAssertFalse(apply("Another Title", to: &waiting), "once it has one it keeps it")
    }

    func testAMeetingRenamedWhileATitleIsWorkedOutKeepsWhatWasTyped() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-title-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "com.yap.tests.meeting-title.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
        let id = YapMeetingLibrary.localID(meetingID)

        for before in [meeting("Meeting · 6:35 AM"), meeting("Meeting", origin: .user)] {
            // Each is what was typed, one after another, before the answer came.
            for typed in [["Meeting"], ["Meeting · 6:35 AM"], ["Meeting · 7:00 AM"], ["Budget Review"], ["Budget Review", before.title]] {
                for isAsked in [true, false] {
                    store.saveMeetings([before])
                    let version = try XCTUnwrap(store.loadMeetings().first).titleVersion
                    for name in typed { store.renameMeeting(id: id, to: name) }
                    var meetings = store.loadMeetings()
                    XCTAssertFalse(
                        YapMeetingTitle.apply("Bleed Gate Fix", to: meetingID, in: &meetings, replacing: version, isAsked: isAsked),
                        "\(before.title) → \(typed), asked \(isAsked)"
                    )
                    XCTAssertEqual(meetings.map(\.title), [try XCTUnwrap(typed.last)])
                    XCTAssertEqual(meetings.map(\.titleOrigin), [.user])
                }
            }
        }

        // Asked for again after the rename, it is given one.
        var meetings = store.loadMeetings()
        meetings[0].rename(to: "Meeting")
        XCTAssertTrue(apply("Bleed Gate Fix", to: &meetings, isAsked: true))
        // Notes typed meanwhile do not cost the meeting its title.
        var noted = [meeting("Meeting · 6:35 AM")]
        let version = noted[0].titleVersion
        noted[0].notes = "Call Sarah"
        XCTAssertTrue(YapMeetingTitle.apply("Bleed Gate Fix", to: meetingID, in: &noted, replacing: version))
    }

    func testTheAppGivesATitleOnlyToTheVersionItWasWorkedOutFor() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bridge = try String(contentsOf: root.appendingPathComponent("Yap/Services/YapDictationBridge.swift"), encoding: .utf8)
        let start = try XCTUnwrap(bridge.range(of: "private func nameMeeting(_ id: UUID"))
        let naming = bridge[start.lowerBound...].prefix(2_500)
        let version = try XCTUnwrap(naming.range(of: "?.titleVersion else { return nil }"))
        let work = try XCTUnwrap(naming.range(of: "await self.title(for: said"))
        let given = try XCTUnwrap(naming.range(of: "replacing: version"))
        XCTAssertTrue(version.lowerBound < work.lowerBound && work.lowerBound < given.lowerBound)
        XCTAssertFalse(bridge.contains(".titleOrigin = .user"), "a rename goes through rename(to:), which counts it")

        // The title it already has, typed again, is a rename like any other, and stops the work.
        func body(_ name: String) throws -> Substring {
            let start = try XCTUnwrap(bridge.range(of: name), name)
            let end = try XCTUnwrap(bridge.range(of: "\n    }\n", range: start.upperBound..<bridge.endIndex))
            return bridge[start.lowerBound..<end.lowerBound]
        }
        let active = try body("func renameActiveMeeting(")
        XCTAssertTrue(active.contains("guard !trimmed.isEmpty, var meeting = activeMeeting else { return }"))
        XCTAssertTrue(active.contains("meeting.rename(to: trimmed)") && active.contains("stopNamingMeeting("))
        XCTAssertTrue(try body("func renameMeeting(id: String").contains("stopNamingMeeting(uuid)"))
        let stop = try body("private func stopNamingMeeting(")
        XCTAssertTrue(stop.contains("namingTasks[id]?.cancel()") && stop.contains("macTitleRequests[id]?.cancel()"))
        for view in ["MeetingDetailView", "MeetingsTabView"] {
            let source = try String(contentsOf: root.appendingPathComponent("Yap/Views/\(view).swift"), encoding: .utf8)
            XCTAssertTrue(source.contains(".takesTitle("), view)
        }
    }

    func testTheTitleAMeetingAlreadyHasIsSavedWhenItIsSubmitted() throws {
        func entry(_ session: YapMeetingSession, isLocked: Bool = false) throws -> YapMeetingLibraryEntry {
            try XCTUnwrap(YapMeetingLibrary.entries(sessions: [session], vibes: [], turns: [], privacyLockEnabled: isLocked).first)
        }
        for title in ["Meeting", "Meeting · 6:35 AM"] {
            for origin in [YapMeetingTitleOrigin.user, nil] {
                XCTAssertTrue(try entry(meeting(title, origin: origin)).takesTitle(" \(title) "), title)
            }
        }
        // What Privacy Lock shows in place of a title Yap made does not replace that title.
        let hidden = try entry(meeting("Bleed Gate Fix", origin: .generated), isLocked: true)
        XCTAssertTrue(YapMeetingTitle.isPlaceholder(hidden.title))
        XCTAssertFalse(hidden.takesTitle(hidden.title))
        XCTAssertTrue(hidden.takesTitle("Budget Review"))
        // A meeting from the Mac keeps following its title there.
        let mac = YapVibesMeeting(id: "mac-1", title: "Northwind", createdAt: YapVibesDates.iso(Date()))
        let fromMac = try XCTUnwrap(YapMeetingLibrary.entries(sessions: [], vibes: [mac], turns: [], privacyLockEnabled: false).first)
        XCTAssertFalse(fromMac.takesTitle("Northwind"))
        XCTAssertTrue(fromMac.takesTitle("Northwind Kickoff"))
    }

    func testRenamingRecordsWhoseTitleItIsAndOldMeetingsStillLoad() throws {
        let saved = try JSONEncoder().encode(meeting("Bleed Gate Fix", origin: .generated))
        XCTAssertEqual(try JSONDecoder().decode(YapMeetingSession.self, from: saved).titleOrigin, .generated)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        old["titleOrigin"] = nil
        old["titleRevision"] = nil
        XCTAssertNil(try JSONDecoder().decode(YapMeetingSession.self, from: JSONSerialization.data(withJSONObject: old)).titleOrigin)
        old["titleOrigin"] = "something newer"
        XCTAssertNil(try JSONDecoder().decode(YapMeetingSession.self, from: JSONSerialization.data(withJSONObject: old)).titleOrigin)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-title-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "com.yap.tests.meeting-title.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
        store.saveMeetings([meeting("Bleed Gate Fix", origin: .generated)])
        store.renameMeeting(id: YapMeetingLibrary.localID(meetingID), to: "Meeting")
        XCTAssertEqual(store.loadMeetings().map(\.titleOrigin), [.user])
        XCTAssertFalse(YapMeetingTitle.awaitsTitle(store.loadMeetings()[0]))
    }

    func testPrivacyLockHidesATitleMadeFromWhatWasSaid() {
        let sessions = [meeting("Bleed Gate Fix", origin: .generated), meeting("Budget Review", origin: .user), meeting("Old Title")]
        XCTAssertEqual(sessions.hidingGeneratedTitles(false), sessions)
        let hidden = sessions.hidingGeneratedTitles(true)
        XCTAssertTrue(YapMeetingTitle.isPlaceholder(hidden[0].title))
        XCTAssertEqual(hidden.dropFirst().map(\.title), ["Budget Review", "Old Title"])

        let entries = YapMeetingLibrary.entries(
            sessions: [sessions[0]], vibes: [], turns: turns("We should fix the bleed gate."), annotations: YapMeetingAnnotations(),
            recordingMeeting: nil, privacyLockEnabled: true
        )
        XCTAssertFalse(entries.contains { $0.title.contains("Bleed") })
    }

    func testPrivacyLockHidesEveryMeetingTitleInYapLocalVibes() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let id = YapMeetingLibrary.localID(meetingID)
        func fromMac(_ id: String, _ title: String, isAmbient: Bool = false, isLocked: Bool = false, at: String? = nil) -> YapVibesMeeting {
            YapVibesMeeting(
                id: id, title: title, createdAt: at ?? YapVibesDates.iso(start), isAmbient: isAmbient, isLocked: isLocked,
                summary: "Secret summary", highlights: ["Secret highlight"], caption: "Secret caption"
            )
        }
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(start), macName: "Studio", timeZone: "UTC",
            meetings: [
                fromMac(id, "Secret Project"), fromMac("mac-1", "Secret Merger"), fromMac("mac-2", "Secret Talk", isAmbient: true),
                fromMac("mac-3", "Secret Vault", isAmbient: true, isLocked: true), fromMac("mac-4", "Secret Date", at: "nonsense"),
            ]
        )
        let said = [YapTranscriptTurn(speaker: "You", text: "Hello there", timestamp: start, source: .meeting, sessionId: meetingID)]
        for origin in [YapMeetingTitleOrigin.generated, .user, nil] {
            let session = YapMeetingSession(id: meetingID, title: "Secret Project", startedAt: start, isActive: false, titleOrigin: origin)
            func snapshot(_ isLocked: Bool) -> YapVibesSnapshot {
                YapLocalVibesBuilder.snapshot(
                    mac: mac, turns: said, dictations: [], sessions: [session], privacyLockEnabled: isLocked, now: start
                )
            }
            XCTAssertEqual(snapshot(false).meetings.filter { $0.title == "Secret Project" }.count, 2)
            let locked = snapshot(true)
            XCTAssertEqual(locked.meetings.count, 6)
            for meeting in locked.meetings where !meeting.isAmbient {
                XCTAssertTrue(YapMeetingTitle.isPlaceholder(meeting.title), meeting.title)
            }
            XCTAssertEqual(locked.meetings.first { $0.id == "mac-1" }?.title, YapMeetingTitle.placeholder(for: start))
            XCTAssertEqual(locked.meetings.first { $0.id == "mac-2" }?.title, YapVibesMeeting.lockedTitle)
            XCTAssertEqual(locked.meetings.first { $0.id == "mac-3" }?.title, YapVibesMeeting.lockedTitle)
            XCTAssertEqual(locked.meetings.first { $0.id == "mac-4" }?.title, "Meeting")
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(locked), as: UTF8.self).contains("Secret"))
        }
        // The Meetings tab hides them too when it is handed the Mac's meetings as they came.
        let entries = YapMeetingLibrary.entries(sessions: [], vibes: mac.meetings, turns: [], privacyLockEnabled: true)
        XCTAssertEqual(entries.filter { $0.title.contains("Secret") }.map(\.id), [])
    }

    // MARK: - Cleaning

    func testAModelsAnswerIsCleaned() {
        for (raw, title) in [
            ("Title: \"Desktop App Crash Fix & Release.\"\nExtra explanation", "Desktop App Crash Fix & Release"),
            ("## **Q3 Budget Deck Review**", "Q3 Budget Deck Review"),
            ("**Title:** Bleed Gate Fix", "Bleed Gate Fix"),
            ("“Microphone   Onboarding Flow”", "Microphone Onboarding Flow"),
            ("Meeting Title: Release Planning", "Release Planning"),
            ("\n\n- Release Planning\n", "Release Planning"),
            ("Topics in Machine Learning", "Topics in Machine Learning"),
            ("Budget Deck and Pricing Review for the Third Quarter", "Budget Deck and Pricing Review"),
            ("来週の予算会議", "来週の予算会議"),
        ] {
            XCTAssertEqual(YapMeetingTitle.sanitized(raw), title, raw)
        }
        // The same list as in the Mac's `testMeetingTitleLosesQuotesAndMarkdownWhereverTheyAre`.
        for (raw, title) in [
            (#"Roadmap "Q4" Review"#, "Roadmap Q4 Review"),
            ("Q4 **Roadmap** Review", "Q4 Roadmap Review"),
            ("Roadmap “Q4” Review", "Roadmap Q4 Review"),
            ("Roadmap 'Q4' Review", "Roadmap Q4 Review"),
            ("Roadmap ‘Q4 Plan’ Review", "Roadmap Q4 Plan Review"),
            ("Fix `parseTitle` Crash", "Fix parseTitle Crash"),
            ("Q4 __Roadmap__ *Budget* ~~Old~~ _Review_", "Q4 Roadmap Budget Old Review"),
            ("***Q4*** Roadmap ** Review", "Q4 Roadmap Review"),
            ("Q4 [Roadmap](https://example.com/a_(b)?q=1) Review", "Q4 Roadmap Review"),
            ("[**Roadmap** Review](https://example.com)", "Roadmap Review"),
            ("Roadmap Review [Notes](https://exam", "Roadmap Review Notes"),
            ("**Title:** ## \"Q4\" Roadmap ##", "Q4 Roadmap"),
            ("O'Brien's Budget Review", "O'Brien's Budget Review"),
            ("Don’t Ship O’Brien’s Build", "Don’t Ship O’Brien’s Build"),
            ("'Don't Ship' Decision", "Don't Ship Decision"),
            ("Users' Feedback Review", "Users' Feedback Review"),
            ("Rock 'n' Roll Playlist", "Rock 'n' Roll Playlist"),
            ("Rename user_id Column", "Rename user_id Column"),
            ("Fix C# Issue #42", "Fix C# Issue #42"),
            ("Budget [Draft] Review (Q4)", "Budget [Draft] Review (Q4)"),
            ("Q4 [outer [inner [deep]]](https://x) Review", "Q4 outer [inner [deep]] Review"),
            ("Q4 [a [b](https://x/(1)) c](https://y/((2))) Review", "Q4 a b c Review"),
            ("Q4 ![Roadmap [v2]](https://x [y) Review", "Q4 Roadmap [v2] Review"),
            ("Q4 Roadmap \\", "Q4 Roadmap"),
            (#"\"Q4\" \*Roadmap\* \[Review\](https://x)"#, "Q4 Roadmap Review"),
            (#"Fix AC\DC \ Playback"#, "Fix AC DC Playback"),
            ("\u{1B}Q4\u{200B} Road\u{200D}map\u{FEFF} \u{202E}Review\u{2066}\u{07}", "Q4 Road map Review"),
            ("> – Release Planning_", "Release Planning"),
        ] {
            XCTAssertEqual(YapMeetingTitle.sanitized(raw), title, raw)
            XCTAssertEqual(YapMeetingTitle.sanitized(title), title, "cleaning it again changes nothing")
        }
        // Any depth, and in no time: a pattern would go over these again and again.
        let depth = 20_000
        let deep = String(repeating: "[", count: depth) + "Roadmap" + String(repeating: "](x)", count: depth)
        XCTAssertEqual(YapMeetingTitle.sanitized("Q4 " + deep + " Review"), "Q4 Roadmap Review")
        let started = Date()
        for hostile in ["[", "[a](", "[](", "](", "\\", "![", "[a](b", "(", "[a]"] {
            _ = YapMeetingTitle.sanitized("Q4 " + String(repeating: hostile, count: depth) + " Review")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        XCTAssertNil(YapMeetingTitle.sanitized("Meeting **Summary**"))
        XCTAssertNil(YapMeetingTitle.sanitized("Meeting\u{200B}\u{1B}"))
        XCTAssertNil(YapMeetingTitle.sanitized("[](https://example.com) \"\""))
        for raw in [
            "", "  \n ", "\"\"", "Meeting", "Transcript", "Summary", "Meeting Summary", "Team Discussion", "OneWord", "Untitled Meeting",
            "Meeting · 6:35 AM", "Meeting — Dec 7, 7:01 AM", "Sure, here is a title for your meeting.", "I cannot do that",
            "This is a long sentence that explains what the meeting was about today", "12 34", "Title:",
            String(repeating: "a", count: 60) + " " + String(repeating: "b", count: 60),
        ] {
            XCTAssertNil(YapMeetingTitle.sanitized(raw), raw)
        }
    }

    /// Yap for iPhone and Yap for Mac clean a title by the same code, which neither can import
    /// from the other.
    func testAMeetingTitleIsCleanedByTheSameRulesOnIPhoneAndMac() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let rules = try [
            "ios/YapCore/Sources/YapCore/YapMeetingTitle.swift", "native/Sources/yap-helper/Meeting/MeetingTitleGenerator.swift",
        ].map { path -> Substring in
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let start = try XCTUnwrap(source.range(of: "// MARK: - Characters and Markdown (the same"), path)
            let end = try XCTUnwrap(source.range(of: "// MARK: End of what is the same"), path)
            return source[start.lowerBound..<end.lowerBound]
        }
        XCTAssertTrue(rules[0].contains("func withoutLinks") && rules[0].contains("func oneLine"))
        XCTAssertTrue(rules[0] == rules[1], "change both, or neither")
    }

    func testATitleThatHasNothingToDoWithWhatWasSaidIsRefused() {
        let said = turns("We need to fix the crash in the bleed gate before the release.")
        XCTAssertEqual(YapMeetingTitle.accepted("Title: Bleed Gate Crash Fix", for: said), "Bleed Gate Crash Fix")
        XCTAssertNil(YapMeetingTitle.accepted("Microphone Onboarding Flow Simplification", for: said), "one of the examples")
        let german = turns("Wir müssen das Budget für das nächste Quartal planen und die Zahlen prüfen.")
        XCTAssertEqual(YapMeetingTitle.accepted("Quarterly Financial Planning", for: german), "Quarterly Financial Planning")
    }

    // MARK: - Enough to Name

    func testSilenceAndSmallTalkAreNotNamed() {
        for said in [
            [], turns(""), turns(" ... "), turns("Um."), turns("Thank you."), turns("Okay, yeah, um, okay, yes, hello, hi."),
            turns("you you you you you"), turns("Yeah.", "Okay.", "Right."), turns("What is it that we do?"),
        ] {
            XCTAssertFalse(YapMeetingTitle.hasEnoughToName(said), "\(said.map(\.text))")
            XCTAssertNil(YapMeetingTitle.extractive(from: said), "\(said.map(\.text))")
        }
        XCTAssertTrue(YapMeetingTitle.hasEnoughToName(turns("Fix the login crash.")))
        XCTAssertTrue(YapMeetingTitle.hasEnoughToName(turns("来週の予算について話しましょう")))
    }

    // MARK: - Extractive

    func testAShortRecordingIsNamedAfterItsOwnWords() {
        for (text, title) in [
            ("Um, so we need to fix the crash in the bleed gate and cut a new release today.", "Bleed Gate"),
            ("Okay, I'm just testing the new recording feature on my iPhone.", "Recording Feature"),
            ("Can you send the updated budget deck to Sarah before Friday?", "Budget Deck"),
        ] {
            let found = YapMeetingTitle.extractive(from: turns(text))
            XCTAssertTrue(found?.contains(title) == true, "\(text) → \(found ?? "nil")")
        }
    }

    func testWhatCameUpMostNamesALongMeeting() throws {
        let said = turns(
            "Let's go over the onboarding flow first.", "The onboarding flow has too many screens.",
            "I saw a funny purple elephant balloon yesterday.", "People drop out of the onboarding flow at the microphone screen.",
            "So the microphone screen goes first.", "Agreed, microphone screen first."
        )
        let title = try XCTUnwrap(YapMeetingTitle.extractive(from: said))
        XCTAssertEqual(title, "Onboarding Flow & Microphone Screen")
        for _ in 0..<5 { XCTAssertEqual(YapMeetingTitle.extractive(from: said), title) }
    }

    func testNumbersAddressesAndOtherLanguagesStayOutOfATitle() throws {
        let title = try XCTUnwrap(YapMeetingTitle.extractive(from: turns(
            "Send the pricing sheet to raj@example.com, my number is 415 555 0100 and the code is A1B2C3."
        )))
        XCTAssertFalse(title.contains(where: \.isNumber), title)
        XCTAssertFalse(title.lowercased().contains("example"), title)
        for text in [
            "Wir müssen das Budget für das nächste Quartal planen und die Zahlen prüfen.",
            "Il faut que nous parlions du budget pour le prochain trimestre avec les équipes.",
            "Нам нужно обсудить бюджет следующего квартала и планы команды.",
        ] {
            XCTAssertNil(YapMeetingTitle.extractive(from: turns(text)), text)
        }
    }

    func testEveryTitleItMakesPassesItsOwnRules() {
        let words = "budget deck release crash microphone the we of and pricing Sarah onboarding a to is server migration".split(separator: " ")
        for seed in 1...200 {
            let text = (0..<(4 + seed % 40)).map { words[($0 * seed * 7 + seed) % words.count] }.joined(separator: seed % 3 == 0 ? ", " : " ")
            guard let title = YapMeetingTitle.extractive(from: turns(text)) else { continue }
            XCTAssertEqual(YapMeetingTitle.sanitized(title), title)
            XCTAssertTrue((2...YapMeetingTitle.maximumWords).contains(title.split(separator: " ").count), title)
        }
    }

    // MARK: - Excerpt

    func testAnExcerptOfALongMeetingKeepsItsBeginningAndItsEndWithinTheLimit() {
        XCTAssertEqual(YapMeetingTitle.excerpt(turns("Hello\nthere", "  ", "Ship it")), "Speaker 1: Hello there\nSpeaker 1: Ship it")
        let long = (0..<400).map { "Line number \($0) of the meeting" }
        let said = long.map { turns($0)[0] }
        let excerpt = YapMeetingTitle.excerpt(said)
        XCTAssertLessThanOrEqual(excerpt.count, YapMeetingTitle.excerptCharacters)
        XCTAssertGreaterThan(excerpt.count, YapMeetingTitle.excerptCharacters / 2)
        XCTAssertTrue(excerpt.hasPrefix("Speaker 1: Line number 0 "))
        XCTAssertTrue(excerpt.hasSuffix("Line number 399 of the meeting"))
        XCTAssertEqual(excerpt.components(separatedBy: "[...]").count, 3)
        let one = YapMeetingTitle.excerpt(turns(String(repeating: "word ", count: 5_000)))
        XCTAssertLessThanOrEqual(one.count, YapMeetingTitle.excerptCharacters)
        XCTAssertGreaterThan(one.count, 1_000)
    }

    // MARK: - Asking a Mac

    private final class Transport: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [(host: String, request: YapHTTPRequest)] = []
        private let answer: @Sendable (String) throws -> YapHTTPResponse

        init(answer: @escaping @Sendable (String) throws -> YapHTTPResponse) { self.answer = answer }

        var titled: [(host: String, request: YapHTTPRequest)] {
            lock.withLock { requests.filter { $0.request.path == "/v1/compute/meeting-title" } }
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.withLock { requests.append((endpoint.name, request)) }
            return try answer(endpoint.name)
        }
    }

    private func mac(_ host: String) -> YapPairedMac {
        YapPairedMac(id: UUID(), macName: host, token: "tok-\(host)", lastHost: host)
    }

    private func ask(
        _ transport: Transport, _ macs: [YapPairedMac], maySend: @escaping @Sendable () async -> Bool = { true }
    ) async -> YapMeetingTitleReport {
        await YapMeetingTitleOffloader(api: YapMacComputeAPI(transport: transport), busyRetryDelay: 0.01).run(
            route: YapComputeRoute(macs: macs), transcript: "Speaker 1: Ship it",
            knownEndpoints: Dictionary(uniqueKeysWithValues: macs.map { ($0.id, YapSyncEndpoint(host: $0.macName)) }), maySend: maySend
        )
    }

    private func reply(_ status: Int, _ body: String) -> YapHTTPResponse {
        YapHTTPResponse(status: status, body: Data(body.utf8))
    }

    func testAMacIsAskedWithItsTokenAndTheTranscriptAlone() async throws {
        let transport = Transport { _ in self.reply(200, #"{"title":"Release Planning","macName":"Studio","llmModel":null,"ms":210}"#) }
        let studio = mac("10.0.0.1")
        let report = await ask(transport, [studio, mac("10.0.0.2")])
        XCTAssertEqual(report.title, "Release Planning")
        XCTAssertEqual(report.logResult, "ok")
        XCTAssertEqual(report.reachedEndpoints[studio.id], YapSyncEndpoint(host: "10.0.0.1"))
        XCTAssertEqual(transport.titled.map(\.host), ["10.0.0.1"], "the first to answer is the last to be asked")
        let request = try XCTUnwrap(transport.titled.first?.request)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers["Authorization"], "Bearer tok-10.0.0.1")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: request.body) as? [String: String], ["transcript": "Speaker 1: Ship it"])
    }

    func testAMacThatCannotHandsOnAndOneWithNoTitleDoesNot() async {
        let refusing = Transport { host in
            switch host {
            case "10.0.0.1": return self.reply(403, #"{"error":"off","code":"disabled"}"#)
            case "10.0.0.2": return self.reply(404, "{}")
            case "10.0.0.3": return self.reply(503, #"{"error":"busy","code":"busy"}"#)
            default: return self.reply(200, #"{"title":"Release Planning"}"#)
            }
        }
        let report = await ask(refusing, (1...4).map { mac("10.0.0.\($0)") })
        XCTAssertEqual(report.attempts.map(\.failure), [.disabled, .unsupported, .busy])
        XCTAssertEqual(report.title, "Release Planning")
        XCTAssertEqual(refusing.titled.map(\.host), ["10.0.0.1", "10.0.0.2", "10.0.0.3", "10.0.0.3", "10.0.0.4"], "a busy one is asked twice")

        let empty = Transport { _ in self.reply(200, #"{"title":null,"macName":"Studio","ms":3}"#) }
        let none = await ask(empty, [mac("10.0.0.1"), mac("10.0.0.2")])
        XCTAssertNil(none.title)
        XCTAssertEqual(none.logResult, "no_title")
        XCTAssertEqual(empty.titled.count, 1)

        let garbled = await ask(Transport { _ in self.reply(200, "nope") }, [mac("10.0.0.1")])
        XCTAssertEqual(garbled.attempts.map(\.failure), [.badResponse])
    }

    func testNothingIsSentWhilePrivacyLockIsOn() async {
        let transport = Transport { _ in self.reply(200, #"{"title":"Release Planning"}"#) }
        let locked = await ask(transport, [mac("10.0.0.1")], maySend: { false })
        XCTAssertNil(locked.title)
        XCTAssertEqual(locked.logResult, "skipped")
        XCTAssertTrue(transport.titled.isEmpty)

        // Switched on while the first Mac was being asked: the second is not.
        final class Lock: @unchecked Sendable { var looks = 0 }
        let lock = Lock()
        let failing = Transport { _ in self.reply(503, #"{"code":"unavailable"}"#) }
        let report = await ask(failing, [mac("10.0.0.1"), mac("10.0.0.2")], maySend: {
            lock.looks += 1
            return lock.looks <= 2
        })
        XCTAssertNil(report.title)
        XCTAssertEqual(failing.titled.map(\.host), ["10.0.0.1"])

        // Switched on while the Mac was thinking: what it says then is not used, and nobody else is asked.
        lock.looks = 0
        let late = await ask(transport, [mac("10.0.0.1"), mac("10.0.0.2")], maySend: {
            lock.looks += 1
            return lock.looks <= 2
        })
        XCTAssertNil(late.title)
        XCTAssertEqual(late.attempts.map(\.failure), [.privacyLocked])
        XCTAssertEqual(transport.titled.map(\.host), ["10.0.0.1"])
    }

    /// What the app adds to that: no route under the lock, and the lock looked at both as it is on
    /// screen and as it is saved, each time.
    func testTheAppAsksNobodyForATitleUnderTheLock() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bridge = try String(contentsOf: root.appendingPathComponent("Yap/Services/YapDictationBridge.swift"), encoding: .utf8)
        XCTAssertTrue(bridge.contains("guard mayAskForTitles, route.usesMac else { return nil }"))
        XCTAssertTrue(bridge.contains("await self?.mayAskForTitles ?? false"))
        XCTAssertTrue(bridge.contains(
            "!settings.privacyLockEnabled && !store.loadPrivacyLockEnabled() && !store.isPrivacyLockOnOrUnknown"))
        let manager = try String(contentsOf: root.appendingPathComponent("Yap/Services/YapSyncManager.swift"), encoding: .utf8)
        XCTAssertTrue(manager.contains("filter { gate.allows($0, for: work) && $0.does(work) }"))
    }
}
