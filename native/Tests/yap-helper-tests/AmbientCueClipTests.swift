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
            MeetingSegment(id: "seg-1", speakerId: "S1", start: 12.4, end: 16.9, text: "Hey Raj, can you check this?"),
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

    // MARK: 5. Sound-event offset resolution, quiet gaps, multi-slice episodes & HAL clock sync

    func testResolveTargetPrefersMatchingSoundEventOverLongSpeechSegment() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var doc = MeetingTranscriptDocument(id: "amb-phone", title: "Ambient — test", createdAt: "", isAmbient: true)
        doc.ambientClockVersion = 2
        doc.metrics.durationSeconds = 120.0
        // Someone spoke continuously from 40...52 s; phone rang specifically at 49.0...51.2 s.
        doc.segments = [
            MeetingSegment(id: "s1", speakerId: "S1", start: 40.0, end: 52.0, text: "We should ship the patch once tests pass and verify the build."),
        ]
        doc.soundEvents = [
            MeetingSoundEvent(id: "ev-ring", label: "Phone ring", category: "alert", start: 49.0, end: 51.2, confidence: 0.91, channel: .mic),
        ]

        // Legacy wall-clock cue (timestampSeconds == nil) fired ~2 s after onset (51 s).
        let cue = AmbientTimelineCue(
            id: "c-ring",
            kind: AmbientAlertEvent.Kind.roomSound.rawValue,
            symbol: "phone.badge.waveform",
            title: "Phone ringing",
            detail: "Heard in room · 91%",
            at: start.addingTimeInterval(51.0),
            sessionId: "amb-phone",
            confidence: 0.91
        )

        let target = AmbientCueClip.resolveTarget(
            for: cue,
            sessionStart: start,
            doc: doc,
            sessionDuration: 120.0
        )
        // Must seek tightly to the phone ring [47.5, 53.2], NOT jump back to speech turn start 38.5!
        XCTAssertEqual(target.transcriptTimestamp, 49.0, accuracy: 0.001)
        XCTAssertEqual(target.audioRange?.lowerBound ?? -1, 47.5, accuracy: 0.001)
        XCTAssertEqual(target.audioRange?.upperBound ?? -1, 53.2, accuracy: 0.001)
    }

    func testSoundLabelMatchesCanonicalRoomAwarenessTitles() {
        XCTAssertTrue(AmbientTimelineStore.soundLabelMatches(cueTitle: "Phone ringing", eventLabel: "Phone ring"))
        XCTAssertTrue(AmbientTimelineStore.soundLabelMatches(cueTitle: "Phone ringing detected", eventLabel: "Phone ring"))
        XCTAssertTrue(AmbientTimelineStore.soundLabelMatches(cueTitle: "Alarm or siren", eventLabel: "Alarm / Siren"))
        XCTAssertTrue(AmbientTimelineStore.soundLabelMatches(cueTitle: "Doorbell or chime", eventLabel: "Notification"))
        XCTAssertTrue(AmbientTimelineStore.soundLabelMatches(cueTitle: "Door knock", eventLabel: "Door knock"))
        XCTAssertTrue(AmbientTimelineStore.soundLabelMatches(cueTitle: "Crying detected", eventLabel: "Crying"))
        XCTAssertFalse(AmbientTimelineStore.soundLabelMatches(cueTitle: "Phone ringing", eventLabel: "Door knock"))
    }

    func testResolveTargetRejectsUnspooledQuietGapAndPostEpisodeSoundAlerts() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var doc = MeetingTranscriptDocument(id: "amb-multi", title: "Ambient — multi-slice", createdAt: "", isAmbient: true)
        doc.ambientClockVersion = 2
        // Multi-slice episode:
        // Slice 1: 0...45 s
        // Unspooled silence-padded quiet gap: 45...195 s (150 s of zeros)
        // Slice 2: 195...240 s
        doc.metrics.durationSeconds = 240.0
        doc.segments = [
            MeetingSegment(id: "s1", speakerId: "S1", start: 2.0, end: 43.0, text: "First slice conversation before a quiet pause."),
            MeetingSegment(id: "s2", speakerId: "S1", start: 197.0, end: 238.0, text: "Second slice conversation after two and a half minutes."),
        ]
        doc.soundEvents = [
            MeetingSoundEvent(id: "ev-ring-s2", label: "Phone ring", category: "alert", start: 215.0, end: 217.5, confidence: 0.89, channel: .mic),
        ]

        // 1. Live sound alert inside Slice 2 with explicit episode-clock timestamp seeks accurately!
        let slice2Cue = AmbientTimelineCue(
            id: "c-slice2",
            kind: AmbientAlertEvent.Kind.roomSound.rawValue,
            symbol: "phone.badge.waveform",
            title: "Phone ringing",
            detail: "Heard in room · 89%",
            at: start.addingTimeInterval(217.5),
            sessionId: "amb-multi",
            confidence: 0.89,
            timestampSeconds: 215.0,
            endSeconds: 217.5
        )
        let slice2Target = AmbientCueClip.resolveTarget(
            for: slice2Cue,
            sessionStart: start,
            doc: doc,
            sessionDuration: 240.0
        )
        XCTAssertEqual(slice2Target.transcriptTimestamp, 215.0, accuracy: 0.001)
        XCTAssertEqual(slice2Target.audioRange?.lowerBound ?? -1, 213.5, accuracy: 0.001)
        XCTAssertEqual(slice2Target.audioRange?.upperBound ?? -1, 219.5, accuracy: 0.001)

        // 2. Wall-clock sound alert during the 150 s unspooled quiet gap (t = 120 s) has NO real audio -> nil!
        let midGapCue = AmbientTimelineCue(
            id: "c-gap",
            kind: AmbientAlertEvent.Kind.roomSound.rawValue,
            symbol: "phone.badge.waveform",
            title: "Phone ringing",
            detail: "Heard in room · 85%",
            at: start.addingTimeInterval(120.0),
            sessionId: "amb-multi",
            confidence: 0.85
        )
        let midGapTarget = AmbientCueClip.resolveTarget(
            for: midGapCue,
            sessionStart: start,
            doc: doc,
            sessionDuration: 240.0
        )
        XCTAssertNil(midGapTarget.audioRange, "Unspooled inter-slice quiet gap must not play dead silence or unrelated audio")

        // 3. Exact 09:46:09 regression: phone rang 120 s AFTER the episode's last spooled slice (t = 360 s > 240 s).
        // Must return audioRange == nil instead of silently clamping to [236, 240]!
        let postEpisodeCue = AmbientTimelineCue(
            id: "c-post",
            kind: AmbientAlertEvent.Kind.roomSound.rawValue,
            symbol: "phone.badge.waveform",
            title: "Phone ringing",
            detail: "Heard in room · 93%",
            at: start.addingTimeInterval(360.0),
            sessionId: "amb-multi",
            confidence: 0.93
        )
        let postEpisodeTarget = AmbientCueClip.resolveTarget(
            for: postEpisodeCue,
            sessionStart: start,
            doc: doc,
            sessionDuration: 240.0
        )
        XCTAssertNil(postEpisodeTarget.audioRange, "Cue after episode audio ended must never clamp into the last 4 s")
    }

    func testResolveTargetRespectsAudioStartOffsetForRoomSoundEvents() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var doc = MeetingTranscriptDocument(id: "amb-off", title: "Ambient — offset", createdAt: "", isAmbient: true)
        doc.ambientClockVersion = 2
        doc.metrics.durationSeconds = 100.0
        doc.audioStartOffsetSeconds = 40.0 // Kept audio file is 60 s long, covering transcript [40, 100].
        doc.soundEvents = [
            MeetingSoundEvent(id: "ev-1", label: "Door knock", category: "alert", start: 65.0, end: 66.5, confidence: 0.84, channel: .mic),
        ]

        // Sound before kept offset (t = 20 s) -> nil.
        let beforeOffset = AmbientTimelineCue(
            id: "c-before",
            kind: AmbientAlertEvent.Kind.roomSound.rawValue,
            symbol: "door.left.hand.closed",
            title: "Door knock",
            detail: "Heard in room · 82%",
            at: start.addingTimeInterval(20.0),
            sessionId: "amb-off",
            confidence: 0.82,
            timestampSeconds: 20.0,
            endSeconds: 21.5
        )
        XCTAssertNil(
            AmbientCueClip.resolveTarget(for: beforeOffset, sessionStart: start, doc: doc, sessionDuration: 60.0).audioRange
        )

        // Sound at transcript 65.0...66.5 shifts by -40 -> audio 25.0...26.5 -> clip [23.5, 28.5].
        let afterOffset = AmbientTimelineCue(
            id: "c-after",
            kind: AmbientAlertEvent.Kind.roomSound.rawValue,
            symbol: "door.left.hand.closed",
            title: "Door knock",
            detail: "Heard in room · 84%",
            at: start.addingTimeInterval(66.0),
            sessionId: "amb-off",
            confidence: 0.84
        )
        let resolved = AmbientCueClip.resolveTarget(for: afterOffset, sessionStart: start, doc: doc, sessionDuration: 60.0)
        XCTAssertEqual(resolved.transcriptTimestamp, 65.0, accuracy: 0.001)
        XCTAssertEqual(resolved.audioRange?.lowerBound ?? -1, 23.5, accuracy: 0.001)
        XCTAssertEqual(resolved.audioRange?.upperBound ?? -1, 28.5, accuracy: 0.001)
    }

    func testAdvanceIdleSilenceKeepsSliceClockAlignedAcrossDeepQuietSleep() {
        var cfg = AmbientSliceConfig.default
        cfg.silenceSliceSeconds = 2.0
        cfg.longSilenceSealSeconds = 2.0
        cfg.episodeGapSeconds = 60.0
        cfg.minSliceSpeechSeconds = 0.5
        let sm = AmbientSliceStateMachine(config: cfg, isDualChannel: false)
        let chunk = [Float](repeating: 0.1, count: TwoStageSpeechGate.chunkSamples)
        let quiet = [Float](repeating: 0.0, count: TwoStageSpeechGate.chunkSamples)

        // Slice 1: ~1.5 s of speech + 2.5 s silence -> seals around t = 4 s.
        var slice1: SealedAudioSlice?
        for _ in 0..<6 { _ = sm.ingest(primary: chunk, stage1Awake: true, isSpeech: true) }
        for _ in 0..<12 {
            if let s = sm.ingest(primary: quiet, stage1Awake: false, isSpeech: false) {
                slice1 = s
                break
            }
        }
        XCTAssertNotNil(slice1)
        XCTAssertEqual(sm.state, .idle)

        // Simulate 30 s of HAL deep-quiet sleep (< 60 s episodeGap -> same episode, sample clock advances 30 s!).
        let beforeSkip = sm.episodeElapsedSeconds
        sm.advanceIdleSilence(seconds: 30.0)
        XCTAssertEqual(sm.episodeElapsedSeconds, beforeSkip + 30.0, accuracy: 0.01)

        // Speech resumes in Slice 2: must stay in episode 0 with startSample shifted by the 30 s quiet gap!
        var slice2: SealedAudioSlice?
        for _ in 0..<6 { _ = sm.ingest(primary: chunk, stage1Awake: true, isSpeech: true) }
        for _ in 0..<12 {
            if let s = sm.ingest(primary: quiet, stage1Awake: false, isSpeech: false) {
                slice2 = s
                break
            }
        }
        XCTAssertNotNil(slice2)
        XCTAssertEqual(slice2?.episodeIndex, slice1?.episodeIndex)
        XCTAssertGreaterThan((slice2?.episodeRelativeStartSeconds ?? 0) - (slice1?.episodeRelativeEndSeconds ?? 0), 25.0)

        // Simulate 75 s of HAL deep-quiet sleep (>= 60 s episodeGap) -> next speech MUST start a new episode!
        sm.advanceIdleSilence(seconds: 75.0)
        XCTAssertGreaterThanOrEqual(sm.secondsSinceLastSeal ?? 0, 60.0)
        for _ in 0..<4 { _ = sm.ingest(primary: chunk, stage1Awake: true, isSpeech: true) }
        XCTAssertEqual(sm.episodeIndex, (slice1?.episodeIndex ?? 0) + 1)
    }

    func testAssignSessionIdAndUpdateCueTimingBackfillCuesCleanly() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-cue-backfill-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let alert = AmbientAlertEvent(
            kind: .roomSound,
            symbol: "phone.badge.waveform",
            title: "Phone ringing",
            detail: "Heard in room · 90%",
            at: now,
            confidence: 0.90,
            label: "Phone ring"
        )
        let saved = AmbientTimelineStore.recordCue(alert, sessionId: nil, now: now, in: url)
        guard let cueId = saved.first?.id else {
            return XCTFail("Expected recorded cue")
        }
        XCTAssertNil(saved.first?.sessionId)
        XCTAssertNil(saved.first?.timestampSeconds)

        let timed = AmbientTimelineStore.updateCueTiming(
            id: cueId,
            sessionId: nil,
            timestampSeconds: 1.2,
            endSeconds: 3.75,
            in: url
        )
        XCTAssertEqual(timed.first?.timestampSeconds ?? -1, 1.2, accuracy: 0.001)
        XCTAssertEqual(timed.first?.endSeconds ?? -1, 3.75, accuracy: 0.001)

        let linked = AmbientTimelineStore.assignSessionId("amb-new", toCueIds: [cueId], in: url)
        XCTAssertEqual(linked.first?.sessionId, "amb-new")
        XCTAssertEqual(linked.first?.timestampSeconds ?? -1, 1.2, accuracy: 0.001)
    }
}
