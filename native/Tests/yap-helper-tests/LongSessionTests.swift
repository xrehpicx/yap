import CoreAudio
import Foundation
import XCTest

@testable import yap_helper

final class LongSessionTests: XCTestCase {
    private func makeTempDir(prefix: String = "yap-long-session-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeTone(seconds: Double, freq: Double = 440, amp: Float = 0.25, sr: Double = 16_000) -> [Float] {
        let n = Int(seconds * sr)
        return (0..<n).map { i in
            amp * sin(Float(2.0 * .pi * freq * Double(i) / sr))
        }
    }

    private func makeDoc(
        id: String,
        title: String,
        createdAt: String,
        duration: Double = 60,
        isPinned: Bool = false,
        isAmbient: Bool = false,
        speakers: [MeetingSpeaker] = [],
        segments: [MeetingSegment] = []
    ) -> MeetingTranscriptDocument {
        var metrics = MeetingQualityMetadata()
        metrics.durationSeconds = duration
        metrics.wordCount = segments.reduce(0) { $0 + $1.text.split(separator: " ").count }
        metrics.speakerCount = speakers.count
        metrics.asrEngine = "fluid-speech-pro"
        metrics.diarizerEngine = "nemotron3-rolling"
        return MeetingTranscriptDocument(
            id: id,
            title: title,
            createdAt: createdAt,
            endedAt: createdAt,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: speakers,
            segments: segments,
            metrics: metrics,
            isPinned: isPinned,
            isAmbient: isAmbient
        )
    }

    // MARK: - 1. Per-Epoch MeetingTimelineMapper (Sleep / Wake & Discontinuities)

    func testTimelineMapperSplitsAcrossSleepWakeAndSupportsInverseLookup() {
        let anchors: [MeetingTimeAnchor] = [
            MeetingTimeAnchor(sampleIndex: 0, hostTime: 100, sessionSeconds: 0.0),
            MeetingTimeAnchor(sampleIndex: 160_000, hostTime: 200, sessionSeconds: 10.0),
            MeetingTimeAnchor(sampleIndex: 320_000, hostTime: 300, sessionSeconds: 20.0),
            // After sleep/wake discontinuity, session clock jumps by +120 s while sample stream continues.
            MeetingTimeAnchor(sampleIndex: 320_000, hostTime: 400, sessionSeconds: 140.0),
            MeetingTimeAnchor(sampleIndex: 480_000, hostTime: 500, sessionSeconds: 150.0),
            MeetingTimeAnchor(sampleIndex: 640_000, hostTime: 600, sessionSeconds: 160.0),
        ]

        let mapper = MeetingTimelineMapper(anchors: anchors, nominalSampleRate: 16_000.0)
        XCTAssertEqual(mapper.epochCount, 2, "must split into 2 independent OLS epochs across discontinuity")

        // Epoch 1 accuracy
        XCTAssertEqual(mapper.sessionTime(forSampleIndex: 160_000), 10.0, accuracy: 0.01)
        // Epoch 2 accuracy
        XCTAssertEqual(mapper.sessionTime(forSampleIndex: 480_000), 150.0, accuracy: 0.01)
        XCTAssertEqual(mapper.sessionTime(forSampleIndex: 640_000), 160.0, accuracy: 0.01)

        // Inverse lookup
        XCTAssertEqual(Double(mapper.sampleIndex(forSessionSeconds: 10.0)), 160_000.0, accuracy: 160.0)
        XCTAssertEqual(Double(mapper.sampleIndex(forSessionSeconds: 150.0)), 480_000.0, accuracy: 160.0)
    }

    // MARK: - 2. MeetingBleedGate: Drift Alignment, High-Coupling Gain Init & Host-Away Room Noise Guard

