import AVFoundation
import XCTest

@testable import yap_helper

/// Splitting one long ambient episode into separate conversations, and opening them from Open
/// Loops on the Ambient tab instead of MEETINGS.
final class AmbientConversationChapterTests: XCTestCase {
    private let sessionStart = Date(timeIntervalSince1970: 1_800_000_000)

    private func doc(
        _ turns: [(id: String, speaker: String, start: Double, end: Double)],
        speakers: [MeetingSpeaker] = [
            MeetingSpeaker(id: "YOU", displayName: "Raj", isYou: true),
            MeetingSpeaker(id: "S1", displayName: "Bishal"),
            MeetingSpeaker(id: "S2", displayName: "Mayank"),
        ],
        provisional: Set<String> = []
    ) -> MeetingTranscriptDocument {
        var d = MeetingTranscriptDocument(
            id: "amb-x", title: "Ambient — x", createdAt: "", captureMode: .singleMic, speakers: speakers,
            segments: turns.map {
                MeetingSegment(
                    id: $0.id, speakerId: $0.speaker, start: $0.start, end: $0.end,
                    text: "Line \($0.id)", isProvisional: provisional.contains($0.id))
            },
            soundEvents: [], isAmbient: true)
        d.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        return d
    }

    /// A 43-minute episode: three conversations separated by long quiet stretches.
    private func longEpisode() -> MeetingTranscriptDocument {
        doc([
            ("a1", "YOU", 240, 262), ("a2", "S1", 265, 300), ("a3", "YOU", 330, 400), ("a4", "S1", 460, 540),
            ("b1", "S2", 1260, 1300), ("b2", "YOU", 1310, 1420), ("b3", "S2", 1440, 1500),
            ("c1", "YOU", 1920, 1950), ("c2", "S1", 1955, 2000), ("c3", "YOU", 2010, 2110),
        ])
    }

