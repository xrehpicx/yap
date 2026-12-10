import AVFoundation
import Foundation
import XCTest

@testable import yap_helper

/// Deterministic tests for archived collaborative room meeting re-transcription:
/// 1. Archived multi-Mac collab sessions (manifest has `.peerChunk`, raw WAVs deleted, `audio.m4a`
///    present) route to the archived `audio.m4a` path instead of wiping `transcript.json` to 0 words.
/// 2. `processMultiMicSession` and `finalizeSession` never overwrite a non-empty `transcript.json`
///    when no audio exists on disk, and `CollabFinalPackage` never publishes a 0-segment transcript
///    for a session whose `audio.m4a` has substantial duration (> 10 s).
/// 3. `CollabSessionState.blocksLocalFinalize` allows retranscribe on `.packageImported` when the
///    transcript is missing/empty OR when only the imported full room `audio.m4a` exists (no local
///    partial WAVs), while still blocking when partial local WAVs would clobber a non-empty
///    imported host transcript.
/// 4. Chunked `MeetingStorageTier.decodeAudioFileTo16kMono` cleanly decodes 16 kHz mono AAC inside
///    both `caff` containers with `.m4a` extension (written by `MeetingPlaybackAudioWriter`) and
///    MP4 `.m4a` containers (written by `MeetingStorageTier.writeCompactAAC`).
final class CollabArchivedRetranscribeTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-collab-archived-retranscribe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Helpers

    private struct ScriptedASR: MeetingASRProvider {
        let words: [MeetingTimedWord]
        let onRequest: (@Sendable (MeetingASRRequest) -> Void)?

        init(words: [MeetingTimedWord], onRequest: (@Sendable (MeetingASRRequest) -> Void)? = nil) {
            self.words = words
            self.onRequest = onRequest
        }

        func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord] {
            onRequest?(request)
            return words
        }
    }

    private func makeSineWave(seconds: Double, sampleRate: Int = 16_000, freqHz: Double = 440, amplitude: Float = 0.25) -> [Float] {
        let count = Int((seconds * Double(sampleRate)).rounded())
        var out = [Float](repeating: 0, count: count)
        let omega = 2.0 * Double.pi * freqHz / Double(sampleRate)
        for i in 0..<count {
            out[i] = amplitude * Float(sin(omega * Double(i)))
        }
        return out
    }

    private func writeWAV(_ samples: [Float], to url: URL, sampleRate: Int = 16_000) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let wav = try PCM16WAVFile(creating: url, sampleRate: sampleRate)
        try wav.append(floats: samples)
        wav.close(sync: true)
    }

    private func writeCollabPlaybackM4A(samples: [Float], in sessionDir: URL) throws -> URL {
        let writer = try XCTUnwrap(MeetingPlaybackAudioWriter(
            sessionDir: sessionDir,
            sampleRate: 16_000,
            expectedTotalFrames: Int64(samples.count)
        ))
        try writer.append(samples)
        return try XCTUnwrap(writer.finish())
    }

    private func makeCollabInfo(host: String, peer: String, local: String? = nil, role: CollabRole = .host) -> MeetingCollabInfo {
        MeetingCollabInfo(
            roomId: "room-archived-test",
            hostDeviceId: host,
            hostEpoch: 1,
            participants: [
                CollabParticipantInfo(deviceId: host, displayName: "Raj", role: .host, joinedAtSessionSeconds: 0),
                CollabParticipantInfo(deviceId: peer, displayName: "Mia", role: .peer, joinedAtSessionSeconds: 0),
            ],
            localDeviceId: local ?? host,
            role: role
        )
    }

    private func writeCollabManifest(
        in dir: URL,
        sessionId: String,
        host: String,
        peer: String,
        title: String = "Weekly Architecture Sync"
    ) throws {
        let info = makeCollabInfo(host: host, peer: peer)
        let events: [MeetingManifestEvent] = [
            .sessionStart(
                id: sessionId,
                title: title,
                createdAt: "2026-12-10T09:00:00Z",
                captureMode: .dualChannel,
                languageMode: .english,
                startHostTime: 0
            ),
            .collabStarted(info),
            .chunkClosed(MeetingChunkRecord(
                channel: .mic, index: 0, filename: "000000.wav",
                startSampleIndex: 0, frameCount: 32_000, sampleRate: 16_000,
                anchors: [MeetingTimeAnchor(sampleIndex: 0, hostTime: 0, sessionSeconds: 0)]
            )),
            .peerChunk(MeetingChunkRecord(
                channel: .mic, index: 0, filename: "000000.wav",
                startSampleIndex: 0, frameCount: 32_000, sampleRate: 16_000,
                anchors: [MeetingTimeAnchor(sampleIndex: 0, hostTime: 0, sessionSeconds: 0)],
                peerId: peer
            )),
            .sessionEnd(endedAt: "2026-12-10T09:10:00Z", durationSeconds: 600),
        ]
        for ev in events {
            try MeetingStore.appendManifestEvent(ev, in: dir)
        }
    }

    private func makeNonEmptyDoc(
        id: String,
        title: String = "Weekly Architecture Sync",
        collab: MeetingCollabInfo? = nil,
        isPinned: Bool = true,
        speakerRenames: [String: String] = ["SPEAKER_00": "Alice"]
    ) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: id,
            title: title,
            createdAt: "2026-12-10T09:00:00Z",
            endedAt: "2026-12-10T09:10:00Z",
            status: .completed,
            captureMode: .singleMic,
            languageMode: .english,
            speakers: [
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Alice", isYou: false, totalSpeakingSeconds: 4, turnCount: 1, wordCount: 5)
            ],
            segments: [
                MeetingSegment(
                    speakerId: "SPEAKER_00",
                    speakerLabel: "Alice",
                    start: 1.0,
                    end: 5.0,
                    text: "We should ship this today.",
                    channel: .mic
                )
            ],
            metrics: MeetingQualityMetadata(durationSeconds: 10, wordCount: 5, speakerCount: 1),
            speakerRenames: speakerRenames,
            collab: collab,
            isPinned: isPinned
        )
    }

    // MARK: - 1. Archived Multi-Mac Collab Routing & Fallback

    func testArchivedCollabSessionRoutesToAudioM4AInsteadOfEmptyMultiMicGrid() async throws {
        let dir = tempRoot.appendingPathComponent("archived-collab", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let host = UUID().uuidString.lowercased()
        let peer = UUID().uuidString.lowercased()
        let collab = makeCollabInfo(host: host, peer: peer)
        try writeCollabManifest(in: dir, sessionId: "archived-collab", host: host, peer: peer)

        // Create archived `audio.m4a` (caff/AAC container from MeetingPlaybackAudioWriter)
        // with empty `mic/`, `sys/`, and deleted `peers/` (post-Tier-2 archival state).
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("mic", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sys", isDirectory: true), withIntermediateDirectories: true)
        let audioURL = try writeCollabPlaybackM4A(samples: makeSineWave(seconds: 3.0), in: dir)
        let originalAudioData = try Data(contentsOf: audioURL)

        let prior = makeNonEmptyDoc(id: "archived-collab", collab: collab, isPinned: true, speakerRenames: ["SPEAKER_00": "Alice"])
        try MeetingStore.saveTranscript(prior, in: dir)

        // Zero raw WAVs on disk -> must NOT route to multi-mic WAV fusion even though manifest has `.peerChunk`.
        XCTAssertFalse(MeetingCollabSessionLayout.hasAnyRawWAVAudio(in: dir))
        XCTAssertFalse(
            MeetingCollabSessionLayout.isMultiMicSession(dir),
            "Archived collab session with deleted WAVs must fall through to audio.m4a path"
        )

        // `loadChannelSamples` transparently decodes `audio.m4a` even for archived collab sessions.
        let loadedMic = MeetingStorageTier.loadChannelSamples(channel: .mic, in: dir)
        XCTAssertGreaterThan(loadedMic.count, 40_000, "loadChannelSamples must decode archived audio.m4a (~3 s)")
        XCTAssertTrue(MeetingStorageTier.loadChannelSamples(channel: .system, in: dir).isEmpty)

        // Direct call to `processMultiMicSession` must ALSO fall back to archived `audio.m4a`
        // instead of wiping `transcript.json` to 0 words.
        let asr = ScriptedASR(words: [
            MeetingTimedWord(text: "Archived", start: 0.5, end: 1.0, speakerId: "SPEAKER_00", channel: .mic),
            MeetingTimedWord(text: "room", start: 1.0, end: 1.4, speakerId: "SPEAKER_00", channel: .mic),
            MeetingTimedWord(text: "recovered", start: 1.4, end: 2.0, speakerId: "SPEAKER_00", channel: .mic),
        ])
        let doc = try await MeetingFinalizer.processMultiMicSession(
            at: dir,
            asr: asr,
            useDefaultProviders: false,
            voiceprintRoot: tempRoot
        )

        XCTAssertEqual(doc.segments.count, 1)
        XCTAssertEqual(doc.segments.first?.text, "Archived room recovered")
        XCTAssertEqual(doc.collab?.roomId, collab.roomId, "collab metadata must be preserved")
        XCTAssertTrue(doc.isPinned, "pinned flag must be preserved")
        XCTAssertEqual(doc.title, "Weekly Architecture Sync", "title must be preserved")
        XCTAssertEqual(doc.speakerRenames["SPEAKER_00"], "Alice", "speaker renames must be preserved")
        XCTAssertEqual(doc.segments.first?.speakerLabel, "Alice")

        // Existing `audio.m4a` must remain untouched byte-for-byte.
        let afterAudioData = try Data(contentsOf: audioURL)
        XCTAssertEqual(afterAudioData.sha256Hex, originalAudioData.sha256Hex, "audio.m4a must not be re-encoded or deleted")

        // Header-only 44-byte empty WAV must NOT count as readable raw WAV audio.
        let emptyWavURL = dir.appendingPathComponent("mic/000000.wav")
        try Data(repeating: 0, count: PCM16WAVFile.headerSize).write(to: emptyWavURL)
        XCTAssertFalse(MeetingCollabSessionLayout.isMultiMicSession(dir), "0-frame WAV header must not trigger multi-mic routing")
        try FileManager.default.removeItem(at: emptyWavURL)

        // Once a real peer WAV with audio frames exists, `isMultiMicSession` returns true.
        let peerWav = dir.appendingPathComponent("peers/\(peer)/000000.wav")
        try writeWAV(makeSineWave(seconds: 0.5), to: peerWav)
        XCTAssertTrue(MeetingCollabSessionLayout.isMultiMicSession(dir))
    }

    func testLoadChannelSamplesDecodesAudioM4AWhenTranscriptJSONIsMissing() throws {
        let dir = tempRoot.appendingPathComponent("missing-transcript-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try writeCollabPlaybackM4A(samples: makeSineWave(seconds: 2.0), in: dir)

        XCTAssertNil(MeetingStore.loadTranscript(in: dir))
        let loaded = MeetingStorageTier.loadChannelSamples(channel: .mic, in: dir)
        XCTAssertGreaterThan(loaded.count, 28_000, "loadChannelSamples must decode audio.m4a even without transcript.json")
    }

    // MARK: - 2. Never Wipe Non-Empty Transcript & Never Publish Empty Host Package

    func testProcessMultiMicSessionWithEmptyTracksNeverWipesExistingNonEmptyTranscript() async throws {
        let dir = tempRoot.appendingPathComponent("no-audio-protect", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let host = UUID().uuidString.lowercased()
        let peer = UUID().uuidString.lowercased()
        let collab = makeCollabInfo(host: host, peer: peer)
        try writeCollabManifest(in: dir, sessionId: "no-audio-protect", host: host, peer: peer)

        let prior = makeNonEmptyDoc(id: "no-audio-protect", collab: collab)
        try MeetingStore.saveTranscript(prior, in: dir)

        // Zero audio files anywhere on disk (no WAVs, no audio.m4a, no mic.m4a/sys.m4a).
        let asr = ScriptedASR(words: [])
        do {
            _ = try await MeetingFinalizer.processMultiMicSession(
                at: dir,
                asr: asr,
                useDefaultProviders: false,
                voiceprintRoot: tempRoot
            )
            XCTFail("Expected processMultiMicSession to throw when no audio exists and prior transcript is non-empty")
        } catch let err as NSError {
            XCTAssertEqual(err.code, 42)
        }

        // `transcript.json` must remain untouched!
        let preserved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(preserved.segments.count, 1)
        XCTAssertEqual(preserved.segments.first?.text, "We should ship this today.")

        // `MeetingFinalizer.finalizeSession` must ALSO refuse to wipe a non-empty transcript when no audio exists.
        do {
            _ = try await MeetingFinalizer.finalizeSession(at: dir)
            XCTFail("Expected finalizeSession to throw when no audio exists and prior transcript is non-empty")
        } catch let err as NSError {
            XCTAssertEqual(err.code, 42)
        }

        let stillPreserved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(stillPreserved.segments.count, 1)
        XCTAssertEqual(stillPreserved.segments.first?.text, "We should ship this today.")
    }

    func testCollabFinalPackageRefusesEmptyTranscriptWhenAudioExceedsTenSeconds() throws {
        let dir = tempRoot.appendingPathComponent("host-empty-guard", isDirectory: true)
        let outDir = tempRoot.appendingPathComponent("outgoing", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let host = UUID().uuidString.lowercased()
        let peer = UUID().uuidString.lowercased()
        let collab = makeCollabInfo(host: host, peer: peer)

        // Write a 12-second audio.m4a (> 10 s threshold).
        _ = try writeCollabPlaybackM4A(samples: makeSineWave(seconds: 12.0), in: dir)

        // Empty 0-segment transcript.
        let emptyDoc = MeetingTranscriptDocument(
            id: "host-empty-guard",
            title: "Empty Room",
            createdAt: "2026-12-10T09:00:00Z",
            status: .completed,
            captureMode: .singleMic,
            speakers: [],
            segments: [],
            collab: collab
        )
        try MeetingStore.saveTranscript(emptyDoc, in: dir)

        XCTAssertFalse(
            CollabFinalPackage.isSafeToPublish(sessionDir: dir),
            "Must refuse publishing a 0-segment transcript when audio.m4a is > 10 s"
        )
        XCTAssertThrowsError(
            try CollabFinalPackage.prepare(
                sessionDir: dir, outgoingDir: outDir, roomId: collab.roomId, hostDeviceId: host, hostEpoch: 1
            )
        )

        // Once a valid non-empty transcript exists, publishing succeeds.
        let validDoc = makeNonEmptyDoc(id: "host-empty-guard", collab: collab)
        try MeetingStore.saveTranscript(validDoc, in: dir)
        XCTAssertTrue(CollabFinalPackage.isSafeToPublish(sessionDir: dir))
        let offer = try CollabFinalPackage.prepare(
            sessionDir: dir, outgoingDir: outDir, roomId: collab.roomId, hostDeviceId: host, hostEpoch: 1
        )
        XCTAssertEqual(offer.roomId, collab.roomId)
    }

    // MARK: - 3. Peer `blocksLocalFinalize` & `.packageImported` Retranscribe Safety

    func testBlocksLocalFinalizeRulesForPackageImportedSessions() throws {
        let host = UUID().uuidString.lowercased()
        let peer = UUID().uuidString.lowercased()
        let collab = makeCollabInfo(host: host, peer: peer, local: peer, role: .peer)

        func makePeerDir(_ name: String) throws -> URL {
            let dir = tempRoot.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            CollabSessionState(
                roomId: collab.roomId, role: .peer, hostDeviceId: host, hostEpoch: 1,
                localDeviceId: peer, phase: .packageImported, roomOffsetSeconds: 0, updatedAt: ""
            ).save(in: dir)
            return dir
        }

        // Case A: Partial local WAVs + non-empty imported host transcript -> MUST BLOCK.
        let dirPartialAndNonEmpty = try makePeerDir("peer-partial-nonempty")
        try writeWAV(makeSineWave(seconds: 1.0), to: dirPartialAndNonEmpty.appendingPathComponent("mic/000000.wav"))
        _ = try writeCollabPlaybackM4A(samples: makeSineWave(seconds: 4.0), in: dirPartialAndNonEmpty)
        try MeetingStore.saveTranscript(makeNonEmptyDoc(id: "peer-partial-nonempty", collab: collab), in: dirPartialAndNonEmpty)
        XCTAssertTrue(
            CollabSessionState.blocksLocalFinalize(dirPartialAndNonEmpty),
            "Must keep blocking when partial local WAVs exist alongside a non-empty imported transcript"
        )

        // Case B: Empty imported transcript (broken host package) even with local WAVs -> MUST ALLOW,
        // and `loadChannelSamples` must read the full imported `audio.m4a` (4 s), NOT the 1 s local WAV!
        let dirEmptyTranscript = try makePeerDir("peer-empty-transcript")
        try writeCollabManifest(in: dirEmptyTranscript, sessionId: "peer-empty-transcript", host: host, peer: peer)
        try writeWAV(makeSineWave(seconds: 1.0), to: dirEmptyTranscript.appendingPathComponent("mic/000000.wav"))
        _ = try writeCollabPlaybackM4A(samples: makeSineWave(seconds: 4.0), in: dirEmptyTranscript)
        let emptyDoc = MeetingTranscriptDocument(
            id: "peer-empty-transcript", title: "Room", createdAt: "2026-12-10T09:00:00Z",
            status: .completed, captureMode: .singleMic, speakers: [], segments: [], collab: collab
        )
        try MeetingStore.saveTranscript(emptyDoc, in: dirEmptyTranscript)
        XCTAssertFalse(
            CollabSessionState.blocksLocalFinalize(dirEmptyTranscript),
            "Must allow retranscribe when imported host transcript has 0 segments"
        )
        XCTAssertFalse(
            MeetingCollabSessionLayout.isMultiMicSession(dirEmptyTranscript),
            "Imported room package with audio.m4a must not route through multi-mic raw WAV fusion"
        )
        let loadedPeerAudio = MeetingStorageTier.loadChannelSamples(channel: .mic, in: dirEmptyTranscript)
        XCTAssertGreaterThan(loadedPeerAudio.count, 56_000, "Must decode 4 s imported audio.m4a rather than 1 s local WAV")
        XCTAssertTrue(MeetingStorageTier.loadChannelSamples(channel: .system, in: dirEmptyTranscript).isEmpty)

        // Case C: Missing transcript.json on `.packageImported` -> MUST ALLOW.
        let dirMissingTranscript = try makePeerDir("peer-missing-transcript")
        _ = try writeCollabPlaybackM4A(samples: makeSineWave(seconds: 2.0), in: dirMissingTranscript)
        XCTAssertFalse(
            CollabSessionState.blocksLocalFinalize(dirMissingTranscript),
            "Must allow retranscribe when imported transcript.json is missing"
        )

        // Case D: Non-empty imported transcript + NO local partial WAVs + full imported `audio.m4a` -> MUST ALLOW.
        let dirFullImportedOnly = try makePeerDir("peer-full-imported-only")
        _ = try writeCollabPlaybackM4A(samples: makeSineWave(seconds: 4.0), in: dirFullImportedOnly)
        try MeetingStore.saveTranscript(makeNonEmptyDoc(id: "peer-full-imported-only", collab: collab), in: dirFullImportedOnly)
        XCTAssertFalse(
            CollabSessionState.blocksLocalFinalize(dirFullImportedOnly),
            "Must allow retranscribe when no partial local WAVs remain and full imported audio.m4a is present"
        )

        // Case E: Non-empty imported transcript + NO audio at all (evicted) -> MUST BLOCK.
        let dirEvictedAudio = try makePeerDir("peer-evicted-audio")
        try MeetingStore.saveTranscript(makeNonEmptyDoc(id: "peer-evicted-audio", collab: collab), in: dirEvictedAudio)
        XCTAssertTrue(
            CollabSessionState.blocksLocalFinalize(dirEvictedAudio),
            "Must block when audio is gone and a non-empty imported transcript already exists"
        )

        // Case F: Host session (`phase == .hostFinal`) -> never blocked.
        let dirHostFinal = tempRoot.appendingPathComponent("host-final", isDirectory: true)
        try FileManager.default.createDirectory(at: dirHostFinal, withIntermediateDirectories: true)
        CollabSessionState(
            roomId: collab.roomId, role: .host, hostDeviceId: host, hostEpoch: 1,
            localDeviceId: host, phase: .hostFinal, roomOffsetSeconds: 0, updatedAt: ""
        ).save(in: dirHostFinal)
        XCTAssertFalse(CollabSessionState.blocksLocalFinalize(dirHostFinal))
    }

    // MARK: - 4. Chunked AAC/CAF `.m4a` Decode & Long-Session Windowing

    func testChunkedDecodeHandlesCAFAACWithM4AExtensionAndMP4AAC() throws {
        let dir = tempRoot.appendingPathComponent("aac-decode", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 10 seconds = 160,000 frames (> 2× default 65,536-frame chunk and > 9× 16,384-frame chunk).
        let input = makeSineWave(seconds: 10.0, sampleRate: 16_000, freqHz: 440, amplitude: 0.3)

        // 1. Exact format produced by `MeetingPlaybackAudioWriter`: CAF container (`caff`) with
        //    16 kHz mono AAC packets saved with `.m4a` extension.
        let cafM4A = try writeCollabPlaybackM4A(samples: input, in: dir)
        let header = try Data(contentsOf: cafM4A).prefix(4)
        XCTAssertEqual(String(decoding: header, as: UTF8.self), "caff", "MeetingPlaybackAudioWriter writes CAF container renamed to .m4a")

        let decodedSmallChunks = try MeetingStorageTier.decodeAudioFileTo16kMono(at: cafM4A, chunkFrames: 16_384)
        let decodedDefaultChunks = try MeetingStorageTier.decodeAudioFileTo16kMono(at: cafM4A)

        XCTAssertEqual(decodedSmallChunks.count, decodedDefaultChunks.count, "Chunk size must not change decoded sample count")
        XCTAssertGreaterThan(decodedDefaultChunks.count, 155_000, "10 s @ 16 kHz must decode ~160,000 frames")
        XCTAssertLessThan(decodedDefaultChunks.count, 165_000)

        // Verify signal energy survived AAC encode/decode cleanly.
        let meanSq = decodedDefaultChunks.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(decodedDefaultChunks.count)
        let rms = sqrt(meanSq)
        XCTAssertGreaterThan(rms, 0.12, "Decoded CAF/AAC audio must preserve sine wave RMS (~0.21)")
        XCTAssertLessThan(rms, 0.30)

        // 2. Compact MP4 `.m4a` container produced by `MeetingStorageTier.writeCompactAAC`.
        let mp4M4A = dir.appendingPathComponent("mic.m4a")
        XCTAssertTrue(MeetingStorageTier.writeCompactAAC(samples16k: input, to: mp4M4A))
        let decodedMP4 = try MeetingStorageTier.decodeAudioFileTo16kMono(at: mp4M4A, chunkFrames: 16_384)
        XCTAssertGreaterThan(decodedMP4.count, 155_000)
        XCTAssertLessThan(decodedMP4.count, 165_000)

        // 3. Verify 8h 46m (31,592 s / ~505.5M frames) bounded slice planning stays strictly bounded.
        let windows = MeetingLongSessionFinalizer.planWindows(totalDurationSeconds: 31_592.0)
        XCTAssertGreaterThanOrEqual(windows.count, 50)
        XCTAssertEqual(windows.first?.startSeconds, 0)
        XCTAssertEqual(windows.last?.endSeconds ?? 0, 31_592.0, accuracy: 0.01)
        for win in windows {
            XCTAssertLessThanOrEqual(
                win.endSeconds - win.startSeconds,
                MeetingLongSessionFinalizer.hardSliceSeconds + 0.01,
                "Every rolling slice must stay bounded <= 12 min"
            )
        }
    }
}
