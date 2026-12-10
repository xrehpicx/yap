import AVFoundation
import CoreML
import XCTest

@testable import yap_helper

final class MeetingFinalizeSpeedupTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String = "finalize-speedup") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    /// Deterministic low-level room noise floor so `rollingNoiseFloor` has realistic quiet frames.
    private func roomFloor(count: Int, amplitude: Float = 0.0015) -> [Float] {
        (0..<count).map { i in
            let x = sinf(Float(i) * 1.13 + 0.7) * cosf(Float(i) * 0.41)
            return x * amplitude
        }
    }
    /// Synthesizes deterministic speech-like tone burst inside the 300-3400 Hz voice band.
    private func tone(duration: Double, frequency: Double = 600, amplitude: Float = 0.2, sampleRate: Int = 16_000) -> [Float] {
        let n = Int((duration * Double(sampleRate)).rounded())
        return (0..<n).map { i in
            amplitude * sinf(2 * .pi * Float(frequency) * Float(i) / Float(sampleRate))
        }
    }

    // MARK: - Q1: Nemotron3 Offline Compute Units Guard

    func testNemotronOfflineNeverUsesNeuralEngine() {
        XCTAssertEqual(
            MeetingDiarizerRunner.effectiveNemotronOfflineComputeUnits(for: .cpuAndNeuralEngine),
            .cpuAndGPU,
            "Nemotron3Config.offline (chunkLen=340) must route to .cpuAndGPU to avoid ANECompilerService cliff"
        )
        XCTAssertEqual(
            MeetingDiarizerRunner.effectiveNemotronOfflineComputeUnits(for: .all),
            .cpuAndGPU
        )
        XCTAssertEqual(
            MeetingDiarizerRunner.effectiveNemotronOfflineComputeUnits(for: .cpuAndGPU),
            .cpuAndGPU
        )
        XCTAssertEqual(
            MeetingDiarizerRunner.effectiveNemotronOfflineComputeUnits(for: .cpuOnly),
            .cpuOnly
        )
    }

    // MARK: - Q7: Energy-Based 10 ms Speech Mask (+-1 s Padding)

    func testNemotronSpeechMaskPadsSpeechAndSkipsSilence() {
        let sr = 16_000
        // 10 s total: [0..3 s] silence, [3..4 s] speech, [4..10 s] silence.
        var audio = [Float](repeating: 0, count: 10 * sr)
        let burst = tone(duration: 1.0, frequency: 240, amplitude: 0.15)
        for i in 0..<burst.count {
            audio[3 * sr + i] = burst[i]
        }

        let mask = MeetingDiarizerRunner.buildNemotronSpeechMask(audio, thresholdRMS: 0.0045, padSeconds: 1.0)
        XCTAssertEqual(mask.count, 1000, "10 s @ 10 ms/frame = 1000 frames")

        // [0..1.90 s] must be silent (false)
        XCTAssertFalse(mask[0..<190].contains(true), "frames before speech - 1.0 s should be false")
        // [2.05..4.95 s] must be active (true due to +-1.0 s pad around [3.0..4.0 s])
        XCTAssertTrue(mask[205..<495].allSatisfy { $0 }, "speech + +-1.0 s pad should all be true")
        // [5.10..10.0 s] must be silent (false)
        XCTAssertFalse(mask[510..<1000].contains(true), "frames after speech + 1.0 s should be false")

        // All-silence audio yields all false.
        let silent = [Float](repeating: 0, count: 5 * sr)
        let silentMask = MeetingDiarizerRunner.buildNemotronSpeechMask(silent)
        XCTAssertEqual(silentMask.count, 500)
        XCTAssertFalse(silentMask.contains(true))

        // Speed check: 10 minutes of audio should mask in < 200 ms.
        let tenMin = [Float](repeating: 0, count: 10 * 60 * sr)
        let t0 = Date()
        let bigMask = MeetingDiarizerRunner.buildNemotronSpeechMask(tenMin)
        let elapsedMs = Date().timeIntervalSince(t0) * 1000
        XCTAssertEqual(bigMask.count, 60_000)
        XCTAssertLessThan(elapsedMs, 500.0, "10-min speechMask took \(elapsedMs) ms")
    }

    // MARK: - Q5: Packed <= 14.8 s CoreML ASR Batching + Exact Timestamp Remapping

    func testPackedASRBatcherPacksShortTurnsAndKeepsLongTurnsDirect() {
        let sr = 16_000
        // 10 short turns of 2.0 s each + 1 long turn of 18.0 s + 2 short turns of 2.0 s each.
        var turns: [MeetingASRBatchPacker.Turn] = []
        var cursor = 10.0
        for i in 0..<10 {
            turns.append(.init(turnIndex: i, origStart: cursor, audio: tone(duration: 2.0)))
            cursor += 5.0
        }
        turns.append(.init(turnIndex: 10, origStart: cursor, audio: tone(duration: 18.0)))
        cursor += 25.0
        for i in 11..<13 {
            turns.append(.init(turnIndex: i, origStart: cursor, audio: tone(duration: 2.0)))
            cursor += 5.0
        }

        let t0 = Date()
        let batches = MeetingASRBatchPacker.pack(turns: turns, sampleRate: sr, maxBatchSeconds: 14.8, gapSeconds: 0.35)
        let packMs = Date().timeIntervalSince(t0) * 1000

        // 2.0 s turns with 0.35 s gaps: 6 turns = 6*2.0 + 5*0.35 = 13.75 s <= 14.8 s (7th would be 16.1 s).
        // So 10 short turns pack into 2 batches (6 + 4), the 18 s turn is 1 direct batch, and last 2 pack into 1 batch => 4 batches total (down from 13!).
        XCTAssertEqual(batches.count, 4, "13 turns should pack into 4 batches")
        XCTAssertEqual(batches[0].entries.count, 6)
        XCTAssertLessThanOrEqual(Double(batches[0].audio.count) / Double(sr), 14.8 + 1e-6)
        XCTAssertEqual(batches[1].entries.count, 4)
        XCTAssertLessThanOrEqual(Double(batches[1].audio.count) / Double(sr), 14.8 + 1e-6)

        // Direct path for > 14.8 s turn.
        XCTAssertEqual(batches[2].entries.count, 1)
        XCTAssertEqual(batches[2].entries[0].turnIndex, 10)
        XCTAssertEqual(Double(batches[2].audio.count) / Double(sr), 18.0, accuracy: 1e-4)

        // Last 2 short turns.
        XCTAssertEqual(batches[3].entries.count, 2)
        XCTAssertLessThan(packMs, 50.0, "Packing 13 turns took \(packMs) ms")

        // Verify exact 0.35 s (5600 zero samples) digital silence separator between entries.
        let e0 = batches[0].entries[0]
        let e1 = batches[0].entries[1]
        XCTAssertEqual(e1.packedStart - e0.packedEnd, 0.35, accuracy: 1e-5)
        let gapStart = Int((e0.packedEnd * Double(sr)).rounded())
        let gapEnd = Int((e1.packedStart * Double(sr)).rounded())
        XCTAssertEqual(gapEnd - gapStart, 5_600)
        XCTAssertTrue(batches[0].audio[gapStart..<gapEnd].allSatisfy { $0 == 0 }, "Separator must be digital silence")
    }

    func testPackedASRBatcherRemapsWordTimestampsAndGapDriftAccurately() {
        let turns: [MeetingASRBatchPacker.Turn] = [
            .init(turnIndex: 0, origStart: 100.0, audio: tone(duration: 2.0)),
            .init(turnIndex: 1, origStart: 250.0, audio: tone(duration: 3.0)),
            .init(turnIndex: 2, origStart: 400.0, audio: tone(duration: 1.5)),
        ]
        let batches = MeetingASRBatchPacker.pack(turns: turns, sampleRate: 16_000, maxBatchSeconds: 14.8, gapSeconds: 0.35)
        XCTAssertEqual(batches.count, 1)
        let entries = batches[0].entries
        // Packed layout:
        // entry 0: [0.00, 2.00] -> orig [100.0, 102.0]
        // entry 1: [2.35, 5.35] -> orig [250.0, 253.0]
        // entry 2: [5.70, 7.20] -> orig [400.0, 401.5]

        let rawWords: [MeetingWord] = [
            MeetingWord(text: "hello", start: 0.20, end: 0.60, confidence: 1, speakerId: "YOU", channel: .mic),
            // Slight drift past end of entry 0 into silence gap (midpoint 2.05 is closer to entry 0 end 2.00 than entry 1 start 2.35)
            MeetingWord(text: "world", start: 1.95, end: 2.15, confidence: 1, speakerId: "YOU", channel: .mic),
            MeetingWord(text: "second", start: 2.85, end: 3.35, confidence: 1, speakerId: "YOU", channel: .mic),
            MeetingWord(text: "third", start: 6.00, end: 6.40, confidence: 1, speakerId: "YOU", channel: .mic),
        ]

        let remapped = MeetingASRBatchPacker.remapWords(rawWords, entries: entries)
        XCTAssertEqual(remapped.count, 4)

        XCTAssertEqual(remapped[0].turnIndex, 0)
        XCTAssertEqual(remapped[0].word.start, 100.20, accuracy: 1e-4)
        XCTAssertEqual(remapped[0].word.end, 100.60, accuracy: 1e-4)

        XCTAssertEqual(remapped[1].turnIndex, 0)
        XCTAssertEqual(remapped[1].word.start, 101.95, accuracy: 1e-4)
        XCTAssertEqual(remapped[1].word.end, 102.00, accuracy: 1e-4, "Clamped cleanly to turn duration")

        XCTAssertEqual(remapped[2].turnIndex, 1)
        XCTAssertEqual(remapped[2].word.start, 250.50, accuracy: 1e-4)
        XCTAssertEqual(remapped[2].word.end, 251.00, accuracy: 1e-4)

        XCTAssertEqual(remapped[3].turnIndex, 2)
        XCTAssertEqual(remapped[3].word.start, 400.30, accuracy: 1e-4)
        XCTAssertEqual(remapped[3].word.end, 400.70, accuracy: 1e-4)
    }

    func testMultiMicFusionUsesPackedBatchingWhenProviderSupportsIt() async throws {
        // 6 short turns (~1.4 s each) separated by 2.0 s silence on one room track -> should batch into 1 ASR call!
        let sr = 16_000
        let totalDur = 24.0
        var samples = roomFloor(count: Int(totalDur * Double(sr)))
        let burst = tone(duration: 1.4, frequency: 650, amplitude: 0.25)
        for k in 0..<6 {
            let startSample = Int((Double(k) * 3.8 + 0.5) * Double(sr))
            for i in 0..<burst.count where startSample + i < samples.count {
                samples[startSample + i] += burst[i]
            }
        }

        let track = MeetingFusionTrack.inMemory(id: "host", kind: .room, ownerDeviceId: "dev-host", displayName: "Host", samples: samples)
        let grid = try XCTUnwrap(MeetingMultiMicFusion.makeGrid(tracks: [track]))
        let analysis = MeetingMultiMicFusion.analyze(room: [track], system: [], grid: grid)
        XCTAssertEqual(analysis.room[0].regions.count, 6, "Should detect 6 separate turns")

        actor CountingPackedASR: MeetingASRProvider {
            var callCount = 0
            nonisolated var supportsPackedBatching: Bool { true }

            func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord] {
                callCount += 1
                // Emit one word per non-silent energy island inside the packed buffer.
                let (_, spans) = MeetingASRRunner.activeAudioSpans(request.audio, thresholdRMS: 0.02, mergeGapSeconds: 0.15, padSeconds: 0.0)
                return spans.enumerated().map { idx, sp in
                    let s = Double(sp.startSample) / 16_000.0
                    let e = Double(sp.endSample) / 16_000.0
                    let mid = 0.5 * (s + e)
                    return MeetingWord(
                        text: "turn\(idx)", start: max(s, mid - 0.15), end: min(e, mid + 0.15),
                        confidence: 1.0, speakerId: request.speakerId, channel: request.channel)
                }
            }
        }

        let asr = CountingPackedASR()
        var partialCount = 0
        let result = try await MeetingMultiMicFusion.transcribe(
            room: [track], system: [], analysis: analysis,
            participants: [.init(deviceId: "dev-host", displayName: "Host", voiceprints: [])],
            asr: asr, embedder: nil, diarizer: nil
        ) { msg in
            if MeetingFinalizeProgressProtocol.decodePartialSegments(from: msg) != nil {
                partialCount += 1
            }
        }

        let calls = await asr.callCount
        XCTAssertLessThanOrEqual(calls, 2, "6 short turns must pack into 1-2 ASR calls, got \(calls)")
        XCTAssertEqual(result.words.count, 6, "All 6 turns must produce remapped words")
        XCTAssertGreaterThanOrEqual(partialCount, 1, "M2: Partial segment progress should emit during batching")
        // Verify remapped words land inside each original region!
        for (idx, reg) in analysis.room[0].regions.enumerated() {
            let w = result.words[idx]
            XCTAssertGreaterThanOrEqual(w.start, reg.startSeconds - 0.05)
            XCTAssertLessThanOrEqual(w.end, reg.endSeconds + 0.05)
        }
    }

    // MARK: - Q2: Guest-Turn Embedding Clustering Shortcut (< 20 s vs > 20 s)

    func testClusterGuestEmbeddingsIsFastAndDeterministic() {
        let g1a: [Float] = [1.0, 0.05, 0.0, 0.0]
        let g1b: [Float] = [0.98, 0.08, 0.02, 0.0]
        let g2a: [Float] = [0.0, 0.0, 1.0, 0.05]
        let g2b: [Float] = [0.02, 0.0, 0.99, 0.04]
        let g3: [Float] = [0.0, 1.0, 0.0, 0.0]

        let t0 = Date()
        let labels = MeetingMultiMicFusion.clusterGuestEmbeddings([g1a, g2a, g1b, g3, g2b], threshold: 0.62)
        let elapsedMs = Date().timeIntervalSince(t0) * 1000

        XCTAssertEqual(labels, ["GUEST_1", "GUEST_2", "GUEST_1", "GUEST_3", "GUEST_2"])
        XCTAssertLessThan(elapsedMs, 5.0, "Embedding AHC should run in < 1 ms")
    }

    func testGuestDiarizerSkippedWhenNoSingleGuestTurnExceeds20sAndInvokedAbove20s() async throws {
        actor SpyDiarizer: MeetingDiarizationProvider {
            var callCount = 0
            func diarize(audio: [Float]) async throws -> MeetingDiarizationOutput {
                callCount += 1
                let dur = Double(audio.count) / 16_000.0
                let segs = [
                    (speakerId: "SPEAKER_00", start: 0.0, end: dur * 0.5),
                    (speakerId: "SPEAKER_01", start: dur * 0.5, end: dur),
                ]
                return MeetingDiarizationOutput(
                    engine: .nemotron3Offline,
                    segments: segs,
                    matrix: SpeakerProbabilityMatrix.fromSegments(segs),
                    speakerEmbeddings: [:],
                    processingSeconds: 0.01
                )
            }
        }

        struct FixedEmbedder: MeetingEmbeddingProvider {
            let map: [(start: Double, end: Double, emb: [Float])]
            func embedding(for request: MeetingEmbeddingRequest) async throws -> [Float]? {
                let mid = 0.5 * (request.startSeconds + request.endSeconds)
                return map.first { mid >= $0.start && mid <= $0.end }?.emb
            }
        }

        struct SimpleMockASR: MeetingASRProvider {
            func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord] {
                let dur = Double(request.audio.count) / 16_000.0
                return [MeetingWord(text: "guestword", start: 0.2, end: min(dur, 0.8), confidence: 1, speakerId: request.speakerId, channel: request.channel)]
            }
        }

        let sr = 16_000
        let ownerEmb: [Float] = [1, 0, 0, 0]
        let guest1Emb: [Float] = [0, 1, 0, 0]
        let guest2Emb: [Float] = [0, 0, 1, 0]
        let participants: [MeetingMultiMicFusion.RoomParticipant] = [
            .init(deviceId: "dev-a", displayName: "Host", voiceprints: [ownerEmb])
        ]

        // Case A: Three 5 s guest turns (total 15 s >= minGuestDiarizationSeconds=10, max single turn 5 s <= 20 s).
        var shortBuf = roomFloor(count: 24 * sr)
        let burst5 = tone(duration: 5.0, frequency: 650, amplitude: 0.25)
        for offset in [1.0, 8.0, 15.0] {
            let s0 = Int(offset * Double(sr))
            for i in 0..<burst5.count { shortBuf[s0 + i] += burst5[i] }
        }
        let shortTrack = MeetingFusionTrack.inMemory(id: "A", kind: .room, ownerDeviceId: "dev-a", displayName: "Host", samples: shortBuf)
        let shortGrid = try XCTUnwrap(MeetingMultiMicFusion.makeGrid(tracks: [shortTrack]))
        let shortAnalysis = MeetingMultiMicFusion.analyze(room: [shortTrack], system: [], grid: shortGrid)
        let shortSpy = SpyDiarizer()
        let shortEmbedder = FixedEmbedder(map: [
            (0.0, 7.0, guest1Emb),
            (7.0, 14.0, guest2Emb),
            (14.0, 22.0, guest1Emb),
        ])
        let shortRes = try await MeetingMultiMicFusion.transcribe(
            room: [shortTrack], system: [], analysis: shortAnalysis, participants: participants,
            asr: SimpleMockASR(), embedder: shortEmbedder, diarizer: shortSpy
        )
        let shortCalls = await shortSpy.callCount
        XCTAssertEqual(shortCalls, 0, "Q2: Must cluster embeddings directly without loading Nemotron3 when all guest turns <= 20 s")
        XCTAssertEqual(shortRes.guestCount, 2)
        XCTAssertEqual(shortRes.words.map(\.speakerId), ["GUEST_1", "GUEST_2", "GUEST_1"])

        // Case B: One 22 s continuous guest turn (> 20 s) -> MUST invoke diarizer!
        var longBuf = roomFloor(count: 25 * sr)
        let burst22 = tone(duration: 22.0, frequency: 650, amplitude: 0.25)
        for i in 0..<burst22.count { longBuf[sr + i] += burst22[i] }
        let longTrack = MeetingFusionTrack.inMemory(id: "A", kind: .room, ownerDeviceId: "dev-a", displayName: "Host", samples: longBuf)
        let longGrid = try XCTUnwrap(MeetingMultiMicFusion.makeGrid(tracks: [longTrack]))
        let longAnalysis = MeetingMultiMicFusion.analyze(room: [longTrack], system: [], grid: longGrid)
        let longSpy = SpyDiarizer()
        let longEmbedder = FixedEmbedder(map: [(0.0, 25.0, guest1Emb)])
        _ = try await MeetingMultiMicFusion.transcribe(
            room: [longTrack], system: [], analysis: longAnalysis, participants: participants,
            asr: SimpleMockASR(), embedder: longEmbedder, diarizer: longSpy
        )
        let longCalls = await longSpy.callCount
        XCTAssertEqual(longCalls, 1, "Q2: Single continuous guest turn > 20 s should invoke neural diarizer")
    }

    // MARK: - Q4: Dead-Gap Compaction, Empty-Block Skipping, Compact System Diarization & Inline Waveform

    func testFourHourDeadGapCompactedAndLeadingDeadGapTrimmed() {
        let clip = tone(duration: 4.0, frequency: 200, amplitude: 0.2)

        // Internal 4-hour dead gap: piece at [0..4 s] and piece at [14396..14400 s].
        let earlyTrack = MeetingFusionTrack.inMemory(id: "host", kind: .room, ownerDeviceId: "h", displayName: "Host", samples: clip, startSeconds: 0)
        let lateTrack = MeetingFusionTrack.inMemory(id: "peer", kind: .room, ownerDeviceId: "p", displayName: "Peer", samples: clip, startSeconds: 14_396.0)

        let t0 = Date()
        let compacted = MeetingMultiMicFusion.compactDeadGaps(room: [earlyTrack, lateTrack], system: [])
        XCTAssertEqual(compacted.collapsedSeconds, 14_390.0, accuracy: 0.01, "14392 s dead gap collapses to 2 s")

        let grid = MeetingMultiMicFusion.makeGrid(tracks: compacted.room)!
        XCTAssertEqual(grid.durationSeconds, 10.0, accuracy: 0.05, "Compacted 4-hour room grid is 10 s, not 14,400 s")
        let analysis = MeetingMultiMicFusion.analyze(room: compacted.room, system: [], grid: grid)
        let elapsedMs = Date().timeIntervalSince(t0) * 1000
        XCTAssertEqual(analysis.room[0].regions.count, 1)
        XCTAssertEqual(analysis.room[1].regions.count, 1)
        XCTAssertLessThan(elapsedMs, 250.0, "Compacted 4-hour analyze took \(elapsedMs) ms")

        // Leading 4-hour dead gap: only captured audio is [14370..14374 s].
        let lateOnly = MeetingFusionTrack.inMemory(id: "peer", kind: .room, ownerDeviceId: "p", displayName: "Peer", samples: clip, startSeconds: 14_370.0)
        let trimmedGrid = MeetingMultiMicFusion.makeGrid(tracks: [lateOnly])!
        XCTAssertEqual(trimmedGrid.originSeconds, 14_370.0, accuracy: 0.05)
        XCTAssertEqual(trimmedGrid.durationSeconds, 4.0, accuracy: 0.05)
    }

    func testAnalyzeSkipsEmpty30sBlocksFast() {
        let clip = tone(duration: 2.0, frequency: 200, amplitude: 0.2)
        // Two pieces separated by 45 s (<= 60 s so not collapsed, but has an empty 30 s block in the middle).
        let t1 = MeetingFusionTrack.inMemory(id: "A", kind: .room, ownerDeviceId: "a", samples: clip, startSeconds: 0.0)
        let t2 = MeetingFusionTrack.inMemory(id: "B", kind: .room, ownerDeviceId: "b", samples: clip, startSeconds: 47.0)
        let grid = MeetingMultiMicFusion.makeGrid(tracks: [t1, t2])!
        let analysis = MeetingMultiMicFusion.analyze(room: [t1, t2], system: [], grid: grid)
        XCTAssertEqual(analysis.room[0].regions.count, 1)
        XCTAssertEqual(analysis.room[1].regions.count, 1)
        XCTAssertEqual(analysis.room[1].regions[0].startSeconds, 47.0, accuracy: 0.35)
    }

    func testSystemDiarizationCompactsActiveRegionsInsteadOfFullGridZeros() async throws {
        // System track has 2 s audio at t=1 s and 2 s audio at t=50 s (55 s grid, 47 s silent gap).
        let clip = tone(duration: 2.0, frequency: 300, amplitude: 0.25)
        let sys = MeetingFusionTrack(
            id: "sys:host", kind: .system, ownerDeviceId: "h", displayName: "Call",
            pieces: [
                .init(source: MeetingInMemorySampleSource(clip), sessionStartSeconds: 1.0, secondsPerSample: 1.0 / 16_000),
                .init(source: MeetingInMemorySampleSource(clip), sessionStartSeconds: 50.0, secondsPerSample: 1.0 / 16_000),
            ]
        )
        let grid = try XCTUnwrap(MeetingMultiMicFusion.makeGrid(tracks: [sys]))
        let analysis = MeetingMultiMicFusion.analyze(room: [], system: [sys], grid: grid)

        actor CapturingDiarizer: MeetingDiarizationProvider {
            var receivedSamples = 0
            func diarize(audio: [Float]) async throws -> MeetingDiarizationOutput {
                receivedSamples = audio.count
                let dur = Double(audio.count) / 16_000.0
                let segs = [
                    (speakerId: "SPEAKER_00", start: 0.0, end: dur * 0.5),
                    (speakerId: "SPEAKER_01", start: dur * 0.5, end: dur),
                ]
                return MeetingDiarizationOutput(
                    engine: .nemotron3Offline, segments: segs,
                    matrix: SpeakerProbabilityMatrix.fromSegments(segs),
                    speakerEmbeddings: [:], processingSeconds: 0.01)
            }
        }

        struct SysASR: MeetingASRProvider {
            func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord] {
                [MeetingWord(text: "hello", start: 0.5, end: 1.0, confidence: 1, speakerId: request.speakerId, channel: .system)]
            }
        }

        let diar = CapturingDiarizer()
        let res = try await MeetingMultiMicFusion.transcribe(
            room: [], system: [sys], analysis: analysis, participants: [],
            asr: SysASR(), embedder: nil, diarizer: diar
        )
        // Compact buffer should be ~8 s (two ~3.5 s padded spans + 1 s sep), FAR smaller than the 52 s full grid!
        let received = await diar.receivedSamples
        XCTAssertLessThan(Double(received) / 16_000.0, 15.0, "System diarizer must receive compacted active regions, not full zero grid")
        XCTAssertEqual(res.words.count, 2)
        // Original session timestamps must be preserved verbatim!
        XCTAssertEqual(res.words[0].start, analysis.system[0].regions[0].startSeconds + 0.5, accuracy: 0.02)
        XCTAssertEqual(res.words[1].start, analysis.system[0].regions[1].startSeconds + 0.5, accuracy: 0.02)
        XCTAssertNotEqual(res.words[0].speakerId, res.words[1].speakerId)
    }

    func testStreamingWaveformAccumulatorMatchesBatchEnvelopeAndSavesInline() throws {
        let sr = 16_000
        var full: [Float] = []
        full.append(contentsOf: tone(duration: 2.0, frequency: 180, amplitude: 0.05))
        full.append(contentsOf: tone(duration: 2.0, frequency: 260, amplitude: 0.30))
        full.append(contentsOf: [Float](repeating: 0, count: 2 * sr))
        full.append(contentsOf: tone(duration: 2.0, frequency: 340, amplitude: 0.15))

        let expected = MeetingAudioPlayer.computeWaveformEnvelope(samples: full, binCount: 320)

        var acc = MeetingStreamingWaveformAccumulator(binCount: 320, expectedTotalFrames: Int64(full.count))
        // Stream in uneven block sizes to stress cross-bin boundaries.
        var pos = 0
        let chunkSizes = [777, 13_333, 4_096, 32_000, 1_999]
        var ci = 0
        while pos < full.count {
            let n = min(chunkSizes[ci % chunkSizes.count], full.count - pos)
            acc.append(Array(full[pos..<(pos + n)]))
            pos += n
            ci += 1
        }
        let streamed = acc.finalize()
        XCTAssertEqual(streamed.count, expected.count)
        for i in 0..<expected.count {
            XCTAssertEqual(streamed[i], expected[i], accuracy: 1e-4, "Bin \(i) mismatch")
        }

        // Verify MeetingPlaybackAudioWriter writes waveform.json inline on finish().
        let dir = try makeTempDir("inline-waveform")
        let writer = try XCTUnwrap(MeetingPlaybackAudioWriter(sessionDir: dir, sampleRate: sr, expectedTotalFrames: Int64(full.count)))
        try writer.append(Array(full[0..<(full.count / 2)]))
        try writer.append(Array(full[(full.count / 2)..<full.count]))
        let url = writer.finish()
        XCTAssertNotNil(url)
        let cached = WaveformCache.load(in: dir)
        XCTAssertNotNil(cached, "waveform.json must be written inline by MeetingPlaybackAudioWriter.finish()")
        XCTAssertEqual(cached?.mixed.count, 320)
    }

    // MARK: - Q6 & M2: Finalize Progress Protocol

    func testFinalizeProgressProtocolRoundTripsPartialSegments() {
        let words = [
            MeetingWord(text: "Good", start: 1.0, end: 1.2, confidence: 1, speakerId: "YOU", channel: .mic),
            MeetingWord(text: "morning", start: 1.25, end: 1.6, confidence: 1, speakerId: "YOU", channel: .mic),
            MeetingWord(text: "Next", start: 5.0, end: 5.3, confidence: 1, speakerId: "YOU", channel: .mic),
            MeetingWord(text: "topic", start: 5.35, end: 5.8, confidence: 1, speakerId: "YOU", channel: .mic),
        ]
        let segs = MeetingFinalizeProgressProtocol.makePartialSegments(
            from: words, speakerId: "YOU", speakerLabel: "You", channel: .mic)
        XCTAssertEqual(segs.count, 2, "Pause > 1.6 s splits into 2 clean partial segments")
        XCTAssertEqual(segs[0].text, "Good morning")
        XCTAssertEqual(segs[1].text, "Next topic")

        let encoded = MeetingFinalizeProgressProtocol.encodePartialSegments(segs)
        XCTAssertNotNil(encoded)
        let decoded = MeetingFinalizeProgressProtocol.decodePartialSegments(from: encoded!)
        XCTAssertEqual(decoded, segs)
    }

    // MARK: - M1: Collab Live-Transcript Catch-Up Protocol & Instant Join Delivery

    func testLiveTranscriptCatchUpWireRoundTripAndInstantJoinDelivery() async throws {
        // 1. Wire encode/decode round-trip.
        let sampleSeg = MeetingSegment(
            id: "seg-1", speakerId: "ROOM_abc", speakerLabel: "Raj (live)",
            start: 12.5, end: 16.0, text: "Let's ship the speedup today.", channel: .mic, isProvisional: true)
        let payload = LiveTranscriptCatchUp(roomId: "room-xyz", hostSessionSeconds: 120.0, segments: [sampleSeg])
        let wire = CollabRoomWire.room(.liveTranscriptCatchUp(payload))
        let (frameType, bytes) = try wire.frame()
        let decoded = try CollabRoomWire.decode(type: frameType.rawValue, payload: bytes)
        XCTAssertEqual(decoded, wire)

        // 2. End-to-end host -> newcomer instant catch-up on join.
        let root = try makeTempDir("collab-catchup")
        let hostStorage = root.appendingPathComponent("host-storage", isDirectory: true)
        let peerStorage = root.appendingPathComponent("peer-storage", isDirectory: true)
        let hostSession = root.appendingPathComponent("host-session", isDirectory: true)
        let peerSession = root.appendingPathComponent("peer-session", isDirectory: true)
        for d in [hostStorage, peerStorage, hostSession, peerSession] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let hostId = CollabIdentity.generate()
        let peerId = CollabIdentity.generate()
        let hostSpeakerId = MeetingMultiMicFusion.speakerId(forDevice: hostId.deviceId)

        // Pre-populate host's live.jsonl (simulating a meeting already in progress for 1 hour).
        let existingHostSegs = [
            MeetingSegment(id: "h-1", speakerId: hostSpeakerId, speakerLabel: "You (live)", start: 10.0, end: 14.0, text: "Welcome everyone to the architecture review.", channel: .mic, isProvisional: true),
            MeetingSegment(id: "h-2", speakerId: "ROOM_other", speakerLabel: "Bishal (live)", start: 3580.0, end: 3586.0, text: "We just profiled the ANE stall down to 1.8 seconds.", channel: .mic, isProvisional: true),
        ]
        for s in existingHostSegs {
            try MeetingStore.appendLiveSegment(s, in: hostSession)
        }

        let clockNs: UInt64 = 1_000_000_000_000
        var hostCfg = CollabSessionManager.Configuration(identity: hostId, displayName: "Raj", storageDirectory: hostStorage)
        hostCfg.meetingsRoot = root
        hostCfg.clock = { clockNs }
        var peerCfg = CollabSessionManager.Configuration(identity: peerId, displayName: "Ananya", storageDirectory: peerStorage)
        peerCfg.meetingsRoot = root
        peerCfg.clock = { clockNs + 5_000_000_000 }

        let hostMgr = CollabSessionManager(configuration: hostCfg)
        let peerMgr = CollabSessionManager(configuration: peerCfg)
        defer { hostMgr.shutdown(); peerMgr.shutdown() }

        let receivedExp = expectation(description: "Peer receives instant host live catch-up")
        var receivedBatches: [[MeetingSegment]] = []
        peerMgr.callbackQueue = DispatchQueue(label: "test.catchup.cb")
        peerMgr.onLiveTranscriptCatchUp = { segs in
            receivedBatches.append(segs)
            receivedExp.fulfill()
        }

        hostMgr.beginLocalSession(sessionId: "host-session", directory: hostSession, originNanos: clockNs, startedAt: Date())
        peerMgr.beginLocalSession(sessionId: "peer-session", directory: peerSession, originNanos: clockNs + 5_000_000_000, startedAt: Date())
        hostMgr.tick(); peerMgr.tick()

        // Connect host and peer over in-memory Noise channel.
        let (tPeer, tHost) = InMemoryCollabTransport.makePair()
        async let cPeer = CollabSecureChannel.establish(role: .initiator, transport: tPeer, staticKey: peerId.staticKey)
        async let cHost = CollabSecureChannel.establish(role: .responder, transport: tHost, staticKey: hostId.staticKey)
        let (chPeer, chHost) = try await (cPeer, cHost)
        async let pPeer = chPeer.exchangeHello(identity: peerId, displayName: "Ananya", intent: .joinRoom, appVersion: "test")
        async let pHost = chHost.exchangeHello(identity: hostId, displayName: "Raj", intent: .joinRoom, appVersion: "test")
        let (seenByPeer, seenByHost) = try await (pPeer, pHost)
        peerMgr.attach(CollabChannelRoomLink(channel: chPeer, remote: seenByPeer))
        hostMgr.attach(CollabChannelRoomLink(channel: chHost, remote: seenByHost), canJoin: true)

        try await Task.sleep(nanoseconds: 60_000_000)
        peerMgr.requestJoin(hostDeviceId: hostId.deviceId)
        await fulfillment(of: [receivedExp], timeout: 3.0)

        let got = receivedBatches.flatMap { $0 }
        XCTAssertEqual(got.count, 2)
        XCTAssertEqual(got[0].speakerLabel, "Raj (live)", "Host 'You (live)' must translate to host display name for peer")
        XCTAssertEqual(got[0].text, existingHostSegs[0].text)
        XCTAssertEqual(got[1].text, existingHostSegs[1].text)
        XCTAssertTrue(peerMgr.hasReceivedHostLiveCatchUp)

        // Verify catch-up segments were persisted to peer's live.jsonl!
        let persisted = MeetingStore.readLiveSegments(in: peerSession)
        XCTAssertEqual(persisted.map(\.id), ["h-1", "h-2"])
    }

    // MARK: - M5: Newest-First Backfill Ordering, Out-of-Order Peer Writer & Fast Early-Leave

    func testNewestFirstBackfillWindowWalksBackwardsToOrigin() {
        let fourHours = Int64(4 * 3600 * 16_000)
        let budget = 64_000 // 4 s per tick
        var high = fourHours
        var windows: [Range<Int64>] = []
        for _ in 0..<5 {
            guard let w = CollabSessionManager.nextNewestFirstBackfillWindow(low: 0, high: high, budget: budget) else {
                XCTFail("Expected backfill window")
                break
            }
            windows.append(w)
            high = w.lowerBound
        }
        XCTAssertEqual(windows[0], (fourHours - 64_000)..<fourHours, "First backfill window must be newest audio")
        XCTAssertEqual(windows[1], (fourHours - 128_000)..<(fourHours - 64_000))
        XCTAssertEqual(windows[2], (fourHours - 192_000)..<(fourHours - 128_000))

        // Near low boundary: clamps cleanly to low.
        let tail = CollabSessionManager.nextNewestFirstBackfillWindow(low: 100, high: 500, budget: 64_000)
        XCTAssertEqual(tail, 100..<500)
        XCTAssertNil(CollabSessionManager.nextNewestFirstBackfillWindow(low: 100, high: 100, budget: 64_000))
    }

    func testPeerTrackWriterReassemblesLiveEdgePlusNewestFirstBackfillLosslessly() throws {
        let dir = try makeTempDir("newest-first-writer")
        let peerId = UUID().uuidString.lowercased()
        let writer = try XCTUnwrap(CollabPeerTrackWriter(
            sessionDirectory: dir,
            deviceId: peerId,
            channel: .mic,
            sessionSecondsForPeerNanos: { Double($0) / 1e9 }
        ))

        let total = 12 * 16_000 // 12 s
        let groundTruth: [Int16] = (0..<total).map { Int16(($0 * 17) % 30_000) }
        let frameLen = 1_600

        func sendBlock(_ range: Range<Int>, flags: CollabPCMFrame.Flags) throws {
            var pos = range.lowerBound
            while pos < range.upperBound {
                let end = min(range.upperBound, pos + frameLen)
                let slice = Array(groundTruth[pos..<end])
                try writer.write(CollabPCMFrame(
                    deviceId: peerId, channel: .mic, flags: flags, trackEpoch: 1,
                    startSampleIndex: Int64(pos),
                    monotonicNanos: UInt64(pos) * CollabRoomConstants.nanosPerSample,
                    samples: slice
                ))
                pos = end
            }
        }

        // Arrive live edge FIRST ([10..12 s]), then newest-first backfill ([6..10 s], [2..6 s], [0..2 s]).
        try sendBlock((10 * 16_000)..<(12 * 16_000), flags: [])
        try sendBlock((6 * 16_000)..<(10 * 16_000), flags: [.backfill])
        // Interleave more live overlap / duplicate frame to ensure deduplication works.
        try sendBlock((10 * 16_000)..<(11 * 16_000), flags: [])
        try sendBlock((2 * 16_000)..<(6 * 16_000), flags: [.backfill])
        try sendBlock(0..<(2 * 16_000), flags: [.backfill])
        try writer.rotate()

        // Verify CollabEpochTimeline reassembles newest-first chunks into ONE contiguous epoch!
        let timeline = CollabEpochTimeline.build(
            deviceId: peerId, channel: .mic, chunks: writer.closedRecords, clockAnchors: [])
        XCTAssertEqual(timeline.epochs.count, 1, "Newest-first backfill chunks in same epoch must reassemble into 1 contiguous epoch")

        // Verify bit-exact Int16 audio across all 12 seconds!
        let peerDir = try XCTUnwrap(MeetingStore.peerDirectory(sessionDirectory: dir, peerId: peerId))
        var reconstructed = [Int16](repeating: -1, count: total)
        for rec in writer.closedRecords {
            let url = peerDir.appendingPathComponent(rec.filename)
            let data = try Data(contentsOf: url)
            let pcm = data.dropFirst(PCM16WAVFile.headerSize)
            let count = pcm.count / 2
            pcm.withUnsafeBytes { raw in
                for i in 0..<count {
                    let lo = UInt16(raw[2 * i])
                    let hi = UInt16(raw[2 * i + 1])
                    reconstructed[Int(rec.startSampleIndex) + i] = Int16(bitPattern: lo | (hi << 8))
                }
            }
        }
        XCTAssertEqual(reconstructed, groundTruth, "Every sample from 0..<12s must be bit-identical")
    }

    func testFastEarlyLeaveDocumentAndLocalSpeechGate() throws {
        let dir = try makeTempDir("fast-early-leave")
        let micDir = dir.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: micDir, withIntermediateDirectories: true)

        // 1. Silent 5 s local mic -> does NOT need full local transcription.
        let silentURL = micDir.appendingPathComponent("000000.wav")
        let wf = try PCM16WAVFile(creating: silentURL, sampleRate: 16_000)
        try wf.append(floats: [Float](repeating: 0.0005, count: 5 * 16_000))
        wf.close(sync: true)
        XCTAssertFalse(MeetingController.localMicNeedsFullTranscription(in: dir, durationSeconds: 5.0))

        // 2. Active 3 s speech on local mic -> DOES need local transcription.
        let speechDir = try makeTempDir("fast-early-leave-speech")
        let speechMicDir = speechDir.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: speechMicDir, withIntermediateDirectories: true)
        let speechURL = speechMicDir.appendingPathComponent("000000.wav")
        let swf = try PCM16WAVFile(creating: speechURL, sampleRate: 16_000)
        try swf.append(floats: tone(duration: 3.0, frequency: 220, amplitude: 0.20))
        swf.close(sync: true)
        XCTAssertTrue(MeetingController.localMicNeedsFullTranscription(in: speechDir, durationSeconds: 5.0))

        // 3. Fast catch-up document builder strips "(live)", derives speakers, and sets collab info.
        let segs = [
            MeetingSegment(id: "c1", speakerId: "ROOM_host", speakerLabel: "Raj (live)", start: 10, end: 15, text: "Decision made on Q1.", channel: .mic, isProvisional: true),
            MeetingSegment(id: "c2", speakerId: "ROOM_peer", speakerLabel: "You (live)", start: 20, end: 24, text: "Sounds great.", channel: .mic, isProvisional: true),
        ]
        var snap = CollabRoomSnapshot()
        snap.phase = .peer
        snap.roomId = "room-99"
        snap.hostDeviceId = "host"
        snap.localDeviceId = "peer"
        let doc = MeetingController.buildFastCatchUpDocument(
            sessionId: "sess-fast", title: "Weekly Sync", segments: segs,
            collabSnapshot: snap, localDeviceId: "peer")
        XCTAssertEqual(doc.segments.count, 2)
        XCTAssertEqual(doc.segments[0].speakerLabel, "Raj")
        XCTAssertEqual(doc.speakers.count, 2)
        XCTAssertTrue(doc.speakers.first { $0.id == "ROOM_peer" }?.isYou == true)
        XCTAssertEqual(doc.collab?.roomId, "room-99")
    }
}
