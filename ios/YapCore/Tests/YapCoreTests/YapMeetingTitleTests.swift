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

    func testATitleSomebodyGaveIsNeverReplaced() {
        var named = [meeting("Budget Review")]
        XCTAssertFalse(YapMeetingTitle.apply("Bleed Gate Fix", to: meetingID, in: &named))
        XCTAssertFalse(YapMeetingTitle.apply("Bleed Gate Fix", to: meetingID, in: &named, isAsked: true))
        XCTAssertEqual(named[0].title, "Budget Review")

        // Somebody who typed "Meeting" meant it, until they ask for another.
        var typed = [meeting("Meeting", origin: .user)]
        XCTAssertFalse(YapMeetingTitle.apply("Bleed Gate Fix", to: meetingID, in: &typed))
        XCTAssertEqual(typed[0].title, "Meeting")
        XCTAssertTrue(YapMeetingTitle.apply("Bleed Gate Fix", to: meetingID, in: &typed, isAsked: true))
        XCTAssertEqual(typed[0].title, "Bleed Gate Fix")

        var waiting = [meeting("Meeting · 6:35 AM")]
        XCTAssertFalse(YapMeetingTitle.apply("Bleed Gate Fix", to: UUID(), in: &waiting), "deleted meanwhile")
        XCTAssertFalse(YapMeetingTitle.apply("Meeting", to: meetingID, in: &waiting))
        XCTAssertTrue(YapMeetingTitle.apply("Bleed Gate Fix", to: meetingID, in: &waiting))
        XCTAssertEqual(waiting[0].title, "Bleed Gate Fix")
        XCTAssertEqual(waiting[0].titleOrigin, .generated)
        XCTAssertFalse(YapMeetingTitle.apply("Another Title", to: meetingID, in: &waiting), "once it has one it keeps it")
    }

    func testRenamingRecordsWhoseTitleItIsAndOldMeetingsStillLoad() throws {
        let saved = try JSONEncoder().encode(meeting("Bleed Gate Fix", origin: .generated))
        XCTAssertEqual(try JSONDecoder().decode(YapMeetingSession.self, from: saved).titleOrigin, .generated)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        old["titleOrigin"] = nil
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
        for raw in [
            "", "  \n ", "\"\"", "Meeting", "Transcript", "Summary", "Meeting Summary", "Team Discussion", "OneWord", "Untitled Meeting",
            "Meeting · 6:35 AM", "Meeting — Dec 7, 7:01 AM", "Sure, here is a title for your meeting.", "I cannot do that",
            "This is a long sentence that explains what the meeting was about today", "12 34", "Title:",
            String(repeating: "a", count: 60) + " " + String(repeating: "b", count: 60),
        ] {
            XCTAssertNil(YapMeetingTitle.sanitized(raw), raw)
        }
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
    }
}