    func testBleedGateAlignsClockDriftBetweenSysAndMic() {
        let sr = 16_000.0
        let duration = 20.0
        let n = Int(duration * sr)

        // Mic runs at nominal 16000 Hz; System runs 1% slow (16000 samples = 1.01 s).
        let micMapper = MeetingTimelineMapper(anchors: [
            MeetingTimeAnchor(sampleIndex: 0, hostTime: 0, sessionSeconds: 0.0),
            MeetingTimeAnchor(sampleIndex: Int64(n), hostTime: 1, sessionSeconds: 20.0),
        ])
        let sysMapper = MeetingTimelineMapper(anchors: [
            MeetingTimeAnchor(sampleIndex: 0, hostTime: 0, sessionSeconds: 0.0),
            MeetingTimeAnchor(sampleIndex: Int64(n), hostTime: 1, sessionSeconds: 20.2),
        ])

        // Place an impulse at session time t = 10.0 s in system audio.
        let sysImpulseIdx = Int(sysMapper.sampleIndex(forSessionSeconds: 10.0))
        var sys = [Float](repeating: 0, count: n)
        sys[sysImpulseIdx] = 1.0

        let aligned = MeetingBleedGate.alignSystemToMicTimeline(
            micCount: n, system: sys, micMapper: micMapper, sysMapper: sysMapper)
        XCTAssertEqual(aligned.count, n)
        // Peak in aligned array should now land within ~2 ms of mic index for t = 10.0 s (160_000), not sysImpulseIdx (~158_416).
        let peakIdx = aligned.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        XCTAssertEqual(Double(peakIdx), 160_000.0, accuracy: 40.0)
    }

    func testBleedGateHighCouplingSuppressesSpeakerphoneBleedWithoutDeadlock() {
        // Remote speech plays loudly on speakers and bleeds into mic at 0.72 gain (well above old 0.25 init).
        let sr = 16_000
        let dur = 8.0
        let n = Int(dur * Double(sr))
        var sys = [Float](repeating: 0, count: n)
        for i in (sr * 1)..<(sr * 7) {
            let t = Double(i) / Double(sr)
            sys[i] = 0.25 * Float(sin(2 * .pi * 220 * t) + 0.6 * sin(2 * .pi * 440 * t) + 0.4 * sin(2 * .pi * 880 * t))
        }
        // Pure bleed into mic (delayed 12 ms, high coupling 0.72, no local speech)
        let delay = 192
        var mic = [Float](repeating: 0, count: n)
        for i in delay..<n {
            mic[i] = 0.72 * sys[i - delay]
        }

        let res = MeetingBleedGate.analyze(mic: mic, system: sys)
        let keptSeconds = res.localSpeechRegions.reduce(0.0) { $0 + ($1.endSeconds - $1.startSeconds) }
        XCTAssertLessThan(keptSeconds, 0.5, "high-coupling speakerphone bleed must not trigger false local speech")
    }

