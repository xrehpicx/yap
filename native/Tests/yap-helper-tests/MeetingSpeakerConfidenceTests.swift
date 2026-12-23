import Foundation
import XCTest

@testable import yap_helper

/// Tiered speaker auto-identification: confident names, unsure `Mayank ?` guesses, and the
/// user's confirm / switch / mark-as-unknown decisions surviving later slice commits.
final class MeetingSpeakerConfidenceTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-speaker-confidence-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    // MARK: Helpers

    /// Unit axes of a small embedding space.
    private func axis(_ i: Int, dim: Int = 8) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[i] = 1
        return v
    }

    /// A unit vector with the given components on axes 0 and 1; the rest goes on `spare`.
    private func voice(_ a: Float, _ b: Float = 0, spare: Int = 2, dim: Int = 8) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[0] = a
        v[1] = b
        v[spare] = (max(0, 1 - a * a - b * b)).squareRoot()
        return v
    }

    private var mayank: SpeakerVoiceprintStore.Entry { .init(name: "Mayank", centroid: axis(0)) }
    private var bishal: SpeakerVoiceprintStore.Entry { .init(name: "Bishal", centroid: axis(1)) }

    private func match(
        _ embeddings: [String: [Float]], _ sensitivity: SpeakerMatchSensitivity = .balanced,
        against entries: [SpeakerVoiceprintStore.Entry]? = nil
    ) -> SpeakerVoiceprintStore.DetailedMatch {
        SpeakerVoiceprintStore.matchDetailed(
            embeddings: embeddings, against: entries ?? [mayank, bishal], sensitivity: sensitivity)
    }

    // MARK: 1. matchDetailed tiers

    func testConfidentMatchIsLabeledWithNoSuggestion() {
        let result = match(["S1": voice(0.80, 0.10)])
        XCTAssertEqual(result.confident, ["S1": "Mayank"])
        XCTAssertTrue(result.unsure.isEmpty)
    }

    func testUnsureBandCarriesAssumedNameAndPercent() {
        let result = match(["S1": voice(0.58, 0.10)])
        XCTAssertTrue(result.confident.isEmpty)
        let guess = result.unsure["S1"]
        XCTAssertEqual(guess?.assumedName, "Mayank")
        XCTAssertEqual(guess?.confidencePercent, 80)
        XCTAssertNil(guess?.runnerUpName, "a runner-up below the unsure floor is not offered")
        XCTAssertNil(guess?.runnerUpPercent)
    }

    func testPlausibleRunnerUpIsReported() {
        let result = match(["S1": voice(0.58, 0.52)])
        XCTAssertEqual(result.unsure["S1"], SpeakerMatchSuggestion(
            assumedName: "Mayank", confidencePercent: 80, runnerUpName: "Bishal", runnerUpPercent: 74))
    }

    func testNarrowMarginAboveConfidentThresholdIsStillUnsure() {
        // Two similar enrolled voices (cosine 0.9 apart): 0.76 vs 0.706 is a 0.054 lead.
        let similar = SpeakerVoiceprintStore.Entry(name: "Bishal", centroid: voice(0.9, (1 - 0.81 as Float).squareRoot(), spare: 3))
        let probe = voice(0.76, 0.05)
        let result = match(["S1": probe], against: [mayank, similar])
        XCTAssertTrue(result.confident.isEmpty, "above 0.62 but too close to the runner-up to call")
        XCTAssertEqual(result.unsure["S1"]?.assumedName, "Mayank")
        XCTAssertEqual(result.unsure["S1"]?.runnerUpName, "Bishal")

        // The same score with a clear lead is confident.
        XCTAssertEqual(match(["S1": probe]).confident, ["S1": "Mayank"])
    }

    func testBelowUnsureFloorStaysUnlabeled() {
        XCTAssertTrue(match(["S1": voice(0.32, 0.10)]).isEmpty)
        XCTAssertTrue(match(["S1": voice(0.32, 0.10)], .relaxed).isEmpty)
        XCTAssertTrue(match([:]).isEmpty)
        XCTAssertTrue(match(["S1": voice(0.9)], against: []).isEmpty)
    }

    func testSensitivityMovesBothThresholds() {
        func tier(_ cosine: Float, _ sensitivity: SpeakerMatchSensitivity) -> String {
            let result = match(["S1": voice(cosine)], sensitivity)
            if result.confident["S1"] != nil { return "confident" }
            return result.unsure["S1"] != nil ? "unsure" : "none"
        }
        // 0.66: only Strict still asks.
        XCTAssertEqual(tier(0.66, .strict), "unsure")
        XCTAssertEqual(tier(0.66, .balanced), "confident")
        XCTAssertEqual(tier(0.66, .relaxed), "confident")
        // 0.58: Relaxed labels outright, the others ask.
        XCTAssertEqual(tier(0.58, .strict), "unsure")
        XCTAssertEqual(tier(0.58, .balanced), "unsure")
        XCTAssertEqual(tier(0.58, .relaxed), "confident")
        // 0.48: under Strict's floor (0.52).
        XCTAssertEqual(tier(0.48, .strict), "none")
        XCTAssertEqual(tier(0.48, .balanced), "unsure")
        XCTAssertEqual(tier(0.48, .relaxed), "unsure")
        // 0.37: only Relaxed guesses at all.
        XCTAssertEqual(tier(0.37, .strict), "none")
        XCTAssertEqual(tier(0.37, .balanced), "none")
        XCTAssertEqual(tier(0.37, .relaxed), "unsure")

        XCTAssertEqual(SpeakerMatchSensitivity.allCases.map(\.confidentCosine), [0.72, 0.62, 0.56])
        XCTAssertEqual(SpeakerMatchSensitivity.allCases.map(\.unsureFloorCosine), [0.52, 0.40, 0.35])
        XCTAssertEqual(SpeakerMatchSensitivity(configValue: " Relaxed "), .relaxed)
        XCTAssertEqual(SpeakerMatchSensitivity(configValue: "nonsense"), .balanced)
        XCTAssertEqual(Config().speakerMatchSensitivity, .balanced)
    }

    func testEachNameGoesToOneSpeakerAndUnsureFallsBackToRunnerUp() {
        let result = match([
            "A": voice(0.82, 0.05),         // clearly Mayank
            "B": voice(0.58, 0.54),         // best guess Mayank (taken), next Bishal
        ])
        XCTAssertEqual(result.confident, ["A": "Mayank"])
        XCTAssertEqual(result.unsure["B"]?.assumedName, "Bishal")
        XCTAssertEqual(result.unsure["B"]?.confidencePercent, 76)
        XCTAssertNil(result.unsure["B"]?.runnerUpName)

        // Two unsure speakers never share an assumed name.
        let both = match(["A": voice(0.60, 0.10), "B": voice(0.57, 0.10)])
        XCTAssertEqual(both.unsure["A"]?.assumedName, "Mayank")
        XCTAssertNil(both.unsure["B"], "no second plausible name, so B stays Speaker N")
    }

    func testPercentIsCalibratedForPeople() {
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.50), 72)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.62), 84)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.68), 90)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.78), 98)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.85), 98)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.95), 99)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: 0.44), 66)
        XCTAssertEqual(SpeakerMatchSuggestion.percent(forCosine: -1), 0)
    }

    // MARK: 2. Document model

    func testSuggestionsRoundTripAndStayNilWhenEmpty() throws {
        var doc = MeetingTranscriptDocument(
            id: "m", title: "T", createdAt: "2026-12-09T10:00:00Z",
            speakers: [MeetingSpeaker(id: "S1", displayName: "Mayank")],
            speakerRenames: ["S1": "Mayank"])
        doc.speakerSuggestions = ["S1": SpeakerMatchSuggestion(
            assumedName: "Mayank", confidencePercent: 84, runnerUpName: "Bishal", runnerUpPercent: 78,
            originalLabel: "Speaker 1")]
        let decoded = try JSONDecoder().decode(MeetingTranscriptDocument.self, from: JSONEncoder().encode(doc))
        XCTAssertEqual(decoded, doc)
        XCTAssertEqual(decoded.activeSuggestion(for: "S1")?.assumedName, "Mayank")

        doc.clearMatchState(for: "S1")
        XCTAssertNil(doc.speakerSuggestions, "nil when empty, never {}")
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(doc), encoding: .utf8))
        XCTAssertFalse(json.contains("speakerSuggestions"))
        XCTAssertFalse(json.contains("speakerMatchDecisions"))

        // Transcripts written before this feature decode untouched.
        let legacy = #"{"id":"old","title":"Old","createdAt":"","status":"completed","captureMode":"single-mic","languageMode":"auto","speakerRenames":{"S1":"Priya"}}"#
        let old = try JSONDecoder().decode(MeetingTranscriptDocument.self, from: Data(legacy.utf8))
        XCTAssertNil(old.speakerSuggestions)
        XCTAssertNil(old.speakerMatchDecisions)
        XCTAssertEqual(old.speakerRenames, ["S1": "Priya"])

        // A guess whose name was since changed is no longer "active".
        var renamed = decoded
        renamed.speakerRenames["S1"] = "Priya"
        XCTAssertNil(renamed.activeSuggestion(for: "S1"))
    }

    func testApplyMatchesNeverTouchesSpeakersThatWereNotOffered() {
        var renames = ["S1": "Priya", "S3": "Mayank"]
        var suggestions = ["S3": SpeakerMatchSuggestion(assumedName: "Mayank", confidencePercent: 80, originalLabel: "Speaker 3")]
        let matches = SpeakerVoiceprintStore.DetailedMatch(
            confident: ["S2": "Bishal"],
            unsure: [:])
        let confident = MeetingTranscriptDocument.applyMatches(
            matches, guessed: ["S2", "S3"], originalLabels: ["S2": "Speaker 2", "S3": "Mayank"],
            renames: &renames, suggestions: &suggestions)
        XCTAssertEqual(confident, ["S2"])
        XCTAssertEqual(renames, ["S1": "Priya", "S2": "Bishal"], "S3's guess no longer holds: back to a placeholder")
        XCTAssertTrue(suggestions.isEmpty)

        // An unsure match keeps the placeholder it replaced, even when re-guessed later.
        var r2: [String: String] = [:]
        var s2: [String: SpeakerMatchSuggestion] = [:]
        let unsure = SpeakerVoiceprintStore.DetailedMatch(
            unsure: ["S3": SpeakerMatchSuggestion(assumedName: "Mayank", confidencePercent: 80)])
        MeetingTranscriptDocument.applyMatches(
            unsure, guessed: ["S3"], originalLabels: ["S3": "Speaker 3"], renames: &r2, suggestions: &s2)
        XCTAssertEqual(r2, ["S3": "Mayank"])
        XCTAssertEqual(s2["S3"]?.originalLabel, "Speaker 3")
        MeetingTranscriptDocument.applyMatches(
            unsure, guessed: ["S3"], originalLabels: ["S3": "Mayank"], renames: &r2, suggestions: &s2)
        XCTAssertEqual(s2["S3"]?.originalLabel, "Speaker 3", "the assumed name is never recorded as the placeholder")
    }

    // MARK: 3. Saved sessions: mark unknown / confirm

    private func saveUnsureMeeting() throws -> (id: String, dir: URL) {
        let created = try MeetingStore.createSession(title: "Standup", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        var doc = MeetingTranscriptDocument(
            id: created.id, title: "Standup", createdAt: "2026-12-09T10:00:00Z", captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "S1", displayName: "Priya", embedding: axis(4)),
                MeetingSpeaker(id: "S2", displayName: "Mayank", embedding: voice(0.58, 0.54)),
            ],
            segments: [
                MeetingSegment(speakerId: "S1", speakerLabel: "Priya", start: 0, end: 2, text: "Morning everyone.", channel: .mic),
                MeetingSegment(speakerId: "S2", speakerLabel: "Mayank", start: 3, end: 6, text: "Morning, the build is green.", channel: .mic),
            ],
            speakerRenames: ["S1": "Priya", "S2": "Mayank"])
        doc.speakerSuggestions = ["S2": SpeakerMatchSuggestion(
            assumedName: "Mayank", confidencePercent: 80, runnerUpName: "Bishal", runnerUpPercent: 76,
            originalLabel: "Speaker 2")]
        let dir = MeetingStore.sessionDirectory(id: created.id, root: tmpRoot)
        try MeetingStore.saveTranscript(doc, in: dir)
        return (created.id, dir)
    }

    func testMarkSpeakerUnknownClearsAssumedNameAndRecordsDecision() throws {
        let (_, dir) = try saveUnsureMeeting()
        let updated = try XCTUnwrap(MeetingStore.markSpeakerUnknown(speakerId: "S2", in: dir))
        XCTAssertNil(updated.speakerRenames["S2"])
        XCTAssertNil(updated.speakerSuggestions)
        XCTAssertEqual(updated.speakerMatchDecisions, ["S2": .unknown])
        XCTAssertTrue(updated.isMarkedUnknown("S2"))
        XCTAssertEqual(updated.resolvedLabel(for: "S2"), "Speaker 2")
        XCTAssertEqual(updated.segments.map(\.speakerLabel), ["Priya", "Speaker 2"])
        XCTAssertEqual(updated.speakerRenames["S1"], "Priya", "other speakers are untouched")

        let onDisk = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(onDisk, updated)
        // The decision is in the manifest too, so a re-transcription keeps it.
        XCTAssertTrue(MeetingStore.readManifest(in: dir).contains(.speakerMarkedUnknown(speakerId: "S2")))

        // Naming them later is the user changing their mind: the decision goes away.
        let renamed = try XCTUnwrap(MeetingStore.renameSpeaker(
            id: updated.id, speakerId: "S2", displayName: "Bishal", enrollVoiceprint: false, root: tmpRoot))
        XCTAssertEqual(renamed.speakerRenames["S2"], "Bishal")
        XCTAssertNil(renamed.speakerMatchDecisions)
    }

    func testConfirmingAnUnsureMatchClearsItsSuggestion() throws {
        let (id, dir) = try saveUnsureMeeting()
        let confirmed = try XCTUnwrap(MeetingStore.renameSpeaker(
            id: id, speakerId: "S2", displayName: "Mayank", enrollVoiceprint: true, root: tmpRoot))
        XCTAssertEqual(confirmed.speakerRenames["S2"], "Mayank")
        XCTAssertNil(confirmed.speakerSuggestions, "confirmed: no ? left")
        XCTAssertNil(confirmed.activeSuggestion(for: "S2"))
        XCTAssertNil(try XCTUnwrap(MeetingStore.loadTranscript(in: dir)).speakerSuggestions)
        // "Add sample to Voice ID" enrolled this clip onto Mayank.
        let profiles = SpeakerVoiceprintStore.load(root: tmpRoot)
        XCTAssertEqual(profiles.first { $0.name == "Mayank" }?.sampleCount, 1)

        // Switching to the runner-up clears it just the same.
        let (id2, _) = try saveUnsureMeeting()
        let switched = try XCTUnwrap(MeetingStore.renameSpeaker(
            id: id2, speakerId: "S2", displayName: "Bishal", enrollVoiceprint: false, root: tmpRoot))
        XCTAssertEqual(switched.speakerRenames["S2"], "Bishal")
        XCTAssertNil(switched.speakerSuggestions)
    }

    // MARK: 4. Ambient: decisions survive later slice commits

    private func sliceDoc(_ turns: [(speaker: String, embedding: [Float], text: String)]) -> MeetingTranscriptDocument {
        var seen: [String] = []
        var speakers: [MeetingSpeaker] = []
        var segments: [MeetingSegment] = []
        for (i, turn) in turns.enumerated() {
            if !seen.contains(turn.speaker) {
                seen.append(turn.speaker)
                speakers.append(MeetingSpeaker(id: turn.speaker, displayName: turn.speaker, embedding: turn.embedding))
            }
            // Long enough to be somebody: Ambient shows no speaker for under 2 s of clean speech.
            let start = 0.4 + Double(i) * 2.6
            let parts = turn.text.split(separator: " ").map(String.init)
            let step = 2.4 / Double(max(1, parts.count))
            segments.append(MeetingSegment(
                speakerId: turn.speaker, speakerLabel: turn.speaker, start: start, end: start + 2.4, text: turn.text,
                words: parts.enumerated().map { j, w in
                    MeetingWord(text: w, start: start + Double(j) * step, end: start + Double(j + 1) * step - 0.02,
                                confidence: 0.9, speakerId: turn.speaker)
                },
                channel: .mic))
        }
        return MeetingTranscriptDocument(
            id: "slice", title: "Slice", createdAt: "", captureMode: .singleMic, speakers: speakers, segments: segments)
    }

    private func makeSlice(index: Int, startSec: Double, seconds: Double = 6) -> SealedAudioSlice {
        let n = Int(seconds * 16_000)
        let samples = (0..<n).map { 0.15 * sinf(2 * .pi * 220 * Float($0) / 16_000) }
        let rel = Int64((startSec * 16_000).rounded())
        return SealedAudioSlice(
            index: index, episodeIndex: 0,
            startSeconds: 100 + startSec, endSeconds: 100 + startSec + seconds,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: seconds,
            primarySamples: samples, secondaryMicSamples: nil,
            episodeStartSeconds: 100, startSample: rel, endSample: rel + Int64(samples.count),
            overlapPrefixSamples: 0)
    }

    private func ambientConfig() -> Config {
        var c = Config()
        c.ambientEnabled = true
        c.paused = false
        c.ambientDeferOnBatteryThermal = false
        c.ambientRoomAlerts = false
        c.ambientExtractOpenLoops = false
        c.ambientAgentContext = false
        c.meetingEmotionHeatmap = false
        c.meetingStorageBudgetGB = 50
        c.meetingAudioRetentionDays = 0
        return c
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ what: String, _ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testAmbientUnsureGuessMarkUnknownAndConfirmSurviveSliceCommits() throws {
        // Two enrolled people; the room hears a far-field voice near each of them.
        SpeakerVoiceprintStore.enroll(name: "Mayank", embedding: axis(0), root: tmpRoot)
        SpeakerVoiceprintStore.enroll(name: "Bishal", embedding: axis(1), root: tmpRoot)
        let nearMayank = voice(0.58, 0.05)                       // unsure Mayank, no plausible runner-up
        let nearBishal: [Float] = voice(0.05, 0.60, spare: 3)    // unsure Bishal

        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: AmbientRecordingController.Storage(
                meetingsRoot: tmpRoot,
                cuesURL: tmpRoot.appendingPathComponent("cues.json"),
                loopsURL: tmpRoot.appendingPathComponent("loops.json")))
        controller.sliceTranscriberOverride = { [self] _, slice in
            switch slice.index {
            case 0:
                return sliceDoc([("A", nearMayank, "did the build finish yet")])
            default:
                return sliceDoc([
                    ("A", nearMayank, "it is still running on the box"),
                    ("B", nearBishal, "i can check the runner now"),
                ])
            }
        }
        controller.applyConfig(ambientConfig())
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }

        // Slice 0: the far-field voice shows as `Mayank ?`, not `Speaker 1`.
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let dir = try XCTUnwrap(try FileManager.default.contentsOfDirectory(
            at: tmpRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ).first { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true })
        let sid = dir.lastPathComponent
        var doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        let a = try XCTUnwrap(doc.speakers.first?.id)
        XCTAssertEqual(doc.speakerRenames[a], "Mayank")
        XCTAssertEqual(doc.resolvedLabel(for: a), "Mayank")
        let guess = try XCTUnwrap(doc.activeSuggestion(for: a))
        XCTAssertEqual(guess.assumedName, "Mayank")
        XCTAssertEqual(guess.confidencePercent, 80)
        XCTAssertEqual(guess.originalLabel, "Speaker 1")
        XCTAssertFalse(doc.speakers[0].isYou)

        // "Mark as Unknown": back to Speaker 1, decision recorded.
        let marked = expectation(description: "marked unknown")
        controller.markSpeakerUnknown(sessionId: sid, speakerId: a) { _ in marked.fulfill() }
        wait(for: [marked], timeout: 10)
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertNil(doc.speakerRenames[a])
        XCTAssertNil(doc.speakerSuggestions)
        XCTAssertEqual(doc.speakerMatchDecisions, [a: .unknown])
        XCTAssertEqual(doc.resolvedLabel(for: a), "Speaker 1")
        XCTAssertEqual(doc.segments.map(\.speakerLabel), ["Speaker 1"])

        // Slice 1: the same voice is back (plus a new one). The unknown speaker is NOT re-guessed.
        controller.ingestSealedSliceForTesting(makeSlice(index: 1, startSec: 6))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakers.count, 2)
        XCTAssertNil(doc.speakerRenames[a], "marked unknown: never re-guessed on later commits")
        XCTAssertEqual(doc.resolvedLabel(for: a), "Speaker 1")
        XCTAssertEqual(doc.speakerMatchDecisions, [a: .unknown])
        let b = try XCTUnwrap(doc.speakers.first { $0.id != a }?.id)
        XCTAssertEqual(doc.activeSuggestion(for: b)?.assumedName, "Bishal", "the new voice gets its own guess")
        XCTAssertEqual(doc.activeSuggestion(for: b)?.originalLabel, "Speaker 2")

        // 1-click Confirm on `Bishal ?` (no Voice ID sample): the ? is gone and stays gone.
        let confirmed = expectation(description: "confirmed")
        controller.applySpeakerEdit(sessionId: sid, speakerId: b, name: "Bishal", enrollVoiceprint: false) { _ in
            confirmed.fulfill()
        }
        wait(for: [confirmed], timeout: 10)
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakerRenames[b], "Bishal")
        XCTAssertNil(doc.speakerSuggestions, "confirming clears speakerSuggestions[spkId]")
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: tmpRoot).first { $0.name == "Bishal" }?.sampleCount, 1,
                       "no sample added when the checkbox is off")

        controller.ingestSealedSliceForTesting(makeSlice(index: 2, startSec: 12))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakerRenames[b], "Bishal")
        XCTAssertNil(doc.speakerSuggestions, "a confirmed speaker is never turned back into a guess")
        XCTAssertNil(doc.speakerRenames[a])
        XCTAssertEqual(doc.speakerMatchDecisions, [a: .unknown])

        // Changing your mind about the unknown speaker works, and clears the decision.
        let named = expectation(description: "named")
        controller.applySpeakerEdit(sessionId: sid, speakerId: a, name: "Hitesh", enrollVoiceprint: false) { _ in
            named.fulfill()
        }
        wait(for: [named], timeout: 10)
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakerRenames[a], "Hitesh")
        XCTAssertNil(doc.speakerMatchDecisions)

        // Closing the episode (final consolidation + write) keeps every decision.
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakerRenames, [a: "Hitesh", b: "Bishal"])
        XCTAssertNil(doc.speakerSuggestions)
        XCTAssertNil(doc.speakerMatchDecisions)
    }

    // MARK: 5. 512-d Metal padding repair, multi-turn enrollment, retroactive matching & v1 migration

    func testSanitizeWeSpeakerSlices512PaddedVectorAndRepairsSavedSessions() throws {
        // Real 256-d WeSpeaker unit vector + 256 floats of Metal padding garbage.
        let true256 = axis(3, dim: 256)
        let garbageTail = (0..<256).map { Float(($0 % 7) + 1) * 0.37 }
        let padded512 = true256 + garbageTail

        let sanitized = SpeakerVoiceprintStore.sanitizeWeSpeaker(padded512)
        XCTAssertEqual(sanitized.count, 256)
        XCTAssertEqual(sanitized, true256)

        let norm = SpeakerVoiceprintStore.normalize(padded512)
        XCTAssertEqual(norm.count, 256)
        XCTAssertEqual(SpeakerVoiceprintStore.cosine(norm, true256), 1.0, accuracy: 0.0001)

        // Saved session with 512-d embeddings in both transcript and speaker-embeddings.json gets repaired on disk.
        let created = try MeetingStore.createSession(title: "Ambient — Test", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        let doc = MeetingTranscriptDocument(
            id: created.id, title: "Ambient — Test", createdAt: "2026-12-09T12:00:00Z",
            captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", embedding: padded512)],
            segments: [MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 0, end: 3, text: "Hello", channel: .mic)],
            isAmbient: true
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)
        MeetingStore.saveSpeakerEmbeddings(["SPEAKER_00": padded512], in: created.directory)

        XCTAssertEqual(MeetingStore.repairPaddedEmbeddings(root: tmpRoot), 1)
        XCTAssertEqual(MeetingStore.repairPaddedEmbeddings(root: tmpRoot), 0, "idempotent on second run")

        let repairedDoc = try XCTUnwrap(MeetingStore.loadTranscript(in: created.directory))
        XCTAssertEqual(repairedDoc.speakers.first?.embedding?.count, 256)
        let repairedEmbs = MeetingStore.loadSpeakerEmbeddings(in: created.directory)
        XCTAssertEqual(repairedEmbs["SPEAKER_00"]?.count, 256)
    }

    func testAllowDuplicateUnsureSuggestionsOffersMergeGuessesForFragmentedAmbientSpeakers() {
        let entries = [mayank, bishal]
        let embeddings: [String: [Float]] = [
            "S1": voice(0.82, 0.05),   // confident Mayank
            "S2": voice(0.54, 0.04),   // over-split second cluster of Mayank (clear lead over Bishal)
            "S3": voice(0.46, 0.38),   // ambiguous lead (< 0.14): must NOT duplicate Mayank
        ]
        let strictNoDup = SpeakerVoiceprintStore.matchDetailed(
            embeddings: embeddings, against: entries, sensitivity: .balanced, allowDuplicateUnsureSuggestions: false)
        XCTAssertEqual(strictNoDup.confident, ["S1": "Mayank"])
        XCTAssertNil(strictNoDup.unsure["S2"])

        let ambientDup = SpeakerVoiceprintStore.matchDetailed(
            embeddings: embeddings, against: entries, sensitivity: .balanced, allowDuplicateUnsureSuggestions: true)
        XCTAssertEqual(ambientDup.confident, ["S1": "Mayank"])
        XCTAssertEqual(ambientDup.unsure["S2"]?.assumedName, "Mayank")
        XCTAssertNil(ambientDup.unsure["S3"], "weak lead should not generate duplicate unsure spam")
    }

    func testEnrollTurnSamplesDeduplicatesAndRetroactiveMatchRespectsManualEdits() throws {
        let added = SpeakerVoiceprintStore.enrollTurnSamples(
            name: "Pooja",
            embeddings: [
                axis(0),
                voice(0.99, 0.05),   // near-duplicate (>= 0.94 cosine) -> skipped
                voice(0.80, 0.0, spare: 3), // distinct prosody -> kept
            ],
            sourceLabel: "Morning sync",
            meetingId: "seed",
            speakerId: "S0",
            root: tmpRoot
        )
        XCTAssertEqual(added, 2)
        let profile = try XCTUnwrap(SpeakerVoiceprintStore.load(root: tmpRoot).first { $0.name == "Pooja" })
        XCTAssertEqual(profile.sampleCount, 2)

        // Create an older Ambient session with:
        // - S1 unnamed matching Pooja confidently
        // - S2 unnamed matching Pooja tentatively (fragmented cluster)
        // - S3 manually renamed to "Priya" (must stay "Priya")
        // - S4 marked Unknown (must stay unnamed)
        let created = try MeetingStore.createSession(title: "Ambient — Old", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        var doc = MeetingTranscriptDocument(
            id: created.id, title: "Ambient — Old", createdAt: "2026-12-08T10:00:00Z",
            captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "S1", displayName: "Speaker 1", embedding: axis(0)),
                MeetingSpeaker(id: "S2", displayName: "Speaker 2", embedding: voice(0.55, 0.02, spare: 4)),
                MeetingSpeaker(id: "S3", displayName: "Priya", embedding: axis(0)),
                MeetingSpeaker(id: "S4", displayName: "Speaker 4", embedding: axis(0)),
            ],
            segments: [
                MeetingSegment(speakerId: "S1", speakerLabel: "Speaker 1", start: 0, end: 3, text: "Hi", channel: .mic),
                MeetingSegment(speakerId: "S2", speakerLabel: "Speaker 2", start: 4, end: 7, text: "Hey", channel: .mic),
                MeetingSegment(speakerId: "S3", speakerLabel: "Priya", start: 8, end: 11, text: "Yo", channel: .mic),
                MeetingSegment(speakerId: "S4", speakerLabel: "Speaker 4", start: 12, end: 15, text: "Test", channel: .mic),
            ],
            speakerRenames: ["S3": "Priya"],
            isAmbient: true
        )
        doc.speakerMatchDecisions = ["S4": .unknown]
        try MeetingStore.saveTranscript(doc, in: created.directory)
        try MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: "S3", displayName: "Priya"), in: created.directory)
        try MeetingStore.appendManifestEvent(.speakerMarkedUnknown(speakerId: "S4"), in: created.directory)

        let summary = MeetingStore.retroactivelyMatchSavedSessions(sensitivity: .balanced, root: tmpRoot)
        XCTAssertEqual(summary.updatedSessions, 1)
        XCTAssertEqual(summary.newlyLabeledSpeakers, 1)
        XCTAssertEqual(summary.newlySuggestedSpeakers, 1)

        let updated = try XCTUnwrap(MeetingStore.loadTranscript(in: created.directory))
        XCTAssertEqual(updated.resolvedLabel(for: "S1"), "Pooja")
        XCTAssertNil(updated.activeSuggestion(for: "S1"))
        XCTAssertEqual(updated.activeSuggestion(for: "S2")?.assumedName, "Pooja")
        XCTAssertEqual(updated.resolvedLabel(for: "S3"), "Priya", "manual rename must be preserved")
        XCTAssertEqual(updated.resolvedLabel(for: "S4"), "Speaker 4", "unknown decision must be preserved")
    }

    func testDataMigrationRunnerV1RepairsBackfillsMatchesClearsCachesOnce() throws {
        let suiteName = "yap.migration.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pooja256 = axis(5, dim: 256)
        let garbage = [Float](repeating: 0.25, count: 256)

        // Session A: labeled Pooja with a 512-d Metal-padded embedding (simulating skipped voiceprint enrollment).
        let sA = try MeetingStore.createSession(title: "Ambient — Labeled", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        let docA = MeetingTranscriptDocument(
            id: sA.id, title: "Ambient — Labeled", createdAt: "2026-12-08T10:00:00Z",
            captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja", embedding: pooja256 + garbage)],
            segments: [MeetingSegment(speakerId: "S0", speakerLabel: "Pooja", start: 0, end: 3, text: "Hello", channel: .mic)],
            speakerRenames: ["S0": "Pooja"],
            isAmbient: true
        )
        try MeetingStore.saveTranscript(docA, in: sA.directory)
        // Naming a speaker always records it here; without that, Pooja could be Ambient's own match.
        try MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: "S0", displayName: "Pooja"), in: sA.directory)

        // Session B: unnamed Speaker 1 with a 512-d Metal-padded embedding matching Pooja.
        let sB = try MeetingStore.createSession(title: "Ambient — Unnamed", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        let docB = MeetingTranscriptDocument(
            id: sB.id, title: "Ambient — Unnamed", createdAt: "2026-12-09T10:00:00Z",
            captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S0", displayName: "Speaker 1", embedding: pooja256 + garbage)],
            segments: [MeetingSegment(speakerId: "S0", speakerLabel: "Speaker 1", start: 0, end: 3, text: "Back again", channel: .mic)],
            isAmbient: true
        )
        try MeetingStore.saveTranscript(docB, in: sB.directory)

        // Stale persona cache files from before v1.
        let pURL = tmpRoot.appendingPathComponent("vibe-persona.json")
        let spURL = tmpRoot.appendingPathComponent("vibe-circle-personas.json")
        try Data("{}".utf8).write(to: pURL)
        try Data("{}".utf8).write(to: spURL)

        let report = try XCTUnwrap(DataMigrationRunner.runIfNeeded(
            sensitivity: .balanced,
            defaults: defaults,
            meetingsRoot: tmpRoot,
            personaCacheURL: pURL,
            speakerPersonaCacheURL: spURL
        ))
        XCTAssertEqual(report.fromVersion, 0)
        XCTAssertEqual(report.toVersion, DataMigrationRunner.currentVersion)
        XCTAssertEqual(report.repairedEmbeddingsSessions, 2)
        XCTAssertEqual(report.backfilledVoiceprintSamples, 1)
        XCTAssertEqual(report.retroactivelyUpdatedSessions, 1)
        XCTAssertEqual(report.newlyLabeledSpeakers, 1)
        XCTAssertEqual(report.retiredAudiolessSessions, 2)
        XCTAssertEqual(MeetingStore.loadTranscript(in: sA.directory)?.moodScanVersion, MeetingTranscriptDocument.currentMoodScanVersion)
        XCTAssertTrue(report.clearedStalePersonas)
        XCTAssertTrue(report.shouldTriggerMoodBackfill)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: spURL.path))
        XCTAssertEqual(MeetingStore.loadTranscript(in: sB.directory)?.resolvedLabel(for: "S0"), "Pooja")

        // Second run is a no-op because the stored version is already current.
        XCTAssertNil(DataMigrationRunner.runIfNeeded(
            sensitivity: .balanced,
            defaults: defaults,
            meetingsRoot: tmpRoot,
            personaCacheURL: pURL,
            speakerPersonaCacheURL: spURL
        ))
    }
}
