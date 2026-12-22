import Foundation
import XCTest

@testable import yap_helper

final class AmbientIntelligenceTests: XCTestCase {
    func testNameCallDetectionMatchesWholeWordIgnoresSelfAndRespectsCooldown() {
        let awareness = AmbientRoomAwareness()
        let iso = ISO8601DateFormatter().string(from: Date())
        let doc = MeetingTranscriptDocument(
            id: "amb-1",
            title: "Ambient",
            createdAt: iso,
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S1", displayName: "Mayank", isYou: false),
            ],
            segments: [
                MeetingSegment(id: "seg-1", speakerId: "YOU", speakerLabel: "You", start: 0, end: 3, text: "Hey Raj, testing my own name", channel: .mic),
                MeetingSegment(id: "seg-2", speakerId: "S1", speakerLabel: "Mayank", start: 4, end: 7, text: "Hey Raj, can you check the build?", channel: .system),
            ]
        )

        let t0 = Date()
        let alert = awareness.checkNameCalls(in: doc, targetNames: ["Raj"], now: t0)
        XCTAssertEqual(alert?.kind, .nameCall)
        XCTAssertEqual(alert?.title, "Mayank called your name")

        // Same segment should not alert twice
        XCTAssertNil(awareness.checkNameCalls(in: doc, targetNames: ["Raj"], now: t0.addingTimeInterval(30)))