    func testSingleClusterEpisodeIsOneChapter() {
        // Gaps of 40 s and 89 s stay under the 90 s threshold.
        let d = doc([("t1", "YOU", 0.5, 10), ("t2", "S1", 50, 70), ("t3", "YOU", 159, 180)])
        let chapters = AmbientTimelineStore.chapters(for: d, sessionStart: sessionStart)
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].index, 0)
        XCTAssertEqual(chapters[0].startSeconds, 0.5)
        XCTAssertEqual(chapters[0].endSeconds, 180)
        XCTAssertEqual(chapters[0].segments.map(\.id), ["t1", "t2", "t3"])
        XCTAssertEqual(chapters[0].speakers, ["Raj", "Bishal"])
        XCTAssertFalse(chapters[0].preview.isEmpty)
    }

    func testEmptyAndProvisionalTurnsAreIgnored() {
        XCTAssertTrue(AmbientTimelineStore.chapters(for: doc([]), sessionStart: sessionStart).isEmpty)
        // The provisional turn would otherwise bridge the two conversations.
        let d = doc([("t1", "YOU", 0, 10), ("p", "S1", 60, 70), ("t2", "S1", 120, 130)], provisional: ["p"])
        let chapters = AmbientTimelineStore.chapters(for: d, sessionStart: sessionStart)
        XCTAssertEqual(chapters.map { $0.segments.map(\.id) }, [["t1"], ["t2"]])
    }

    func testGapAtThresholdSplits() {
        let d = doc([("t1", "YOU", 0, 10), ("t2", "S1", 100, 110)])
        XCTAssertEqual(AmbientTimelineStore.chapters(for: d, sessionStart: sessionStart).count, 2)
        XCTAssertEqual(AmbientTimelineStore.chapters(for: d, sessionStart: sessionStart, gapThresholdSeconds: 91).count, 1)
    }

    func testMultiClusterEpisodeSplitsWithWallClockDurationAndSpeakers() {
        let chapters = AmbientTimelineStore.chapters(for: longEpisode(), sessionStart: sessionStart)
        XCTAssertEqual(chapters.count, 3)
        XCTAssertEqual(chapters.map(\.index), [0, 1, 2])
        XCTAssertEqual(Set(chapters.map(\.id)).count, 3)

        XCTAssertEqual(chapters[0].wallClockStart, sessionStart.addingTimeInterval(240))
        XCTAssertEqual(chapters[0].durationSeconds, 300)
        XCTAssertEqual(chapters[0].speakers, ["Raj", "Bishal"])
        XCTAssertEqual(chapters[0].segments.map(\.id), ["a1", "a2", "a3", "a4"])

        XCTAssertEqual(chapters[1].wallClockStart, sessionStart.addingTimeInterval(1260))
        XCTAssertEqual(chapters[1].durationSeconds, 240)
        XCTAssertEqual(chapters[1].speakers, ["Mayank", "Raj"])

        XCTAssertEqual(chapters[2].wallClockStart, sessionStart.addingTimeInterval(1920))
        XCTAssertEqual(chapters[2].durationSeconds, 190)
        XCTAssertEqual(chapters[2].speakers, ["Raj", "Bishal"])
        XCTAssertEqual(chapters[2].wallClockEnd, sessionStart.addingTimeInterval(2110))
    }

    func testRenamedSpeakersAreResolvedAndDeduplicated() {
        var d = doc([("t1", "S1", 0, 10), ("t2", "S2", 12, 20), ("t3", "S1", 22, 30)])
        d.speakerRenames["S2"] = "Bishal"
        let chapters = AmbientTimelineStore.chapters(for: d, sessionStart: sessionStart)
        XCTAssertEqual(chapters.first?.speakers, ["Bishal"])
    }

    func testChapterIndexPicksTheOpenLoopsConversation() {
        let chapters = AmbientTimelineStore.chapters(for: longEpisode(), sessionStart: sessionStart)
        XCTAssertEqual(AmbientTimelineStore.chapterIndex(containing: 1990, in: chapters), 2)
        XCTAssertEqual(AmbientTimelineStore.chapterIndex(containing: 240, in: chapters), 0)
        XCTAssertEqual(AmbientTimelineStore.chapterIndex(containing: 1500, in: chapters), 1)
        // Just outside a chapter snaps to it; deep in a quiet stretch belongs to none.
        XCTAssertEqual(AmbientTimelineStore.chapterIndex(containing: 1525, in: chapters), 1)
        XCTAssertEqual(AmbientTimelineStore.chapterIndex(containing: 1900, in: chapters), 2)
        XCTAssertNil(AmbientTimelineStore.chapterIndex(containing: 800, in: chapters))
        XCTAssertNil(AmbientTimelineStore.chapterIndex(containing: 10, in: []))
    }

    func testSegmentNearestTimestamp() {
        let segments = longEpisode().segments
        XCTAssertEqual(AmbientTimelineStore.segmentId(nearest: 1990, in: segments), "c2")
        XCTAssertEqual(AmbientTimelineStore.segmentId(nearest: 2005, in: segments), "c3")
        XCTAssertNil(AmbientTimelineStore.segmentId(nearest: 800, in: segments))
    }

    func testLegacyClockMapsWallClockFromFirstWord() {
        var d = doc([("t1", "YOU", 5_000.5, 5_010), ("t2", "S1", 5_200, 5_210)])
        d.ambientClockVersion = nil
        let chapters = AmbientTimelineStore.chapters(for: d, sessionStart: sessionStart)
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].wallClockStart, sessionStart.addingTimeInterval(0.5))
        XCTAssertEqual(chapters[1].wallClockStart, sessionStart.addingTimeInterval(200))
    }

    // MARK: Routing

    @MainActor
    private func store(with sessions: [MeetingSessionRecord]) -> AppStore {
        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewAmbient(
            sessions: sessions, cues: [], loops: [], snapshot: AmbientRecordingController.Snapshot())
        store.selectedTab = .home
        return store
    }

    private func record(_ id: String, ambient: Bool) -> MeetingSessionRecord {
        MeetingSessionRecord(
            id: id, title: "t", createdAt: "2026-12-09T12:00:00Z", endedAt: "2026-12-09T12:43:00Z",
            status: .completed, captureMode: .singleMic, languageMode: .auto, durationSeconds: 2580,
            speakerCount: 2, wordCount: 100, asrEngine: "", diarizerEngine: "", previewText: "",
            directoryPath: "/nonexistent/\(id)", speakerNames: [], soundLabels: [], searchIndexText: "",
            isPinned: false, isAmbient: ambient, momentCount: 0)
    }

    @MainActor
    func testOpenAmbientMomentRoutesToAmbientTabWithoutSelectingAMeeting() {
        let store = store(with: [record("amb-long", ambient: true)])
        store.openAmbientMoment(id: "amb-long", at: 1990, focused: true)
        XCTAssertEqual(store.selectedTab, .ambient)
        XCTAssertNil(store.selectedMeetingId)
        XCTAssertEqual(store.pendingAmbientJump?.sessionId, "amb-long")
        XCTAssertEqual(store.pendingAmbientJump?.timestampSeconds, 1990)
        XCTAssertEqual(store.pendingAmbientJump?.openFocusedView, true)

        // Each jump is distinct, even to the same moment and time.
        let first = store.pendingAmbientJump
        store.openAmbientMoment(id: "amb-long", at: 1990, focused: true)
        XCTAssertNotEqual(store.pendingAmbientJump, first)
    }

    @MainActor
    func testOpenLoopJumpOnAmbientMomentNeverOpensMeetings() {
        let store = store(with: [record("amb-long", ambient: true), record("mtg-1", ambient: false)])
        store.openOpenLoopSession(id: "amb-long", at: 1990)
        XCTAssertEqual(store.selectedTab, .ambient)
        XCTAssertNil(store.selectedMeetingId)
        XCTAssertEqual(store.pendingAmbientJump?.openFocusedView, true)
        XCTAssertNil(store.pendingMeetingJump)
    }

    @MainActor
    func testOpenLoopJumpOnRecordedMeetingStillOpensTheMeeting() {
        let store = store(with: [record("mtg-1", ambient: false)])
        store.openOpenLoopSession(id: "mtg-1", at: 42)
        XCTAssertEqual(store.selectedMeetingId, "mtg-1")
        XCTAssertNil(store.pendingAmbientJump)
        XCTAssertEqual(store.pendingMeetingJump?.timestampSeconds, 42)
        XCTAssertNotEqual(store.selectedTab, .ambient)
    }
}

