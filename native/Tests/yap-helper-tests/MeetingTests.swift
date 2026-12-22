import Foundation
import XCTest
@testable import yap_helper

final class MeetingTests: XCTestCase {

    // MARK: - Timeline Clock-Drift Mapper

    func testTimelineMapperCompensatesClockDriftPiecewiseLinearly() {
        // Simulate +50 ppm clock drift over 60 minutes: nominal 16 kHz writes 16000.8 samples/sec.
        let anchors = [
            MeetingTimeAnchor(sampleIndex: 0, hostTime: 0, sessionSeconds: 0.0),
            MeetingTimeAnchor(sampleIndex: 16_000_800, hostTime: 1_000_000_000_000, sessionSeconds: 1000.0),
            MeetingTimeAnchor(sampleIndex: 57_602_880, hostTime: 3_600_000_000_000, sessionSeconds: 3600.0),
        ]
        let mapper = MeetingTimelineMapper(anchors: anchors)
        // Midpoint at 30 minutes (28,801,440 samples) must map to ~1800.0 s (within 1 ms), not 1800.09 s.
        let midTime = mapper.sessionTime(forSampleIndex: 28_801_440)
        XCTAssertEqual(midTime, 1800.0, accuracy: 0.002)
        let endTime = mapper.sessionTime(forSampleIndex: 57_602_880)
        XCTAssertEqual(endTime, 3600.0, accuracy: 0.001)
    }

    // MARK: - Crash-Resilient WAV Header Repair & Store Recovery

    func testPCM16WAVHeaderRepairAndRoundTripAfterSimulatedCrash() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-meeting-wav-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let wavURL = tmpDir.appendingPathComponent("000000.wav")
        let writer = try PCM16WAVFile(creating: wavURL, sampleRate: 16_000)
        let signal: [Float] = (0..<1600).map { sin(Float($0) * 0.1) * 0.5 }
        try writer.append(floats: signal)
        // Simulate SIGKILL: close handle WITHOUT updating RIFF/data header and append 1 dangling byte.
        writer.close(sync: true)

