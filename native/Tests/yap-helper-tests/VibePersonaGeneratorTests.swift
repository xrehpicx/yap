import Foundation
import XCTest

@testable import yap_helper

final class VibePersonaGeneratorTests: XCTestCase {
    private let iso = ISO8601DateFormatter()
    private var now: Date { iso.date(from: "2026-12-09T20:00:00Z")! }
    private var cacheURL: URL!

    override func setUp() {
        super.setUp()
        cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-vibe-persona-\(UUID().uuidString.prefix(8))", isDirectory: true)
            .appendingPathComponent("vibe-persona.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func report(words: Int = 30, seconds: Double = 12, takes: Int = 5) -> VibeAnalytics.Report {
        let history = (0..<takes).map { i in
            HistoryEntry(
                at: "2026-12-0\(i % 7 + 1)T07:30:00Z",
                text: "Actually let's ship it " + Array(repeating: "now", count: max(0, words - 4)).joined(separator: " "),
                raw: nil, audioSeconds: seconds, transcribeMs: 40, delivery: "pasted",
                model: "fluid-speech-pro", emotion: "neutral", emotionScore: 0.9
            )
        }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        return VibeAnalytics.buildReport(history: history, meetings: [], now: now, calendar: utc)
    }

    // MARK: Parsing

    func testParsesCleanJSON() {
        let parsed = VibePersonaGenerator.parse(#"{"title":"Dawn Shipwright","tagline":"150 wpm before 8 AM — you ship while everyone else is still booting."}"#)
        XCTAssertEqual(parsed?.title, "Dawn Shipwright")
        XCTAssertEqual(parsed?.tagline, "150 wpm before 8 AM — you ship while everyone else is still booting.")
    }

    func testParsesFencedJSONWithChatter() {
        let raw = """
        Sure! Here you go:
        ```json
        {
          "title": "Quiet  Torch",
          "tagline": "Short 12-word turns that always land."
        }
        ```
        """
        let parsed = VibePersonaGenerator.parse(raw)
        XCTAssertEqual(parsed?.title, "Quiet Torch")
        XCTAssertEqual(parsed?.tagline, "Short 12-word turns that always land.")
    }

    func testRejectsInvalidEmptyAndClicheReplies() {
        XCTAssertNil(VibePersonaGenerator.parse(""))
        XCTAssertNil(VibePersonaGenerator.parse("not json at all"))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"","tagline":""}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"Builder","tagline":"One word titles are not allowed here."}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"The Very Long Five Word Title","tagline":"Too many words in that title."}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"Rapid Builder","tagline":"Too short"}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"Zen Operator","tagline":"Ice-cold composure, nothing rattles you."}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"AI Whisperer","tagline":"You talk to models all day at 150 wpm."}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"Synergy Captain","tagline":"Pure synergy across every single call."}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"Calm \"Ship\" Lead","tagline":"Quotes inside the title are rejected."}"#))
        XCTAssertNil(VibePersonaGenerator.parse(#"{"title":"Calm Lead"}"#))
        let long = String(repeating: "x", count: 141)
        XCTAssertNil(VibePersonaGenerator.parse("{\"title\":\"Calm Lead\",\"tagline\":\"\(long)\"}"))
    }

    // MARK: Prompt

    func testPromptCarriesOnlyVoiceDNAAndAFewSnippets() {
        let r = report()
        let msgs = VibePersonaGenerator.messages(for: r)
        XCTAssertEqual(msgs.map { $0["role"] }, ["system", "user"])
        let system = msgs[0]["content"] ?? ""
        XCTAssertTrue(system.contains("Zen Operator") && system.contains("synergy"), "system prompt must forbid clichés")
        let user = msgs[1]["content"] ?? ""
        XCTAssertTrue(user.contains("Pace: 150 words per minute"), user)
        XCTAssertTrue(user.contains("Calm score: 100%"), user)
        XCTAssertTrue(user.contains("Peak time: 7:30 AM (Early Bird)"), user)
        XCTAssertLessThanOrEqual(user.components(separatedBy: "\n- ").count - 1, 4)
    }

    // MARK: Cache + fingerprint

    func testGenerateSavesCacheAndReusesItUntilFingerprintChanges() async {
        let r = report()
        let calls = Counter()
        let completer: VibePersonaGenerator.Completer = { _ in
            await calls.increment()
            return #"{"title":"Dawn Shipwright","tagline":"150 wpm before 8 AM — you ship while everyone else boots."}"#
        }

        let first = await VibePersonaGenerator.generate(from: r, cacheURL: cacheURL, completer: completer, now: now)
        XCTAssertEqual(first?.title, "Dawn Shipwright")
        XCTAssertEqual(first?.fingerprint, VibePersonaGenerator.fingerprint(for: r))
        XCTAssertEqual(VibePersonaGenerator.loadCached(from: cacheURL), first)
        XCTAssertEqual(VibePersonaGenerator.cachedPersona(for: r, cacheURL: cacheURL), first)

        // Same fingerprint → cache hit, no LLM call.
        let second = await VibePersonaGenerator.generate(from: r, cacheURL: cacheURL, completer: completer, now: now)
        XCTAssertEqual(second, first)
        let afterHit = await calls.value
        XCTAssertEqual(afterHit, 1)

        // force → always regenerates.
        _ = await VibePersonaGenerator.generate(from: r, force: true, cacheURL: cacheURL, completer: completer, now: now)
        let afterForce = await calls.value
        XCTAssertEqual(afterForce, 2)

        // Faster pace → new fingerprint → cache miss.
        let faster = report(seconds: 9) // 200 wpm
        XCTAssertNotEqual(VibePersonaGenerator.fingerprint(for: faster), VibePersonaGenerator.fingerprint(for: r))
        XCTAssertNil(VibePersonaGenerator.cachedPersona(for: faster, cacheURL: cacheURL))
        _ = await VibePersonaGenerator.generate(from: faster, cacheURL: cacheURL, completer: completer, now: now)
        let afterMiss = await calls.value
        XCTAssertEqual(afterMiss, 3)
    }

    func testFingerprintIgnoresSmallDrift() {
        // 150 vs. 155 wpm share a 10-wpm bucket; 5 vs. 6 samples share a 20-sample bucket.
        XCTAssertEqual(
            VibePersonaGenerator.fingerprint(for: report(seconds: 12)),
            VibePersonaGenerator.fingerprint(for: report(seconds: 11.7, takes: 6))
        )
    }

    func testGenerateReturnsNilAndKeepsCacheOnBadReply() async {
        let r = report()
        let good = VibePersona(title: "Old Persona", tagline: "Still here after a failed regenerate.", fingerprint: "old", generatedAt: "x")
        VibePersonaGenerator.save(good, to: cacheURL)
        let bad: VibePersonaGenerator.Completer = { _ in "Sorry, I can't help with that." }
        let unavailable: VibePersonaGenerator.Completer = { _ in nil }
        let badResult = await VibePersonaGenerator.generate(from: r, cacheURL: cacheURL, completer: bad, now: now)
        XCTAssertNil(badResult)
        let unavailableResult = await VibePersonaGenerator.generate(from: r, force: true, cacheURL: cacheURL, completer: unavailable, now: now)
        XCTAssertNil(unavailableResult)
        XCTAssertEqual(VibePersonaGenerator.loadCached(from: cacheURL), good)
    }

    func testEmptyReportNeverCallsModel() async {
        let empty = VibeAnalytics.buildReport(history: [], meetings: [], now: now)
        let calls = Counter()
        let result = await VibePersonaGenerator.generate(from: empty, force: true, cacheURL: cacheURL, completer: { _ in
            await calls.increment()
            return nil
        }, now: now)
        XCTAssertNil(result)
        let n = await calls.value
        XCTAssertEqual(n, 0)
    }

    func testRejectsSpeakerProperNameAndAmbientAndOmitsNameFromPrompt() {
        // Banned "ambient" and speaker proper name in title are rejected.
        XCTAssertNil(VibePersonaGenerator.parse(
            #"{"title":"Pooja Ambient","tagline":"157 wpm crisp bursts across three calls."}"#,
            forbiddenName: "Pooja"
        ))
        XCTAssertNil(VibePersonaGenerator.parse(
            #"{"title":"Pooja Sprinter","tagline":"157 wpm crisp bursts across three calls."}"#,
            forbiddenName: "Pooja"
        ))
        XCTAssertNil(VibePersonaGenerator.parse(
            #"{"title":"Ambient Closer","tagline":"157 wpm crisp bursts across three calls."}"#
        ))
        let clean = VibePersonaGenerator.parse(
            #"{"title":"Crisp Inquirer","tagline":"157 wpm with 24% questions and 6-word bursts."}"#,
            forbiddenName: "Pooja"
        )
        XCTAssertEqual(clean?.title, "Crisp Inquirer")

        // Fingerprint carries v2 schema prefix and person prompt does NOT leak the speaker's proper name.
        let meeting = MeetingTranscriptDocument(
            id: "m1", title: "Ambient — Today", createdAt: "2026-12-09T12:15:00Z",
            status: .completed, captureMode: .singleMic, languageMode: .auto,
            speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja", isYou: false)],
            segments: [
                MeetingSegment(speakerId: "S0", speakerLabel: "Pooja", start: 0, end: 4, text: "Should we check the build again?", channel: .mic, emotion: "neutral", emotionScore: 0.9),
            ],
            isAmbient: true
        )
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let full = VibeAnalytics.buildReport(history: [], meetings: [meeting], now: now, calendar: utc)
        let spReport = full.speakerProfile(for: "pooja")!.asReport()
        XCTAssertTrue(VibePersonaGenerator.fingerprint(for: spReport).hasPrefix("v2|"))
        let userPrompt = VibePersonaGenerator.userPrompt(for: spReport)
        XCTAssertFalse(userPrompt.contains("Pooja"), "speaker proper name should not be passed into persona prompt: \(userPrompt)")
        XCTAssertTrue(userPrompt.contains("meeting participant"), userPrompt)
    }

    func testSecondPersonVoicePromptAndThirdPersonSanitizer() {
        // Prompt for self profile explicitly enforces 2nd-person voice ("You", never "This speaker").
        let selfReport = report()
        let system = VibePersonaGenerator.messages(for: selfReport)[0]["content"] ?? ""
        XCTAssertTrue(system.contains("2nd-person") && system.contains("This speaker"), system)

        // Direct sanitizer converts common 3rd-person prefixes cleanly to 2nd-person.
        XCTAssertEqual(
            VibePersonaGenerator.sanitizeSecondPersonTagline("This speaker delivers crisp 143 wpm updates with zero filler."),
            "You deliver crisp 143 wpm updates with zero filler."
        )
        XCTAssertEqual(
            VibePersonaGenerator.sanitizeSecondPersonTagline("The speaker keeps meetings grounded at 90% chill."),
            "You keep meetings grounded at 90% chill."
        )
        XCTAssertEqual(
            VibePersonaGenerator.sanitizeSecondPersonTagline("They speak directly in 11-word bursts."),
            "You speak directly in 11-word bursts."
        )
        XCTAssertEqual(
            VibePersonaGenerator.sanitizeSecondPersonTagline("Speaks quickly with minimal filler, getting straight to the point."),
            "You speak quickly with minimal filler, getting straight to the point."
        )
        // Already 2nd-person or metric-led taglines stay untouched.
        XCTAssertEqual(
            VibePersonaGenerator.sanitizeSecondPersonTagline("You speak quickly at 143 wpm with calm precision."),
            "You speak quickly at 143 wpm with calm precision."
        )
        XCTAssertEqual(
            VibePersonaGenerator.sanitizeSecondPersonTagline("150 wpm before 8 AM — you ship while everyone else boots."),
            "150 wpm before 8 AM — you ship while everyone else boots."
        )

        // Parse sanitizes self taglines automatically, and loadCached cleans up legacy cached JSON on disk.
        let parsed = VibePersonaGenerator.parse(
            #"{"title":"Direct Measured","tagline":"This speaker delivers rapid 143 wpm bursts with calm clarity."}"#
        )
        XCTAssertEqual(parsed?.tagline, "You deliver rapid 143 wpm bursts with calm clarity.")

        let legacy = VibePersona(
            title: "Direct Measured",
            tagline: "Speaks quickly with minimal filler, focusing on getting straight to the point.",
            fingerprint: VibePersonaGenerator.fingerprint(for: selfReport),
            generatedAt: "2026-12-10T10:00:00Z"
        )
        VibePersonaGenerator.save(legacy, to: cacheURL)
        let loaded = VibePersonaGenerator.loadCached(from: cacheURL)
        XCTAssertEqual(loaded?.tagline, "You speak quickly with minimal filler, focusing on getting straight to the point.")
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}