        // Partial substring ("garage") should NOT match "raj"
        XCTAssertFalse(AmbientRoomAwareness.textCallsName("Parked in the garage today", names: ["raj"]))
        XCTAssertTrue(AmbientRoomAwareness.textCallsName("Yo Raj! Quick question", names: ["raj"]))
    }

    func testOpenLoopExtractionPersistenceAndPrivacyPrune() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-open-loops-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let now = Date()
        let iso = ISO8601DateFormatter().string(from: now)
        let doc = MeetingTranscriptDocument(
            id: "amb-2",
            title: "Hallway Chat",
            createdAt: iso,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S1", displayName: "Mayank", isYou: false),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 12, end: 18, text: "Yeah, I'll send you the benchmark link after lunch.", channel: .mic),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 20, end: 24, text: "Sounds good, nice weather today.", channel: .mic),
                MeetingSegment(speakerId: "S1", speakerLabel: "Mayank", start: 26, end: 30, text: "I'll send you the Figma file too.", channel: .system),
            ]
        )

        let loops = AmbientOpenLoopStore.ingest(document: doc, youAliases: ["raj"], in: url)
        XCTAssertEqual(loops.count, 1)
        XCTAssertEqual(loops[0].withSpeaker, "Mayank")
        XCTAssertEqual(loops[0].text, "Send you the benchmark link after lunch")
        XCTAssertFalse(loops[0].completed)

        // Idempotent re-ingest
        let loops2 = AmbientOpenLoopStore.ingest(document: doc, youAliases: ["raj"], in: url)
        XCTAssertEqual(loops2.count, 1)

        // Privacy prune removes forgotten session immediately
        let pruned = AmbientOpenLoopStore.prune(sessionIds: ["amb-2"], in: url)
        XCTAssertTrue(pruned.isEmpty)
    }

    // MARK: Tighter open-loop extractor

    func testExtractorRejectsVagueFragmentsAndKeepsRealCommitments() {
        // Nothing to act on: a pronoun, a bare verb, or small talk.
        for vague in [
            "I will add it", "I will add it later", "I'll do it for sure", "let me see what happens",
            "I'll check it later okay", "we need to fix it", "let me check on that", "I'll get back to you",
            "I should probably test this more", "I'll send it to you", "I'll just check, yeah",
        ] {
            XCTAssertNil(AmbientOpenLoopStore.extractCommitmentClause(vague), vague)
        }

        // A concrete object survives, with the "I'll" / "I have to" lead-in stripped.
        let kept: [(String, String)] = [
            ("I'll send the updated DMG to Mayank after lunch", "Send the updated DMG to Mayank after lunch"),
            ("Don't forget to pick up tea", "Pick up tea"),
            ("I'll drop off the parcel tonight", "Drop off the parcel tonight"),
            ("I have to send this to my manager", "Send this to my manager"),
            ("I'll send link after lunch", "Send link after lunch"),
            ("Yeah so I'll just quickly check the deploy logs", "Check the deploy logs"),
            ("Remind me to call the bank on Monday", "Call the bank on Monday"),
            ("We need to fix the flaky build, but not today", "Fix the flaky build"),
            ("I need to follow up with Pooja about the invoice", "Follow up with Pooja about the invoice"),
            ("I'll send the agenda after or something", "Send the agenda"),
            ("Let me look into the retention bug because it keeps coming back", "Look into the retention bug"),
            ("I'll call you back tomorrow morning", "Call you back tomorrow morning"),
        ]
        for (spoken, task) in kept {
            XCTAssertEqual(AmbientOpenLoopStore.extractCommitmentClause(spoken), task, spoken)
        }

        XCTAssertNil(AmbientOpenLoopStore.extractCommitmentClause("I'll send it over to you as soon as I can"))
    }

    func testTodoSentenceBoundariesAndObjects() {
        for utterance in [
            "I'll check with her and I think she's", "I should add theirs as", "I'll order something and cook",
            "I'll send it how it would appear on the website", "I'll send you, I'll send you, I was just sending",
            "I'll share the link so we can review it", "I'll send link after or something",
            "I used to think I should replace the phone", "I thought I should call the hotel",
            "I will send the file?", "Maybe I'll order lunch", "If I have time, I'll fix the build",
            "I said I'll send the agenda", "I will book a ticket, actually no", "I'll share the report if needed"
        ] {
            XCTAssertNil(AmbientOpenLoopStore.extractCommitmentClause(utterance), utterance)
        }
        // "I'll order lunch" is small talk: no person, no date, nothing to deliver.
        let promises = YapPromiseFilter.promises(in:
            "I should order coffee? I'll order lunch. I'll pay 12.50 tomorrow. I'll share the release link so we can review it.")
        XCTAssertEqual(promises.map(\.text).compactMap(AmbientOpenLoopStore.extractCommitmentClause),
                       ["Pay 12.50 tomorrow", "Share the release link"])
    }

    func testRoomMicrophoneDoesNotImplyOwnerAndNoArbitraryCounterparty() {
        var doc = conversation()
        doc.captureMode = .singleMic
        doc.speakers.append(MeetingSpeaker(id: "S2", displayName: "Dana"))
        doc.segments = [MeetingSegment(id: "other", speakerId: "S2", speakerLabel: "Dana",
            start: 5, end: 9, text: "I'll check the printer this afternoon.", channel: .mic)]
        XCTAssertTrue(AmbientOpenLoopStore.extract(from: doc).isEmpty)
        let loops = AmbientOpenLoopStore.extract(from: doc, youAliases: ["Dana"])
        XCTAssertEqual(loops.map(\.text), ["Check the printer this afternoon"])
        doc.speakerMatchDecisions = ["S2": .unknown]
        XCTAssertTrue(AmbientOpenLoopStore.extract(from: doc, youAliases: ["Dana"]).isEmpty)
    }

    func testSavedSuggestionsKeepDecisionsAndDismissals() throws {
        var loop = try XCTUnwrap(AmbientOpenLoopStore.extract(from: conversation()).first)
        loop.text = "Send yours as"
        XCTAssertTrue(AmbientOpenLoopStore.sanitized([loop]).isEmpty)
        loop.completed = true
        XCTAssertEqual(AmbientOpenLoopStore.sanitized([loop]), [loop])
        loop.completed = false
        loop.rejectedDoneSessionIds = ["another"]
        XCTAssertEqual(AmbientOpenLoopStore.sanitized([loop]), [loop])
        XCTAssertEqual(AmbientOpenLoopStore.canonicalText("Send the blueprint so we can check it"),
                       AmbientOpenLoopStore.canonicalText("Send the blueprint"))
    }

    private func conversation(title: String = "Ambient — Dec 9, 11:40 AM") -> MeetingTranscriptDocument {
        func seg(_ id: String, _ speaker: String, _ start: Double, _ text: String) -> MeetingSegment {
            MeetingSegment(id: id, speakerId: speaker, speakerLabel: speaker, start: start, end: start + 4, text: text,
                           channel: speaker == "YOU" ? .mic : .system)
        }
        return MeetingTranscriptDocument(
            id: "amb-ctx", title: title, createdAt: "2026-12-09T11:40:00Z", captureMode: .dualChannel,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S1", displayName: "Bishal"),
            ],
            segments: [
                seg("t0", "S1", 100, "Morning. Did you see the weather?"),
                seg("t1", "S1", 110, "The decoder run finished, the long clips are twelve percent faster."),
                seg("t2", "S1", 118, "I put the numbers in a one-page summary."),
                seg("t3", "YOU", 124, "Nice. I'll send this to my manager before Thursday."),
                seg("t4", "S1", 130, "I'll export it as a PDF."),
                seg("t5", "YOU", 136, "Perfect."),
            ])
    }

    func testExtractCapturesSurroundingContextLines() throws {
        let loops = AmbientOpenLoopStore.extract(from: conversation())
        XCTAssertEqual(loops.map(\.text), ["Send this to my manager before Thursday"])
        let loop = try XCTUnwrap(loops.first)
        XCTAssertEqual(loop.withSpeaker, "Bishal")
        XCTAssertEqual(loop.timestampSeconds, 124)
        XCTAssertNil(loop.contextSummary)

        // Two turns before, the commitment, one after. Nothing further out.
        let lines = try XCTUnwrap(loop.contextLines)
        XCTAssertEqual(lines.map(\.speaker), ["Bishal", "Bishal", "You", "Bishal"])
        XCTAssertEqual(lines.map(\.isMatch), [false, false, true, false])
        XCTAssertEqual(lines[0].text, "The decoder run finished, the long clips are twelve percent faster.")
        XCTAssertEqual(lines[1].text, "I put the numbers in a one-page summary.")
        XCTAssertEqual(lines[2].text, "Nice. I'll send this to my manager before Thursday.")
        XCTAssertEqual(lines[3].text, "I'll export it as a PDF.")

        // "this" dangles: with an auto title, the hint is the gist of the turn right before.
        XCTAssertTrue(loop.hasDanglingReference)
        XCTAssertNil(loop.topicLabel)
        XCTAssertEqual(loop.displayContextHint, "I put the numbers in a one-page summary")
        // A title that says something wins, and a summary wins over that.
        var titled = loop
        titled.sessionTitle = "Q3 benchmark sync"
        XCTAssertEqual(titled.displayContextHint, "Q3 benchmark sync")
        titled.contextSummary = "Decoder numbers"
        XCTAssertEqual(titled.displayContextHint, "Decoder numbers")
        // An action that names its object needs no hint.
        var standalone = loop
        standalone.text = "Call the bank on Monday"
        XCTAssertNil(standalone.displayContextHint)
    }

    func testContextSkipsProvisionalTurnsEchoesAndTrimsLongLines() throws {
        var doc = conversation()
        let long = String(repeating: "and another thing about the release plan ", count: 8)
        doc.segments = [
            MeetingSegment(id: "a", speakerId: "S1", speakerLabel: "Bishal", start: 0, end: 4, text: long, channel: .system),
            // A slice-boundary echo of the next turn, same speaker.
            MeetingSegment(id: "b", speakerId: "S1", speakerLabel: "Bishal", start: 5, end: 7, text: "Can you own the rollout", channel: .system),
            MeetingSegment(id: "c", speakerId: "S1", speakerLabel: "Bishal", start: 7, end: 10, text: "Can you own the rollout note for Friday?", channel: .system),
            MeetingSegment(id: "d", speakerId: "YOU", speakerLabel: "You", start: 11, end: 15,
                           text: long + "is fine. Sure, I'll write the rollout note tonight.", channel: .mic),
            MeetingSegment(id: "e", speakerId: "S1", speakerLabel: "Bishal", start: 16, end: 18, text: "still typing", channel: .system, isProvisional: true),
        ]
        let loop = try XCTUnwrap(AmbientOpenLoopStore.extract(from: doc).first)
        XCTAssertEqual(loop.text, "Write the rollout note tonight")
        let lines = try XCTUnwrap(loop.contextLines)
        XCTAssertEqual(lines.count, 3, "echo and provisional turn are left out; there is no finished turn after")
        XCTAssertEqual(lines.map(\.isMatch), [false, false, true])
        XCTAssertEqual(lines[1].text, "Can you own the rollout note for Friday?")
        XCTAssertTrue(lines[0].text.hasSuffix("…"))
        XCTAssertLessThanOrEqual(lines[0].text.count, AmbientOpenLoopStore.contextLineLimit + 1)
        // The long commitment turn is cut around the commitment, not from its start.
        XCTAssertTrue(lines[2].text.hasPrefix("…"))
        XCTAssertTrue(lines[2].text.contains("I'll write the rollout note tonight"))
        XCTAssertLessThanOrEqual(lines[2].text.count, AmbientOpenLoopStore.contextLineLimit + 2)
    }

    func testLegacyOpenLoopJSONDecodesAndGetsContextLazily() throws {
        // Written before context existed: no contextSummary / contextLines keys at all.
        let legacy = """
        [{"id":"amb-ctx-124-1","text":"I have to send this to my manager before Thursday","withSpeaker":"Bishal",
          "sessionId":"amb-ctx","sessionTitle":"Ambient — Dec 9, 11:40 AM","timestampSeconds":124,
          "createdAt":"2026-12-09T11:40:00Z","completed":false},
         {"id":"amb-ctx-200-2","text":"I will add it","sessionId":"amb-ctx","sessionTitle":"x",
          "timestampSeconds":200,"createdAt":"2026-12-09T11:40:00Z","completed":false}]
        """
        let decoded = try JSONDecoder().decode([AmbientOpenLoop].self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertNil(decoded[0].contextLines)
        XCTAssertNil(decoded[0].contextSummary)
        XCTAssertNil(decoded[1].withSpeaker)

        // Loading brings old loops up to date: crisp phrasing, vague fragments gone.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-open-loops-legacy-\(UUID().uuidString.prefix(8)).json")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: AmbientOpenLoopStore.dismissedURL(for: url))
        }
        try Data(legacy.utf8).write(to: url)
        let loaded = AmbientOpenLoopStore.load(from: url)
        XCTAssertEqual(loaded.map(\.text), ["Send this to my manager before Thursday"])
        XCTAssertEqual(loaded.first?.id, "amb-ctx-124-1", "the loop keeps its identity")

        // The popover's lazy path: context from the transcript around the loop's timestamp.
        let lazy = AmbientOpenLoopStore.contextLines(for: loaded[0], in: conversation())
        XCTAssertEqual(lazy.map(\.isMatch), [false, false, true, false])
        XCTAssertEqual(lazy[2].text, "Nice. I'll send this to my manager before Thursday.")

        // Re-ingesting the session does not duplicate the legacy loop: it fills in its context
        // and picks up the session's new title.
        let reingested = AmbientOpenLoopStore.ingest(document: conversation(title: "Q3 benchmark sync"), in: url)
        XCTAssertEqual(reingested.count, 1)
        XCTAssertEqual(reingested[0].id, "amb-ctx-124-1")
        XCTAssertEqual(reingested[0].contextLines?.count, 4)
        XCTAssertEqual(reingested[0].sessionTitle, "Q3 benchmark sync")
        XCTAssertEqual(reingested[0].topicLabel, "Q3 benchmark sync")

        // With context, the loop still round-trips.
        let again = try JSONDecoder().decode([AmbientOpenLoop].self, from: JSONEncoder().encode(reingested))
        XCTAssertEqual(again, reingested)

        // A loop dismissed under its old phrasing stays dismissed under the new one.
        try JSONEncoder().encode(["amb-ctx::i have to send this to my manager before thursday"])
            .write(to: AmbientOpenLoopStore.dismissedURL(for: url))
        AmbientOpenLoopStore.save([], to: url)
        XCTAssertTrue(AmbientOpenLoopStore.ingest(document: conversation(), in: url).isEmpty)
    }

    func testOpenLoopShowsWallClockTimeNotEpisodeOffset() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let iso = ISO8601DateFormatter()
        func time(_ stamp: String) throws -> String {
            AmbientOpenLoop.compactTime(try XCTUnwrap(iso.date(from: stamp)), calendar: utc)
        }
        XCTAssertEqual(try time("2026-12-09T11:42:00Z"), "11:42a")
        XCTAssertEqual(try time("2026-12-09T15:05:59Z"), "3:05p")
        XCTAssertEqual(try time("2026-12-09T00:07:00Z"), "12:07a")
        XCTAssertEqual(try time("2026-12-09T12:00:00Z"), "12:00p")

        // Nearly two hours into a long episode: the label is when it was said, not `1:57:50`.
        let loop = AmbientOpenLoop(
            id: "l", text: "Send the invoice", withSpeaker: nil, sessionId: "s", sessionTitle: "Ambient — x",
            timestampSeconds: 7070, createdAt: "2026-12-09T09:44:10Z", completed: false)
        XCTAssertEqual(loop.spokenAt, iso.date(from: "2026-12-09T11:42:00Z"))
        XCTAssertFalse(loop.wallClockLabel.contains("1:57:50"))
        XCTAssertTrue(loop.wallClockLabel.hasSuffix("a") || loop.wallClockLabel.hasSuffix("p"))
        XCTAssertTrue(AmbientOpenLoop.isGenericTitle("Ambient — Dec 9, 9:46 AM"))
        XCTAssertTrue(AmbientOpenLoop.isGenericTitle("Conversation"))
        XCTAssertFalse(AmbientOpenLoop.isGenericTitle("Sync with Bishal"))
        XCTAssertNil(OpenLoopPillText.contextTag(for: loop))
        var tagged = loop
        tagged.withSpeaker = "Bishal"
        tagged.sessionTitle = "Quarterly storage budget review"
        XCTAssertEqual(OpenLoopPillText.contextTag(for: tagged), "with Bishal · Quarterly storage…")
    }

    func testAgentContextBridgeWritesRollingWindowAndClearsOnPrivacyMute() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-agent-recent-\(UUID().uuidString.prefix(8)).md")
        defer { try? FileManager.default.removeItem(at: url) }

        let now = Date()
        let createdAt = now.addingTimeInterval(-30 * 60) // 30 minutes ago
        let iso = ISO8601DateFormatter().string(from: createdAt)
        let doc = MeetingTranscriptDocument(
            id: "amb-3",
            title: "Desk Brainstorm",
            createdAt: iso,
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 10, end: 20, text: "Old discussion 30 minutes ago.", channel: .mic),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 25 * 60, end: 26 * 60, text: "Let's add knock detection on AirPods.", channel: .mic),
            ]
        )

        AmbientAgentContextBridge.updateRecentContext(from: doc, windowMinutes: 15, now: now, to: url)
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(content.contains("Old discussion"))
        XCTAssertTrue(content.contains("knock detection on AirPods"))

        AmbientAgentContextBridge.clear(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testOpenLoopsGroupByConversationOrMeetingWithLiveTitlesAndChronologicalOrder() {
        let loops = [
            AmbientOpenLoop(
                id: "l1", text: "Check the sounds", withSpeaker: "Hitesh",
                sessionId: "amb-1", sessionTitle: "Ambient — Dec 9, 9:00 AM",
                timestampSeconds: 120, createdAt: "2026-12-09T09:00:00Z", completed: false),
            AmbientOpenLoop(
                id: "l2", text: "Send the PR link", withSpeaker: "Mayank",
                sessionId: "mtg-2", sessionTitle: "Sprint Review",
                timestampSeconds: 45, createdAt: "2026-12-09T11:00:00Z", completed: false),
            AmbientOpenLoop(
                id: "l3", text: "Send you an account", withSpeaker: "Hitesh",
                sessionId: "amb-1", sessionTitle: "Ambient — Dec 9, 9:00 AM",
                timestampSeconds: 30, createdAt: "2026-12-09T09:00:00Z", completed: false),
        ]
        // Live session record has an updated AI title for amb-1.
        let sessions = [
            MeetingSessionRecord(
                id: "amb-1", title: "Coating Application Feedback",
                createdAt: "2026-12-09T09:00:00Z", status: .completed,
                captureMode: .singleMic, languageMode: .auto,
                durationSeconds: 300, speakerCount: 2, wordCount: 200,
                asrEngine: "", diarizerEngine: "", previewText: "", directoryPath: "/tmp/amb-1",
                isAmbient: true),
            MeetingSessionRecord(
                id: "mtg-2", title: "Sprint Review",
                createdAt: "2026-12-09T11:00:00Z", status: .completed,
                captureMode: .dualChannel, languageMode: .auto,
                durationSeconds: 600, speakerCount: 3, wordCount: 500,
                asrEngine: "", diarizerEngine: "", previewText: "", directoryPath: "/tmp/mtg-2",
                isAmbient: false),
        ]

        let groups = AmbientOpenLoopStore.grouped(loops: loops, sessions: sessions)
        XCTAssertEqual(groups.map(\.sessionId), ["mtg-2", "amb-1"], "newest conversation/meeting first")
        XCTAssertEqual(groups[0].title, "Sprint Review")
        XCTAssertFalse(groups[0].isAmbient)
        XCTAssertEqual(groups[0].loops.map(\.id), ["l2"])

        XCTAssertEqual(groups[1].title, "Coating Application Feedback", "prefers updated live session title")
        XCTAssertTrue(groups[1].isAmbient)
        XCTAssertEqual(groups[1].loops.map(\.id), ["l3", "l1"], "chronological order within a conversation")

        // When grouped under a header, pills omit the repeated session title but keep speaker context.
        XCTAssertEqual(OpenLoopPillText.contextTag(for: loops[1], includeSessionTitle: false), "with Mayank")
        XCTAssertEqual(OpenLoopPillText.contextTag(for: loops[1], includeSessionTitle: true), "with Mayank · Sprint Review")
    }
}
