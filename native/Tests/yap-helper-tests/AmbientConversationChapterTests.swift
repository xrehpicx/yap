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
}
