import Foundation
import XCTest

@testable import yap_helper

final class OpenLoopAutoDoneTests: XCTestCase {
    private func tempLoopsURL(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-open-loops-autodone-\(tag)-\(UUID().uuidString.prefix(8)).json")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: AmbientOpenLoopStore.dismissedURL(for: url))
    }

    private func makeDoc(
        id: String,
        title: String = "Ambient — Dec 10, 11:20 AM",
        createdAt: String = "2026-12-10T11:20:00Z",
        speakers: [MeetingSpeaker] = [
            MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
            MeetingSpeaker(id: "S1", displayName: "Bishal", isYou: false),
        ],
        segments: [(id: String, speaker: String, start: Double, text: String)]
    ) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: id,
            title: title,
            createdAt: createdAt,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: speakers,
            segments: segments.map { s in
                MeetingSegment(
                    id: s.id,
                    speakerId: s.speaker,
                    speakerLabel: s.speaker,
                    start: s.start,
                    end: s.start + 4,
                    text: s.text,
                    channel: s.speaker == "YOU" ? .mic : .system
                )
            }
        )
    }

    // MARK: 1. Backwards-compatible Codable & Strip Visibility

    func testBackwardsCompatibleDecodingAndStripVisibility() throws {
        // Legacy JSON written before auto-done fields existed: includes a legacy completed item.
        let legacyJSON = """
        [
          {
            "id": "old-done",
            "text": "Send the deck to Priya",
            "withSpeaker": "Priya",
            "sessionId": "amb-old",
            "sessionTitle": "Sync",
            "timestampSeconds": 30,
            "createdAt": "2026-12-08T09:00:00Z",
            "completed": true
          },
          {
            "id": "open-1",
            "text": "Check with the guy about the watch",
            "withSpeaker": "Bishal",
            "sessionId": "amb-1",
            "sessionTitle": "Morning chat",
            "timestampSeconds": 60,
            "createdAt": "2026-12-10T10:00:00Z",
            "completed": false
          }
        ]
        """
        let url = tempLoopsURL("legacy")
        defer { cleanup(url) }
        try Data(legacyJSON.utf8).write(to: url)

        let loaded = AmbientOpenLoopStore.load(from: url)
        XCTAssertEqual(loaded.count, 2)

        let legacyDone = try XCTUnwrap(loaded.first(where: { $0.id == "old-done" }))
        XCTAssertTrue(legacyDone.completed)
        XCTAssertNil(legacyDone.completionSource)
        XCTAssertFalse(legacyDone.isAutoSuggestedDone)
        XCTAssertFalse(legacyDone.isVisibleOnStrip, "legacy completed history must not flood the strip")

        let open = try XCTUnwrap(loaded.first(where: { $0.id == "open-1" }))
        XCTAssertTrue(open.isVisibleOnStrip)

        // Manual completion sets `.manual` and stays visible on the strip until dismissed.
        let afterManual = AmbientOpenLoopStore.setCompleted(id: "open-1", completed: true, in: url)
        let manuallyDone = try XCTUnwrap(afterManual.first(where: { $0.id == "open-1" }))
        XCTAssertTrue(manuallyDone.completed)
        XCTAssertEqual(manuallyDone.completionSource, .manual)
        XCTAssertFalse(manuallyDone.isAutoSuggestedDone)
        XCTAssertTrue(manuallyDone.isVisibleOnStrip)
        XCTAssertEqual(OpenLoopPillText.doneTag(for: manuallyDone), "Done")

        // Round-trip `.autoSuggested` fields cleanly.
        let resolvedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-10T11:24:00Z"))
        var autoLoop = AmbientOpenLoop(
            id: "auto-1",
            text: "Check with the guy about the watch",
            withSpeaker: "Bishal",
            sessionId: "amb-1",
            sessionTitle: "Morning chat",
            timestampSeconds: 60,
            createdAt: "2026-12-10T10:00:00Z",
            completed: false
        )
        autoLoop.rejectedDoneSessionIds = ["amb-false"]
        AmbientOpenLoopStore.save([autoLoop], to: url)

        let marked = try XCTUnwrap(AmbientOpenLoopStore.markSuggestedDone(
            id: "auto-1",
            sessionId: "amb-2",
            timestampSeconds: 240,
            quote: "Talked to Bishal, watch is ready",
            at: resolvedAt,
            in: url
        ))
        let persisted = try XCTUnwrap(AmbientOpenLoopStore.load(from: url).first)
        XCTAssertEqual(persisted, marked.first)
        XCTAssertTrue(persisted.isAutoSuggestedDone)
        XCTAssertTrue(persisted.isVisibleOnStrip)
        XCTAssertEqual(persisted.completionSource, .autoSuggested)
        XCTAssertEqual(persisted.suggestedDoneSessionId, "amb-2")
        XCTAssertEqual(persisted.suggestedDoneTimestampSeconds, 240)
        XCTAssertEqual(persisted.suggestedDoneQuote, "Talked to Bishal, watch is ready")
        XCTAssertEqual(persisted.rejectedDoneSessionIds, ["amb-false"])
        XCTAssertTrue(OpenLoopPillText.doneTag(for: persisted)?.hasPrefix("Auto-done · ") == true)
        XCTAssertEqual(OpenLoopPillText.dismissAllDoneLabel(count: 1), "Dismiss all done")
        XCTAssertEqual(OpenLoopPillText.dismissAllDoneLabel(count: 3), "Dismiss done (3)")

        // Grouping orders open loops before done loops within the same conversation.
        let openLater = AmbientOpenLoop(
            id: "open-later",
            text: "Order watch strap",
            withSpeaker: "Bishal",
            sessionId: "amb-1",
            sessionTitle: "Morning chat",
            timestampSeconds: 180,
            createdAt: "2026-12-10T10:00:00Z",
            completed: false
        )
        let grouped = AmbientOpenLoopStore.grouped(loops: [persisted, openLater])
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped[0].loops.map(\.id), ["open-later", "auto-1"])
    }

    // MARK: 2. Stage 1 Fast Pre-Filter Precision & Recall

    func testStage1PreFilterMatchesValidResolutionsAndRejectsNoiseAndNegations() {
        let watchLoop = AmbientOpenLoop(
            id: "loop-watch",
            text: "Check with the guy about the watch",
            withSpeaker: "Bishal",
            sessionId: "amb-morning",
            sessionTitle: "Ambient — Dec 10, 10:00 AM",
            timestampSeconds: 120,
            createdAt: "2026-12-10T10:00:00Z",
            completed: false
        )

        // Positive match: topic ("watch") + speaker ("Bishal") + completion cue ("checked with").
        let positiveDoc = makeDoc(
            id: "amb-later-1",
            createdAt: "2026-12-10T11:20:00Z",
            segments: [
                ("s1", "YOU", 15, "I checked with Bishal about the watch and it's ready."),
            ]
        )
        let positiveMatches = OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: positiveDoc)
        XCTAssertEqual(positiveMatches.count, 1)
        XCTAssertEqual(positiveMatches[0].loop.id, "loop-watch")
        XCTAssertEqual(positiveMatches[0].sessionId, "amb-later-1")
        XCTAssertEqual(positiveMatches[0].timestampSeconds, 15)

        // Positive match across a 2-turn Q&A window.
        let qaDoc = makeDoc(
            id: "amb-later-qa",
            createdAt: "2026-12-10T11:25:00Z",
            segments: [
                ("s1", "S1", 10, "Did you check with Bishal about the watch?"),
                ("s2", "YOU", 14, "Yeah, already sorted it this morning."),
            ]
        )
        let qaMatches = OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: qaDoc)
        XCTAssertEqual(qaMatches.count, 1)
        XCTAssertEqual(qaMatches[0].timestampSeconds, 14)

        // Positive match in a contrast clause ("didn't yesterday, but talked to Bishal today").
        let contrastDoc = makeDoc(
            id: "amb-later-contrast",
            createdAt: "2026-12-10T11:30:00Z",
            segments: [
                ("s1", "YOU", 20, "I didn't catch him yesterday, but I talked to Bishal about the watch and it's all set."),
            ]
        )
        XCTAssertEqual(OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: contrastDoc).count, 1)

        // Unrelated conversation -> 0 candidates (0 LLM calls).
        let unrelatedDoc = makeDoc(
            id: "amb-unrelated",
            createdAt: "2026-12-10T11:35:00Z",
            segments: [
                ("s1", "YOU", 10, "I finished the espresso and sorted the cables on my desk."),
                ("s2", "S1", 20, "Nice, we shipped the landing page update too."),
            ]
        )
        XCTAssertTrue(OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: unrelatedDoc).isEmpty)

        // Negated / still-pending phrases -> 0 candidates.
        for negated in [
            "I still haven't checked with Bishal about the watch.",
            "I didn't check with Bishal about the watch yet.",
            "I still need to check with Bishal about the watch.",
            "Not done with the watch yet.",
            "Did you check with Bishal about the watch?",
        ] {
            let negDoc = makeDoc(
                id: "amb-neg",
                createdAt: "2026-12-10T11:40:00Z",
                segments: [("s1", "YOU", 10, negated)]
            )
            XCTAssertTrue(
                OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: negDoc).isEmpty,
                "Should reject negated/question turn: \(negated)"
            )
        }

        // Unrelated positive turn right before a negated topic turn must NOT falsely trigger a 2-turn window.
        let crossTurnNegDoc = makeDoc(
            id: "amb-cross-neg",
            createdAt: "2026-12-10T11:42:00Z",
            segments: [
                ("s1", "YOU", 10, "I fixed the coffee machine."),
                ("s2", "YOU", 15, "I still haven't checked with Bishal about the watch."),
            ]
        )
        XCTAssertTrue(OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: crossTurnNegDoc).isEmpty)

        // Originating turn in the same session must NEVER self-complete the loop.
        let sameTurnDoc = makeDoc(
            id: "amb-morning",
            createdAt: "2026-12-10T10:00:00Z",
            segments: [
                ("s1", "YOU", 120, "I already know I need to check with Bishal about the watch, sorted."),
                ("s2", "YOU", 121.5, "Checked with Bishal about the watch echo."),
            ]
        )
        XCTAssertTrue(OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: sameTurnDoc).isEmpty)

        // Earlier session (before loop was spoken) must NOT resolve a newer loop.
        let earlierDoc = makeDoc(
            id: "amb-earlier",
            createdAt: "2026-12-10T09:00:00Z",
            segments: [
                ("s1", "YOU", 30, "I checked with Bishal about the watch and it's ready."),
            ]
        )
        XCTAssertTrue(OpenLoopCompletionDetector.findCandidates(openLoops: [watchLoop], in: earlierDoc).isEmpty)

        // Rejected session IDs are always skipped after user undo.
        var rejectedLoop = watchLoop
        rejectedLoop.rejectedDoneSessionIds = ["amb-later-1"]
        XCTAssertTrue(OpenLoopCompletionDetector.findCandidates(openLoops: [rejectedLoop], in: positiveDoc).isEmpty)
    }

    // MARK: 3. Stage 2 Verdict Parsing & Detector Thresholds

    func testStage2VerdictParsing() {
        let valid = SpeechRewriter.parseOpenLoopCompletionVerdict(
            #"{"done": true, "confidence": 0.92, "evidence": "Talked to Bishal, watch is ready"}"#
        )
        XCTAssertEqual(
            valid,
            SpeechRewriter.OpenLoopCompletionVerdict(
                done: true, confidence: 0.92, evidence: "Talked to Bishal, watch is ready"
            )
        )

        // Handles optional markdown code fence gracefully.
        let fenced = SpeechRewriter.parseOpenLoopCompletionVerdict("""
            ```json
            {"done": false, "confidence": 0.25, "evidence": "Still waiting on reply"}
            ```
            """)
        XCTAssertEqual(fenced?.done, false)
        XCTAssertEqual(fenced?.confidence, 0.25)

        // Clips evidence longer than 80 chars.
        let longEvidence = String(repeating: "a", count: 120)
        let clipped = SpeechRewriter.parseOpenLoopCompletionVerdict(
            #"{"done": true, "confidence": 0.85, "evidence": ""# + longEvidence + #""}"#
        )
        XCTAssertLessThanOrEqual(clipped?.evidence?.count ?? 999, 80)

        // Rejects malformed JSON, missing fields, wrong types, or out-of-range confidence.
        XCTAssertNil(SpeechRewriter.parseOpenLoopCompletionVerdict("yes it is done"))
        XCTAssertNil(SpeechRewriter.parseOpenLoopCompletionVerdict(#"{"done": true}"#))
        XCTAssertNil(SpeechRewriter.parseOpenLoopCompletionVerdict(#"{"done": true, "confidence": 1.5}"#))
        XCTAssertNil(SpeechRewriter.parseOpenLoopCompletionVerdict(#"{"done": true, "confidence": -0.1}"#))
        XCTAssertNil(SpeechRewriter.parseOpenLoopCompletionVerdict(#"{"done": true, "confidence": true}"#))
    }

    func testDetectorRequiresHighConfidenceAndFailsClosedWhenUnavailable() async throws {
        let url = tempLoopsURL("detector")
        defer { cleanup(url) }

        let loop = AmbientOpenLoop(
            id: "loop-watch",
            text: "Check with the guy about the watch",
            withSpeaker: "Bishal",
            sessionId: "amb-1",
            sessionTitle: "Morning chat",
            timestampSeconds: 60,
            createdAt: "2026-12-10T10:00:00Z",
            completed: false
        )
        AmbientOpenLoopStore.save([loop], to: url)

        let resolvingDoc = makeDoc(
            id: "amb-2",
            createdAt: "2026-12-10T11:20:00Z",
            segments: [
                ("s1", "YOU", 240, "I checked with Bishal about the watch and it's ready."),
            ]
        )

        final class Counter: @unchecked Sendable { var value = 0 }

        // 0. Unrelated chatter -> 0 engine checks and 0 LLM calls.
        let unrelatedDoc = makeDoc(
            id: "amb-noise",
            createdAt: "2026-12-10T11:15:00Z",
            segments: [("s1", "YOU", 10, "I finished lunch and sorted my desk.")]
        )
        let noiseEngineChecks = Counter()
        let noiseConfirmCalls = Counter()
        let noiseDetector = OpenLoopCompletionDetector(
            url: url,
            isEngineAvailable: {
                noiseEngineChecks.value += 1
                return true
            },
            confirm: { _ in
                noiseConfirmCalls.value += 1
                return .init(done: true, confidence: 0.99, evidence: "should not run")
            }
        )
        let noiseResult = await noiseDetector.detect(document: unrelatedDoc, openLoops: [loop])
        XCTAssertNil(noiseResult)
        XCTAssertEqual(noiseEngineChecks.value, 0)
        XCTAssertEqual(noiseConfirmCalls.value, 0)

        // 1. Engine unavailable -> fails closed with 0 LLM calls.
        let confirmCalls = Counter()
        let unavailableDetector = OpenLoopCompletionDetector(
            url: url,
            isEngineAvailable: { false },
            confirm: { _ in
                confirmCalls.value += 1
                return .init(done: true, confidence: 0.99, evidence: "should not run")
            }
        )
        let unavailableResult = await unavailableDetector.detect(document: resolvingDoc, openLoops: [loop])
        XCTAssertNil(unavailableResult)
        XCTAssertEqual(confirmCalls.value, 0)
        XCTAssertFalse(AmbientOpenLoopStore.load(from: url)[0].completed)

        // 2. Low confidence (< 0.75) leaves loop open.
        let lowConfDetector = OpenLoopCompletionDetector(
            url: url,
            isEngineAvailable: { true },
            confirm: { _ in .init(done: true, confidence: 0.68, evidence: "Maybe done") }
        )
        let lowConfResult = await lowConfDetector.detect(document: resolvingDoc, openLoops: [loop])
        XCTAssertNil(lowConfResult)
        XCTAssertFalse(AmbientOpenLoopStore.load(from: url)[0].completed)

        // 3. `done: false` leaves loop open, and repeating the exact same unchanged turn skips re-query.
        let counter = Counter()
        let falseDetector = OpenLoopCompletionDetector(
            url: url,
            isEngineAvailable: { true },
            confirm: { _ in
                counter.value += 1
                return .init(done: false, confidence: 0.95, evidence: "Still open")
            }
        )
        let falseResult1 = await falseDetector.detect(document: resolvingDoc, openLoops: [loop])
        let falseResult2 = await falseDetector.detect(document: resolvingDoc, openLoops: [loop])
        XCTAssertNil(falseResult1)
        XCTAssertNil(falseResult2)
        XCTAssertEqual(counter.value, 1, "same unchanged turn should not re-query LLM after a valid verdict")
        XCTAssertFalse(AmbientOpenLoopStore.load(from: url)[0].completed)

        // 4. High confidence (`done: true`, `confidence: 0.91`) marks `.autoSuggested` and persists metadata.
        let confirmedDetector = OpenLoopCompletionDetector(
            url: url,
            isEngineAvailable: { true },
            confirm: { _ in
                .init(done: true, confidence: 0.91, evidence: "Talked to Bishal, watch is ready")
            }
        )
        let confirmedRaw = await confirmedDetector.detect(document: resolvingDoc, openLoops: [loop])
        let confirmedResult = try XCTUnwrap(confirmedRaw)
        XCTAssertEqual(confirmedResult.newlySuggested.count, 1)
        let updated = try XCTUnwrap(AmbientOpenLoopStore.load(from: url).first)
        XCTAssertTrue(updated.completed)
        XCTAssertTrue(updated.isAutoSuggestedDone)
        XCTAssertTrue(updated.isVisibleOnStrip)
        XCTAssertEqual(updated.suggestedDoneSessionId, "amb-2")
        XCTAssertEqual(updated.suggestedDoneTimestampSeconds, 240)
        XCTAssertEqual(updated.suggestedDoneQuote, "Talked to Bishal, watch is ready")
        XCTAssertEqual(updated.suggestedDoneAt, "2026-12-10T11:24:00Z")
    }

    // MARK: 4. Dismiss All Completed

    func testDismissAllCompletedRemovesOnlyDoneLoopsAndPreventsResurrection() throws {
        let url = tempLoopsURL("dismiss-all")
        defer { cleanup(url) }

        let doc = makeDoc(
            id: "amb-src",
            title: "Standup",
            createdAt: "2026-12-10T10:00:00Z",
            segments: [
                ("s1", "YOU", 10, "I'll send the benchmark report to Bishal."),
                ("s2", "YOU", 30, "I'll book the flight tomorrow."),
                ("s3", "YOU", 50, "I'll update the release notes today."),
            ]
        )
        let ingested = AmbientOpenLoopStore.ingest(document: doc, in: url)
        XCTAssertEqual(ingested.count, 3)

        let reportLoop = try XCTUnwrap(ingested.first(where: { $0.text.contains("benchmark") }))
        let flightLoop = try XCTUnwrap(ingested.first(where: { $0.text.contains("flight") }))
        let notesLoop = try XCTUnwrap(ingested.first(where: { $0.text.contains("release notes") }))

        // Mark one manually done and one auto-suggested done; leave the third open.
        _ = AmbientOpenLoopStore.setCompleted(id: reportLoop.id, completed: true, in: url)
        _ = AmbientOpenLoopStore.markSuggestedDone(
            id: flightLoop.id,
            sessionId: "amb-later",
            timestampSeconds: 12,
            quote: "Booked the flight",
            in: url
        )

        let remaining = AmbientOpenLoopStore.dismissAllCompleted(in: url)
        XCTAssertEqual(remaining.map(\.id), [notesLoop.id])

        // Re-ingesting the original session must NOT resurrect the dismissed completed loops.
        let afterReingest = AmbientOpenLoopStore.ingest(document: doc, in: url)
        XCTAssertEqual(afterReingest.map(\.id), [notesLoop.id])

        let dismissedKeys = AmbientOpenLoopStore.loadDismissedKeys(for: url)
        XCTAssertTrue(dismissedKeys.contains(AmbientOpenLoopStore.canonicalKey(sessionId: "amb-src", text: reportLoop.text)))
        XCTAssertTrue(dismissedKeys.contains(AmbientOpenLoopStore.canonicalKey(sessionId: "amb-src", text: flightLoop.text)))
    }

    // MARK: 5. Reopening Auto-Suggested Loop Suppresses Re-Detection

    func testReopeningAutoSuggestedLoopClearsMetadataAndSuppressesSession() throws {
        let url = tempLoopsURL("reopen")
        defer { cleanup(url) }

        let loop = AmbientOpenLoop(
            id: "loop-invoice",
            text: "Send the invoice to Pooja",
            withSpeaker: "Pooja",
            sessionId: "amb-1",
            sessionTitle: "Billing",
            timestampSeconds: 45,
            createdAt: "2026-12-10T09:00:00Z",
            completed: false
        )
        AmbientOpenLoopStore.save([loop], to: url)

        _ = AmbientOpenLoopStore.markSuggestedDone(
            id: "loop-invoice",
            sessionId: "amb-false-pos",
            timestampSeconds: 80,
            quote: "Mentioned the invoice to Pooja",
            in: url
        )

        // User reopens the false positive.
        let reopenedList = AmbientOpenLoopStore.setCompleted(id: "loop-invoice", completed: false, in: url)
        let reopened = try XCTUnwrap(reopenedList.first)
        XCTAssertFalse(reopened.completed)
        XCTAssertNil(reopened.completionSource)
        XCTAssertNil(reopened.suggestedDoneAt)
        XCTAssertNil(reopened.suggestedDoneSessionId)
        XCTAssertNil(reopened.suggestedDoneTimestampSeconds)
        XCTAssertNil(reopened.suggestedDoneQuote)
        XCTAssertEqual(reopened.rejectedDoneSessionIds, ["amb-false-pos"])

        // Future slice commits of the rejected session cannot re-mark it done.
        XCTAssertNil(AmbientOpenLoopStore.markSuggestedDone(
            id: "loop-invoice",
            sessionId: "amb-false-pos",
            timestampSeconds: 120,
            quote: "Still same session",
            in: url
        ))

        // A *newer* session can still auto-suggest it done later.
        let newlyMarked = AmbientOpenLoopStore.markSuggestedDone(
            id: "loop-invoice",
            sessionId: "amb-real-done",
            timestampSeconds: 30,
            quote: "Just emailed Pooja the invoice",
            in: url
        )
        XCTAssertEqual(newlyMarked?.first?.suggestedDoneSessionId, "amb-real-done")
        XCTAssertEqual(newlyMarked?.first?.completionSource, .autoSuggested)
    }

    // MARK: 6. Hook Payload & Ambient Privacy Gate

    func testAutoSuggestedLoopHookPayloadIncludesFieldsAndGatesAmbientQuote() {
        let loop = AmbientOpenLoop(
            id: "loop-1",
            text: "Check with the guy about the watch",
            withSpeaker: "Bishal",
            sessionId: "amb-1",
            sessionTitle: "Chat",
            timestampSeconds: 60,
            createdAt: "2026-12-10T10:00:00Z",
            completed: true,
            completionSource: .autoSuggested,
            suggestedDoneAt: "2026-12-10T11:24:00Z",
            suggestedDoneSessionId: "amb-2",
            suggestedDoneTimestampSeconds: 240,
            suggestedDoneQuote: "Talked to Bishal, watch is ready"
        )
        let event = HookEvent.openLoopChanged(loop: loop, change: .completed, source: .ambient, transcriptPath: nil)
        XCTAssertEqual(event.data["completionSource"], .string("autoSuggested"))
        XCTAssertEqual(event.data["suggestedDoneSessionId"], .string("amb-2"))
        XCTAssertEqual(event.data["suggestedDoneQuote"], .string("Talked to Bishal, watch is ready"))
        XCTAssertEqual(event.ambientTextKeys, ["contextLines", "suggestedDoneQuote"])
    }
}
