import Foundation
import XCTest

@testable import yap_helper

final class AmbientCueClipTests: XCTestCase {
    // MARK: 1. Pure clipRange(for:endSeconds:segmentBounds:sessionDuration:)

    func testClipRangeAddsLeadInAndDefaultPostSpan() {
        let range = AmbientCueClip.clipRange(for: 20.0, sessionDuration: 120.0)
        XCTAssertEqual(range.lowerBound, 18.5, accuracy: 0.001)
        XCTAssertEqual(range.upperBound, 28.0, accuracy: 0.001)
    }

    func testClipRangeClampsStartToZeroNearSessionStart() {
        let range = AmbientCueClip.clipRange(for: 0.4, sessionDuration: 60.0)
        XCTAssertEqual(range.lowerBound, 0.0, accuracy: 0.001)
        XCTAssertEqual(range.upperBound, 8.4, accuracy: 0.001)
    }

    func testClipRangeUsesExplicitEndSecondsWithTailPadding() {
        let range = AmbientCueClip.clipRange(for: 30.0, endSeconds: 34.0, sessionDuration: 120.0)
        XCTAssertEqual(range.lowerBound, 28.5, accuracy: 0.001)
        XCTAssertEqual(range.upperBound, 36.0, accuracy: 0.001)
    }

    func testClipRangeUsesSurroundingSegmentBoundsWhenCompact() {
        // Cue timestamp landed 1 s into a 4.5 s turn (20.0...24.5): clip wraps the full turn.
        let range = AmbientCueClip.clipRange(
            for: 21.0,
            segmentBounds: 20.0...24.5,
            sessionDuration: 120.0
        )
        XCTAssertEqual(range.lowerBound, 18.5, accuracy: 0.001)
        XCTAssertEqual(range.upperBound, 26.5, accuracy: 0.001)
    }

    func testClipRangeAnchorsOnCueTimestampWhenSegmentIsVeryLongMonologue() {
        // 55 s monologue (10...65) with cue at 50 s must stay centered around 50 s, not jump back to 10 s.
        let range = AmbientCueClip.clipRange(
            for: 50.0,
            segmentBounds: 10.0...65.0,
            sessionDuration: 120.0
        )
        XCTAssertEqual(range.lowerBound, 48.5, accuracy: 0.001)
        XCTAssertEqual(range.upperBound, 60.0, accuracy: 0.001)
        XCTAssertTrue(range.contains(50.0))
        XCTAssertLessThanOrEqual(range.upperBound - range.lowerBound, AmbientCueClip.maxDurationSeconds + 0.001)
    }

    func testClipRangeEnforcesMinAndMaxDurationBounds() {
        // Very short turn right at t = 0.2...0.8 s -> padded up to minDurationSeconds (4.0 s).
        let shortRange = AmbientCueClip.clipRange(
            for: 0.2,
            endSeconds: 0.8,
            segmentBounds: 0.2...0.8,
            sessionDuration: 60.0
        )
        XCTAssertEqual(shortRange.lowerBound, 0.0, accuracy: 0.001)
        XCTAssertEqual(shortRange.upperBound, AmbientCueClip.minDurationSeconds, accuracy: 0.001)

        // Very long explicit turn 10...40 s -> capped to maxDurationSeconds (15.0 s).
        let longRange = AmbientCueClip.clipRange(
            for: 10.0,
            endSeconds: 40.0,
            sessionDuration: 120.0
        )
        XCTAssertEqual(longRange.lowerBound, 8.5, accuracy: 0.001)
        XCTAssertEqual(longRange.upperBound, 23.5, accuracy: 0.001)
        XCTAssertEqual(longRange.upperBound - longRange.lowerBound, AmbientCueClip.maxDurationSeconds, accuracy: 0.001)
    }

    func testClipRangeClampsToSessionDurationAndSlidesStartNearEnd() {
        // Cue at 59 s of a 60 s recording -> clamped at 60 s, start pulled back for 4 s clip.
        let endRange = AmbientCueClip.clipRange(for: 59.0, sessionDuration: 60.0)
        XCTAssertEqual(endRange.lowerBound, 56.0, accuracy: 0.001)
        XCTAssertEqual(endRange.upperBound, 60.0, accuracy: 0.001)

        // Entire session shorter than minDurationSeconds (2.5 s) -> full [0, 2.5].
        let tinySession = AmbientCueClip.clipRange(for: 1.0, sessionDuration: 2.5)
        XCTAssertEqual(tinySession.lowerBound, 0.0, accuracy: 0.001)
        XCTAssertEqual(tinySession.upperBound, 2.5, accuracy: 0.001)

        // Zero duration -> empty 0...0.
        let emptySession = AmbientCueClip.clipRange(for: 5.0, sessionDuration: 0.0)
        XCTAssertEqual(emptySession, 0.0...0.0)
    }

    // MARK: 2. Cue resolution (snippet matching, explicit timestamps, legacy audio offset)