/// "Hear this voice": which clips of a speaker the naming popover offers.
final class AmbientVoiceSampleTests: XCTestCase {
    private func doc(ambient: Bool, audioOffset: Double? = nil) -> MeetingTranscriptDocument {
        func seg(_ id: String, _ spk: String, _ s: Double, _ e: Double, provisional: Bool = false, overlap: Bool = false) -> MeetingSegment {
            MeetingSegment(id: id, speakerId: spk, start: s, end: e, text: "Line \(id)", isOverlap: overlap, isProvisional: provisional)
        }
        var d = MeetingTranscriptDocument(
            id: "x", title: "x", createdAt: "", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Speaker 1"), MeetingSpeaker(id: "S2", displayName: "Bishal")],
            segments: [
                seg("a", "S1", 2, 3),            // 1.0 s: too short
                seg("b", "S1", 5, 9),            // 4 s
                seg("c", "S2", 10, 30),          // someone else
                seg("d", "S1", 31, 51),          // 20 s: capped clip
                seg("e", "S1", 60, 62),          // 2 s
                seg("f", "S1", 70, 76),          // 6 s
                seg("g", "S1", 80, 99, provisional: true),
                seg("h", "S1", 100, 120, overlap: true),
            ],
            soundEvents: [], isAmbient: ambient)
        if ambient { d.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion }
        d.audioStartOffsetSeconds = audioOffset
        return d
    }

    func testPicksTheLongestCleanTurnsInSpokenOrder() {
        let samples = AmbientVoiceSamples.pick(speakerId: "S1", in: doc(ambient: true))
        XCTAssertEqual(samples.map(\.id), ["b", "d", "f"])
        XCTAssertEqual(samples.map(\.timeLabel), ["0:05", "0:31", "1:10"])
        // A clip stops just after its turn, never past 8 s, so no one else bleeds in.
        XCTAssertEqual(samples[0].audioStart, 5)
        XCTAssertEqual(samples[0].audioEnd, 9.15, accuracy: 0.001)
        XCTAssertEqual(samples[1].audioEnd - samples[1].audioStart, 8, accuracy: 0.001)
    }

    func testSkipsTurnsWhoseAudioWasNotKept() {
        let samples = AmbientVoiceSamples.pick(speakerId: "S1", in: doc(ambient: true, audioOffset: 40))
        XCTAssertEqual(samples.map(\.id), ["e", "f"])
        XCTAssertEqual(samples.first?.audioStart, 20)
    }

    func testMeetingClockMapsOneToOneAndUnknownSpeakerHasNone() {
        let samples = AmbientVoiceSamples.pick(speakerId: "S1", in: doc(ambient: false))
        XCTAssertEqual(samples.map(\.audioStart), [5, 31, 70])
        XCTAssertTrue(AmbientVoiceSamples.pick(speakerId: "nobody", in: doc(ambient: false)).isEmpty)
    }

