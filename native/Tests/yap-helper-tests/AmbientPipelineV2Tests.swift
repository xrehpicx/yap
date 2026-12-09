import Foundation
import XCTest

@testable import yap_helper

final class AmbientPipelineV2Tests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-amb-v2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    // MARK: Helpers

    private let sr = 16_000

    private func tone(seconds: Double, amplitude: Float = 0.2, freq: Float = 220) -> [Float] {
        let n = Int(seconds * Double(sr))
        return (0..<n).map { amplitude * sinf(2 * .pi * freq * Float($0) / Float(sr)) }
    }

    private func words(_ text: String, start: Double, end: Double, speaker: String) -> [MeetingWord] {
        let parts = text.split(separator: " ").map(String.init)
        let step = (end - start) / Double(max(1, parts.count))
        return parts.enumerated().map { i, w in
            MeetingWord(text: w, start: start + Double(i) * step, end: start + Double(i + 1) * step - 0.02,
                        confidence: 0.9, speakerId: speaker)
        }
    }

    private func segment(
        _ speaker: String, _ start: Double, _ end: Double, _ text: String,
        emotion: String? = nil, score: Float? = nil
    ) -> MeetingSegment {
        MeetingSegment(speakerId: speaker, speakerLabel: speaker, start: start, end: end, text: text,
                       words: words(text, start: start, end: end, speaker: speaker), channel: .mic,
                       emotion: emotion, emotionScore: score)
    }

    private func sliceDoc(_ segments: [MeetingSegment], events: [MeetingSoundEvent] = []) -> MeetingTranscriptDocument {
        let ids = Array(Set(segments.map(\.speakerId))).sorted()
        return MeetingTranscriptDocument(
            id: "slice", title: "Slice", createdAt: "", captureMode: .singleMic,
            speakers: ids.map { MeetingSpeaker(id: $0, displayName: $0) },
            segments: segments, soundEvents: events)
    }

    private func storage() -> AmbientRecordingController.Storage {
        AmbientRecordingController.Storage(
            meetingsRoot: tmpRoot,
            cuesURL: tmpRoot.appendingPathComponent("cues.json"),
            loopsURL: tmpRoot.appendingPathComponent("loops.json"))
    }

    private func ambientConfig(enabled: Bool) -> Config {
        var c = Config()
        c.ambientEnabled = enabled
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

    private func sessionDirs() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: tmpRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    // MARK: 1. Zero-anchored episode clock + breakEpisode

    func testEpisodeClockIsZeroAnchoredAndBreakEpisodeSplits() {
        var cfg = AmbientSliceConfig()
        cfg.preRollSeconds = 0.512
        cfg.silenceSliceSeconds = 2.0
        cfg.minSliceSpeechSeconds = 1.0
        let m = AmbientSliceStateMachine(config: cfg)
        let chunk = [Float](repeating: 0.01, count: TwoStageSpeechGate.chunkSamples)
        var sealed: [SealedAudioSlice] = []
        func feed(_ speech: Bool, seconds: Double) {
            let n = Int((seconds * 16_000 / Double(TwoStageSpeechGate.chunkSamples)).rounded())
            for _ in 0..<n {
                if let s = m.ingest(primary: chunk, stage1Awake: speech, isSpeech: speech) { sealed.append(s) }
            }
        }

        feed(false, seconds: 100)      // Ambient has been on for 100 s
        feed(true, seconds: 3)
        feed(false, seconds: 3)        // slice A seals (silence)
        feed(false, seconds: 5)
        feed(true, seconds: 3)
        feed(false, seconds: 3)        // slice B seals, same episode
        XCTAssertEqual(sealed.count, 2)
        let a = sealed[0], b = sealed[1]
        XCTAssertEqual(a.episodeIndex, b.episodeIndex)
        XCTAssertGreaterThan(a.startSeconds, 90, "absolute clock is kept for replay")
        XCTAssertEqual(a.startSample, 0, "episode clock starts at the first pre-roll sample")
        XCTAssertEqual(a.episodeRelativeStartSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(a.episodeStartSeconds, a.startSeconds, accuracy: 0.001)
        XCTAssertEqual(b.episodeRelativeStartSeconds, b.startSeconds - a.startSeconds, accuracy: 0.01)
        XCTAssertEqual(Double(b.endSample - b.startSample) / 16_000, b.endSeconds - b.startSeconds, accuracy: 0.001)

        // Mute / Sleep while idle → next speech starts a new, zero-anchored episode.
        m.breakEpisode()
        feed(false, seconds: 2)
        feed(true, seconds: 3)
        feed(false, seconds: 3)
        XCTAssertEqual(sealed.count, 3)
        XCTAssertEqual(sealed[2].episodeIndex, a.episodeIndex + 1)
        XCTAssertEqual(sealed[2].startSample, 0)

        // Break while a slice is active → the buffered audio moves into a new episode.
        feed(true, seconds: 3)
        m.breakEpisode()
        feed(true, seconds: 1)
        feed(false, seconds: 3)
        XCTAssertEqual(sealed.count, 4)
        XCTAssertEqual(sealed[3].episodeIndex, a.episodeIndex + 2)
        XCTAssertEqual(sealed[3].startSample, 0)
        XCTAssertEqual(sealed[3].overlapPrefixSamples, 0)
    }

    // MARK: 2. Cumulative spool → streaming AAC

    func testSpoolPadsInterSliceSilenceTrimsOverlapAndStreamsFullEpisodeAAC() throws {
        let dir = tmpRoot.appendingPathComponent("spool", isDirectory: true)
        let spool = AmbientEpisodeSpool(sessionDir: dir)
        // Slice 1: 0–2 s. Slice 2: 5–8 s (3 s of padded silence). Slice 3: rolling cut starting at
        // 7 s with a 1 s overlap prefix that must not be written twice → ends at 11 s.
        try spool.append(primary: tone(seconds: 2), secondary: nil, startSample: 0, overlapPrefixSamples: 0)
        try spool.append(primary: tone(seconds: 3), secondary: nil, startSample: 5 * 16_000, overlapPrefixSamples: 0)
        try spool.append(primary: tone(seconds: 4), secondary: nil, startSample: 7 * 16_000, overlapPrefixSamples: 16_000)
        XCTAssertEqual(spool.totalFrames, 11 * 16_000)

        let pcm = try PCM16WAVFile.loadChunksDirectly(in: spool.micDirectory)
        XCTAssertEqual(pcm.count, 11 * 16_000)
        XCTAssertEqual(pcm[(3 * 16_000)..<(4 * 16_000)].map(abs).max() ?? 1, 0, "inter-slice gap is padded silence")
        XCTAssertGreaterThan(pcm[(6 * 16_000)..<(6 * 16_000 + 400)].map(abs).max() ?? 0, 0.1)

        let wf = try XCTUnwrap(spool.waveformCache())
        XCTAssertEqual(wf.mixed.count, 11 * 20, "20 Hz envelope (fewer bins than 320)")
        XCTAssertLessThan(wf.mixed[70], 0.05, "silent bin at 3.5 s")
        XCTAssertGreaterThan(wf.mixed[10], 0.5)

        let m4a = dir.appendingPathComponent("audio.m4a")
        XCTAssertTrue(MeetingStorageTier.writeCompactAAC(streamingFromWAVChunksIn: spool.micDirectory, to: m4a, gain: 2))
        let duration = try XCTUnwrap(MeetingStorageTier.audioDurationSeconds(of: m4a))
        XCTAssertEqual(duration, 11, accuracy: 0.15, "audio.m4a matches the whole padded episode")

        spool.close()
        let saved = WaveformCache(binCount: 1, mic: [1], sys: [], mixed: [1])
        try MeetingStore.saveTranscript(MeetingTranscriptDocument(id: "x", title: "x", createdAt: ""), in: dir)
        XCTAssertTrue(AmbientEpisodeArchiver.archiveSpool(in: dir, gain: 1, waveform: saved))
        XCTAssertTrue(AmbientEpisodeArchiver.wavFiles(in: spool.micDirectory).isEmpty, "spool deleted after archive")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.m4a").path),
                       "single-mic episodes keep only audio.m4a")
    }

    // MARK: 3. Stitcher: emotion, sound events, stable labels, mergeSpeaker

    func testStitcherKeepsEmotionDedupesSoundEventsAcrossSeamAndKeepsStableSpeakerNumbers() {
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        // Slice 0 (0–30 s): A early, B inside the future overlap (its only turn gets trimmed).
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 30, overlapPrefixSeconds: 0, doc: sliceDoc(
            [segment("A", 1, 5, "hello there my friend", emotion: "happy", score: 0.9),
             segment("B", 28, 29.5, "see you later")],
            events: [
                MeetingSoundEvent(label: "Door knock", category: "workspace", start: 23.0, end: 24.6, confidence: 0.6),
                MeetingSoundEvent(label: "Laughter", category: "reaction", start: 26.0, end: 28.5, confidence: 0.7),
            ]))
        func doc() -> MeetingTranscriptDocument {
            st.buildDocument(id: "e", title: "t", createdAt: "", endedAt: nil, captureMode: .singleMic,
                             languageMode: .auto, durationSeconds: 0, asrEngine: "", diarizerEngine: "",
                             processingSeconds: 0, isAmbient: true)
        }
        let first = doc()
        XCTAssertEqual(first.speakers.map(\.displayName), ["Speaker 1", "Speaker 2"])

        // Slice 1 (rolling cut at 20 s, 10 s overlap prefix): C appears; B is gone after the seam.
        st.ingestSlice(sliceIndex: 1, sliceStartSeconds: 20, sliceEndSeconds: 50, overlapPrefixSeconds: 10, doc: sliceDoc(
            [segment("C", 10, 14, "totally new voice here", emotion: "sad", score: 0.8)],
            events: [
                MeetingSoundEvent(label: "Door knock", category: "workspace", start: 4.8, end: 6.0, confidence: 0.9),
                MeetingSoundEvent(label: "Laughter", category: "reaction", start: 6.2, end: 8.7, confidence: 0.75),
            ]))
        let second = doc()
        let a = second.segments.first { $0.text.hasPrefix("hello") }
        XCTAssertEqual(a?.emotion, "happy", "emotion survives stitching")
        XCTAssertEqual(a?.emotionScore ?? 0, 0.9, accuracy: 0.001)
        let c = second.segments.first { $0.text.hasPrefix("totally") }
        XCTAssertEqual(c?.emotion, "sad")
        XCTAssertEqual(c?.start ?? 0, 30, accuracy: 0.001)
        XCTAssertEqual(second.speakers.first { $0.id == c?.speakerId }?.displayName, "Speaker 3",
                       "a new speaker never takes a number someone else already had")
        XCTAssertEqual(second.speakers.first { $0.id == a?.speakerId }?.displayName, "Speaker 1")

        let events = second.soundEvents
        XCTAssertEqual(events.map(\.label), ["Door knock", "Laughter"], "one event per sound across the seam")
        XCTAssertEqual(events[0].start, 23.0, accuracy: 0.001)
        XCTAssertEqual(events[0].end, 26.0, accuracy: 0.001, "cross-cut hits (gap <= 1 s) merge")
        XCTAssertEqual(events[0].confidence, 0.9, accuracy: 0.001)
        XCTAssertEqual(events[1].start, 26.2, accuracy: 0.001, "pre-cut copy of the overlap is dropped")

        // mergeSpeaker folds C into A everywhere and keeps A's number.
        XCTAssertTrue(st.mergeSpeaker(drop: c!.speakerId, into: a!.speakerId))
        let merged = doc()
        XCTAssertEqual(merged.speakers.count, 1)
        XCTAssertEqual(merged.speakers[0].displayName, "Speaker 1")
        XCTAssertTrue(merged.segments.allSatisfy { $0.speakerId == a!.speakerId })
        XCTAssertFalse(st.mergeSpeaker(drop: "nope", into: a!.speakerId))
    }

    // MARK: 4/5. Controller: commit, rename, bookmark, close, forget

    private func makeSlice(index: Int, startSec: Double, seconds: Double, episodeStart: Double = 100) -> SealedAudioSlice {
        let samples = tone(seconds: seconds, amplitude: 0.15)
        let rel = Int64((startSec * 16_000).rounded())
        return SealedAudioSlice(
            index: index, episodeIndex: 0,
            startSeconds: episodeStart + startSec, endSeconds: episodeStart + startSec + seconds,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: seconds,
            primarySamples: samples, secondaryMicSamples: nil,
            episodeStartSeconds: episodeStart, startSample: rel, endSample: rel + Int64(samples.count),
            overlapPrefixSamples: 0)
    }

    func testOpenEpisodeCommitRenameBookmarkCloseAndForget() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        controller.sliceTranscriberOverride = { _, slice in
            if slice.index == 0 {
                return self.sliceDoc([self.segment("S0", 0.5, 3.0, "can you grab the charger", emotion: "neutral", score: 0.7)])
            }
            return self.sliceDoc([self.segment("S9", 0.4, 3.4, "sure it's on the desk")])
        }
        var closedTitles: [String] = []
        controller.onEpisodeClosedForTitle = { doc, _ in closedTitles.append(doc.id) }
        controller.applyConfig(ambientConfig(enabled: true))
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }

        // Slice 0 → materializes the episode folder (locked while open).
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let dirs = sessionDirs()
        XCTAssertEqual(dirs.count, 1)
        let dir = try XCTUnwrap(dirs.first)
        let sid = dir.lastPathComponent
        XCTAssertTrue(MeetingStore.isSessionLocked(dir), "open episode holds recording.lock")
        var doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.ambientClockVersion, 2)
        XCTAssertEqual(doc.segments.first?.start ?? -1, 0.5, accuracy: 0.001, "zero-anchored, not daemon clock")
        XCTAssertEqual(doc.segments.first?.emotion, "neutral")
        let iso = ISO8601DateFormatter()
        let created = try XCTUnwrap(iso.date(from: doc.createdAt))
        let ended = try XCTUnwrap(doc.endedAt.flatMap { iso.date(from: $0) })
        XCTAssertEqual(ended.timeIntervalSince(created), 4, accuracy: 1.0, "endedAt = createdAt + duration")
        let listed = MeetingStore.listSessions(root: tmpRoot, activeSessionId: "")
        XCTAssertEqual(listed.map(\.id), [sid], "open ambient episodes still list from summary.json")
        XCTAssertEqual(listed.first?.status, .completed)
        let firstSpeaker = try XCTUnwrap(doc.speakers.first?.id)

        // Inline rename without Voice ID enrollment.
        let renamed = expectation(description: "renamed")
        controller.applySpeakerEdit(sessionId: sid, speakerId: firstSpeaker, name: "Mayank",
                                    enrollVoiceprint: false) { _ in renamed.fulfill() }
        wait(for: [renamed], timeout: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: SpeakerVoiceprintStore.fileURL(root: tmpRoot).path),
                       "enrollVoiceprint: false never creates a voiceprint")

        // Slice 1 (6 s later) → rename survives the next commit; audio is padded to 10 s.
        controller.ingestSealedSliceForTesting(makeSlice(index: 1, startSec: 6, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakerRenames[firstSpeaker], "Mayank")
        XCTAssertEqual(doc.speakers.first { $0.id == firstSpeaker }?.displayName, "Mayank")
        XCTAssertEqual(doc.segments.map(\.speakerLabel), ["Mayank", "Speaker 2"])
        XCTAssertEqual(doc.segments.last?.start ?? 0, 6.4, accuracy: 0.001)
        XCTAssertEqual(doc.metrics.durationSeconds, 10, accuracy: 0.01)
        let playback = dir.appendingPathComponent("audio.m4a")
        XCTAssertEqual(MeetingStorageTier.audioDurationSeconds(of: playback) ?? 0, 10, accuracy: 0.15)
        XCTAssertNotNil(WaveformCache.load(in: dir))

        // Bookmark a quote inside the open episode.
        let bookmarked = expectation(description: "bookmarked")
        let seg = try XCTUnwrap(doc.segments.last)
        controller.toggleTurnBookmark(sessionId: sid, segmentId: seg.id, start: seg.start, end: seg.end,
                                      quote: seg.text, speakerNames: ["Speaker 2"]) { moments, on in
            XCTAssertTrue(on)
            XCTAssertEqual(moments.count, 1)
            bookmarked.fulfill()
        }
        wait(for: [bookmarked], timeout: 10)
        XCTAssertEqual(MeetingStore.listSessions(root: tmpRoot, activeSessionId: "").first?.momentCount, 1)

        // Close → consolidate, final audio, spool deleted, lock released, title callback.
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        waitUntil(10, "title callback") { closedTitles == [sid] }
        XCTAssertFalse(MeetingStore.isSessionLocked(dir))
        XCTAssertTrue(AmbientEpisodeArchiver.wavFiles(in: dir.appendingPathComponent("mic")).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.m4a").path))
        XCTAssertEqual(MeetingStorageTier.audioDurationSeconds(of: playback) ?? 0, 10, accuracy: 0.15)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.speakerRenames[firstSpeaker], "Mayank")
        XCTAssertFalse(MeetingStorageTier.loadChannelSamples(channel: .mic, in: dir).isEmpty,
                       "single-mic ambient re-finalization falls back to audio.m4a")

        // forget(.last15Minutes) matches by span overlap, not just createdAt.
        func diskAmbient(_ id: String, startAgo: TimeInterval, endAgo: TimeInterval) throws {
            let d = MeetingStore.sessionDirectory(id: id, root: tmpRoot)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            var old = MeetingTranscriptDocument(
                id: id, title: "Ambient — old", createdAt: iso.string(from: Date().addingTimeInterval(-startAgo)),
                endedAt: iso.string(from: Date().addingTimeInterval(-endAgo)), captureMode: .singleMic,
                segments: [segment("S0", 0.5, 2, "old words here")])
            old.isAmbient = true
            try MeetingStore.saveTranscript(old, in: d)
        }
        try diskAmbient("overlapping", startAgo: 20 * 60, endAgo: 10 * 60)
        try diskAmbient("older", startAgo: 40 * 60, endAgo: 30 * 60)
        let forgot = expectation(description: "forgot")
        controller.forget(.last15Minutes) { count in
            XCTAssertEqual(count, 2)
            forgot.fulfill()
        }
        wait(for: [forgot], timeout: 10)
        XCTAssertEqual(Set(sessionDirs().map(\.lastPathComponent)), ["older"])
    }

    func testOpenEpisodeSaveSurvivesCommitAndRenameMergesIntoExistingName() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        controller.sliceTranscriberOverride = { _, slice in
            self.sliceDoc([self.segment("L\(slice.index)", 0.5, 3.0, "words from slice number \(slice.index)")])
        }
        controller.applyConfig(ambientConfig(enabled: true))
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        controller.ingestSealedSliceForTesting(makeSlice(index: 1, startSec: 5, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let dir = try XCTUnwrap(sessionDirs().first)
        let sid = dir.lastPathComponent
        var doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakers.count, 2)

        let saved = expectation(description: "saved")
        controller.setPinned(sessionId: sid, pinned: true) { _ in saved.fulfill() }
        wait(for: [saved], timeout: 10)

        // Two speakers given the same name merge into one.
        let r1 = expectation(description: "r1")
        controller.applySpeakerEdit(sessionId: sid, speakerId: doc.speakers[0].id, name: "Sam",
                                    enrollVoiceprint: false) { _ in r1.fulfill() }
        wait(for: [r1], timeout: 10)
        let r2 = expectation(description: "r2")
        controller.applySpeakerEdit(sessionId: sid, speakerId: doc.speakers[1].id, name: "sam",
                                    enrollVoiceprint: false) { _ in r2.fulfill() }
        wait(for: [r2], timeout: 10)

        controller.ingestSealedSliceForTesting(makeSlice(index: 2, startSec: 10, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertTrue(doc.isPinned, "Saved survives later commits")
        XCTAssertEqual(doc.segments.prefix(2).map(\.speakerLabel), ["sam", "sam"])
        XCTAssertEqual(Set(doc.segments.prefix(2).map(\.speakerId)).count, 1)
        XCTAssertEqual(doc.segments.count, 3)
    }

    // MARK: 6. Turn bookmarks + retention protection

    func testTurnBookmarkToggleUpdatesIndexAndProtectsAudio() throws {
        func makeSession(_ title: String) throws -> URL {
            let created = try MeetingStore.createSession(title: title, captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
            var doc = MeetingTranscriptDocument(
                id: created.id, title: title, createdAt: "2026-01-0\(title == "a" ? 1 : 2)T10:00:00Z",
                captureMode: .singleMic, segments: [segment("S0", 1, 4, "remember the milk please")])
            doc.isAmbient = true
            try MeetingStore.saveTranscript(doc, in: created.directory)
            try Data(repeating: 7, count: 50_000).write(to: created.directory.appendingPathComponent("audio.m4a"))
            return created.directory
        }
        let a = try makeSession("a")
        let b = try makeSession("b")
        let seg = try XCTUnwrap(MeetingStore.loadTranscript(in: a)?.segments.first)

        var r = MeetingStore.toggleTurnBookmark(segmentId: seg.id, start: seg.start, end: seg.end,
                                                quote: seg.text, speakerNames: ["Speaker 1"], in: a)
        XCTAssertTrue(r.isBookmarked)
        // A second quote 3 s later stays a separate moment (no 15 s collapse).
        r = MeetingStore.toggleTurnBookmark(segmentId: "other", start: 4, end: 6, quote: "and eggs", speakerNames: [], in: a)
        XCTAssertEqual(r.moments.count, 2)
        var rec = MeetingStore.listSessions(root: tmpRoot, activeSessionId: "").first { $0.id == a.lastPathComponent }
        XCTAssertEqual(rec?.momentCount, 2)
        XCTAssertTrue(rec?.isAudioProtected ?? false)
        XCTAssertTrue(rec?.searchIndexText.contains("and eggs") ?? false, "saved quotes are searchable")

        let saved = AmbientTimelineStore.savedItems(from: MeetingStore.listSessions(root: tmpRoot, activeSessionId: ""), root: tmpRoot)
        XCTAssertEqual(saved.map(\.id), [a.lastPathComponent])
        XCTAssertEqual(saved.first?.moments.count, 2)

        MeetingRetentionManager.enforcePolicy(budgetBytes: 1, root: tmpRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.appendingPathComponent("audio.m4a").path),
                      "a bookmarked quote protects the whole parent audio")
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathComponent("audio.m4a").path))

        // Toggle both off → unprotected.
        MeetingStore.toggleTurnBookmark(segmentId: seg.id, start: seg.start, end: seg.end, quote: "", speakerNames: [], in: a)
        r = MeetingStore.toggleTurnBookmark(segmentId: "other", start: 4, end: 6, quote: "", speakerNames: [], in: a)
        XCTAssertFalse(r.isBookmarked)
        XCTAssertTrue(r.moments.isEmpty)
        rec = MeetingStore.listSessions(root: tmpRoot, activeSessionId: "").first { $0.id == a.lastPathComponent }
        XCTAssertEqual(rec?.momentCount, 0)
        MeetingRetentionManager.enforcePolicy(budgetBytes: 1, root: tmpRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.appendingPathComponent("audio.m4a").path))
    }

    func testSoundEventCueDedupe() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let cue = AmbientTimelineCue(id: "c", kind: "roomSound", symbol: "bell", title: "Door knock", detail: "",
                                     at: start.addingTimeInterval(12), sessionId: nil, confidence: 0.9)
        let events = [
            MeetingSoundEvent(label: "Door knock", start: 10, end: 10.5, confidence: 0.8),
            MeetingSoundEvent(label: "Door knock", start: 40, end: 41, confidence: 0.8),
            MeetingSoundEvent(label: "Laughter", start: 11, end: 12, confidence: 0.8),
        ]
        let kept = AmbientTimelineStore.dedupeSoundEvents(events, sessionStart: start, against: [cue])
        XCTAssertEqual(kept.map(\.start), [40, 11])
    }

    // MARK: 7. Legacy repair

    func testLegacyAmbientClockRepairShiftsInflatedTimestamps() throws {
        var legacy = MeetingTranscriptDocument(
            id: "legacy", title: "Ambient — old", createdAt: "2026-12-01T10:00:00Z", captureMode: .singleMic,
            segments: [segment("S0", 1380, 1385, "this was recorded long ago"),
                       segment("S1", 1400, 1410, "and the clock was absolute")],
            soundEvents: [MeetingSoundEvent(label: "Laughter", start: 1402, end: 1403, confidence: 0.7)])
        legacy.isAmbient = true
        legacy.metrics.durationSeconds = 1410

        let fixed = AmbientLegacyClockRepair.repaired(legacy, audioDurationSeconds: 8)
        XCTAssertEqual(fixed.ambientClockVersion, 2)
        XCTAssertEqual(fixed.segments[0].start, 0.5, accuracy: 0.001)
        XCTAssertEqual(fixed.segments[0].words[0].start, 0.5, accuracy: 0.001)
        XCTAssertEqual(fixed.segments[1].end, 30.5, accuracy: 0.001)
        XCTAssertEqual(fixed.soundEvents[0].start, 22.5, accuracy: 0.001)
        XCTAssertEqual(fixed.metrics.durationSeconds, 30.5, accuracy: 0.001, "no more inflated 23m durations")
        XCTAssertEqual(fixed.audioStartOffsetSeconds ?? -1, 22.5, accuracy: 0.001)

        // On disk: repaired once, idempotent, never touches non-ambient meetings.
        let d = MeetingStore.sessionDirectory(id: "legacy", root: tmpRoot)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(legacy, in: d)
        let m = MeetingStore.sessionDirectory(id: "meeting", root: tmpRoot)
        try FileManager.default.createDirectory(at: m, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(MeetingTranscriptDocument(
            id: "meeting", title: "Standup", createdAt: "", segments: [segment("S0", 900, 901, "hi")]), in: m)
        XCTAssertEqual(AmbientLegacyClockRepair.repairAll(root: tmpRoot), 1)
        XCTAssertEqual(AmbientLegacyClockRepair.repairAll(root: tmpRoot), 0)
        XCTAssertEqual(MeetingStore.loadTranscript(in: d)?.segments.first?.start ?? 0, 0.5, accuracy: 0.001)
        XCTAssertNil(MeetingStore.loadTranscript(in: d)?.audioStartOffsetSeconds, "no audio on disk → no offset")
        XCTAssertEqual(MeetingStore.loadTranscript(in: m)?.segments.first?.start, 900)
    }

    // MARK: Worker request compatibility

    func testWorkerRequestCarriesExcludedSpansAndDecodesOldPayloads() throws {
        let req = AmbientFinalizeWorker.Request(
            sessionDir: "/tmp", sliceIndex: 3, startSeconds: 1, endSeconds: 9, overlapPrefixSeconds: 0,
            micPath: "/tmp/mic.wav", sysPath: nil, isDualChannel: false,
            emotionTagging: true, detectSounds: true, excludedSpans: [[1, 2.5], [4, 3]])
        let round = try JSONDecoder().decode(AmbientFinalizeWorker.Request.self, from: JSONEncoder().encode(req))
        XCTAssertTrue(round.emotionTagging)
        XCTAssertEqual(round.excludedSpanTuples.count, 1, "inverted spans are ignored")
        XCTAssertEqual(round.excludedSpanTuples.first?.end ?? 0, 2.5)

        let old = #"{"sessionDir":"/tmp","sliceIndex":1,"startSeconds":0,"endSeconds":4,"overlapPrefixSeconds":0,"micPath":"/tmp/m.wav","isDualChannel":false}"#
        let decoded = try JSONDecoder().decode(AmbientFinalizeWorker.Request.self, from: Data(old.utf8))
        XCTAssertFalse(decoded.detectSounds)
        XCTAssertTrue(decoded.excludedSpans.isEmpty)
    }
}