        // Corrupt header back to 0 data bytes + append 1 odd trailing byte to simulate crash mid-write.
        let fh = try FileHandle(forUpdating: wavURL)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: PCM16WAVFile.makeHeader(dataBytes: 0, sampleRate: 16_000))
        _ = try fh.seekToEnd()
        try fh.write(contentsOf: Data([0xAB]))
        try fh.close()

        let repaired = PCM16WAVFile.repairHeaderIfNeeded(at: wavURL)
        XCTAssertTrue(repaired)

        let decoded = try PCM16WAVFile.readFloats(from: wavURL)
        XCTAssertEqual(decoded.count, signal.count)
        for i in stride(from: 0, to: signal.count, by: 50) {
            XCTAssertEqual(decoded[i], signal[i], accuracy: 0.001)
        }
    }

    func testMeetingStoreCrashRecoveryAndSpeakerRename() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-meeting-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Architecture Sync", captureMode: .dualChannel, languageMode: .auto, root: root)
        // Simulate an unclosed session (no sessionEnd event, no transcript.json).
        let interrupted = MeetingStore.recoverInterruptedSessions(root: root)
        XCTAssertEqual(interrupted.map(\.lastPathComponent), [created.id])

        // Save a completed transcript and test speaker renaming & Markdown/RTTM/CTM rendering.
        let word = MeetingWord(text: "Hello", start: 1.0, end: 1.4, speakerId: "SPEAKER_00", channel: .system)
        let seg = MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 1.0, end: 1.4, text: "Hello", words: [word], channel: .system)
        let spk = MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", totalSpeakingSeconds: 0.4, turnCount: 1, wordCount: 1)
        let doc = MeetingTranscriptDocument(
            id: created.id, title: created.title, createdAt: created.createdAt,
            status: .completed, captureMode: .dualChannel, languageMode: .auto,
            speakers: [spk], segments: [seg]
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)

        let renamed = try MeetingStore.renameSpeaker(id: created.id, speakerId: "SPEAKER_00", displayName: "Priya", root: root)
        XCTAssertEqual(renamed?.resolvedLabel(for: "SPEAKER_00"), "Priya")
        XCTAssertTrue(renamed?.renderMarkdown().contains("Priya") == true)
        XCTAssertTrue(renamed?.renderRTTM().contains("SPEAKER \(created.id) 1 1.000") == true)
        XCTAssertTrue(renamed?.renderCTM().contains("Hello") == true)
        XCTAssertTrue(MeetingStore.recoverInterruptedSessions(root: root).isEmpty)
    }

    // MARK: - Lock-Free SPSC Ring Buffer

    func testSPSCFloatRingBufferWraparoundAndIntegrity() {
        let ring = SPSCFloatRingBuffer(minCapacity: 1024)
        var out: [Float] = []
        for round in 0..<8 {
            let input: [Float] = (0..<300).map { Float(round * 300 + $0) }
            let written = input.withUnsafeBufferPointer { ptr in
                ring.write(from: ptr.baseAddress!, count: input.count, hostTime: UInt64(round + 1), sampleRate: 48_000)
            }
            XCTAssertEqual(written, 300)
            let meta = ring.drain(into: &out)
            XCTAssertEqual(out, input)
            XCTAssertEqual(meta.dropped, 0)
            XCTAssertEqual(meta.sampleRate, 48_000)
        }
    }

    // MARK: - Acoustic Bleed Gate

    func testBleedGateSuppressesDelayedRemoteBleedAndPreservesLocalSpeech() {
        let sr = 16_000
        let total = sr * 12 // 12 seconds
        var sys = [Float](repeating: 0, count: total)
        var mic = [Float](repeating: 0, count: total)

        // Remote speaks strongly during [1.0, 5.0] and [7.0, 10.0].
        for i in (sr * 1)..<(sr * 5) {
            sys[i] = sin(Float(i) * 0.08) * 0.25 + sin(Float(i) * 0.23) * 0.15
        }
        for i in (sr * 7)..<(sr * 10) {
            sys[i] = sin(Float(i) * 0.09) * 0.25 + sin(Float(i) * 0.19) * 0.15
        }

        // -14 dB (~0.20x) bleed delayed by 60 ms (960 samples) into mic across whole recording.
        let delay = 960
        for i in delay..<total {
            mic[i] += sys[i - delay] * 0.20
        }

        // Local user ("You") speaks during [5.5, 6.8] (quiet remote) AND [8.0, 9.2] (double-talk over remote!).
        for i in Int(5.5 * Double(sr))..<Int(6.8 * Double(sr)) {
            mic[i] += sin(Float(i) * 0.15) * 0.22 + sin(Float(i) * 0.41) * 0.12
        }
        for i in Int(8.0 * Double(sr))..<Int(9.2 * Double(sr)) {
            mic[i] += sin(Float(i) * 0.17) * 0.24 + sin(Float(i) * 0.45) * 0.14
        }

        let analysis = MeetingBleedGate.analyze(mic: mic, system: sys)
        // Remote-only bleed [1.0, 5.0] must be suppressed!
        XCTAssertGreaterThan(analysis.bleedSuppressedRatio, 0.50)
        // Both local speech turns ([5.5, 6.8] and double-talk [8.0, 9.2]) must be preserved!
        let coversTurn1 = analysis.localSpeechRegions.contains { $0.startSeconds <= 5.7 && $0.endSeconds >= 6.6 }
        let coversDoubleTalk = analysis.localSpeechRegions.contains { $0.startSeconds <= 8.2 && $0.endSeconds >= 9.0 }
        XCTAssertTrue(coversTurn1, "Expected solo local turn to be preserved: \(analysis.localSpeechRegions)")
        XCTAssertTrue(coversDoubleTalk, "Expected double-talk local turn to be preserved: \(analysis.localSpeechRegions)")
        // Ensure bleed-only interval [1.5, 4.5] is NOT marked local speech.
        let falseLocalInBleed = analysis.localSpeechRegions.contains { $0.startSeconds < 4.0 && $0.endSeconds > 2.0 }
        XCTAssertFalse(falseLocalInBleed, "Remote-only bleed leaked as local speech: \(analysis.localSpeechRegions)")
    }

    func testBleedGateHandlesFrameZeroSpeechAndShortTailWindows() {
        let sr = 16_000
        // 1) Active speech at frame 0 (t = 0.0 s) where f < lag - 1 must never trap on inverted ClosedRange.
        let n1 = sr * 2
        let micActiveAtZero = (0..<n1).map { sin(Float($0) * 0.14) * 0.25 }
        let sysQuiet = [Float](repeating: 0, count: n1)
        let res1 = MeetingBleedGate.analyze(mic: micActiveAtZero, system: sysQuiet)
        XCTAssertFalse(res1.localSpeechRegions.isEmpty)

        // 2) Continuous remote bleed present from sample 0 must be suppressed without trapping.
        let sysBleedAtZero = (0..<n1).map { sin(Float($0) * 0.11) * 0.30 }
        let micBleedAtZero = sysBleedAtZero.map { $0 * 0.15 }
        let res2 = MeetingBleedGate.analyze(mic: micBleedAtZero, system: sysBleedAtZero)
        XCTAssertTrue(res2.localSpeechRegions.isEmpty, "Bleed at t=0 should stay suppressed: \(res2.localSpeechRegions)")

        // 3) Very short buffer (< maxLag frames) and 10.06s buffer (tail window < maxLag frames)
        // must not trap on (start + lag)..<end in estimateLag.
        let shortN = 320 * 3 // 60 ms = 3 frames (< maxLag = 10)
        let shortMic = (0..<shortN).map { sin(Float($0) * 0.12) * 0.2 }
        let shortSys = [Float](repeating: 0, count: shortN)
        let resShort = MeetingBleedGate.analyze(mic: shortMic, system: shortSys)
        XCTAssertEqual(resShort.totalFrames, 3)

        let tailN = sr * 10 + 320 * 3 // 10.06 s -> second window has only 3 frames
        let tailMic = (0..<tailN).map { sin(Float($0) * 0.12) * 0.2 }
        let tailSys = (0..<tailN).map { sin(Float($0) * 0.09) * 0.02 }
        let resTail = MeetingBleedGate.analyze(mic: tailMic, system: tailSys)
        XCTAssertEqual(resTail.totalFrames, 503)
    }

    // MARK: - Viterbi Speaker Attribution, Backchannels & Dual-Channel Fusion

    func testViterbiAttributionSmoothsMidClauseJitterAndPreservesHinglishBackchannel() {
        // 10 ms frame grid over 6 seconds, 2 speakers.
        // Speaker 0 talks 0.0–5.0 s; Speaker 1 briefly says "haan" at [2.5, 2.8] and takes over at 5.2–6.0 s.
        // Add a single noisy frame blip for Speaker 1 inside Speaker 0's continuous clause at 1.0–1.05 s.
        let frames = 600
        var probs = [Float](repeating: 0, count: frames * 2)
        for f in 0..<500 {
            probs[f * 2 + 0] = 0.85
            probs[f * 2 + 1] = 0.05
        }
        // Single brief acoustic jitter inside continuous speech (should be smoothed away).
        for f in 100..<106 {
            probs[f * 2 + 0] = 0.40
            probs[f * 2 + 1] = 0.52
        }
        // Genuine Hinglish backchannel "haan" by Speaker 1 at [2.50, 2.80].
        for f in 250..<280 {
            probs[f * 2 + 0] = 0.30
            probs[f * 2 + 1] = 0.88
        }
        // Speaker 1 takes over cleanly after pause at 5.20 s.
        for f in 520..<600 {
            probs[f * 2 + 0] = 0.05
            probs[f * 2 + 1] = 0.92
        }

        let matrix = SpeakerProbabilityMatrix(
            speakerIDs: ["SPEAKER_00", "SPEAKER_01"], frameDurationSeconds: 0.01, probabilities: probs)

        let words = [
            MeetingWord(text: "We", start: 0.50, end: 0.70),
            MeetingWord(text: "should", start: 0.72, end: 0.98),
            MeetingWord(text: "ship", start: 1.00, end: 1.12), // sits on brief jitter mid-clause
            MeetingWord(text: "this", start: 1.15, end: 1.45),
            MeetingWord(text: "today.", start: 1.48, end: 1.95),
            MeetingWord(text: "haan", start: 2.52, end: 2.78), // short Hinglish backchannel
            MeetingWord(text: "And", start: 3.00, end: 3.30),
            MeetingWord(text: "next", start: 3.35, end: 3.80),
            MeetingWord(text: "week.", start: 3.85, end: 4.30),
            MeetingWord(text: "Sounds", start: 5.25, end: 5.55),
            MeetingWord(text: "good.", start: 5.58, end: 5.90),
        ]

        let attributed = MeetingSpeakerAttribution.attribute(words: words, matrix: matrix)
        XCTAssertEqual(attributed[2].speakerId, "SPEAKER_00", "Mid-clause jitter should stay with SPEAKER_00")
        XCTAssertEqual(attributed[5].speakerId, "SPEAKER_01", "Hinglish backchannel 'haan' should be attributed to SPEAKER_01")
        XCTAssertEqual(attributed[9].speakerId, "SPEAKER_01", "Post-pause turn should switch cleanly to SPEAKER_01")
        XCTAssertEqual(attributed[10].speakerId, "SPEAKER_01")
    }

    func testDualChannelFusionSuppressesResidualEchoAndFlagsOverlaps() {
        let remote = [
            MeetingWord(text: "quarterly", start: 1.00, end: 1.50, speakerId: "SPEAKER_00", channel: .system),
            MeetingWord(text: "revenue", start: 1.55, end: 2.00, speakerId: "SPEAKER_00", channel: .system),
            MeetingWord(text: "grew", start: 2.05, end: 2.40, speakerId: "SPEAKER_00", channel: .system),
        ]
        let mic = [
            // Residual echo of "revenue" 80 ms later (must be deduplicated!).
            MeetingWord(text: "revenue", start: 1.63, end: 2.05, speakerId: "YOU", channel: .mic),
            // Genuine simultaneous backchannel "yeah" by You (must be kept and marked overlap!).
            MeetingWord(text: "yeah", start: 2.10, end: 2.35, speakerId: "YOU", channel: .mic),
            // Genuine solo response by You.
            MeetingWord(text: "awesome", start: 2.60, end: 3.00, speakerId: "YOU", channel: .mic),
        ]

        let fused = MeetingSpeakerAttribution.fuseDualChannel(micWords: mic, remoteWords: remote)
        let youWords = fused.filter { $0.speakerId == "YOU" }.map(\.text)
        XCTAssertEqual(youWords, ["yeah", "awesome"])
        let yeahWord = fused.first { $0.text == "yeah" }
        XCTAssertEqual(yeahWord?.isOverlap, true)
    }

    // MARK: - Hungarian Solver, Hysteresis, Speech Units & Config Decoding

    func testHungarianSolverFindsOptimalAssignment() {
        // 3x3 cost matrix where optimal assignment is (0->1, 1->2, 2->0) with total cost 3.
        let cost = [
            10, 1, 9,
            8, 7, 1,
            1, 9, 8,
        ]
        let assign = MeetingDiarizerRunner.solveHungarian(costSquare: cost, n: 3)
        XCTAssertEqual(assign, [1, 2, 0])
    }

    func testHysteresisSegmentationFillsShortGapsAndDropsTinyBursts() {
        // 200 frames @ 10 ms = 2.0 s, 1 speaker.
        // Burst 1: frames 10..15 (0.05 s -> dropped < minOn 0.15)
        // Main speech: frames 40..80 (p=0.40 >= onset 0.35), dip at 80..95 (0.15 s < minOff 0.25 -> filled!),
        //              continues 95..140 (p=0.25 >= offset 0.22 -> stays active!).
        var probs = [Float](repeating: 0.05, count: 200)
        for f in 10..<15 { probs[f] = 0.60 }
        for f in 40..<80 { probs[f] = 0.45 }
        for f in 95..<140 { probs[f] = 0.40 }
        for f in 140..<155 { probs[f] = 0.25 } // stays above offset 0.22!

        let segs = MeetingDiarizerRunner.hysteresisSegments(
            probabilities: probs, frameCount: 200, numSpeakers: 1,
            frameSeconds: 0.01, onset: 0.35, offset: 0.22, minOn: 0.15, minOff: 0.25, pad: 0.0)
        XCTAssertEqual(segs.count, 1)
        XCTAssertEqual(segs[0].start, 0.40, accuracy: 0.02)
        XCTAssertEqual(segs[0].end, 1.55, accuracy: 0.02)
    }

    func testMultilingualSpeechUnitsPreserveDiarizerMissedSpeech() {
        // 4 s audio: speech energy during [0.5, 3.5], diarizer only fires during [0.5, 1.5] (misses [1.5, 3.5]).
        let sr = 16_000
        var audio = [Float](repeating: 0, count: sr * 4)
        for i in Int(0.5 * Double(sr))..<Int(3.5 * Double(sr)) {
            audio[i] = sin(Float(i) * 0.12) * 0.15
        }
        let mat = SpeakerProbabilityMatrix.fromSegments([(speakerId: "SPEAKER_00", start: 0.5, end: 1.5)])
        let units = MeetingASRRunner.buildMultilingualSpeechUnits(audio: audio, matrix: mat)
        XCTAssertFalse(units.isEmpty)
        let maxEnd = units.map(\.end).max() ?? 0
        XCTAssertGreaterThanOrEqual(maxEnd, 3.3, "Speech unit union must retain audio missed by diarizer")
    }

    func testConfigResilientDecodingForMeetingModeKeys() throws {
        let json = """
        {
          "hotkey": "fn",
          "meetingCaptureMode": "single-mic",
          "meetingLanguage": "multilingual",
          "meetingASRModel": "mlx-qwen3-asr",
          "meetingDiarizer": "nemotron3-rolling",
          "meetingExcludeDictation": false
        }
        """
        let cfg = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.meetingCaptureMode, .singleMic)
        XCTAssertEqual(cfg.meetingLanguage, .multilingual)
        XCTAssertEqual(cfg.meetingASRModel, "mlx-qwen3-asr")
        XCTAssertEqual(cfg.meetingDiarizer, "nemotron3-rolling")
        XCTAssertEqual(cfg.meetingExcludeDictation, false)

        // Malformed meeting key must fall back cleanly without breaking unrelated keys.
        let badJson = """
        {
          "history": false,
          "meetingCaptureMode": "bogus-mode"
        }
        """
        let fallback = try JSONDecoder().decode(Config.self, from: Data(badJson.utf8))
        XCTAssertEqual(fallback.history, false)
        XCTAssertEqual(fallback.meetingCaptureMode, .dualChannel)
    }

    func testActiveSessionLockPreventsRecoveryAndDeletion() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-lock-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Active Standup", captureMode: .dualChannel, languageMode: .auto, root: root)
        let lockFD = MeetingStore.acquireSessionLock(in: created.directory)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        defer { MeetingStore.releaseSessionLock(fd: lockFD, in: created.directory) }

        // While locked (or passed as activeSessionId), session is labeled `.recording` — never `.interrupted`.
        let listed = MeetingStore.listSessions(root: root, activeSessionId: created.id)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].status, .recording)

        // Crash recovery MUST skip locked/active sessions.
        let recoverable = MeetingStore.recoverInterruptedSessions(root: root, excludingIds: [created.id])
        XCTAssertTrue(recoverable.isEmpty, "Active recording session must never be recovered")

        // Delete MUST refuse active/locked sessions.
        XCTAssertThrowsError(try MeetingStore.deleteSession(id: created.id, root: root, activeSessionId: created.id))

        // After releasing lock and writing sessionEnd without transcript (simulating shutdown mid-finalize),
        // session must be `.interrupted` (not stuck as `.finalizing` forever) and recoverable.
        MeetingStore.releaseSessionLock(fd: lockFD, in: created.directory)
        try MeetingStore.appendManifestEvent(.sessionEnd(endedAt: "2026-01-01T00:10:00Z", durationSeconds: 600), in: created.directory)
        let afterShutdown = MeetingStore.listSessions(root: root)
        XCTAssertEqual(afterShutdown.first?.status, .interrupted)
        let afterRecover = MeetingStore.recoverInterruptedSessions(root: root)
        XCTAssertEqual(afterRecover.count, 1)
    }

    func testSummaryJSONCacheWrittenAndUsedByListSessions() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-summary-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Cached Summary Call", captureMode: .singleMic, languageMode: .english, root: root)
        let doc = MeetingTranscriptDocument(
            id: created.id, title: created.title, createdAt: created.createdAt, endedAt: created.createdAt,
            status: .completed, captureMode: .singleMic, languageMode: .english,
            speakers: [MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", totalSpeakingSeconds: 12, turnCount: 1, wordCount: 4)],
            segments: [MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 0, end: 12, text: "Hello from cached summary")],
            metrics: MeetingQualityMetadata(durationSeconds: 12, wordCount: 4, speakerCount: 1, asrEngine: "fluid-speech-pro", diarizerEngine: "nemotron3-rolling")
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.directory.appendingPathComponent("summary.json").path))

        // Remove transcript.json to prove listSessions reads lightweight summary.json without touching transcript.json.
        try FileManager.default.removeItem(at: created.directory.appendingPathComponent("transcript.json"))
        let listed = MeetingStore.listSessions(root: root)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].title, "Cached Summary Call")
        XCTAssertEqual(listed[0].wordCount, 4)
        XCTAssertEqual(listed[0].previewText, "Hello from cached summary")
    }

    func testLinearRegressionTimelineSmoothsAnchorJitter() {
        // 600 anchors with +80 ppm drift PLUS ±35 ms random-like deterministic jitter.
        let sr = 16_000.0
        let trueRate = sr * (1.0 + 80e-6)
        var anchors: [MeetingTimeAnchor] = []
        for sec in 0...600 {
            let jitter = Double((sec % 3) - 1) * 0.035 // -35ms, 0ms, +35ms
            let idx = Int64((Double(sec) * trueRate).rounded())
            anchors.append(MeetingTimeAnchor(sampleIndex: idx, hostTime: UInt64(sec) * 1_000_000_000, sessionSeconds: max(0, Double(sec) + jitter)))
        }
        let mapper = MeetingTimelineMapper(anchors: anchors, nominalSampleRate: sr)
        let mapped = mapper.sessionTime(forSampleIndex: Int64((300.0 * trueRate).rounded()))
        XCTAssertEqual(mapped, 300.0, accuracy: 0.015, "OLS regression should smooth out ±35 ms anchor jitter")
    }

    func testSPSCRingBufferReturnsFirstHostTimeAndMonotonicDropDelta() {
        let ring = SPSCFloatRingBuffer(minCapacity: 64)
        let a = [Float](repeating: 0.25, count: 32)
        let b = [Float](repeating: 0.5, count: 32)
        let c = [Float](repeating: 0.75, count: 20) // overflows capacity 64 -> 20 dropped

        _ = a.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 32, hostTime: 1000, sampleRate: 48_000) }
        _ = b.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 32, hostTime: 2000, sampleRate: 48_000) }
        _ = c.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 20, hostTime: 3000, sampleRate: 48_000) }

        var out: [Float] = []
        let first = ring.drain(into: &out)
        XCTAssertEqual(out.count, 64)
        XCTAssertEqual(first.firstHostTime, 1000, "Must return hostTime of FIRST batch in drain, not last")
        XCTAssertEqual(first.dropped, 20)

        // Second drain with no new drops must report 0 dropped delta.
        let second = ring.drain(into: &out)
        XCTAssertTrue(out.isEmpty)
        XCTAssertEqual(second.dropped, 0)
    }

    func testPreviewFloatRingWraparoundWithoutMemmove() {
        let ring = PreviewFloatRing(capacity: 10)
        ring.append([1, 2, 3, 4, 5, 6], sessionSeconds: 1.0)
        ring.append([7, 8, 9, 10, 11, 12], sessionSeconds: 2.0)
        let (samples, _) = ring.drain()
        XCTAssertEqual(samples, [3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
        XCTAssertTrue(ring.isEmpty)
    }

    func testDirectChunkLoaderReadsMultiChunkDirectoryWithoutTempFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-chunks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let w0 = try PCM16WAVFile(creating: dir.appendingPathComponent("000000.wav"), sampleRate: 16_000)
        try w0.append(floats: [Float](repeating: 0.25, count: 400))
        w0.close(sync: false)

        let w1 = try PCM16WAVFile(creating: dir.appendingPathComponent("000001.wav"), sampleRate: 16_000)
        try w1.append(floats: [Float](repeating: -0.5, count: 600))
        w1.close(sync: false)

        let loaded = try PCM16WAVFile.loadChunksDirectly(in: dir)
        XCTAssertEqual(loaded.count, 1000)
        XCTAssertEqual(loaded[100], 0.25, accuracy: 0.002)
        XCTAssertEqual(loaded[700], -0.5, accuracy: 0.002)
    }

    func testRoomModeFilterExcludedWordsDropsDictationSpans() {
        let words = [
            MeetingWord(text: "hello", start: 1.0, end: 1.4, speakerId: "SPEAKER_00"),
            MeetingWord(text: "private", start: 5.2, end: 5.6, speakerId: "SPEAKER_00"),
            MeetingWord(text: "dictation", start: 5.7, end: 6.2, speakerId: "SPEAKER_00"),
            MeetingWord(text: "back", start: 10.0, end: 10.4, speakerId: "SPEAKER_01"),
        ]
        let filtered = MeetingFinalizer.filterExcludedWords(words, excludedSpans: [(5.0, 6.5)])
        XCTAssertEqual(filtered.map(\.text), ["hello", "back"])
    }

    func testMeetingIPCServerAuthenticatedRoundtrip() throws {
        let sockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-ipc-\(UUID().uuidString.prefix(8)).sock")
        defer { unlink(sockURL.path) }

        let server = MeetingIPCServer(socketURL: sockURL) { req, reply in
            reply(MeetingIPCResponse(ok: true, sessionId: "sess-123", message: "got \(req.command)", error: nil))
        }
        server.start()
        defer { server.stop() }

        let resp = MeetingIPC.send(
            MeetingIPCRequest(command: "start", title: "Sync", mode: nil, lang: nil),
            socketURL: sockURL,
            timeoutSeconds: 3.0
        )
        XCTAssertNotNil(resp)
        XCTAssertTrue(resp?.ok == true)
        XCTAssertEqual(resp?.sessionId, "sess-123")
        XCTAssertEqual(resp?.message, "got start")
    }

    func testSpeakerVoiceprintEnrollAndCrossMeetingMatch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-vp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Design Sync", captureMode: .singleMic, languageMode: .english, root: root)
        let aliceEmb: [Float] = [1.0, 0.0, 0.0, 0.0]
        let bobEmb: [Float] = [0.0, 1.0, 0.0, 0.0]
        let doc = MeetingTranscriptDocument(
            id: created.id, title: created.title, createdAt: created.createdAt, endedAt: created.createdAt,
            status: .completed, captureMode: .singleMic, languageMode: .english,
            speakers: [
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", totalSpeakingSeconds: 10, turnCount: 1, wordCount: 5, embedding: aliceEmb),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Speaker 2", totalSpeakingSeconds: 10, turnCount: 1, wordCount: 5, embedding: bobEmb),
            ],
            segments: [
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 0, end: 5, text: "Hi team"),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Speaker 2", start: 5, end: 10, text: "Hey Alice"),
            ]
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)

        // Renaming Speaker 1 -> Alice enrolls her voiceprint automatically.
        _ = try MeetingStore.renameSpeaker(id: created.id, speakerId: "SPEAKER_00", displayName: "Alice", root: root)
        _ = try MeetingStore.renameSpeaker(id: created.id, speakerId: "SPEAKER_01", displayName: "Bob", root: root)

        let enrolled = SpeakerVoiceprintStore.load(root: root)
        XCTAssertEqual(Set(enrolled.map(\.name)), Set(["Alice", "Bob"]))

        // In a new meeting with rotated speaker IDs and slight noise, 1-to-1 matching identifies both.
        let nextEmbeddings: [String: [Float]] = [
            "REMOTE_00": [0.05, 0.98, 0.02, 0.0],   // Bob
            "REMOTE_01": [0.97, 0.04, 0.0, 0.01],   // Alice
            "REMOTE_02": [0.0, 0.0, 1.0, 0.0],      // Unknown stranger -> must stay unmatched
        ]
        let matches = SpeakerVoiceprintStore.match(embeddings: nextEmbeddings, against: enrolled)
        XCTAssertEqual(matches["REMOTE_00"], "Bob")
        XCTAssertEqual(matches["REMOTE_01"], "Alice")
        XCTAssertNil(matches["REMOTE_02"])
    }

    func testMeetingHotkeyTogglesWithoutDisturbingDictation() throws {
        let fnSpec = try HotkeySpec.parse("fn")
        let meetingSpec = try HotkeySpec.parse("ctrl+opt+m")
        let monitor = HotkeyMonitor(specs: [fnSpec], meetingSpec: meetingSpec)
        var toggled = 0
        var dictationDown = 0
        monitor.onMeetingToggle = { toggled += 1 }
        monitor.onDown = { _ in dictationDown += 1 }

        let keyDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 46, keyDown: true))
        keyDown.flags = [.maskControl, .maskAlternate]
        XCTAssertTrue(monitor.handle(type: .keyDown, event: keyDown))
        XCTAssertEqual(toggled, 1)
        XCTAssertEqual(dictationDown, 0)

        let keyUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 46, keyDown: false))
        keyUp.flags = [.maskControl, .maskAlternate]
        XCTAssertTrue(monitor.handle(type: .keyUp, event: keyUp))
        XCTAssertEqual(toggled, 1)
    }

    func testMeetingModelsSetupDetectsNestedCompiledCoreMLBundles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-model-check-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertFalse(MeetingModelsSetup.hasCompiledModel(in: root))
        let nested = root.appendingPathComponent("monolithic/v2/Nemotron3Diarizer_offline.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        // Directory without coremldata.bin is not yet valid.
        XCTAssertFalse(MeetingModelsSetup.hasCompiledModel(in: root))
        // Non-empty coremldata.bin marks the nested model bundle as ready.
        try Data([0x01, 0x02, 0x03]).write(to: nested.appendingPathComponent("coremldata.bin"))
        XCTAssertTrue(MeetingModelsSetup.hasCompiledModel(in: root))
    }

    func testPreRollSeedingAlignsMicAndSystemChannelsAndRotatesChunks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-preroll-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Continued Note", captureMode: .dualChannel, languageMode: .auto, root: root)
        let micDir = created.directory.appendingPathComponent("mic", isDirectory: true)
        let sysDir = created.directory.appendingPathComponent("sys", isDirectory: true)

        let micWriter = MeetingRecorder.ChannelWriter(channel: .mic, directory: micDir)
        let sysWriter = MeetingRecorder.ChannelWriter(channel: .system, directory: sysDir)

        // 61 seconds of pre-roll (> 60 s chunk boundary) to verify clean multi-chunk rotation.
        let preRollFrames = Int(MeetingRecorder.chunkTargetFrames) + 16_000
        let preRollSec = Double(preRollFrames) / MeetingRecorder.targetSampleRate
        var preRoll = [Float](repeating: 0, count: preRollFrames)
        for i in stride(from: 0, to: preRollFrames, by: 1) {
            preRoll[i] = sin(Float(i) * 0.05) * 0.4
        }

        try micWriter.appendPreRoll(samples16k: preRoll, sessionDir: created.directory)
        try sysWriter.appendPreRollSilence(frames: preRollFrames, sessionDir: created.directory)

        XCTAssertEqual(micWriter.totalSamplesWritten, Int64(preRollFrames))
        XCTAssertEqual(sysWriter.totalSamplesWritten, Int64(preRollFrames))

        // Append two live batches after pre-roll so live anchors verify seamless timeline mapping.
        let liveBatch = [Float](repeating: 0.25, count: 16_000)
        try micWriter.append(
            samples16k: liveBatch,
            firstHostTime: 100,
            anchorSessionSeconds: preRollSec,
            sessionDir: created.directory)
        try micWriter.append(
            samples16k: liveBatch,
            firstHostTime: 200,
            anchorSessionSeconds: preRollSec + 1.0,
            sessionDir: created.directory)
        try sysWriter.append(
            samples16k: [Float](repeating: 0.1, count: 32_000),
            firstHostTime: 100,
            anchorSessionSeconds: preRollSec,
            sessionDir: created.directory)

        micWriter.flushAndClose(sessionDir: created.directory, sessionSeconds: preRollSec + 2.0)
        sysWriter.flushAndClose(sessionDir: created.directory, sessionSeconds: preRollSec + 2.0)

        // Verify chunk records & zero spurious `.gap` events.
        let events = MeetingStore.readManifest(in: created.directory)
        let gapEvents = events.filter {
            if case .gap = $0 { return true }
            return false
        }
        XCTAssertTrue(gapEvents.isEmpty, "Pre-roll silence alignment must not emit dropout .gap events")

        var micAnchors: [MeetingTimeAnchor] = []
        for event in events {
            if case .chunkClosed(let rec) = event, rec.channel == .mic {
                micAnchors.append(contentsOf: rec.anchors)
            }
        }
        let mapper = MeetingTimelineMapper(anchors: micAnchors)
        XCTAssertEqual(mapper.sessionTime(forSampleIndex: 0), 0.0, accuracy: 0.01)
        XCTAssertEqual(mapper.sessionTime(forSampleIndex: Int64(preRollFrames)), preRollSec, accuracy: 0.01)

        // Verify concatenated WAV samples match on both channels.
        let mic0 = try PCM16WAVFile.readFloats(from: micDir.appendingPathComponent("000000.wav"))
        let mic1 = try PCM16WAVFile.readFloats(from: micDir.appendingPathComponent("000001.wav"))
        let sys0 = try PCM16WAVFile.readFloats(from: sysDir.appendingPathComponent("000000.wav"))
        let sys1 = try PCM16WAVFile.readFloats(from: sysDir.appendingPathComponent("000001.wav"))

        XCTAssertEqual(mic0.count, Int(MeetingRecorder.chunkTargetFrames))
        XCTAssertEqual(mic1.count, 16_000 + 32_000)
        XCTAssertEqual(sys0.count, Int(MeetingRecorder.chunkTargetFrames))
        XCTAssertEqual(sys1.count, 16_000 + 32_000)
        XCTAssertEqual(mic0[100], preRoll[100], accuracy: 0.001)
        XCTAssertEqual(sys0[100], 0.0, accuracy: 0.0001)
        XCTAssertEqual(sys1[16_000 + 10], 0.1, accuracy: 0.001)
    }

    func testMeetingHUDClampsOriginAcrossDisplaysAndOffScreenRecovery() {
        let primary = NSRect(x: 0, y: 0, width: 1512, height: 940)
        let secondary = NSRect(x: 1512, y: 0, width: 1920, height: 1055)
        let panelSize = NSSize(width: 264, height: 48)

        // Free dragging onto a secondary display preserves the target coordinates.
        let movedToSecondary = MeetingHUD.clampedOrigin(
            NSPoint(x: 2000, y: 500),
            panelSize: panelSize,
            visibleFrames: [primary, secondary])
        XCTAssertEqual(movedToSecondary.x, 2000)
        XCTAssertEqual(movedToSecondary.y, 500)

        // Unplugging the secondary display clamps the saved origin back inside the primary display.
        let recovered = MeetingHUD.clampedOrigin(
            movedToSecondary,
            panelSize: panelSize,
            visibleFrames: [primary])
        XCTAssertEqual(recovered.x, primary.maxX - panelSize.width)
        XCTAssertEqual(recovered.y, 500)

        // Dragging above the menu bar clamps cleanly to the top visible edge.
        let clampedTop = MeetingHUD.clampedOrigin(
            NSPoint(x: -50, y: 1200),
            panelSize: panelSize,
            visibleFrames: [primary])
        XCTAssertEqual(clampedTop.x, 0)
        XCTAssertEqual(clampedTop.y, primary.maxY - panelSize.height)
    }

    func testSpeakerProfilesAutocompleteEditMergeAndPropagation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-profiles-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Create a saved meeting with two speakers + WeSpeaker embeddings.
        let created = try MeetingStore.createSession(
            title: "Design Review", captureMode: .singleMic, languageMode: .english, root: root)
        let doc = MeetingTranscriptDocument(
            id: created.id, title: created.title, createdAt: created.createdAt,
            status: .completed, captureMode: .singleMic, languageMode: .english,
            speakers: [
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", totalSpeakingSeconds: 12, turnCount: 1, wordCount: 4, embedding: [1, 0, 0, 0]),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Speaker 2", totalSpeakingSeconds: 10, turnCount: 1, wordCount: 3, embedding: [0, 1, 0, 0]),
            ],
            segments: [
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 0, end: 5, text: "Hello team"),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Speaker 2", start: 5, end: 10, text: "Looks great"),
            ]
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)

        _ = try MeetingStore.renameSpeaker(id: created.id, speakerId: "SPEAKER_00", displayName: "Pooja", root: root)
        _ = try MeetingStore.renameSpeaker(id: created.id, speakerId: "SPEAKER_01", displayName: "Rohan", root: root)
        SpeakerVoiceprintStore.ensureProfile(name: "Apo", role: "Product Lead", notes: "Design partner", root: root)

        let loaded = SpeakerVoiceprintStore.load(root: root)
        // Autocomplete: prefix match ("Pooja") must rank before substring match ("Apo").
        let poMatches = SpeakerVoiceprintStore.suggestions(matching: "po", in: loaded)
        XCTAssertEqual(poMatches.first?.name, "Pooja")
        XCTAssertTrue(poMatches.contains { $0.name == "Apo" })
        // Generic default label ("Speaker 1") returns all saved speakers.
        XCTAssertEqual(SpeakerVoiceprintStore.suggestions(matching: "Speaker 1", in: loaded).count, 3)

        // Updating profile name + role + notes propagates rename into saved meeting transcript & keeps voiceprint.
        let afterEdit = SpeakerVoiceprintStore.updateProfile(
            oldName: "Pooja",
            newName: "Pooja Sharma",
            role: "Staff Engineer",
            notes: "Platform lead",
            propagateToMeetings: true,
            root: root)
        let pooja = try XCTUnwrap(afterEdit.first { $0.name == "Pooja Sharma" })
        XCTAssertEqual(pooja.role, "Staff Engineer")
        XCTAssertEqual(pooja.notes, "Platform lead")
        XCTAssertTrue(pooja.hasVoiceprint)

        let reloadedDoc = try XCTUnwrap(MeetingStore.loadTranscript(in: created.directory))
        XCTAssertEqual(reloadedDoc.resolvedLabel(for: "SPEAKER_00"), "Pooja Sharma")
        XCTAssertEqual(reloadedDoc.segments.first?.speakerLabel, "Pooja Sharma")

        let appearances = MeetingStore.meetingsFeaturingSpeaker(named: "Pooja Sharma", root: root)
        XCTAssertEqual(appearances.map(\.id), [created.id])

        // Clearing voiceprint preserves name/role/notes.
        let afterClear = SpeakerVoiceprintStore.clearVoiceprint(name: "Pooja Sharma", root: root)
        let cleared = try XCTUnwrap(afterClear.first { $0.name == "Pooja Sharma" })
        XCTAssertFalse(cleared.hasVoiceprint)
        XCTAssertEqual(cleared.role, "Staff Engineer")

        // Deleting removes the profile cleanly.
        let afterDelete = SpeakerVoiceprintStore.deleteProfile(name: "Apo", root: root)
        XCTAssertFalse(afterDelete.contains { $0.name == "Apo" })
    }

    func testMultiSampleVoiceSignaturesAndInMeetingSpeakerMerge() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-multisample-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Associate TWO distinct voice signatures (e.g. AirPods vs Studio Mic) to one speaker ("Pooja").
        SpeakerVoiceprintStore.enroll(
            name: "Pooja",
            embedding: [1, 0, 0, 0],
            sourceLabel: "Laptop mic",
            root: root)
        let enrolled = SpeakerVoiceprintStore.enroll(
            name: "Pooja",
            embedding: [0, 1, 0, 0],
            sourceLabel: "AirPods call",
            root: root)
        let pooja = try XCTUnwrap(enrolled.first { $0.name == "Pooja" })
        XCTAssertEqual(pooja.samples.count, 2)
        XCTAssertEqual(pooja.sampleCount, 2)

        // Matching against a clip close to EITHER signature recognizes "Pooja" cleanly.
        let matchAirPods = SpeakerVoiceprintStore.match(
            embeddings: ["SPK_A": [0.05, 0.99, 0.0, 0.0]],
            against: enrolled)
        XCTAssertEqual(matchAirPods["SPK_A"], "Pooja")

        let matchLaptop = SpeakerVoiceprintStore.match(
            embeddings: ["SPK_B": [0.99, 0.05, 0.0, 0.0]],
            against: enrolled)
        XCTAssertEqual(matchLaptop["SPK_B"], "Pooja")

        // Removing one individual voice sample leaves the other intact.
        let sampleToRemove = try XCTUnwrap(pooja.samples.first { $0.label == "AirPods call" })
        let afterRemove = SpeakerVoiceprintStore.removeVoiceSample(
            from: "Pooja", sampleId: sampleToRemove.id, root: root)
        let remaining = try XCTUnwrap(afterRemove.first { $0.name == "Pooja" })
        XCTAssertEqual(remaining.samples.count, 1)
        XCTAssertEqual(remaining.samples.first?.label, "Laptop mic")

        // Renaming SPEAKER_01 to match SPEAKER_00 in the same meeting merges them cleanly into one speaker.
        let created = try MeetingStore.createSession(
            title: "Sync", captureMode: .singleMic, languageMode: .english, root: root)
        let doc = MeetingTranscriptDocument(
            id: created.id, title: created.title, createdAt: created.createdAt,
            status: .completed, captureMode: .singleMic, languageMode: .english,
            speakers: [
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Pooja", totalSpeakingSeconds: 10, turnCount: 1, wordCount: 4, embedding: [1, 0, 0, 0]),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Speaker 2", totalSpeakingSeconds: 8, turnCount: 1, wordCount: 3, embedding: [0, 0, 1, 0]),
            ],
            segments: [
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Pooja", start: 0, end: 5, text: "First part"),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Speaker 2", start: 5, end: 10, text: "Second part"),
            ]
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)
        let merged = try XCTUnwrap(
            try MeetingStore.renameSpeaker(id: created.id, speakerId: "SPEAKER_01", displayName: "Pooja", root: root)
        )
        XCTAssertEqual(merged.speakers.count, 1)
        XCTAssertEqual(merged.speakers.first?.totalSpeakingSeconds, 18)
        XCTAssertEqual(merged.segments.map(\.speakerId), ["SPEAKER_00", "SPEAKER_00"])
        XCTAssertEqual(merged.segments.map(\.speakerLabel), ["Pooja", "Pooja"])
    }

    func testHistorySingleEntryDelete() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-history-del-\(UUID().uuidString.prefix(8)).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        History.append(text: "First note", raw: nil, audioSeconds: 1.0, transcribeMs: 40, delivery: "pasted", to: url)
        History.append(text: "Secret password", raw: nil, audioSeconds: 1.0, transcribeMs: 40, delivery: "pasted", to: url)
        History.append(text: "Third note", raw: nil, audioSeconds: 1.0, transcribeMs: 40, delivery: "pasted", to: url)

        let before = History.entries(limit: 10, from: url)
        XCTAssertEqual(before.count, 3)
        let secret = try XCTUnwrap(before.first { $0.text == "Secret password" })
        History.delete(secret, at: url)
        let after = History.entries(limit: 10, from: url)
        XCTAssertEqual(after.map(\.text), ["Third note", "First note"])
    }

    func testMeetingRecorderPauseWhenIdleIsNoOp() {
        let recorder = MeetingRecorder()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isPaused)
        recorder.setPaused(true)
        XCTAssertFalse(recorder.isPaused)
        XCTAssertEqual(recorder.elapsedSeconds, 0)
    }

    func testMeetingHUDExpandClampsInsideVisibleScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Compact chip sitting near the bottom-right corner; expanding downward must clamp inside screen.
        let expandedOrigin = NSPoint(x: 1120, y: -150)
        let clamped = MeetingHUD.clampedOrigin(
            expandedOrigin,
            panelSize: MeetingHUD.expandedPanelSize,
            visibleFrames: [screen]
        )
        XCTAssertGreaterThanOrEqual(clamped.y, screen.minY)
        XCTAssertLessThanOrEqual(clamped.x + MeetingHUD.expandedPanelSize.width, screen.maxX)

        // Chip parked flush on the left edge stays pinned to the left edge when expanding & collapsing notes.
        let leftCompact = NSRect(origin: NSPoint(x: 0, y: 700), size: MeetingHUD.compactPanelSize)
        let leftExpandedOrigin = MeetingHUD.anchoredOrigin(
            from: leftCompact, to: MeetingHUD.expandedPanelSize, visibleFrames: [screen])
        XCTAssertEqual(leftExpandedOrigin.x, 0)
        let leftCollapsedOrigin = MeetingHUD.anchoredOrigin(
            from: NSRect(origin: leftExpandedOrigin, size: MeetingHUD.expandedPanelSize),
            to: MeetingHUD.compactPanelSize,
            visibleFrames: [screen])
        XCTAssertEqual(leftCollapsedOrigin.x, 0)

        // Chip parked flush on the right edge stays pinned to the right edge when expanding & collapsing.
        let rightCompact = NSRect(
            origin: NSPoint(x: screen.maxX - MeetingHUD.compactPanelSize.width, y: 700),
            size: MeetingHUD.compactPanelSize)
        let rightExpandedOrigin = MeetingHUD.anchoredOrigin(
            from: rightCompact, to: MeetingHUD.expandedPanelSize, visibleFrames: [screen])
        XCTAssertEqual(rightExpandedOrigin.x, screen.maxX - MeetingHUD.expandedPanelSize.width)
    }

    func testEmptyMeetingDetectionAndDiscard() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-empty-meeting-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Silent Test", captureMode: .singleMic, languageMode: .auto, root: root)
        let emptyDoc = MeetingTranscriptDocument(
            id: created.id, title: created.title, createdAt: created.createdAt,
            status: .completed, captureMode: .singleMic, languageMode: .auto,
            speakers: [], segments: []
        )
        XCTAssertTrue(MeetingStore.isEmptySession(emptyDoc, in: created.directory))
        XCTAssertFalse(MeetingStore.isEmptySession(emptyDoc, in: created.directory, inMemoryNotes: "Action item"))

        MeetingStore.saveNotes("My call notes", in: created.directory)
        XCTAssertFalse(MeetingStore.isEmptySession(emptyDoc, in: created.directory))

        let spokenDoc = MeetingTranscriptDocument(
            id: created.id, title: created.title, createdAt: created.createdAt,
            status: .completed, captureMode: .singleMic, languageMode: .auto,
            speakers: [MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", totalSpeakingSeconds: 2, turnCount: 1, wordCount: 2)],
            segments: [MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 0, end: 2, text: "Hello world")]
        )
        MeetingStore.saveNotes("", in: created.directory)
        XCTAssertFalse(MeetingStore.isEmptySession(spokenDoc, in: created.directory))

        MeetingStore.discardSessionDirectory(created.directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.directory.path))
    }

    func testPlaybackAudioGenerationAndSynchronizedHighlighting() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-audio-play-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Audio Playback Test", captureMode: .dualChannel, languageMode: .english, root: root)
        // Generate 1 second of distinct sine tones on mic & sys channels.
        let sr = 16_000
        let mic: [Float] = (0..<sr).map { Float(sin(2.0 * .pi * 440.0 * Double($0) / Double(sr))) * 0.4 }
        let sys: [Float] = (0..<sr).map { Float(sin(2.0 * .pi * 880.0 * Double($0) / Double(sr))) * 0.4 }
        let micWav = try PCM16WAVFile(creating: created.directory.appendingPathComponent("mic/000000.wav"), sampleRate: sr)
        try micWav.append(floats: mic)
        micWav.close(sync: true)
        let sysWav = try PCM16WAVFile(creating: created.directory.appendingPathComponent("sys/000000.wav"), sampleRate: sr)
        try sysWav.append(floats: sys)
        sysWav.close(sync: true)

        let audioURL = try XCTUnwrap(MeetingStore.ensurePlaybackAudio(in: created.directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertTrue(audioURL.lastPathComponent == "audio.m4a" || audioURL.lastPathComponent == "audio.wav")

        // Repeated call returns cached file immediately.
        XCTAssertEqual(MeetingStore.ensurePlaybackAudio(in: created.directory), audioURL)

        // Real audio RMS waveform envelope extraction (both from samples and from cached .m4a/.wav).
        let sampleBins = MeetingAudioPlayer.computeWaveformEnvelope(samples: mic, binCount: 64)
        XCTAssertEqual(sampleBins.count, 64)
        XCTAssertTrue(sampleBins.allSatisfy { $0 >= 0 && $0 <= 1.0 })
        XCTAssertGreaterThan(sampleBins.max() ?? 0, 0.5)

        let fileBins = MeetingAudioPlayer.computeWaveformEnvelope(from: audioURL, binCount: 64)
        XCTAssertEqual(fileBins.count, 64)
        XCTAssertGreaterThan(fileBins.max() ?? 0, 0.5)

        // Synchronized segment & word matching tests.
        let words = [
            MeetingWord(text: "Hello", start: 0.2, end: 0.6, speakerId: "YOU"),
            MeetingWord(text: "everyone", start: 0.7, end: 1.3, speakerId: "YOU"),
            MeetingWord(text: "today", start: 1.4, end: 1.9, speakerId: "YOU"),
        ]
        let seg1 = MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0.2, end: 1.9, text: "Hello everyone today", words: words)
        let seg2 = MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Pooja", start: 2.5, end: 4.0, text: "Great to be here", words: [])
        XCTAssertEqual(MeetingAudioPlayer.activeSegmentID(in: [seg1, seg2], at: 1.0), seg1.id)
        XCTAssertEqual(MeetingAudioPlayer.activeSegmentID(in: [seg1, seg2], at: 3.1), seg2.id)
        XCTAssertNil(MeetingAudioPlayer.activeSegmentID(in: [seg1, seg2], at: 2.2))

        XCTAssertEqual(MeetingAudioPlayer.activeWordIndex(in: words, at: 0.35), 0)
        XCTAssertEqual(MeetingAudioPlayer.activeWordIndex(in: words, at: 1.0), 1)
        XCTAssertEqual(MeetingAudioPlayer.activeWordIndex(in: words, at: 1.6), 2)
    }

    func testResumeExistingMeetingInspectionAlignmentAndPlaybackRegeneration() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-resume-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Original Sync", captureMode: .dualChannel, languageMode: .auto, root: root)
        MeetingStore.saveTitleOverride("IMAI Daily Call", in: created.directory)
        MeetingStore.saveNotes("- Action item 1", in: created.directory)

        let sr = 16_000
        let micDir = created.directory.appendingPathComponent("mic", isDirectory: true)
        let sysDir = created.directory.appendingPathComponent("sys", isDirectory: true)

        // Write 2 chunks on sys (1.5 s total) and 1 chunk on mic (1.0 s total) to simulate slight drift.
        let mic0 = try PCM16WAVFile(creating: micDir.appendingPathComponent("000000.wav"), sampleRate: sr)
        try mic0.append(floats: [Float](repeating: 0.2, count: sr))
        mic0.close(sync: true)

        let sys0 = try PCM16WAVFile(creating: sysDir.appendingPathComponent("000000.wav"), sampleRate: sr)
        try sys0.append(floats: [Float](repeating: 0.15, count: sr))
        sys0.close(sync: true)
        let sys1 = try PCM16WAVFile(creating: sysDir.appendingPathComponent("000001.wav"), sampleRate: sr)
        try sys1.append(floats: [Float](repeating: 0.15, count: sr / 2))
        sys1.close(sync: true)

        // Generate initial playback audio (1.5 s).
        let firstAudio = try XCTUnwrap(MeetingStore.ensurePlaybackAudio(in: created.directory))
        let firstSize = ((try? FileManager.default.attributesOfItem(atPath: firstAudio.path)[.size]) as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(firstSize, 256)

        // Save a finalized transcript with a speaker rename to verify resume loads existing turns.
        let doc = MeetingTranscriptDocument(
            id: created.id,
            title: "IMAI Daily Call",
            createdAt: "2026-12-07T01:30:00Z",
            endedAt: "2026-12-07T01:31:30Z",
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1")],
            segments: [MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 0.2, end: 1.2, text: "Hello Raj")],
            speakerRenames: ["SPEAKER_00": "Syed"]
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)

        let info = try MeetingStore.inspectSessionForResume(in: created.directory)
        XCTAssertEqual(info.id, created.id)
        XCTAssertEqual(info.title, "IMAI Daily Call")
        XCTAssertEqual(info.captureMode, .dualChannel)
        XCTAssertEqual(info.micNextChunkIndex, 1)
        XCTAssertEqual(info.sysNextChunkIndex, 2)
        XCTAssertEqual(info.micExistingFrames, Int64(sr))
        XCTAssertEqual(info.sysExistingFrames, Int64(sr + sr / 2))
        XCTAssertEqual(info.baseFrames, Int64(sr + sr / 2))
        XCTAssertEqual(info.baseSeconds, 1.5, accuracy: 0.001)
        XCTAssertEqual(info.existingNotes, "- Action item 1")
        XCTAssertEqual(info.existingSegments.count, 1)
        XCTAssertEqual(info.existingSegments.first?.speakerLabel, "Syed")

        // Simulate resumed ChannelWriters aligning mic to sys (padding 0.5 s) then appending 1.0 s more on both.
        let micWriter = MeetingRecorder.ChannelWriter(
            channel: .mic, directory: micDir,
            startingChunkIndex: info.micNextChunkIndex,
            existingSamples: info.micExistingFrames,
            lastAnchorSessionSec: info.baseSeconds - 1.0)
        let sysWriter = MeetingRecorder.ChannelWriter(
            channel: .system, directory: sysDir,
            startingChunkIndex: info.sysNextChunkIndex,
            existingSamples: info.sysExistingFrames,
            lastAnchorSessionSec: info.baseSeconds - 1.0)

        try micWriter.appendPreRollSilence(frames: Int(info.baseFrames - info.micExistingFrames), sessionDir: created.directory)
        let extraAudio = (0..<sr).map { Float(sin(2.0 * .pi * 520.0 * Double($0) / Double(sr))) * 0.35 }
        try micWriter.append(samples16k: extraAudio, firstHostTime: 1000, anchorSessionSeconds: 1.5, sessionDir: created.directory)
        try sysWriter.append(samples16k: extraAudio, firstHostTime: 1000, anchorSessionSeconds: 1.5, sessionDir: created.directory)
        try micWriter.rotateChunk(sessionDir: created.directory)
        try sysWriter.rotateChunk(sessionDir: created.directory)

        // Prior chunks must remain untouched and new chunks must align to exact equal total length (2.5 s).
        XCTAssertTrue(FileManager.default.fileExists(atPath: micDir.appendingPathComponent("000001.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sysDir.appendingPathComponent("000002.wav").path))
        let combinedMic = try PCM16WAVFile.loadChunksDirectly(in: micDir)
        let combinedSys = try PCM16WAVFile.loadChunksDirectly(in: sysDir)
        XCTAssertEqual(combinedMic.count, sr * 2 + sr / 2)
        XCTAssertEqual(combinedSys.count, sr * 2 + sr / 2)

        // Regenerating playback audio produces a fresh, larger file covering the full 2.5 s recording.
        let updatedAudio = try XCTUnwrap(
            MeetingStore.ensurePlaybackAudio(
                in: created.directory, micSamples: combinedMic, sysSamples: combinedSys, forceRegenerate: true))
        let updatedSize = ((try? FileManager.default.attributesOfItem(atPath: updatedAudio.path)[.size]) as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(updatedSize, firstSize)
    }

    func testMeetingTitleLosesQuotesAndMarkdownWhereverTheyAre() {
        // The same list as in the iPhone's `testAModelsAnswerIsCleaned`.
        for (raw, title) in [
            (#"Roadmap "Q4" Review"#, "Roadmap Q4 Review"),
            ("Q4 **Roadmap** Review", "Q4 Roadmap Review"),
            ("Roadmap “Q4” Review", "Roadmap Q4 Review"),
            ("Roadmap 'Q4' Review", "Roadmap Q4 Review"),
            ("Roadmap ‘Q4 Plan’ Review", "Roadmap Q4 Plan Review"),
            ("Fix `parseTitle` Crash", "Fix parseTitle Crash"),
            ("Q4 __Roadmap__ *Budget* ~~Old~~ _Review_", "Q4 Roadmap Budget Old Review"),
            ("***Q4*** Roadmap ** Review", "Q4 Roadmap Review"),
            ("Q4 [Roadmap](https://example.com/a_(b)?q=1) Review", "Q4 Roadmap Review"),
            ("[**Roadmap** Review](https://example.com)", "Roadmap Review"),
            ("Roadmap Review [Notes](https://exam", "Roadmap Review Notes"),
            ("**Title:** ## \"Q4\" Roadmap ##", "Q4 Roadmap"),
            ("O'Brien's Budget Review", "O'Brien's Budget Review"),
            ("Don’t Ship O’Brien’s Build", "Don’t Ship O’Brien’s Build"),
            ("'Don't Ship' Decision", "Don't Ship Decision"),
            ("Users' Feedback Review", "Users' Feedback Review"),
            ("Rock 'n' Roll Playlist", "Rock 'n' Roll Playlist"),
            ("Rename user_id Column", "Rename user_id Column"),
            ("Fix C# Issue #42", "Fix C# Issue #42"),
            ("Budget [Draft] Review (Q4)", "Budget [Draft] Review (Q4)"),
            ("Q4 [outer [inner [deep]]](https://x) Review", "Q4 outer [inner [deep]] Review"),
            ("Q4 [a [b](https://x/(1)) c](https://y/((2))) Review", "Q4 a b c Review"),
            ("Q4 ![Roadmap [v2]](https://x [y) Review", "Q4 Roadmap [v2] Review"),
            ("Q4 Roadmap \\", "Q4 Roadmap"),
            (#"\"Q4\" \*Roadmap\* \[Review\](https://x)"#, "Q4 Roadmap Review"),
            (#"Fix AC\DC \ Playback"#, "Fix AC DC Playback"),
            ("\u{1B}Q4\u{200B} Road\u{200D}map\u{FEFF} \u{202E}Review\u{2066}\u{07}", "Q4 Road map Review"),
            ("> – Release Planning_", "Release Planning"),
        ] {
            XCTAssertEqual(MeetingTitleGenerator.sanitizeTitle(raw), title, raw)
            XCTAssertEqual(MeetingTitleGenerator.sanitizeTitle(title), title, "cleaning it again changes nothing")
        }
        // Any depth, and in no time: a pattern would go over these again and again.
        let depth = 20_000
        let deep = String(repeating: "[", count: depth) + "Roadmap" + String(repeating: "](x)", count: depth)
        XCTAssertEqual(MeetingTitleGenerator.sanitizeTitle("Q4 " + deep + " Review"), "Q4 Roadmap Review")
        let started = Date()
        for hostile in ["[", "[a](", "[](", "](", "\\", "![", "[a](b", "(", "[a]"] {
            _ = MeetingTitleGenerator.sanitizeTitle("Q4 " + String(repeating: hostile, count: depth) + " Review")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        for value in [0x1B, 0x07, 0x7F, 0x9B, 0xAD, 0x200B, 0x200C, 0x200D, 0x200E, 0x202A, 0x202E, 0x2060, 0x2066, 0x2069, 0xFEFF] {
            let hidden = String(Unicode.Scalar(UInt32(value))!)
            XCTAssertEqual(MeetingTitleGenerator.sanitizeTitle("\(hidden)Q4\(hidden) Roadmap\(hidden)"), "Q4 Roadmap", String(value, radix: 16))
        }
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("Meeting **Summary**"))
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("Meeting\u{200B}\u{1B}"))
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("[](https://example.com) \"\""))
    }

    /// Yap for iPhone and Yap for Mac clean a title by the same code, which neither can import
    /// from the other.
    func testAMeetingTitleIsCleanedByTheSameRulesOnIPhoneAndMac() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let rules = try [
            "ios/YapCore/Sources/YapCore/YapMeetingTitle.swift", "native/Sources/yap-helper/Meeting/MeetingTitleGenerator.swift",
        ].map { path -> Substring in
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let start = try XCTUnwrap(source.range(of: "// MARK: - Characters and Markdown (the same"), path)
            let end = try XCTUnwrap(source.range(of: "// MARK: End of what is the same"), path)
            return source[start.lowerBound..<end.lowerBound]
        }
        XCTAssertTrue(rules[0].contains("func withoutLinks") && rules[0].contains("func oneLine"))
        XCTAssertTrue(rules[0] == rules[1], "change both, or neither")
    }

    func testMeetingTitleGeneratorDefaultCheckSanitizerAndExcerpt() throws {
        // Default vs custom title detection.
        XCTAssertTrue(MeetingTitleGenerator.isDefaultTitle(MeetingFormatting.defaultTitle()))
        XCTAssertTrue(MeetingTitleGenerator.isDefaultTitle("Meeting — Dec 7, 7:01 AM"))
        XCTAssertTrue(MeetingTitleGenerator.isDefaultTitle(""))
        XCTAssertFalse(MeetingTitleGenerator.isDefaultTitle("IMAI Daily Call"))
        XCTAssertFalse(MeetingTitleGenerator.isDefaultTitle("Desktop App Release Sync"))

        // Sanitizer cleans formatting artifacts and rejects generic / drift responses.
        XCTAssertEqual(
            MeetingTitleGenerator.sanitizeTitle("Title: \"Desktop App Crash Fix & Release.\"\nExtra explanation"),
            "Desktop App Crash Fix & Release"
        )
        XCTAssertEqual(
            MeetingTitleGenerator.sanitizeTitle("## **Q3 Budget Deck Review**"),
            "Q3 Budget Deck Review"
        )
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("Meeting Summary"))
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("Team Discussion"))
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("Sure, here is a title for your meeting."))
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("Meeting — Dec 7, 7:01 AM"))
        XCTAssertNil(MeetingTitleGenerator.sanitizeTitle("OneWord"))

        // Short meeting (< 12 words) skips title generation.
        let tinyDoc = MeetingTranscriptDocument(
            id: "tiny", title: "Meeting — Dec 7, 7:01 AM",
            createdAt: "2026-12-07T01:30:00Z", status: .completed,
            captureMode: .dualChannel, languageMode: .auto,
            speakers: [],
            segments: [MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 1, text: "Hello there")]
        )
        XCTAssertNil(MeetingTitleGenerator.buildContextExcerpt(doc: tinyDoc, notes: ""))

        // Long meeting samples opening, middle, and closing within budget and preserves notes + renamed speakers.
        var longSegs: [MeetingSegment] = []
        for i in 0..<40 {
            let text = "Segment \(i) discussing desktop audio capture architecture, diarization latency, and release packaging checklist."
            longSegs.append(MeetingSegment(
                speakerId: i % 2 == 0 ? "YOU" : "SPEAKER_00",
                speakerLabel: i % 2 == 0 ? "You" : "Speaker 1",
                start: Double(i * 10), end: Double(i * 10 + 8), text: text))
        }
        let longDoc = MeetingTranscriptDocument(
            id: "long", title: "Meeting — Dec 7, 7:01 AM",
            createdAt: "2026-12-07T01:30:00Z", status: .completed,
            captureMode: .dualChannel, languageMode: .auto,
            speakers: [MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1")],
            segments: longSegs,
            speakerRenames: ["SPEAKER_00": "Syed"]
        )
        let excerpt = try XCTUnwrap(
            MeetingTitleGenerator.buildContextExcerpt(doc: longDoc, notes: "- Ship v0.1.14 DMG today", maxChars: 1_200))
        XCTAssertTrue(excerpt.contains("Notes:\n- Ship v0.1.14 DMG today"))
        XCTAssertTrue(excerpt.contains("Syed:"))
        XCTAssertTrue(excerpt.contains("Segment 0"))
        XCTAssertTrue(excerpt.contains("Segment 39"))
        XCTAssertTrue(excerpt.contains("[...]"))

        // renameTitle persists title.txt so auto-generated and manual titles survive re-transcribe.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-title-persist-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let created = try MeetingStore.createSession(title: nil, captureMode: .singleMic, languageMode: .auto, root: root)
        try MeetingStore.saveTranscript(longDoc, in: created.directory)
        let renamed = try XCTUnwrap(MeetingStore.renameTitle(id: created.id, title: "Desktop Audio Release Sync", root: root))
        XCTAssertEqual(renamed.title, "Desktop Audio Release Sync")
        XCTAssertEqual(MeetingStore.loadTitleOverride(in: created.directory), "Desktop Audio Release Sync")
    }

    func testSpeakerProfileCustomColorPersistenceUpdateAndReset() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-spk-color-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(SpeakerVoiceprintStore.normalizedHex("38bd80"), "#38BD80")
        XCTAssertEqual(SpeakerVoiceprintStore.normalizedHex(" #4794f5 "), "#4794F5")
        XCTAssertNil(SpeakerVoiceprintStore.normalizedHex("not-a-color"))
        XCTAssertNil(SpeakerVoiceprintStore.normalizedHex(""))

        // Create profile with custom color and verify persistence across load().
        let created = SpeakerVoiceprintStore.ensureProfile(
            name: "Syed", role: "Engineering", notes: nil, colorHex: "#38bd80", root: root)
        XCTAssertEqual(created.first(where: { $0.name == "Syed" })?.colorHex, "#38BD80")

        // Update color to a new hex value.
        let updated = SpeakerVoiceprintStore.updateProfile(
            oldName: "Syed", newName: "Syed", role: "Engineering", notes: nil,
            colorHex: "#AD75F0", updateColor: true, propagateToMeetings: false, root: root)
        XCTAssertEqual(updated.first(where: { $0.name == "Syed" })?.colorHex, "#AD75F0")

        // Reset color back to Auto (nil).
        let reset = SpeakerVoiceprintStore.updateProfile(
            oldName: "Syed", newName: "Syed", role: "Engineering", notes: nil,
            colorHex: nil, updateColor: true, propagateToMeetings: false, root: root)
        XCTAssertNil(reset.first(where: { $0.name == "Syed" })?.colorHex)

        // Color <-> hex conversion round-trip.
        let swiftColor = try XCTUnwrap(HomeNotetakerView.color(fromHex: "#4794F5"))
        XCTAssertEqual(HomeNotetakerView.hexString(from: swiftColor), "#4794F5")
    }

    func testSoundEventFilteringMergingAndLiveCoreMLDetection() throws {
        // 1) Pure rule mapping, speech suppression, merging, and cross-channel deduplication.
        let labels = ["Speech", "Giggle", "Chuckle", "Computer keyboard", "Fireworks"]
        let probs: [Float] = [0.95, 0.42, 0.25, 0.36, 0.61]
        let hits = MeetingSoundEventDetector.extractWindowEvents(probs: probs, labels: labels, start: 1.0, end: 3.55)
        XCTAssertFalse(hits.contains { $0.label == "Speech" })
        // Top 2 distinct non-speech events kept: Fireworks (0.61) and Laughter (0.42 from Giggle).
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[0].label, "Fireworks")
        XCTAssertEqual(hits[1].label, "Laughter")

        let merged = MeetingSoundEventDetector.mergeWindowHits(
            [
                (label: "Laughter", category: "reaction", start: 1.0, end: 3.5, confidence: 0.42),
                (label: "Laughter", category: "reaction", start: 2.3, end: 4.8, confidence: 0.78),
                (label: "Laughter", category: "reaction", start: 12.0, end: 14.5, confidence: 0.55),
            ],
            channel: .system
        )
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].start, 1.0, accuracy: 0.01)
        XCTAssertEqual(merged[0].end, 4.8, accuracy: 0.01)
        XCTAssertEqual(merged[0].confidence, 0.78, accuracy: 0.001)
        XCTAssertEqual(merged[1].start, 12.0, accuracy: 0.01)

        let deduped = MeetingSoundEventDetector.deduplicateAcrossChannels([
            MeetingSoundEvent(label: "Applause", category: "reaction", start: 5.0, end: 8.0, confidence: 0.82, channel: .system),
            MeetingSoundEvent(label: "Applause", category: "reaction", start: 5.2, end: 7.9, confidence: 0.44, channel: .mic),
        ])
        XCTAssertEqual(deduped.count, 1)
        XCTAssertEqual(deduped[0].channel, .system)

        // 2) Live Core ML CED-Tiny inference check (when YapSoundTagger.mlmodelc is present).
        if MeetingSoundEventDetector.shared.isAvailable {
            let sr = 16_000
            let silence = [Float](repeating: 0, count: sr * 3)
            XCTAssertTrue(MeetingSoundEventDetector.shared.detect(samples16k: silence, channel: .mic).isEmpty)

            // Rich harmonic piano-like C-major arpeggio / chord should run cleanly and detect music/sound.
            let freqs: [Double] = [261.63, 329.63, 392.00, 523.25, 659.25]
            let musicSamples: [Float] = (0..<(sr * 3)).map { i in
                let t = Double(i) / Double(sr)
                let env = Float(exp(-0.6 * (t.truncatingRemainder(dividingBy: 0.75))))
                var sum: Float = 0
                for (k, f) in freqs.enumerated() {
                    sum += Float(sin(2.0 * .pi * f * t)) * (0.22 / Float(k + 1))
                }
                return sum * env
            }
            let detected = MeetingSoundEventDetector.shared.detect(samples16k: musicSamples, channel: .mixed)
            XCTAssertTrue(detected.allSatisfy { $0.label != "Speech" })
        }
    }

    func testMeetingLibraryFullTextSearchAcrossTitleSpeakersTranscriptNotesAndSounds() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-search-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(
            title: "Weekly Product Sync", captureMode: .dualChannel, languageMode: .auto, root: root)
        MeetingStore.saveNotes("Follow up on notarized DMG distribution", in: created.directory)

        let doc = MeetingTranscriptDocument(
            id: created.id,
            title: "Weekly Product Sync",
            createdAt: "2026-12-07T02:00:00Z",
            endedAt: "2026-12-07T02:15:00Z",
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1"),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 4, text: "Let's review the multitrack waveform design."),
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 5, end: 11, text: "The diarization pipeline looks solid after fixing the bleed gate."),
            ],
            soundEvents: [
                MeetingSoundEvent(label: "Keyboard typing", category: "workspace", start: 6.0, end: 9.0, confidence: 0.72, channel: .mic),
                MeetingSoundEvent(label: "Laughter", category: "reaction", start: 10.0, end: 12.0, confidence: 0.81, channel: .system),
            ],
            speakerRenames: ["SPEAKER_00": "Syed"]
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)

        let sessions = MeetingStore.listSessions(root: root)
        let rec = try XCTUnwrap(sessions.first)
        XCTAssertTrue(rec.speakerNames.contains("Syed"))
        XCTAssertTrue(rec.soundLabels.contains("Keyboard typing"))

        // Search by title
        XCTAssertNotNil(MeetingStore.searchMatch(query: "Product Sync", in: rec))
        // Search by speaker name -> shows Speaker badge
        let speakerMatch = try XCTUnwrap(MeetingStore.searchMatch(query: "syed", in: rec))
        XCTAssertEqual(speakerMatch.badge, "Speaker: Syed")
        // Search by deep transcript text -> shows snippet
        let transcriptMatch = try XCTUnwrap(MeetingStore.searchMatch(query: "bleed gate", in: rec))
        XCTAssertTrue(transcriptMatch.snippet?.localizedCaseInsensitiveContains("bleed gate") == true)
        // Search by notes text
        XCTAssertNotNil(MeetingStore.searchMatch(query: "notarized DMG", in: rec))
        // Search by detected sound event -> shows Sound badge
        let soundMatch = try XCTUnwrap(MeetingStore.searchMatch(query: "keyboard", in: rec))
        XCTAssertEqual(soundMatch.badge, "Sound: Keyboard typing")
        // Cross-field multi-term query (speaker + transcript word)
        XCTAssertNotNil(MeetingStore.searchMatch(query: "Syed multitrack", in: rec))
        // Unrelated query does not match
        XCTAssertNil(MeetingStore.searchMatch(query: "kubernetes deployment", in: rec))
    }

    func testQuietMicAutoGainNormalizationRecoversLocalSpeechWithoutAmplifyingFlatNoise() {
        let sr = 16_000
        let total = sr * 6 // 6 seconds

        // 1) Quiet call-AGC mic (~-55 dB speech, -70 dB room noise) with loud remote speaker bleed on sys.
        var quietMic = [Float](repeating: 0, count: total)
        var loudSys = [Float](repeating: 0, count: total)
        for i in 0..<total {
            let t = Double(i) / Double(sr)
            // Tiny ambient room floor (~0.00035 RMS)
            let floor = Float(sin(2.0 * .pi * 120.0 * t)) * 0.00045
            if t >= 0.5 && t < 2.5 {
                // Remote speaker active on sys (0.12 RMS) + 1.5% bleed into quiet mic (~0.0018 RMS)
                let remote = Float(sin(2.0 * .pi * 320.0 * t)) * 0.16
                loudSys[i] = remote
                quietMic[i] = floor + remote * 0.015
            } else if t >= 3.2 && t < 5.0 {
                // Local speaker ("You") speaking quietly (~0.0018 RMS, peak ~0.004) while sys is silent
                let local = Float(sin(2.0 * .pi * 440.0 * t)) * 0.0035
                quietMic[i] = floor + local
            } else {
                quietMic[i] = floor
            }
        }

        // Before normalization, hardcoded 0.008 RMS floor misses all local speech.
        let rawGate = MeetingBleedGate.analyze(mic: quietMic, system: loudSys)
        XCTAssertTrue(rawGate.localSpeechRegions.isEmpty)

        // After SNR-gated normalization, mic is boosted cleanly and MeetingBleedGate recovers "You"
        // around 3.2–5.0s while still suppressing remote speaker bleed at 0.5–2.5s!
        let (normMic, gain) = MeetingBleedGate.normalizeQuietMicIfNeeded(quietMic)
        XCTAssertGreaterThan(gain, 5.0)
        XCTAssertLessThanOrEqual(gain, 25.0)

        let gate = MeetingBleedGate.analyze(mic: normMic, system: loudSys)
        XCTAssertFalse(gate.localSpeechRegions.isEmpty, "Normalized quiet mic must recover local speech turns")
        XCTAssertTrue(
            gate.localSpeechRegions.contains { $0.startSeconds <= 3.6 && $0.endSeconds >= 4.6 },
            "Expected local speech region covering 3.2–5.0s, got \(gate.localSpeechRegions)"
        )

        // 2) Flat steady noise (no speech dynamic range) must NOT be boosted.
        let flatNoise: [Float] = (0..<total).map { i in
            Float(sin(2.0 * .pi * 180.0 * Double(i) / Double(sr))) * 0.004
        }
        let (_, flatGain) = MeetingBleedGate.normalizeQuietMicIfNeeded(flatNoise)
        XCTAssertEqual(flatGain, 1.0, accuracy: 0.001)

        // 3) Normal loud mic (>= 0.04 p95 RMS) must remain untouched.
        let loudMic: [Float] = (0..<total).map { i in
            let t = Double(i) / Double(sr)
            return t >= 1.0 && t < 3.0 ? Float(sin(2.0 * .pi * 440.0 * t)) * 0.15 : 0.001
        }
        let (_, loudGain) = MeetingBleedGate.normalizeQuietMicIfNeeded(loudMic)
        XCTAssertEqual(loudGain, 1.0, accuracy: 0.001)
    }
}