    func testShortTurnBelowMinDurationProducesPaddedPlayableClip() {
        // Reproduces the `Hitesh ?` (~1s of turns) case: turns < 1.2s must fall back to Tier 2
        // with gentle lead/tail padding so the voice is still audible and recognizable.
        var d = MeetingTranscriptDocument(
            id: "short-doc", title: "Short", createdAt: "", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S3", displayName: "Hitesh")],
            segments: [
                MeetingSegment(id: "near0", speakerId: "S3", start: 0.05, end: 0.65, text: "Yeah"),
                MeetingSegment(id: "mid", speakerId: "S3", start: 12.0, end: 12.8, text: "Sounds good"),
            ],
            soundEvents: [], isAmbient: true)
        d.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion

        let samples = AmbientVoiceSamples.pick(speakerId: "S3", in: d)
        XCTAssertEqual(samples.map(\.id), ["near0", "mid"])
        XCTAssertEqual(samples.map(\.isOverlap), [false, false])

        // Near-zero clip clamps audioStart to 0 (lead = 0.05) and keeps 0.25s tail.
        XCTAssertEqual(samples[0].audioStart, 0.0, accuracy: 0.001)
        XCTAssertEqual(samples[0].audioEnd, 0.90, accuracy: 0.001)

        // 0.8s clip at 12.0s gets 0.15s lead and 0.25s tail -> [11.85, 13.05].
        XCTAssertEqual(samples[1].audioStart, 11.85, accuracy: 0.001)
        XCTAssertEqual(samples[1].audioEnd, 13.05, accuracy: 0.001)
    }

