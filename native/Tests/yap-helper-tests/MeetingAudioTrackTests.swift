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
        let track = try MeetingAudioTrack.decoding(url, maxInMemorySeconds: 0)
        XCTAssertEqual(try leftovers(), [], "the unpacked file has no name")
        XCTAssertEqual(track.count, all.count)
        for range in [0..<5_000, 100_000..<170_000, (all.count - 10)..<all.count] {
            for (x, y) in zip(try track.read(range), all[range]) { XCTAssertEqual(x, y, accuracy: 1.0 / 32_768) }
        }
        XCTAssertEqual(try MeetingAudioTrack.decoding(url).readAll(), all, "a short one is simply decoded")
        let broken = url.deletingLastPathComponent().appendingPathComponent("broken.m4a")
        try Data("not audio".utf8).write(to: broken)
        XCTAssertThrowsError(try MeetingAudioTrack.decoding(broken))

        // A file that keeps its name must not be filled.
        var isCut = true
        XCTAssertNoThrow(try MeetingAudioTrack.decoding(url, maxInMemorySeconds: 0) { path in
            defer { isCut = false }
            if isCut { errno = EINTR; return -1 }
            return unlink(path)
        }, "a signal is no failure")
        var named = ""
        XCTAssertThrowsError(try MeetingAudioTrack.decoding(url, maxInMemorySeconds: 0) { path in
            named = path
            errno = EPERM
            return -1
        }) {
            guard case MeetingAudioTrack.Failure.cannotUnpackPrivately = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(named.contains("yap-audio-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: named))
    }

    func testAFileThatIsNotARecordingIsNeitherReadNorChanged() throws {
        let root = try temporaryFolder()
        let good = root.appendingPathComponent("good", isDirectory: true)
        try write(noise(4_000, peak: 0.5), to: good, lengths: [])
        let recording = try Data(contentsOf: good.appendingPathComponent("000000.wav"))
        // A recording that would be repaired, were it in its own place, and a file that is none.
        let unfinished = PCM16WAVFile.makeHeader(dataBytes: 0, sampleRate: 16_000) + recording.dropFirst(44) + Data([1])
        let other = Data(repeating: 0x58, count: 201)
        let cases: [(name: String, bytes: Data, place: (URL, URL) throws -> Void)] = [
            ("link to another file", other, { try FileManager.default.createSymbolicLink(at: $1, withDestinationURL: $0) }),
            ("link to a recording", unfinished, { try FileManager.default.createSymbolicLink(at: $1, withDestinationURL: $0) }),
            ("second name of another file", other, { try FileManager.default.linkItem(at: $0, to: $1) }),
            ("second name of a recording", unfinished, { try FileManager.default.linkItem(at: $0, to: $1) }),
            ("not a recording", other, { try FileManager.default.moveItem(at: $0, to: $1) }),
            ("a recording that lost its end", recording.dropLast(100), { try FileManager.default.moveItem(at: $0, to: $1) }),
        ]
        for (i, c) in cases.enumerated() {
            let victim = root.appendingPathComponent("victim-\(i)")
            let mic = root.appendingPathComponent("mic-\(i)", isDirectory: true)
            try c.bytes.write(to: victim)
            try write(noise(2_000, peak: 0.5), to: mic, lengths: [])
            let wav = mic.appendingPathComponent("000001.wav")
            try c.place(victim, wav)
            XCTAssertThrowsError(try MeetingAudioTrack(wavFilesIn: mic), c.name)
            XCTAssertThrowsError(try PCM16WAVFile.loadChunksDirectly(in: mic), c.name)
            XCTAssertFalse(PCM16WAVFile.repairHeaderIfNeeded(at: wav), c.name)
            XCTAssertEqual(try Data(contentsOf: wav), c.bytes, c.name)
        }
        // A pipe is not waited for, and a folder that is a link is not gone into.
        let piped = root.appendingPathComponent("piped", isDirectory: true)
        try FileManager.default.createDirectory(at: piped, withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(piped.appendingPathComponent("000000.wav").path, 0o600), 0)
        XCTAssertThrowsError(try MeetingAudioTrack(wavFilesIn: piped))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
        XCTAssertThrowsError(try MeetingAudioTrack(wavFilesIn: link))

        // Swapped for a link after it was opened.
        let track = try XCTUnwrap(try MeetingAudioTrack(wavFilesIn: good))
        let wav = good.appendingPathComponent("000000.wav")
        let moved = root.appendingPathComponent("moved.wav")
        try FileManager.default.moveItem(at: wav, to: moved)
        try FileManager.default.createSymbolicLink(at: wav, withDestinationURL: moved)
        XCTAssertThrowsError(try track.readAll())
    }

    func testARecordingYapWasKilledOverIsRepaired() throws {
        let folder = try temporaryFolder()
        try write(noise(4_000, peak: 0.5), to: folder, lengths: [])
        let wav = folder.appendingPathComponent("000000.wav")
        let whole = try Data(contentsOf: wav)
        try (PCM16WAVFile.makeHeader(dataBytes: 0, sampleRate: 16_000) + whole.dropFirst(44) + Data([1])).write(to: wav)
        // Killed before anything was written, and not done being rewritten.
        try Data().write(to: folder.appendingPathComponent("000001.wav"))
        try Data("x".utf8).write(to: folder.appendingPathComponent(".000000.wav.scrub.tmp.wav"))
        XCTAssertEqual(try MeetingAudioTrack(wavFilesIn: folder)?.count, 4_000)
        XCTAssertEqual(try Data(contentsOf: wav), whole)
        XCTAssertFalse(PCM16WAVFile.repairHeaderIfNeeded(at: wav), "nothing left to do")
    }

    func testAChannelThatCannotBeOpenedStopsTheSession() async throws {
        let session = try temporaryFolder()
        let mic = session.appendingPathComponent("mic", isDirectory: true)
        let sys = session.appendingPathComponent("sys", isDirectory: true)
        try write(talk(seconds: 3, peak: 0.3), to: mic, lengths: [16_000, 16_000])
        try write(talk(seconds: 3, peak: 0.3), to: sys, lengths: [16_000, 16_000])
        try Data("{}".utf8).write(to: session.appendingPathComponent("transcript.json"))
        func setMode(_ mode: Int, _ url: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        defer { try? setMode(0o700, sys) }
        // Closed altogether, only its names readable, and its names not readable.
        for mode in [0, 0o400, 0o300] {
            try setMode(mode, sys)
            XCTAssertThrowsError(try MeetingAudioTrack(wavFilesIn: sys), "\(mode)")
            XCTAssertThrowsError(try MeetingStorageTier.openChannel(.system, in: session), "\(mode)")
            XCTAssertNoThrow(try MeetingStorageTier.openChannel(.mic, in: session))
            do {
                _ = try await MeetingFinalizer.finalizeSession(at: session, options: .init())
                XCTFail("finished with one channel: \(mode)")
            } catch MeetingAudioTrack.Failure.unreadable {}
            XCTAssertFalse(AmbientEpisodeArchiver.archiveSpool(in: session, gain: 1, waveform: nil))
            XCTAssertFalse(MeetingStorageTier.writeCompactAAC(
                streamingFromWAVChunksIn: mic, mixingWith: sys, to: session.appendingPathComponent("audio.m4a")))
        }
        try setMode(0o700, sys)
        for channel in [mic, sys] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: channel.path).count, 3)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.appendingPathComponent("audio.m4a").path))

        // Once both can be read, both are archived whole, and only then deleted.
        XCTAssertTrue(AmbientEpisodeArchiver.archiveSpool(in: session, gain: 1, waveform: nil))
        for name in ["mic.m4a", "sys.m4a", "audio.m4a"] {
            let samples = try MeetingAudioTrack.decoding(session.appendingPathComponent(name)).readAll()
            XCTAssertEqual(Double(samples.count), 48_000, accuracy: 2_500, name)
            XCTAssertGreaterThan(Self.rms(samples[...]), 0.05, name)
        }
        for channel in [mic, sys] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: channel.path), [])
        }
    }

    func testARecordingThatFailsHalfWayIsNotTakenForAWholeOne() throws {
        let folder = try temporaryFolder()
        let sound = talk(seconds: 60, peak: 0.3)
        func make(_ name: String, _ settings: [String: Any]) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: url)
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
            for start in stride(from: 0, to: sound.count, by: 16_000) {
                buffer.frameLength = 16_000
                buffer.floatChannelData![0].update(from: Array(sound[start..<(start + 16_000)]), count: 16_000)
                try file.write(from: buffer)
            }
            return url
        }
        func aac(_ rate: Double) -> [String: Any] {
            [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
        }
        func pcm(_ rate: Double) -> [String: Any] {
            [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
             AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        }
        func keep(_ share: Double, of url: URL) throws {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(Double(try file.seekToEnd()) * share))
        }
        // At 24 kHz it goes through a converter as well.
        for (name, settings) in [
            ("a.m4a", aac(16_000)), ("a.caf", aac(16_000)), ("a.wav", pcm(16_000)), ("b.m4a", aac(24_000)), ("b.wav", pcm(24_000)),
        ] {
            let url = try make(name, settings)
            var whole = 0
            try MeetingStorageTier.decodeAudioFileTo16kMono(at: url) { whole += $0.count }
            let rate = try XCTUnwrap(settings[AVSampleRateKey] as? Double)
            XCTAssertEqual(Double(whole), 960_000 * 16_000 / rate, accuracy: 2_500, name)
            for share in [0.5, 0.97] {
                let url = try make(name, settings)
                var heard = 0
                XCTAssertThrowsError(try MeetingStorageTier.decodeAudioFileTo16kMono(at: url) { chunk in
                    if heard == 0 { try keep(share, of: url) }
                    heard += chunk.count
                }, "\(name) cut to \(share)")
                XCTAssertGreaterThan(heard, 0, name)
            }
        }
        let cut = try make("cut.caf", aac(16_000))
        try keep(0.6, of: cut)
        XCTAssertThrowsError(try MeetingAudioTrack.decoding(cut))
        XCTAssertThrowsError(try MeetingAudioTrack.decoding(cut, maxInMemorySeconds: 0))

        // A length that was only an estimate, a little too long, is not a failure.
        let long = try make("long.caf", aac(16_000))
        let count = try MeetingStorageTier.decodeAudioFileTo16kMono(at: long).count
        var bytes = try Data(contentsOf: long)
        // The number of valid frames: after the chunk's name, its size and the number of packets.
        let at = try XCTUnwrap(bytes.range(of: Data("pakt".utf8))).upperBound + 16
        let frames = bytes[at..<(at + 8)].reduce(Int64(0)) { $0 << 8 | Int64($1) } + 1_500
        for i in 0..<8 { bytes[at + i] = UInt8(truncatingIfNeeded: frames >> Int64(56 - 8 * i)) }
        try bytes.write(to: long)
        XCTAssertGreaterThan(try AVAudioFile(forReading: long).length, Int64(count) + 1_000)
        XCTAssertGreaterThanOrEqual(try MeetingAudioTrack.decoding(long).count, count)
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

    // MARK: Erasing

    private func peak(_ x: ArraySlice<Float>) -> Float { x.map(abs).max() ?? 0 }

    func testErasingFailsWhenAChunkCannotBeRead() throws {
        for locked in 0..<2 {
            let session = try temporaryFolder()
            let mic = session.appendingPathComponent("mic")
            try write(noise(32_000, peak: 0.5), to: mic, lengths: [16_000])
            let chunks = (0..<2).map { mic.appendingPathComponent(String(format: "%06d.wav", $0)) }
            let before = try Data(contentsOf: chunks[locked])
            XCTAssertEqual(chmod(chunks[locked].path, 0), 0)
            func erase() -> Bool {
                AmbientEpisodeArchiver.scrubArchivedAudio(in: session, spans: [(start: 0.5, end: 1.5)])
            }

            XCTAssertFalse(erase(), "chunk \(locked) still has its sound")
            // The other one was erased all the same, and in the right place.
            let other = try PCM16WAVFile.readFloats(from: chunks[1 - locked])
            XCTAssertEqual(other.count, 16_000)
            XCTAssertEqual(peak(locked == 1 ? other[8_000...] : other[..<8_000]), 0)
            XCTAssertGreaterThan(peak(locked == 1 ? other[..<7_000] : other[9_000...]), 0.4)
            XCTAssertEqual(chmod(chunks[locked].path, 0o600), 0)
            XCTAssertEqual(try Data(contentsOf: chunks[locked]), before, "left as it was")

            XCTAssertTrue(erase())
            let all = try PCM16WAVFile.loadChunksDirectly(in: mic)
            XCTAssertEqual(all.count, 32_000)
            XCTAssertEqual(peak(all[8_000..<24_000]), 0)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mic.path).count, 2, "no draft left")
        }
    }

    func testErasingFailsForAnythingThatStaysAsItWas() throws {
        let fm = FileManager.default
        let spans = [(start: 0.5, end: 1.5)]
        let sound = noise(32_000, peak: 0.5)

        // Nothing in the way, and a chunk that cannot be read but has none of the audio in question.
        for lastIsLocked in [false, true] {
            let session = try temporaryFolder()
            try write(sound, to: session.appendingPathComponent("mic"), lengths: [24_000])
            XCTAssertTrue(MeetingStorageTier.writeCompactAAC(samples16k: sound, to: session.appendingPathComponent("audio.m4a")))
            if lastIsLocked { XCTAssertEqual(chmod(session.appendingPathComponent("mic/000001.wav").path, 0), 0) }
            XCTAssertTrue(AmbientEpisodeArchiver.scrubArchivedAudio(in: session, spans: spans))
            let playback = try MeetingStorageTier.decodeAudioFileTo16kMono(at: session.appendingPathComponent("audio.m4a"))
            XCTAssertLessThan(peak(playback[12_000..<20_000]), 0.01)
        }

        for kind in ["mic folder", "mic/000000.wav", "sys/000000.wav", "audio.m4a", "audio.wav", "mic.m4a", "sys.m4a",
                     "a link", "a second name", "a folder that cannot be written"] {
            let session = try temporaryFolder()
            let mic = session.appendingPathComponent("mic"), sys = session.appendingPathComponent("sys")
            try write(sound, to: mic, lengths: [])
            try write(sound, to: sys, lengths: [])
            for name in ["audio.m4a", "mic.m4a", "sys.m4a"] {
                XCTAssertTrue(MeetingStorageTier.writeCompactAAC(samples16k: sound, to: session.appendingPathComponent(name)))
            }
            let chunk = mic.appendingPathComponent("000000.wav")
            try fm.copyItem(at: chunk, to: session.appendingPathComponent("audio.wav"))
            let elsewhere = session.appendingPathComponent("elsewhere")
            var locked: URL?
            switch kind {
            case "a link":
                try fm.moveItem(at: chunk, to: elsewhere)
                try fm.createSymbolicLink(at: chunk, withDestinationURL: elsewhere)
            case "a second name": XCTAssertEqual(link(chunk.path, elsewhere.path), 0)
            case "mic folder": locked = mic
            case "a folder that cannot be written": locked = mic
            // Compressed ones are replaced whole, so they are damaged here.
            case let name where name.hasSuffix(".m4a"): try Data("no sound".utf8).write(to: session.appendingPathComponent(name))
            default: locked = session.appendingPathComponent(kind)
            }
            if let locked { XCTAssertEqual(chmod(locked.path, kind == "a folder that cannot be written" ? 0o500 : 0), 0) }
            // A damaged `audio.m4a` is made anew from the chunks, unless there are none.
            if kind == "audio.m4a" { try fm.removeItem(at: mic) }
            XCTAssertFalse(AmbientEpisodeArchiver.scrubArchivedAudio(in: session, spans: spans), kind)
            if let locked { XCTAssertEqual(chmod(locked.path, 0o700), 0) }

            // What could be erased was, and never made anew from a chunk that still has the sound.
            if kind != "audio.m4a" {
                let playback = try MeetingStorageTier.decodeAudioFileTo16kMono(at: session.appendingPathComponent("audio.m4a"))
                XCTAssertLessThan(peak(playback[12_000..<20_000]), 0.01, kind)
                XCTAssertGreaterThan(peak(playback[..<6_000]), 0.1, kind)
            }
        }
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
