import AVFoundation
import XCTest

@testable import yap_helper

/// A finished recording is read from disk in parts, and gives the same results as it did in memory.
final class MeetingAudioTrackTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-track-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func noise(_ count: Int, peak: Float, seed: UInt64 = 7) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(state >> 40) / Float(1 << 23) - 1) * peak
        }
    }

    /// Bursts of sound with silence between them, quiet enough that the archive turns it up.
    private func talk(seconds: Int, peak: Float) -> [Float] {
        var x = noise(seconds * 16_000, peak: peak)
        for i in x.indices where (i / 8_000) % 3 == 0 { x[i] *= 0.02 }
        return x
    }

    /// Writes `samples` as WAV files of the given lengths, the last one taking the rest.
    private func write(_ samples: [Float], to folder: URL, lengths: [Int]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var at = 0
        for (i, n) in (lengths + [Int.max]).enumerated() where at < samples.count {
            let end = n > samples.count - at ? samples.count : at + n
            let wav = try PCM16WAVFile(creating: folder.appendingPathComponent(String(format: "%06d.wav", i)))
            try wav.append(floats: Array(samples[at..<end]))
            wav.close()
            at = end
        }
    }

    func testReadsTheSameSamplesAsLoadingEverything() throws {
        let folder = try temporaryFolder()
        try write(noise(200_000, peak: 0.9), to: folder, lengths: [16_000, 1, 70_001, 40_000])
        let all = try PCM16WAVFile.loadChunksDirectly(in: folder)
        let track = try XCTUnwrap(try MeetingAudioTrack(wavFilesIn: folder))
        XCTAssertEqual(track.count, 200_000)
        XCTAssertEqual(try track.readAll(), all)
        for range in [0..<1, 15_990..<16_010, 86_000..<86_010, 199_999..<200_000, 5..<199_000] {
            XCTAssertEqual(try track.read(range), Array(all[range]), "\(range)")
        }
        XCTAssertEqual(try track.read(199_990..<300_000), Array(all[199_990...]), "as much as there is")
        XCTAssertEqual(try track.read(300_000..<400_000), [])
        for frames in [1_000, 65_536, 500_000] {
            for source in [track, MeetingAudioTrack(samples: all)] {
                var joined: [Float] = []
                try source.forEachChunk(in: 100..<190_000, frames: frames) { chunk, start in
                    XCTAssertEqual(start, 100 + joined.count)
                    joined.append(contentsOf: chunk)
                }
                XCTAssertEqual(joined, Array(all[100..<190_000]))
            }
        }
        XCTAssertEqual(try track.scaled(by: 2).scaled(by: 0.25).read(0..<50), all[0..<50].map { $0 * 0.5 })
        XCTAssertNil(try MeetingAudioTrack(wavFilesIn: temporaryFolder()))
    }

    func testEveryStepGivesTheSameResultFromDisk() throws {
        let folder = try temporaryFolder()
        try write(talk(seconds: 90, peak: 0.02), to: folder, lengths: [16_000 * 60, 7_777])
        let all = try PCM16WAVFile.loadChunksDirectly(in: folder)
        let disk = try XCTUnwrap(try MeetingAudioTrack(wavFilesIn: folder))

        let skip = [100_000..<300_123]
        let a = MeetingASRRunner.activeAudioSpans(all, thresholdRMS: 0.008, mergeGapSeconds: 0.1, padSeconds: 0.05, skipping: skip)
        let b = try MeetingASRRunner.activeAudioSpans(in: disk, thresholdRMS: 0.008, mergeGapSeconds: 0.1, padSeconds: 0.05, skipping: skip)
        XCTAssertGreaterThan(a.spans.count, 10)
        XCTAssertEqual(a.activeSeconds, b.activeSeconds)
        XCTAssertEqual(a.spans.map(\.startSample), b.spans.map(\.startSample))
        XCTAssertEqual(a.spans.map(\.endSample), b.spans.map(\.endSample))

        XCTAssertEqual(
            MeetingASRRunner.buildSystemSpeechProbeBuffer(all, skipping: skip).probeSamples,
            try MeetingASRRunner.buildSystemSpeechProbeBuffer(in: disk, skipping: skip).probeSamples)

        let gain = MeetingBleedGate.normalizeQuietMicIfNeeded(all).gain
        XCTAssertGreaterThan(gain, 1.5)
        XCTAssertEqual(try MeetingBleedGate.quietMicGain(disk), gain)

        let labels = ["Speech", "Music"]
        let judge: ([Float]) -> [Float]? = { [0.01, $0[0] > 0 ? 0.9 : 0.1] }
        XCTAssertEqual(
            MeetingSoundEventDetector.musicVerdicts(samples16k: all, labels: labels, classify: judge),
            MeetingSoundEventDetector.musicVerdicts(in: disk, labels: labels, classify: judge))

        let expected = WaveformCache.compute(mic: all, sys: [])
        let streamed = try WaveformCache.compute(mic: disk, sys: MeetingAudioTrack(samples: []))
        XCTAssertEqual(streamed.mixed.count, expected.mixed.count)
        for (x, y) in zip(streamed.mixed, expected.mixed) { XCTAssertEqual(x, y, accuracy: 1e-3) }
    }

    func testACompressedRecordingIsUnpackedOnceAndLeavesNothingBehind() throws {
        let url = try temporaryFolder().appendingPathComponent("mic.m4a")
        XCTAssertTrue(MeetingStorageTier.writeCompactAAC(samples16k: talk(seconds: 20, peak: 0.4), to: url))
        let all = try MeetingStorageTier.decodeAudioFileTo16kMono(at: url)
        func leftovers() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
                .filter { $0.hasPrefix("yap-audio-") }
        }
        let track = try XCTUnwrap(try MeetingAudioTrack.decoding(url, maxInMemorySeconds: 0))
        XCTAssertEqual(try leftovers(), [], "the unpacked file has no name")
        XCTAssertEqual(track.count, all.count)
        for range in [0..<5_000, 100_000..<170_000, (all.count - 10)..<all.count] {
            for (x, y) in zip(try track.read(range), all[range]) { XCTAssertEqual(x, y, accuracy: 1.0 / 32_768) }
        }
        XCTAssertEqual(try MeetingAudioTrack.decoding(url)?.readAll(), all, "a short one is simply decoded")
        let broken = url.deletingLastPathComponent().appendingPathComponent("broken.m4a")
        try Data("not audio".utf8).write(to: broken)
        XCTAssertNil(try MeetingAudioTrack.decoding(broken))
    }

    func testAudioThatCannotBeReadIsNeverTakenForSilence() throws {
        let session = try temporaryFolder()
        let mic = session.appendingPathComponent("mic", isDirectory: true)
        try write(talk(seconds: 12, peak: 0.3), to: mic, lengths: [64_000, 64_000])
        try Data("{}".utf8).write(to: session.appendingPathComponent("transcript.json"))
        let track = try MeetingStorageTier.openChannel(.mic, in: session)
        // Cut short after it was opened.
        let second = mic.appendingPathComponent("000001.wav")
        try FileHandle(forWritingTo: second).truncate(atOffset: 1_000)
        XCTAssertThrowsError(try track.readAll())
        XCTAssertThrowsError(try MeetingASRRunner.activeAudioSpans(in: track))
        XCTAssertNil(MeetingSoundEventDetector.musicVerdicts(in: track, labels: ["Speech", "Music"]) { _ in [0, 1] })
        MeetingStorageTier.archiveToCompactTier(in: session, mic: track, sys: MeetingAudioTrack(samples: []))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mic.path).count, 3, "the recording is kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.appendingPathComponent("audio.m4a").path))

        // An older playback file must not pass for the one that could not be made.
        let playback = session.appendingPathComponent("audio.m4a")
        XCTAssertTrue(MeetingStorageTier.writeCompactAAC(samples16k: talk(seconds: 5, peak: 0.3), to: playback))
        let nothing = MeetingAudioTrack(samples: [])
        XCTAssertNil(MeetingStore.ensurePlaybackAudio(in: session, mic: track, sys: nothing, forceRegenerate: true))
        XCTAssertEqual(MeetingStore.ensurePlaybackAudio(in: session, mic: track, sys: nothing), playback)

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: second.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: second.path) }
        XCTAssertThrowsError(try MeetingStorageTier.openChannel(.mic, in: session))
    }

    // MARK: Memory

    /// The most this process has used above where it started, sampled while `body` runs.
    private func peakGrowthMB(_ body: () async throws -> Void) async rethrows -> Double {
        final class Watch: @unchecked Sendable {
            let lock = NSLock()
            var peak = 0.0
            var isOver = false
            func sample() -> Bool {
                let now = ProcessMemory.physicalFootprintMB()
                lock.lock(); defer { lock.unlock() }
                peak = max(peak, now)
                return !isOver
            }
        }
        let watch = Watch()
        let start = ProcessMemory.physicalFootprintMB()
        Thread.detachNewThread { while watch.sample() { usleep(3_000) } }
        defer { watch.lock.withLock { watch.isOver = true } }
        try await body()
        _ = watch.sample()
        return watch.lock.withLock { watch.peak } - start
    }

    /// A long recording that takes almost no disk space: one second of sound in each minute, and holes.
    private func writeLongChannel(_ folder: URL, minutes: Int, burst: [Float]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for minute in 0..<minutes {
            let url = folder.appendingPathComponent(String(format: "%06d.wav", minute))
            let wav = try PCM16WAVFile(creating: url)
            try wav.append(floats: burst.map { $0 * (0.5 + Float(minute % 7) * 0.05) })
            wav.close()
            try FileHandle(forWritingTo: url).truncate(atOffset: UInt64(PCM16WAVFile.headerSize + 60 * 16_000 * 2))
        }
    }

    private static func rms(_ x: ArraySlice<Float>) -> Float {
        (x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))).squareRoot()
    }

    func testALongSessionIsNeverHeldInMemory() async throws {
        let session = try temporaryFolder().appendingPathComponent("session", isDirectory: true)
        let minutes = 60
        let burst = noise(16_000, peak: 0.3)
        try writeLongChannel(session.appendingPathComponent("mic"), minutes: minutes, burst: burst)
        // Too little sound for anyone to be on the other end, so no recognizer is asked.
        try writeLongChannel(session.appendingPathComponent("sys"), minutes: minutes, burst: Array(burst[0..<30]))

        final class Heard: @unchecked Sendable {
            let lock = NSLock()
            var windows: [MeetingLongSessionFinalizer.SliceWindow] = []
            var wrong: [String] = []
        }
        let heard = Heard()
        var options = MeetingFinalizer.Options()
        options.denoiseBeforeTranscribe = false
        options.emotionTagging = false
        let level = Self.rms(burst[...])
        var doc: MeetingTranscriptDocument?
        let growth = try await peakGrowthMB {
            doc = try await MeetingFinalizer.finalizeSession(
                at: session, options: options,
                sliceTranscriber: { window, mic, sys in
                    let seconds = window.endSeconds - window.startSeconds
                    let isWhole = mic.count == Int(seconds * 16_000) && sys.count == mic.count
                    // The second of sound at the start of the first whole minute in this slice.
                    let minute = Int((window.startSeconds / 60).rounded(.up))
                    let at = (minute * 60 - Int(window.startSeconds)) * 16_000
                    let expected = level * (0.5 + Float(minute % 7) * 0.05)
                    let found = Self.rms(mic[(at + 1_000)..<(at + 15_000)])
                    heard.lock.withLock {
                        heard.windows.append(window)
                        if !isWhole || abs(found - expected) > expected * 0.1 {
                            heard.wrong.append("\(window.index): \(mic.count) samples, \(found) for \(expected)")
                        }
                    }
                    return MeetingTranscriptDocument(
                        id: "s", title: "", createdAt: "", endedAt: nil, status: .completed, captureMode: .singleMic,
                        languageMode: .auto,
                        speakers: [MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1")],
                        segments: [MeetingSegment(
                            speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: seconds - 60, end: seconds - 59,
                            text: "slice \(window.index)", channel: .mixed)])
                })
        }
        XCTAssertEqual(heard.windows, MeetingLongSessionFinalizer.planWindows(totalDurationSeconds: Double(minutes) * 60))
        XCTAssertEqual(heard.wrong, [])
        XCTAssertEqual(doc?.segments.count, heard.windows.count)
        XCTAssertEqual(try XCTUnwrap(doc?.metrics.durationSeconds), Double(minutes) * 60, accuracy: 0.1)
        // Archived whole, and only then deleted.
        for name in ["mic.m4a", "sys.m4a", "audio.m4a"] {
            let length = MeetingStorageTier.audioDurationSeconds(of: session.appendingPathComponent(name))
            XCTAssertEqual(try XCTUnwrap(length, name), Double(minutes) * 60, accuracy: 1, name)
        }
        XCTAssertEqual(WaveformCache.load(in: session)?.mic.count, MeetingAudioPlayer.defaultWaveformBinCount)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: session.appendingPathComponent("mic").path), [])
        // One slice of both channels, copied a few times over. As samples the hour alone is 439 MB.
        print("an hour, two channels: peak growth \(Int(growth)) MB")
        XCTAssertLessThan(growth, 300)
    }
}