    func testOverlapOnlySpeakerFallsBackWhileCleanTurnsStayPreferred() {
        var d = MeetingTranscriptDocument(
            id: "ov-doc", title: "Overlap", createdAt: "", captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "OV", displayName: "Speaker 2"),
                MeetingSpeaker(id: "MIX", displayName: "Speaker 3"),
            ],
            segments: [
                // OV only ever talks during overlaps.
                MeetingSegment(id: "ov1", speakerId: "OV", start: 4.0, end: 6.5, text: "Hold on a second", isOverlap: true),
                MeetingSegment(id: "ov2", speakerId: "OV", start: 14.0, end: 15.0, text: "Right there", isOverlap: true),
                // MIX has one clean short turn (0.9s) plus a much longer overlap turn (8s):
                // clean Tier 2 must still be preferred over Tier 3 overlap.
                MeetingSegment(id: "mix-clean", speakerId: "MIX", start: 20.0, end: 20.9, text: "Got it", isOverlap: false),
                MeetingSegment(id: "mix-ov", speakerId: "MIX", start: 25.0, end: 33.0, text: "Longer overlapping reply", isOverlap: true),
            ],
            soundEvents: [], isAmbient: true)
        d.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion

        let ovSamples = AmbientVoiceSamples.pick(speakerId: "OV", in: d)
        XCTAssertEqual(ovSamples.map(\.id), ["ov1", "ov2"])
        XCTAssertTrue(ovSamples.allSatisfy(\.isOverlap))
        XCTAssertEqual(ovSamples[0].audioStart, 4.0, accuracy: 0.001)
        XCTAssertEqual(ovSamples[0].audioEnd, 6.65, accuracy: 0.001)

        let mixSamples = AmbientVoiceSamples.pick(speakerId: "MIX", in: d)
        XCTAssertEqual(mixSamples.map(\.id), ["mix-clean"])
        XCTAssertFalse(mixSamples[0].isOverlap)
    }

    func testProvisionalOnlyAndUltraShortSpeakerFallBackToTier4() {
        var d = MeetingTranscriptDocument(
            id: "live-doc", title: "Live", createdAt: "", captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "PROV", displayName: "Speaker 4"),
                MeetingSpeaker(id: "TINY", displayName: "Speaker 5"),
            ],
            segments: [
                MeetingSegment(id: "p1", speakerId: "PROV", start: 8.0, end: 10.5, text: "Testing live mic", isProvisional: true),
                MeetingSegment(id: "t1", speakerId: "TINY", start: 15.0, end: 15.15, text: "Hi"),
            ],
            soundEvents: [], isAmbient: true)
        d.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion

        let provSamples = AmbientVoiceSamples.pick(speakerId: "PROV", in: d)
        XCTAssertEqual(provSamples.map(\.id), ["p1"])
        XCTAssertEqual(provSamples[0].audioStart, 8.0, accuracy: 0.001)
        XCTAssertEqual(provSamples[0].audioEnd, 10.65, accuracy: 0.001)

        let tinySamples = AmbientVoiceSamples.pick(speakerId: "TINY", in: d)
        XCTAssertEqual(tinySamples.map(\.id), ["t1"])
        XCTAssertEqual(tinySamples[0].audioStart, 14.85, accuracy: 0.001)
        XCTAssertEqual(tinySamples[0].audioEnd, 15.40, accuracy: 0.001)
    }

    func testZeroDurationPeerMutedBlankAndPreAudioOffsetReturnEmpty() {
        var d = MeetingTranscriptDocument(
            id: "empty-doc", title: "Empty", createdAt: "", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Speaker 1")],
            segments: [
                MeetingSegment(id: "zero", speakerId: "S1", start: 50.0, end: 50.0, text: "Zero length"),
                MeetingSegment(id: "neg", speakerId: "S1", start: 55.0, end: 54.0, text: "Negative length"),
                MeetingSegment(id: "blank", speakerId: "S1", start: 60.0, end: 64.0, text: "   \n "),
                MeetingSegment(id: "muted", speakerId: "S1", start: 70.0, end: 75.0, text: "Redacted", isPeerMutedRedaction: true),
                MeetingSegment(id: "pre", speakerId: "S1", start: 10.0, end: 15.0, text: "Before kept audio"),
            ],
            soundEvents: [], isAmbient: true)
        d.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        d.audioStartOffsetSeconds = 40.0

        XCTAssertTrue(AmbientVoiceSamples.pick(speakerId: "S1", in: d).isEmpty)
    }

    func testUnlockedVaultAudioDataAndLiveSpoolExtractionArePlayable() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-voice-samples-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. Live unclosed spool WAV (header dataBytes left at 0, simulating active recording).
        let micDir = tmp.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: micDir, withIntermediateDirectories: true)
        let chunkURL = micDir.appendingPathComponent("chunk_0000.wav")
        let sampleRate = 16_000
        let totalSamples = sampleRate * 3 // 3.0 seconds
        var tone = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            tone[i] = 0.25 * sin(2.0 * .pi * 440.0 * Float(i) / Float(sampleRate))
        }
        var unclosed = PCM16WAVFile.makeHeader(dataBytes: 0, sampleRate: sampleRate)
        var pcm = [Int16](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples { pcm[i] = Int16(tone[i] * 32767.0).littleEndian }
        pcm.withUnsafeBytes { unclosed.append(contentsOf: $0) }
        try unclosed.write(to: chunkURL)

        XCTAssertEqual(AmbientVoiceSamples.spoolDurationSeconds(in: tmp), 3.0, accuracy: 0.01)

        let clipWAV = try XCTUnwrap(AmbientVoiceSamples.extractLiveSpoolClipWAV(in: tmp, start: 0.5, end: 1.5))
        let clipPlayer = try AVAudioPlayer(data: clipWAV)
        XCTAssertEqual(clipPlayer.duration, 1.0, accuracy: 0.05)

        // Confirm read-only extraction never mutated the open chunk's 0-byte WAV header.
        let diskHeader = try Data(contentsOf: chunkURL).subdata(in: 40..<44)
        let recordedDataBytes = diskHeader.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        XCTAssertEqual(recordedDataBytes, 0, "Live spool extraction must remain strictly read-only")

        // 2. AmbientVault sealed -> unlocked in-RAM audio data decodes cleanly for AmbientClipPlayer.
        let vaultDir = tmp.appendingPathComponent("vault-session", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        let wavData = AmbientVoiceSamples.encodePCM16WAV(samples: tone, sampleRate: sampleRate)
        try wavData.write(to: vaultDir.appendingPathComponent("audio.wav"))
        var doc = MeetingTranscriptDocument(
            id: "vault-1", title: "Vault", createdAt: "", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Hitesh")],
            segments: [MeetingSegment(id: "s1", speakerId: "S1", start: 0.4, end: 1.2, text: "Hey there")],
            soundEvents: [], isAmbient: true)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        let backend = SoftwareVaultBackend()
        _ = try AmbientVault.sealSession(in: vaultDir, doc: doc, backend: backend)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: vaultDir))
        XCTAssertNil(MeetingStore.loadTranscript(in: vaultDir))

        let unlocked = try AmbientVault.unlockSession(in: vaultDir, reason: "test", backend: backend)
        let picked = AmbientVoiceSamples.pick(speakerId: "S1", in: unlocked.doc)
        XCTAssertEqual(picked.map(\.id), ["s1"])
        let decryptedAudio = try XCTUnwrap(unlocked.decryptAudioData())
        let ramPlayer = try AVAudioPlayer(data: decryptedAudio)
        XCTAssertEqual(ramPlayer.duration, 3.0, accuracy: 0.05)

        // Verify AmbientClipPlayer accepts in-memory Data and cleanly resets without crashing.
        let clipController = AmbientClipPlayer()
        clipController.toggle(picked[0], data: decryptedAudio)
        clipController.stop()
        XCTAssertNil(clipController.playingId)
        clipController.toggleClip(picked[0], wavData: clipWAV)
        clipController.reset()
        XCTAssertNil(clipController.playingId)
    }
}