    func testResolveTargetMatchesLegacyNameCallBySnippetEvenWhenWallClockWasDelayed() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var doc = MeetingTranscriptDocument(id: "amb-1", title: "Ambient — test", createdAt: "", isAmbient: true)
        doc.ambientClockVersion = 2
        doc.metrics.durationSeconds = 90
        doc.segments = [
            MeetingSegment(id: "s1", speakerId: "S1", start: 5.0, end: 11.0, text: "We should check the deploy."),
            MeetingSegment(id: "s2", speakerId: "S2", start: 22.0, end: 26.0, text: "No. Because nobody shares the stuff for Raj either."),
            MeetingSegment(id: "s3", speakerId: "S1", start: 42.0, end: 47.0, text: "Okay, let's fix that tomorrow."),
        ]

        // Legacy persisted cue (timestampSeconds == nil) emitted 18 s late after slice finalization.
        let cue = AmbientTimelineCue(
            id: "c-legacy",
            kind: AmbientAlertEvent.Kind.nameCall.rawValue,
            symbol: "person.wave.2.fill",
            title: "Bishal called your name",
            detail: "“No. Because nobody shares the stuff for Raj either.”",
            at: start.addingTimeInterval(40.0),
            sessionId: "amb-1",
            confidence: nil
        )

        let target = AmbientCueClip.resolveTarget(
            for: cue,
            sessionStart: start,
            doc: doc,
            sessionDuration: 90.0
        )
        XCTAssertEqual(target.transcriptTimestamp, 22.0, accuracy: 0.001)
        XCTAssertEqual(target.audioRange?.lowerBound ?? -1, 20.5, accuracy: 0.001)
        XCTAssertEqual(target.audioRange?.upperBound ?? -1, 28.0, accuracy: 0.001)
    }

    func testResolveTargetRespectsLegacyAudioStartOffset() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var doc = MeetingTranscriptDocument(id: "amb-legacy", title: "Ambient — legacy", createdAt: "", isAmbient: true)
        doc.ambientClockVersion = 2
        doc.metrics.durationSeconds = 80
        doc.audioStartOffsetSeconds = 30.0 // Only [30, 80] audio was kept (50 s file)
        doc.segments = [
            MeetingSegment(id: "s1", speakerId: "S1", start: 10.0, end: 14.0, text: "Hey Raj check this early turn"),
            MeetingSegment(id: "s2", speakerId: "S1", start: 50.0, end: 54.0, text: "Hey Raj check this later turn"),
        ]

        let earlyCue = AmbientTimelineCue(
            id: "c-early",
            kind: AmbientAlertEvent.Kind.nameCall.rawValue,
            symbol: "person.wave.2.fill",
            title: "Pooja called your name",
            detail: "“Hey Raj check this early turn”",
            at: start.addingTimeInterval(15),
            sessionId: "amb-legacy",
            confidence: nil,
            timestampSeconds: 10.0,
            endSeconds: 14.0
        )
        let earlyTarget = AmbientCueClip.resolveTarget(
            for: earlyCue,
            sessionStart: start,
            doc: doc,
            sessionDuration: 50.0
        )
        XCTAssertNil(earlyTarget.audioRange, "cues before audioStartOffsetSeconds have no kept audio")

        let lateCue = AmbientTimelineCue(
            id: "c-late",
            kind: AmbientAlertEvent.Kind.nameCall.rawValue,
            symbol: "person.wave.2.fill",
            title: "Pooja called your name",
            detail: "“Hey Raj check this later turn”",
            at: start.addingTimeInterval(55),
            sessionId: "amb-legacy",
            confidence: nil,
            timestampSeconds: 50.0,
            endSeconds: 54.0
        )
        let lateTarget = AmbientCueClip.resolveTarget(
            for: lateCue,
            sessionStart: start,
            doc: doc,
            sessionDuration: 50.0
        )
        // Transcript 50...54 shifts by -30 to audio 20...24 -> clip [18.5, 26.0].
        XCTAssertEqual(lateTarget.audioRange?.lowerBound ?? -1, 18.5, accuracy: 0.001)
        XCTAssertEqual(lateTarget.audioRange?.upperBound ?? -1, 26.0, accuracy: 0.001)
    }

    func testCueCodableRoundTripPreservesTimestampsAndDecodesLegacyJSON() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-cue-codable-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let alert = AmbientAlertEvent(
            kind: .nameCall,
            symbol: "person.wave.2.fill",
            title: "Pooja called your name",
            detail: "“So glad she's dating Raj”",
            at: now,
            timestampSeconds: 42.5,
            endSeconds: 46.2
        )
        let saved = AmbientTimelineStore.recordCue(alert, sessionId: "amb-42", now: now, in: url)
        XCTAssertEqual(saved.first?.timestampSeconds, 42.5)
        XCTAssertEqual(saved.first?.endSeconds, 46.2)

        let reloaded = AmbientTimelineStore.loadCues(from: url)
        XCTAssertEqual(reloaded.first?.timestampSeconds, 42.5)
        XCTAssertEqual(reloaded.first?.endSeconds, 46.2)

        // Legacy JSON without timestampSeconds / endSeconds must still decode cleanly.
        let legacyJSON = """
        [{"at":"2026-12-10T10:00:00Z","detail":"“Raj?”","id":"legacy-1","kind":"nameCall","sessionId":"amb-1","symbol":"person.wave.2.fill","title":"Pooja called your name"}]
        """
        try Data(legacyJSON.utf8).write(to: url)
        let legacyDecoded = AmbientTimelineStore.loadCues(from: url)
        XCTAssertEqual(legacyDecoded.count, 1)
        XCTAssertEqual(legacyDecoded[0].id, "legacy-1")
        XCTAssertNil(legacyDecoded[0].timestampSeconds)
        XCTAssertNil(legacyDecoded[0].endSeconds)
    }

    func testCheckNameCallsPopulatesExactSegmentTimestamps() {
        let awareness = AmbientRoomAwareness()
        var doc = MeetingTranscriptDocument(id: "amb-nc", title: "Ambient — test", createdAt: "", isAmbient: true)
        doc.speakers = [MeetingSpeaker(id: "S1", displayName: "Pooja", isYou: false)]
        doc.segments = [
            MeetingSegment(id: "seg-1", speakerId: "S1", start: 12.4, end: 16.9, text: "So glad she's dating Raj honestly."),
        ]

        let alert = awareness.checkNameCalls(in: doc, targetNames: ["Raj"])
        XCTAssertNotNil(alert)
        XCTAssertEqual(alert?.timestampSeconds ?? -1, 12.4, accuracy: 0.001)
        XCTAssertEqual(alert?.endSeconds ?? -1, 16.9, accuracy: 0.001)
    }

    // MARK: 3. Playable audio detection on disk

    func testHasPlayableAudioDetectsM4AWavAndMicChunks() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-cue-audio-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(AmbientCueClip.hasPlayableAudio(in: dir))

        // Tiny / header-only audio.m4a does not count.
        let m4a = dir.appendingPathComponent("audio.m4a")
        try Data(repeating: 0, count: 64).write(to: m4a)
        XCTAssertFalse(AmbientCueClip.hasPlayableAudio(in: dir))

        // Non-trivial audio.m4a counts.
        try Data(repeating: 1, count: 512).write(to: m4a)
        XCTAssertTrue(AmbientCueClip.hasPlayableAudio(in: dir))
        try FileManager.default.removeItem(at: m4a)

        // mic/chunk_0000.wav counts.
        let micDir = dir.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: micDir, withIntermediateDirectories: true)
        let wav = try PCM16WAVFile(creating: micDir.appendingPathComponent("chunk_0000.wav"), sampleRate: 16_000)
        try wav.appendSilence(frames: 1_600)
        wav.close(sync: true)
        XCTAssertTrue(AmbientCueClip.hasPlayableAudio(in: dir))
    }

    // MARK: 4. Bounded auto-stop state transitions on MeetingAudioPlayer

    func testBoundedClipAutoStopsAtClipEndAndSwitchesCleanlyBetweenCues() {
        let player = MeetingAudioPlayer()
        player.applyPreviewState(
            sessionId: "amb-1",
            duration: 120.0,
            currentTime: 0.0,
            micBins: [],
            sysBins: []
        )

        // Start clip A: 18.5...26.0
        player.beginBoundedClipForTesting(clipId: "cue-A", range: 18.5...26.0)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.activeClipId, "cue-A")
        XCTAssertEqual(player.activeClipRange, 18.5...26.0)
        XCTAssertEqual(player.currentTime, 18.5, accuracy: 0.001)

        // Mid-clip tick must keep playing.
        XCTAssertFalse(player.handleBoundedPlaybackTick(at: 22.0))
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.activeClipId, "cue-A")

        // Reaching clip end must auto-stop cleanly while keeping session available for instant replay.
        XCTAssertTrue(player.handleBoundedPlaybackTick(at: 26.0))
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.activeClipId)
        XCTAssertNil(player.activeClipRange)
        XCTAssertEqual(player.currentTime, 26.0, accuracy: 0.001)
        XCTAssertTrue(player.isAvailable)

        // Starting clip B then immediately switching to clip C replaces B cleanly (no overlap).
        player.beginBoundedClipForTesting(clipId: "cue-B", range: 40.0...48.0)
        XCTAssertEqual(player.activeClipId, "cue-B")
        player.beginBoundedClipForTesting(clipId: "cue-C", range: 70.0...78.0)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.activeClipId, "cue-C")
        XCTAssertEqual(player.activeClipRange, 70.0...78.0)
        XCTAssertEqual(player.currentTime, 70.0, accuracy: 0.001)

        // Manual stopClip() clears active clip state immediately.
        player.stopClip()
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.activeClipId)
        XCTAssertNil(player.activeClipRange)
        XCTAssertTrue(player.isAvailable)

        // Full stop() clears clip state and unloads player.
        player.beginBoundedClipForTesting(clipId: "cue-D", range: 5.0...10.0)
        player.stop()
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.activeClipId)
        XCTAssertNil(player.activeClipRange)
        XCTAssertFalse(player.isAvailable)
    }
}