    func testBleedGateHostAwaySteadyRoomNoiseIsSuppressed() {
        // System is silent; mic has steady broadband HVAC/fan room noise (no speech modulation).
        let sr = 16_000
        let n = sr * 10
        let sys = [Float](repeating: 0, count: n)
        var state: UInt64 = 42
        let mic: [Float] = (0..<n).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) / Float(Int32.max)
            return u * 0.025 // steady fan hiss (~ -32 dBFS)
        }

        let res = MeetingBleedGate.analyze(mic: mic, system: sys)
        let keptSeconds = res.localSpeechRegions.reduce(0.0) { $0 + ($1.endSeconds - $1.startSeconds) }
        XCTAssertLessThan(keptSeconds, 0.4, "steady broadband room noise with host away must be suppressed")
    }

    // MARK: - 3. Tiered Storage (24 kbps AAC Archival + Waveform Cache + Fallback Loader)

    func testTieredStorageArchivesToCompactAACAndLoadsBackTransparently() throws {
        let dir = try makeTempDir(prefix: "yap-tier-test")
        let micDir = dir.appendingPathComponent("mic", isDirectory: true)
        let sysDir = dir.appendingPathComponent("sys", isDirectory: true)
        try FileManager.default.createDirectory(at: micDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sysDir, withIntermediateDirectories: true)

        let micSamples = makeTone(seconds: 10.0, freq: 320, amp: 0.25)
        let sysSamples = makeTone(seconds: 10.0, freq: 520, amp: 0.20)

        let micWav = try PCM16WAVFile(creating: micDir.appendingPathComponent("mic_0000.wav"))
        try micWav.append(floats: micSamples)
        micWav.close()

        let sysWav = try PCM16WAVFile(creating: sysDir.appendingPathComponent("sys_0000.wav"))
        try sysWav.append(floats: sysSamples)
        sysWav.close()

        let rawSizeBefore = MeetingRetentionManager.measureSessionBytes(in: dir).audioBytes
        XCTAssertGreaterThan(rawSizeBefore, 150_000)

        // Safety guard: without transcript.json, raw WAVs are NOT deleted.
        MeetingStorageTier.archiveToCompactTier(in: dir, micSamples: micSamples, sysSamples: sysSamples)
        XCTAssertTrue(FileManager.default.fileExists(atPath: micDir.appendingPathComponent("mic_0000.wav").path), "raw WAVs must stay until transcript.json exists")

        // After saving transcript.json, Tier 2 archival verifies outputs and removes hot PCM16 WAVs.
        let doc = makeDoc(id: "tier-1", title: "Tier Test", createdAt: "2026-12-07T10:00:00Z", duration: 3.0)
        try MeetingStore.saveTranscript(doc, in: dir)
        MeetingStorageTier.archiveToCompactTier(in: dir, micSamples: micSamples, sysSamples: sysSamples)

        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("waveform.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("sys.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("audio.m4a").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: micDir.appendingPathComponent("mic_0000.wav").path), "raw mic WAV deleted after verified AAC archive")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sysDir.appendingPathComponent("sys_0000.wav").path), "raw sys WAV deleted after verified AAC archive")

        // WaveformCache loads precomputed bins cleanly.
        let wf = try XCTUnwrap(WaveformCache.load(in: dir))
        XCTAssertEqual(wf.mic.count, MeetingAudioPlayer.defaultWaveformBinCount)
        XCTAssertEqual(wf.sys.count, MeetingAudioPlayer.defaultWaveformBinCount)
        XCTAssertEqual(wf.mixed.count, MeetingAudioPlayer.defaultWaveformBinCount)
        XCTAssertGreaterThan(wf.mic.max() ?? 0, 0.1)

        // Transparent fallback loader decodes `mic.m4a` and `sys.m4a` cleanly for re-transcription/resume.
        let reloadedMic = MeetingStorageTier.loadChannelSamples(channel: .mic, in: dir)
        let reloadedSys = MeetingStorageTier.loadChannelSamples(channel: .system, in: dir)
        XCTAssertGreaterThan(reloadedMic.count, 44_000)
        XCTAssertGreaterThan(reloadedSys.count, 44_000)

        let compactSizeAfter = MeetingRetentionManager.measureSessionBytes(in: dir).audioBytes
        XCTAssertLessThan(compactSizeAfter, rawSizeBefore / 4, "compact AAC tier (mic + sys + mixed) must be >4x smaller than raw PCM16 WAVs")
    }

    // MARK: - 4. Disk-Cap LRU Retention & Permanent Forget Scrubbing

    func testRetentionManagerEvictsOldestUnpinnedAudioOnlyAndPreservesTranscripts() throws {
        let root = try makeTempDir(prefix: "yap-retention-test")
        let fm = FileManager.default

        func createSession(id: String, createdAt: String, isPinned: Bool, audioBytes: Int) throws -> URL {
            let dir = root.appendingPathComponent(id, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let doc = makeDoc(id: id, title: "Session \(id)", createdAt: createdAt, isPinned: isPinned)
            try MeetingStore.saveTranscript(doc, in: dir)
            MeetingStore.saveNotes("Important notes for \(id)", in: dir)
            WaveformCache.save(WaveformCache(binCount: 2, mic: [0.2, 0.5], sys: [0.1, 0.3], mixed: [0.2, 0.5]), in: dir)
            try Data(repeating: 0xAB, count: audioBytes).write(to: dir.appendingPathComponent("audio.m4a"))
            return dir
        }

        let oldPinned = try createSession(id: "s-old-pinned", createdAt: "2026-01-01T10:00:00Z", isPinned: true, audioBytes: 40_000)
        let oldUnpinned = try createSession(id: "s-old-unpinned", createdAt: "2026-01-02T10:00:00Z", isPinned: false, audioBytes: 40_000)
        let midUnpinned = try createSession(id: "s-mid-unpinned", createdAt: "2026-01-03T10:00:00Z", isPinned: false, audioBytes: 40_000)
        let newest = try createSession(id: "s-newest", createdAt: "2026-01-04T10:00:00Z", isPinned: false, audioBytes: 40_000)

        // Budget of 100 KB forces eviction of at least 2 unpinned sessions while skipping `s-old-pinned`.
        let evicted = MeetingRetentionManager.enforcePolicy(budgetBytes: 100_000, maxAudioAgeDays: nil, root: root)
        XCTAssertEqual(evicted, 2)

        // Pinned session keeps its audio!
        XCTAssertTrue(fm.fileExists(atPath: oldPinned.appendingPathComponent("audio.m4a").path))
        // Oldest 2 unpinned sessions had their audio evicted, while transcripts/notes/waveforms remain intact!
        XCTAssertFalse(fm.fileExists(atPath: oldUnpinned.appendingPathComponent("audio.m4a").path))
        XCTAssertFalse(fm.fileExists(atPath: midUnpinned.appendingPathComponent("audio.m4a").path))
        XCTAssertTrue(fm.fileExists(atPath: oldUnpinned.appendingPathComponent("transcript.json").path))
        XCTAssertTrue(fm.fileExists(atPath: oldUnpinned.appendingPathComponent("notes.md").path))
        XCTAssertTrue(fm.fileExists(atPath: oldUnpinned.appendingPathComponent("waveform.json").path))
        // Newest session still fits within budget.
        XCTAssertTrue(fm.fileExists(atPath: newest.appendingPathComponent("audio.m4a").path))

        // Permanent delete scrubs the entire folder immediately (never Trash).
        MeetingRetentionManager.permanentlyDeleteSession(id: "s-newest", root: root)
        XCTAssertFalse(fm.fileExists(atPath: newest.path))
    }

    // MARK: - 5. SQLite FTS5 Search Index

    func testMeetingSearchIndexUpsertSearchAndRemove() throws {
        let dir = try makeTempDir(prefix: "yap-fts5-test")
        let idx = MeetingSearchIndex(databaseURL: dir.appendingPathComponent("meetings.sqlite"))
        defer { idx.close() }

        let doc1 = makeDoc(
            id: "sess-1",
            title: "Q3 Infrastructure Review",
            createdAt: "2026-12-01T10:00:00Z",
            speakers: [MeetingSpeaker(id: "YOU", displayName: "Raj", isYou: true, totalSpeakingSeconds: 10)],
            segments: [MeetingSegment(speakerId: "YOU", start: 0, end: 5, text: "We should migrate the PostgreSQL cluster before Friday.", channel: .mic)]
        )
        let doc2 = makeDoc(
            id: "sess-2",
            title: "Design Critique",
            createdAt: "2026-12-02T10:00:00Z",
            speakers: [MeetingSpeaker(id: "S0", displayName: "Priya", isYou: false, totalSpeakingSeconds: 10)],
            segments: [MeetingSegment(speakerId: "S0", start: 0, end: 5, text: "The typography hierarchy looks super crisp now.", channel: .system)]
        )

        var rec1 = MeetingStore.summaryRecord(for: doc1, directoryPath: dir.appendingPathComponent("sess-1").path)
        rec1.searchIndexText += " Follow up on replica failover"
        var rec2 = MeetingStore.summaryRecord(for: doc2, directoryPath: dir.appendingPathComponent("sess-2").path)
        rec2.searchIndexText += " Ship dark mode polish"

        idx.upsert(rec1)
        idx.upsert(rec2)

        XCTAssertEqual(idx.search(query: "PostgreSQL"), ["sess-1"])
        XCTAssertEqual(idx.search(query: "failover"), ["sess-1"])
        XCTAssertEqual(idx.search(query: "Priya"), ["sess-2"])
        XCTAssertEqual(idx.search(query: "typography"), ["sess-2"])

        idx.remove(id: "sess-1")
        XCTAssertEqual(idx.search(query: "PostgreSQL"), [])
    }

    // MARK: - 6. Ambient Audio Router (AirPods HFP Protection)

    func testAmbientAudioRouterProtectsAirPodsA2DPAndHandlesCallsAndClamshell() {
        let builtIn = AmbientAudioRouter.AudioInputDevice(
            deviceID: 10, name: "MacBook Pro Microphone",
            transportType: kAudioDeviceTransportTypeBuiltIn, isRunningSomewhere: false)
        let airpodsIdle = AmbientAudioRouter.AudioInputDevice(
            deviceID: 20, name: "AirPods Pro",
            transportType: kAudioDeviceTransportTypeBluetooth, isRunningSomewhere: false)
        let airpodsInCall = AmbientAudioRouter.AudioInputDevice(
            deviceID: 20, name: "AirPods Pro",
            transportType: kAudioDeviceTransportTypeBluetooth, isRunningSomewhere: true)
        let usbMic = AmbientAudioRouter.AudioInputDevice(
            deviceID: 30, name: "Shure MV7",
            transportType: kAudioDeviceTransportTypeUSB, isRunningSomewhere: false)

        // 1. AirPods connected, idle (listening to music): pin Built-in Mic so AirPods stay in 48 kHz A2DP!
        let r1 = AmbientAudioRouter.resolveRoute(snapshot: .init(
            defaultInput: airpodsIdle, allInputs: [builtIn, airpodsIdle], isClamshellClosed: false))
        if case .capture(let dev, _) = r1 {
            XCTAssertEqual(dev, builtIn.deviceID)
        } else {
            XCTFail("expected built-in mic capture, got \(r1)")
        }

        // 2. AirPods active in a Zoom/FaceTime call: join Bluetooth mic cleanly.
        let r2 = AmbientAudioRouter.resolveRoute(snapshot: .init(
            defaultInput: airpodsInCall, allInputs: [builtIn, airpodsInCall], isClamshellClosed: false))
        if case .capture(let dev, _) = r2 {
            XCTAssertEqual(dev, airpodsInCall.deviceID)
        } else {
            XCTFail("expected bluetooth mic during active call, got \(r2)")
        }

        // 3. Clamshell closed with only Bluetooth audio attached: pause cleanly to protect AirPods A2DP.
        let r3 = AmbientAudioRouter.resolveRoute(snapshot: .init(
            defaultInput: airpodsIdle, allInputs: [builtIn, airpodsIdle], isClamshellClosed: true))
        if case .pauseToProtectBluetooth = r3 {
            // Expected!
        } else {
            XCTFail("expected pauseToProtectBluetooth in clamshell mode, got \(r3)")
        }

        // 4. Clamshell closed with wired USB mic available: route to USB mic instead of pausing.
        let r4 = AmbientAudioRouter.resolveRoute(snapshot: .init(
            defaultInput: airpodsIdle, allInputs: [builtIn, airpodsIdle, usbMic], isClamshellClosed: true))
        if case .capture(let dev, _) = r4 {
            XCTAssertEqual(dev, usbMic.deviceID)
        } else {
            XCTFail("expected wired USB mic in clamshell mode, got \(r4)")
        }
    }

    // MARK: - 7. AmbientSliceStateMachine & CrossSliceSpeakerStitcher

    func testAmbientSliceStateMachineDiscardsShortBurstsAndCapturesWithPreRoll() {
        var cfg = AmbientSliceConfig.default
        cfg.preRollSeconds = 3.0
        cfg.onsetMinChunks = 2
        cfg.minSliceSpeechSeconds = 1.2
        cfg.silenceSliceSeconds = 2.0
        cfg.episodeGapSeconds = 5.0

        let sm = AmbientSliceStateMachine(config: cfg, isDualChannel: false)
        let chunkN = 4096 // 256 ms
        let silent = [Float](repeating: 0, count: chunkN)
        let speech = makeTone(seconds: 0.256, freq: 300, amp: 0.2)

        // Feed 4 s of silence to warm pre-roll.
        for _ in 0..<16 {
            XCTAssertNil(sm.ingest(primary: silent, stage1Awake: false, isSpeech: false))
        }

        // Feed a short 0.768 s burst (3 chunks) followed by 3 s silence -> should be discarded (< 1.2 s)!
        for _ in 0..<3 { _ = sm.ingest(primary: speech, stage1Awake: true, isSpeech: true) }
        var emitted: [SealedAudioSlice] = []
        for _ in 0..<15 {
            if let s = sm.ingest(primary: silent, stage1Awake: false, isSpeech: false) { emitted.append(s) }
        }
        XCTAssertTrue(emitted.isEmpty, "short burst below minSliceSpeechSeconds must be discarded")
        XCTAssertEqual(sm.metrics.discardedShortBursts, 1)

        // Now feed 3.0 s of sustained speech (12 chunks) followed by 6 s silence -> emits 1 sealed episode slice with pre-roll!
        for _ in 0..<12 {
            if let s = sm.ingest(primary: speech, stage1Awake: true, isSpeech: true) { emitted.append(s) }
        }
        for _ in 0..<24 {
            if let s = sm.ingest(primary: silent, stage1Awake: false, isSpeech: false) { emitted.append(s) }
        }

        XCTAssertEqual(emitted.count, 1)
        if let s = emitted.first {
            XCTAssertEqual(s.trigger, .silence)
            // Duration should include ~3 s pre-roll + ~3 s speech (at least 5 s total).
            XCTAssertGreaterThan(s.endSeconds - s.startSeconds, 5.0)
        }
    }

    func testCrossSliceSpeakerStitcherHandlesRollingOverlapRejoinAndSeamWordDedup() {
        let stitcher = CrossSliceSpeakerStitcher()
        let embAlice: [Float] = [1, 0, 0, 0]
        let embBob: [Float] = [0, 1, 0, 0]
        let embAliceSlightShift: [Float] = [0.96, 0.28, 0, 0] // cosine ~0.96 with Alice

        // Slice 0: [0..600s] with Alice (S0) and Bob (S1), speaking across the [575..600s] overlap.
        let slice0 = makeDoc(
            id: "s0", title: "Ep", createdAt: "2026-12-07T10:00:00Z", duration: 600,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Speaker 1", isYou: false, totalSpeakingSeconds: 200, embedding: embAlice),
                MeetingSpeaker(id: "S1", displayName: "Speaker 2", isYou: false, totalSpeakingSeconds: 180, embedding: embBob),
            ],
            segments: [
                MeetingSegment(speakerId: "S0", start: 10, end: 20, text: "Hello everyone", words: [
                    MeetingWord(text: "Hello", start: 10, end: 10.5, speakerId: "S0", channel: .system),
                    MeetingWord(text: "everyone", start: 10.6, end: 11.2, speakerId: "S0", channel: .system),
                ], channel: .system),
                MeetingSegment(speakerId: "S1", start: 576, end: 598, text: "before seam and after seam", words: [
                    MeetingWord(text: "before", start: 578, end: 579, speakerId: "S1", channel: .system),
                    MeetingWord(text: "seam", start: 579.2, end: 580, speakerId: "S1", channel: .system),
                    // Widest pause here: 580..589 (9 s pause!)
                    MeetingWord(text: "and", start: 589, end: 590, speakerId: "S1", channel: .system),
                    MeetingWord(text: "after", start: 590.2, end: 591, speakerId: "S1", channel: .system),
                    MeetingWord(text: "seam", start: 591.2, end: 592, speakerId: "S1", channel: .system),
                ], channel: .system),
            ]
        )
        let map0 = stitcher.ingestSlice(
            sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 600, overlapPrefixSeconds: 0, doc: slice0)
        let bobGlobal = map0["S1"]!
        let aliceGlobal = map0["S0"]!

        // Slice 1: Rolling overlap [575..1175s] where local IDs flipped (local S0 = Bob, local S1 = Alice).
        let slice1 = makeDoc(
            id: "s1", title: "Ep", createdAt: "2026-12-07T10:00:00Z", duration: 600,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Speaker 1", isYou: false, totalSpeakingSeconds: 200, embedding: embBob),
                MeetingSpeaker(id: "S1", displayName: "Speaker 2", isYou: false, totalSpeakingSeconds: 150, embedding: embAliceSlightShift),
            ],
            segments: [
                MeetingSegment(speakerId: "S0", start: 1, end: 23, text: "before seam and after seam", words: [
                    MeetingWord(text: "before", start: 3, end: 4, speakerId: "S0", channel: .system),
                    MeetingWord(text: "seam", start: 4.2, end: 5, speakerId: "S0", channel: .system),
                    MeetingWord(text: "and", start: 14, end: 15, speakerId: "S0", channel: .system),
                    MeetingWord(text: "after", start: 15.2, end: 16, speakerId: "S0", channel: .system),
                    MeetingWord(text: "seam", start: 16.2, end: 17, speakerId: "S0", channel: .system),
                ], channel: .system),
                MeetingSegment(speakerId: "S1", start: 50, end: 60, text: "Great point Bob", words: [
                    MeetingWord(text: "Great", start: 50, end: 50.5, speakerId: "S1", channel: .system),
                    MeetingWord(text: "point", start: 50.6, end: 51.0, speakerId: "S1", channel: .system),
                    MeetingWord(text: "Bob", start: 51.1, end: 51.5, speakerId: "S1", channel: .system),
                ], channel: .system),
            ]
        )
        let map1 = stitcher.ingestSlice(
            sliceIndex: 1, sliceStartSeconds: 575, sliceEndSeconds: 1175, overlapPrefixSeconds: 25, doc: slice1)
        XCTAssertEqual(map1["S0"], bobGlobal, "Tier 1 overlap Hungarian must keep Bob's global ID despite local permutation")
        XCTAssertEqual(map1["S1"], aliceGlobal, "Tier 2 centroid matching must keep Alice's global ID")

        // Verify word-accurate seam deduplication: "before seam and after seam" appears ONCE (no duplicated words).
        let seamWords = stitcher.committedWords.filter { $0.start >= 575 && $0.start <= 600 }.map(\.text)
        XCTAssertEqual(seamWords, ["before", "seam", "and", "after", "seam"])

        // Slice 2: Disjoint slice 45 minutes later [3875..4100s] — Alice returns after long absence!
        let slice2 = makeDoc(
            id: "s2", title: "Ep", createdAt: "2026-12-07T10:00:00Z", duration: 225,
            speakers: [
                MeetingSpeaker(id: "S9", displayName: "Speaker 1", isYou: false, totalSpeakingSeconds: 40, embedding: embAliceSlightShift),
            ],
            segments: [
                MeetingSegment(speakerId: "S9", start: 5, end: 15, text: "I am back from the break", words: [
                    MeetingWord(text: "I", start: 5, end: 5.2, speakerId: "S9", channel: .system),
                    MeetingWord(text: "am", start: 5.3, end: 5.5, speakerId: "S9", channel: .system),
                    MeetingWord(text: "back", start: 5.6, end: 6.0, speakerId: "S9", channel: .system),
                ], channel: .system),
            ]
        )
        let map2 = stitcher.ingestSlice(
            sliceIndex: 2, sliceStartSeconds: 3875, sliceEndSeconds: 4100, overlapPrefixSeconds: 0, doc: slice2)
        XCTAssertEqual(map2["S9"], aliceGlobal, "returning speaker after 45-min absence must keep original global ID")
    }

    // MARK: - 8. Config Decoding Compatibility

    func testConfigDecodesNewAmbientAndStorageFieldsWithSafeDefaults() throws {
        let legacyJSON = Data(#"{"hotkey": "fn", "meetingLanguage": "en"}"#.utf8)
        let cfg = try JSONDecoder().decode(Config.self, from: legacyJSON)
        XCTAssertFalse(cfg.ambientEnabled)
        XCTAssertTrue(cfg.ambientDeferOnBatteryThermal)
        XCTAssertEqual(cfg.ambientExcludedApps, [])
        XCTAssertEqual(cfg.meetingStorageBudgetGB, 2.0, accuracy: 0.001)
        XCTAssertEqual(cfg.meetingAudioRetentionDays, 0)

        let customJSON = Data(#"{"ambientEnabled": true, "meetingStorageBudgetGB": 5.0, "meetingAudioRetentionDays": 30}"#.utf8)
        let custom = try JSONDecoder().decode(Config.self, from: customJSON)
        XCTAssertTrue(custom.ambientEnabled)
        XCTAssertEqual(custom.meetingStorageBudgetGB, 5.0, accuracy: 0.001)
        XCTAssertEqual(custom.meetingAudioRetentionDays, 30)
    }

    // MARK: - 9. System Track Speech Probe (Silent-System Dual-Channel Fallback)

    func testSystemSpeechProbeRejectsBriefChimeAndExtractsCompactActiveWindow() {
        let sr = 16_000
        // 1. 60-second silent track with a single 80 ms chime (4 frames >= 0.008) -> rejected (< 0.4 s)!
        var chimeTrack = [Float](repeating: 0, count: 60 * sr)
        let chime = makeTone(seconds: 0.08, freq: 880, amp: 0.15)
        chimeTrack.replaceSubrange((20 * sr)..<(20 * sr + chime.count), with: chime)
        let chimeProbe = MeetingASRRunner.buildSystemSpeechProbeBuffer(chimeTrack, thresholdRMS: 0.008)
        XCTAssertLessThan(chimeProbe.activeSeconds, 0.4)
        XCTAssertTrue(chimeProbe.probeSamples.isEmpty, "brief notification chime must not produce a probe buffer")

        // 2. 120-second silent track with one 4-second active clip -> extracts only that ~4.6 s window.
        var clipTrack = [Float](repeating: 0, count: 120 * sr)
        let clip = makeTone(seconds: 4.0, freq: 320, amp: 0.12)
        clipTrack.replaceSubrange((50 * sr)..<(50 * sr + clip.count), with: clip)
        let clipProbe = MeetingASRRunner.buildSystemSpeechProbeBuffer(clipTrack, thresholdRMS: 0.008, maxProbeSeconds: 25.0)
        XCTAssertEqual(clipProbe.activeSeconds, 4.0, accuracy: 0.1)
        XCTAssertGreaterThan(clipProbe.probeSamples.count, Int(3.8 * Double(sr)))
        XCTAssertLessThan(clipProbe.probeSamples.count, Int(6.0 * Double(sr)))

        // 3. 120-second fully active track -> caps probe buffer around maxProbeSeconds (25 s + separators).
        let fullActive = makeTone(seconds: 120.0, freq: 280, amp: 0.10)
        let cappedProbe = MeetingASRRunner.buildSystemSpeechProbeBuffer(fullActive, thresholdRMS: 0.008, maxProbeSeconds: 25.0)
        XCTAssertEqual(cappedProbe.activeSeconds, 120.0, accuracy: 0.2)
        XCTAssertGreaterThan(cappedProbe.probeSamples.count, Int(20.0 * Double(sr)))
        XCTAssertLessThanOrEqual(cappedProbe.probeSamples.count, Int(27.0 * Double(sr)))
    }

    // MARK: - 10. Playback Mixer Plan & Tuned Sound Event Filtering

    func testAudioMixerPlanMutesSpecificSpeakerPreservesDoubleTalkAndGatesSounds() {
        let segs: [MeetingSegment] = [
            MeetingSegment(speakerId: "A", start: 1.0, end: 5.0, text: "Hello from A"),
            MeetingSegment(speakerId: "B", start: 6.0, end: 10.0, text: "Muted turn from B"),
            // Simultaneous double-talk: A speaks [12..15] while muted B overlaps [13..16]
            MeetingSegment(speakerId: "A", start: 12.0, end: 15.0, text: "A keeps talking"),
            MeetingSegment(speakerId: "B", start: 13.0, end: 16.0, text: "B overlaps then continues"),
        ]

        // 1. Pass-through when nothing muted or soloed.
        let pass = MeetingAudioMixerPlan.build(segments: segs, mutedSpeakerIds: [])
        XCTAssertTrue(pass.isPassThrough)
        XCTAssertEqual(pass.gain(at: 8.0), 1.0, accuracy: 0.001)

        // 2. Muting B silences B's exclusive turn [6..10] & exclusive tail [15.2..16],
        //    while keeping A's turn [1..5] AND double-talk [12..15] audible!
        let muteB = MeetingAudioMixerPlan.build(segments: segs, mutedSpeakerIds: ["B"])
        XCTAssertEqual(muteB.gain(at: 3.0), 1.0, accuracy: 0.01)
        XCTAssertEqual(muteB.gain(at: 8.0), 0.0, accuracy: 0.01)
        XCTAssertEqual(muteB.gain(at: 13.5), 1.0, accuracy: 0.01)
        XCTAssertEqual(muteB.gain(at: 15.6), 0.0, accuracy: 0.01)

        // 3. Mute Background Sounds silences non-speech gaps [0..0.8] and [10.3..11.8] while preserving voices.
        let voicesOnly = MeetingAudioMixerPlan.build(segments: segs, mutedSpeakerIds: [], muteBackgroundSounds: true)
        XCTAssertEqual(voicesOnly.gain(at: 0.2), 0.0, accuracy: 0.01)
        XCTAssertEqual(voicesOnly.gain(at: 3.0), 1.0, accuracy: 0.01)
        XCTAssertEqual(voicesOnly.gain(at: 11.0), 0.0, accuracy: 0.01)
        XCTAssertEqual(voicesOnly.nextAudibleTime(after: 0.2) ?? -1, 0.92, accuracy: 0.05)

        // 4. Tuned sound detector blocks unfiltered AudioSet-527 noise ("Fart", "Owl", "Mantra") and folds
        //    orchestral/soundtrack classes ("Scary music", "Timpani") cleanly into "Music" with 12 s coalescing.
        let labels = ["Fart", "Owl", "Scary music", "Timpani", "Crying"]
        let probs: [Float] = [0.85, 0.80, 0.58, 0.82, 0.42]
        let hits = MeetingSoundEventDetector.extractWindowEvents(probs: probs, labels: labels, start: 0, end: 2.55)
        XCTAssertEqual(hits.map(\.label), ["Music"], "only curated Music should pass; Fart/Owl/low-conf Crying must be filtered")

        let mergedMusic = MeetingSoundEventDetector.mergeWindowHits(
            [
                (label: "Music", category: "music", start: 0.0, end: 3.0, confidence: 0.6),
                (label: "Music", category: "music", start: 11.0, end: 14.0, confidence: 0.7),
            ],
            channel: .mic
        )
        XCTAssertEqual(mergedMusic.count, 1, "continuous background music within 12 s gap should coalesce into one span")
    }
}
