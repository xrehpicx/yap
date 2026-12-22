import Accelerate
import AVFoundation
import FluidAudio
import Foundation

// MARK: - Precomputed Waveform Cache (`waveform.json`)

/// Precomputed 320-bin normalized RMS envelopes saved alongside `transcript.json` during
/// finalization (~4 KB), so opening a meeting in `MeetingAudioPlayer` takes ~1 ms and never loads
/// raw multi-hour PCM audio into daemon RAM.
struct WaveformCache: Codable, Equatable, Sendable {
    static let fileName = "waveform.json"
    static let currentVersion = 1

    var version: Int = currentVersion
    var binCount: Int
    var mic: [Float]
    var sys: [Float]
    var mixed: [Float]

    static func compute(
        mic: [Float],
        sys: [Float],
        binCount: Int = MeetingAudioPlayer.defaultWaveformBinCount
    ) -> WaveformCache {
        let micBins = mic.isEmpty ? [] : MeetingAudioPlayer.computeWaveformEnvelope(samples: mic, binCount: binCount)
        let sysBins = sys.isEmpty ? [] : MeetingAudioPlayer.computeWaveformEnvelope(samples: sys, binCount: binCount)
        let mixedBins: [Float]
        if !micBins.isEmpty && !sysBins.isEmpty {
            let n = min(micBins.count, sysBins.count)
            mixedBins = (0..<n).map { max(micBins[$0], sysBins[$0]) }
        } else if !micBins.isEmpty {
            mixedBins = micBins
        } else {
            mixedBins = sysBins
        }
        return WaveformCache(binCount: binCount, mic: micBins, sys: sysBins, mixed: mixedBins)
    }

    /// The same from tracks that may be on disk, a chunk at a time.
    static func compute(
        mic: MeetingAudioTrack, sys: MeetingAudioTrack, binCount: Int = MeetingAudioPlayer.defaultWaveformBinCount
    ) throws -> WaveformCache {
        func bins(_ track: MeetingAudioTrack) throws -> [Float] {
            guard !track.isEmpty else { return [] }
            var envelope = MeetingStreamingWaveformAccumulator(binCount: binCount, expectedTotalFrames: Int64(track.count))
            try track.forEachChunk { chunk, _ in envelope.append(Array(chunk)) }
            return envelope.finalize()
        }
        let micBins = try bins(mic), sysBins = try bins(sys)
        let mixed = micBins.isEmpty || sysBins.isEmpty ? micBins + sysBins : zip(micBins, sysBins).map { max($0, $1) }
        return WaveformCache(binCount: binCount, mic: micBins, sys: sysBins, mixed: mixed)
    }

    static func compute(fromPlaybackURL url: URL, binCount: Int = MeetingAudioPlayer.defaultWaveformBinCount) -> WaveformCache? {
        let bins = MeetingAudioPlayer.computeWaveformEnvelope(from: url, binCount: binCount)
        guard !bins.isEmpty else { return nil }
        return WaveformCache(binCount: binCount, mic: [], sys: [], mixed: bins)
    }

    static func load(in sessionDir: URL) -> WaveformCache? {
        let url = sessionDir.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(WaveformCache.self, from: data),
              !cache.mixed.isEmpty
        else { return nil }
        return cache
    }

    static func save(_ cache: WaveformCache, in sessionDir: URL) {
        guard !cache.mixed.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(cache) else { return }
        try? data.write(to: sessionDir.appendingPathComponent(fileName), options: .atomic)
    }
}

// MARK: - Tier 2 Compact Audio Archival

/// Compresses finalized hot PCM16 WAV chunks (`115–230 MB/hr`) into speech-tuned 24 kbps AAC-LC
/// `.m4a` (`~11.2 MB/hr`, 10–13× smaller with empirically identical WER/cpWER/DER), saves
/// `waveform.json`, and deletes the hot WAV chunks only after atomic verification.
enum MeetingStorageTier {
    /// Speech-tuned 24 kbps AAC-LC at 16 kHz mono (~11.2 MB/hr; universal macOS playback).
    static let compactBitRate = 24_000

    static let micArchiveName = "mic.m4a"
    static let sysArchiveName = "sys.m4a"

    /// Encodes 16 kHz mono Float samples to compact AAC-LC `.m4a` atomically.
    @discardableResult
    static func writeCompactAAC(samples16k: [Float], to destinationURL: URL, bitRate: Int = compactBitRate) -> Bool {
        writeCompactAAC(track: MeetingAudioTrack(samples: samples16k), to: destinationURL, bitRate: bitRate)
    }

    /// The same for a track that may be on disk, a chunk at a time.
    @discardableResult
    static func writeCompactAAC(track: MeetingAudioTrack, to destinationURL: URL, bitRate: Int = compactBitRate) -> Bool {
        guard !track.isEmpty else { return false }
        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else { return false }

        let fm = FileManager.default
        let tmpURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp.m4a")
        try? fm.removeItem(at: tmpURL)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        do {
            do {
                let outFile = try AVAudioFile(
                    forWriting: tmpURL,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                let chunkFrames = 65_536
                guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(chunkFrames)),
                      let dst = buffer.floatChannelData?[0]
                else {
                    try? fm.removeItem(at: tmpURL)
                    return false
                }
                try track.forEachChunk(frames: chunkFrames) { chunk, _ in
                    buffer.frameLength = AVAudioFrameCount(chunk.count)
                    dst.update(from: chunk.baseAddress!, count: chunk.count)
                    try outFile.write(from: buffer)
                }
            }
            guard let attrs = try? fm.attributesOfItem(atPath: tmpURL.path),
                  let size = attrs[.size] as? NSNumber, size.intValue > 256
            else {
                try? fm.removeItem(at: tmpURL)
                return false
            }
            try? fm.removeItem(at: destinationURL)
            try fm.moveItem(at: tmpURL, to: destinationURL)
            return true
        } catch {
            try? fm.removeItem(at: tmpURL)
            return false
        }
    }

    /// True when `sessionDir` holds a non-trivial playback mix (`audio.m4a` or `audio.wav`).
    static func hasUsablePlaybackAudio(in sessionDir: URL) -> Bool {
        let fm = FileManager.default
        let m4a = sessionDir.appendingPathComponent("audio.m4a")
        if let attrs = try? fm.attributesOfItem(atPath: m4a.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 256
        {
            return true
        }
        let wav = sessionDir.appendingPathComponent("audio.wav")
        if let attrs = try? fm.attributesOfItem(atPath: wav.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > Int64(PCM16WAVFile.headerSize)
        {
            return true
        }
        return false
    }

    /// True when `sessionDir` holds any archived audio (`audio.m4a`, `audio.wav`, `mic.m4a`, or `sys.m4a`).
    static func hasArchivedAudio(in sessionDir: URL) -> Bool {
        if hasUsablePlaybackAudio(in: sessionDir) { return true }
        let fm = FileManager.default
        for name in [micArchiveName, sysArchiveName] {
            let url = sessionDir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value, size > 256
            {
                return true
            }
        }
        return false
    }

    /// Decodes an audio file (`.m4a`, `caff`-container AAC saved with `.m4a`, `.wav`, etc.) into
    /// 16 kHz mono Float32 samples in safe bounded chunks (`65_536` frames per `AVAudioPCMBuffer`).
    ///
    /// Safe for 8+ hour (`500M+` frame) recordings: never allocates a giant `AVAudioPCMBuffer`,
    /// reserves exact output capacity once to avoid 2–3× geometric growth spikes, and treats a
    /// trailing AAC/CAF `file.length` overshoot error after decoded frames as clean EOF.
    static func decodeAudioFileTo16kMono(at url: URL, chunkFrames: Int = 65_536) throws -> [Float] {
        var samples: [Float] = []
        let estimated = (audioDurationSeconds(of: url) ?? 0) * 16_000
        if estimated > 0, estimated <= 1_000_000_000 { samples.reserveCapacity(Int(estimated.rounded(.up)) + 4096) }
        try decodeAudioFileTo16kMono(at: url, chunkFrames: chunkFrames) { samples.append(contentsOf: $0) }
        return samples
    }

    /// The same, handing over each piece as it is decoded and keeping none of them.
    static func decodeAudioFileTo16kMono(
        at url: URL, chunkFrames: Int = 65_536, onChunk: (UnsafeBufferPointer<Float>) throws -> Void
    ) throws {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        guard inputFormat.sampleRate > 0 else { return }
        let targetRate: Double = 16_000
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetRate,
            channels: 1,
            interleaved: false
        ) else {
            return
        }

        let boundedChunk = AVAudioFrameCount(max(4096, min(chunkFrames, 262_144)))
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: boundedChunk) else {
            return
        }

        let ratio = targetRate / inputFormat.sampleRate
        let totalLength = file.length

        var readAny = false
        let readChunk: () throws -> Bool = {
            if totalLength > 0 && file.framePosition >= totalLength {
                return false
            }
            let toRead: AVAudioFrameCount
            if totalLength > 0 {
                toRead = AVAudioFrameCount(min(Int64(boundedChunk), totalLength - file.framePosition))
            } else {
                toRead = boundedChunk
            }
            guard toRead > 0 else { return false }
            inputBuffer.frameLength = 0
            do {
                try file.read(into: inputBuffer, frameCount: toRead)
            } catch {
                // Packetized formats (AAC in MP4 or CAF) can report an estimated `file.length`
                // past the last decodable packet; once audio has already been decoded, treat a
                // trailing read error as EOF instead of discarding the whole recording.
                if readAny {
                    let remaining = totalLength > 0 ? max(0, totalLength - file.framePosition) : 0
                    Log.info("meeting storage: audio decode hit early EOF on \(url.lastPathComponent) (\(remaining) est. frames remaining): \(error.localizedDescription)")
                    return false
                }
                throw error
            }
            guard inputBuffer.frameLength > 0 else { return false }
            readAny = true
            return true
        }

        // Fast path: already 16 kHz mono Float32 non-interleaved (all Yap `.m4a` / `caff` archives).
        if inputFormat.sampleRate == targetRate
            && inputFormat.channelCount == 1
            && inputFormat.commonFormat == .pcmFormatFloat32
            && !inputFormat.isInterleaved
        {
            guard let ch = inputBuffer.floatChannelData?[0] else { return }
            while try readChunk() {
                try onChunk(UnsafeBufferPointer(start: ch, count: Int(inputBuffer.frameLength)))
            }
            return
        }

        // General path: chunked AVAudioConverter to 16 kHz mono Float32.
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            return try AudioConverter().resampleAudioFile(url).withUnsafeBufferPointer(onChunk)
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        let outCap = AVAudioFrameCount((Double(boundedChunk) * ratio).rounded(.up)) + 4096
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCap),
              let outCh = outputBuffer.floatChannelData?[0]
        else {
            return
        }

        var hasOutput = false
        var ended = false
        var readError: Error?
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if ended {
                outStatus.pointee = .endOfStream
                return nil
            }
            do {
                if try readChunk() {
                    outStatus.pointee = .haveData
                    return inputBuffer
                }
            } catch {
                readError = error
            }
            ended = true
            outStatus.pointee = .endOfStream
            return nil
        }

        var convError: NSError?
        while true {
            outputBuffer.frameLength = 0
            let status = converter.convert(to: outputBuffer, error: &convError, withInputFrom: inputBlock)
            if let readError { throw readError }
            if status == .error {
                if readAny && hasOutput { break }
                throw convError ?? NSError(
                    domain: "Yap",
                    code: 43,
                    userInfo: [NSLocalizedDescriptionKey: "Audio conversion failed for \(url.lastPathComponent)."]
                )
            }
            if outputBuffer.frameLength > 0 {
                hasOutput = true
                try onChunk(UnsafeBufferPointer(start: outCh, count: Int(outputBuffer.frameLength)))
            }
            if status == .endOfStream { break }
        }
    }

    /// Loads 16 kHz mono Float samples for `channel` from hot WAV chunks if present, transparently
    /// falling back to Tier 2 compact `.m4a` (`mic.m4a` / `sys.m4a`) or `audio.m4a` so
    /// re-transcribe works even after raw WAV deletion.
    static func loadChannelSamples(channel: MeetingChannel, in sessionDir: URL) -> [Float] {
        firstAudio(
            of: channel, in: sessionDir,
            wavFiles: { try? PCM16WAVFile.loadChunksDirectly(in: $0) },
            audioFile: { try? decodeAudioFileTo16kMono(at: $0) },
            isEmpty: \.isEmpty) ?? []
    }

    /// The same audio without loading it. Throws when there is audio that cannot be read or
    /// unpacked, which must not pass for a recording with nothing in it.
    static func openChannel(_ channel: MeetingChannel, in sessionDir: URL) throws -> MeetingAudioTrack {
        try firstAudio(
            of: channel, in: sessionDir,
            wavFiles: { try MeetingAudioTrack(wavFilesIn: $0) },
            audioFile: { try MeetingAudioTrack.decoding($0) },
            isEmpty: \.isEmpty) ?? MeetingAudioTrack(samples: [])
    }

    /// The first place that has audio for `channel`, opened with `wavFiles` or `audioFile`.
    private static func firstAudio<Audio>(
        of channel: MeetingChannel, in sessionDir: URL,
        wavFiles: (URL) throws -> Audio?, audioFile: (URL) throws -> Audio?, isEmpty: (Audio) -> Bool
    ) rethrows -> Audio? {
        let fm = FileManager.default
        // For a peer-imported room package, `audio.m4a` IS the host's full room mix; never let
        // lingering local partial `mic/`/`sys/` WAV chunks override it during re-transcription.
        if CollabSessionState.load(in: sessionDir)?.phase == .packageImported,
           hasUsablePlaybackAudio(in: sessionDir)
        {
            guard channel != .system else { return nil }
            for name in ["audio.m4a", "audio.wav"] {
                let playback = sessionDir.appendingPathComponent(name)
                if fm.fileExists(atPath: playback.path),
                   let decoded = try audioFile(playback),
                   !isEmpty(decoded)
                {
                    return decoded
                }
            }
        }

        let sub = channel == .system ? "sys" : "mic"
        let wavDir = sessionDir.appendingPathComponent(sub, isDirectory: true)
        if let raw = try wavFiles(wavDir), !isEmpty(raw) {
            return raw
        }
        let archiveURL = sessionDir.appendingPathComponent(channel == .system ? sysArchiveName : micArchiveName)
        if fm.fileExists(atPath: archiveURL.path),
           let decoded = try audioFile(archiveURL),
           !isEmpty(decoded)
        {
            return decoded
        }
        // Single-mic sessions (Ambient or archived room meetings) keep only `audio.m4a` (no duplicate `mic.m4a`).
        // Do not require `transcript.json` to exist: a missing/empty transcript still has playable `audio.m4a`.
        if channel != .system {
            let doc = MeetingStore.loadTranscript(in: sessionDir)
            let hasSysArchive = fm.fileExists(atPath: sessionDir.appendingPathComponent(sysArchiveName).path)
            if doc?.captureMode == .singleMic || !hasSysArchive {
                for name in ["audio.m4a", "audio.wav"] {
                    let playback = sessionDir.appendingPathComponent(name)
                    if fm.fileExists(atPath: playback.path),
                       let decoded = try audioFile(playback),
                       !isEmpty(decoded)
                    {
                        return decoded
                    }
                }
            }
        }
        return nil
    }

    /// Streams sorted 16 kHz PCM16 WAV chunks in `directory` (optionally mixed with a second
    /// aligned chunk directory, e.g. `sys/`) into compact AAC-LC `destinationURL` with 64k-frame
    /// buffers, so a 3 h Ambient episode never loads into RAM. `gain` scales the first directory
    /// only (quiet far-field mic). Written to a temp file and moved atomically.
    @discardableResult
    static func writeCompactAAC(
        streamingFromWAVChunksIn directory: URL,
        mixingWith secondDirectory: URL? = nil,
        to destinationURL: URL,
        gain: Float = 1.0,
        bitRate: Int = compactBitRate
    ) -> Bool {
        let primary = PCM16ChunkStreamReader(directory: directory)
        let secondary = secondDirectory.map { PCM16ChunkStreamReader(directory: $0) }
        guard primary.totalFrames > 0 || (secondary?.totalFrames ?? 0) > 0 else { return false }
        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { return false }

        let fm = FileManager.default
        let tmpURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp.m4a")
        try? fm.removeItem(at: tmpURL)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        let chunkFrames = 65_536
        do {
            do {
                let outFile = try AVAudioFile(
                    forWriting: tmpURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(chunkFrames)),
                      let dst = buffer.floatChannelData?[0]
                else {
                    try? fm.removeItem(at: tmpURL)
                    return false
                }
                var a = [Float](repeating: 0, count: chunkFrames)
                var b = [Float](repeating: 0, count: chunkFrames)
                while true {
                    let na = primary.read(into: &a, maxFrames: chunkFrames)
                    let nb = secondary?.read(into: &b, maxFrames: chunkFrames) ?? 0
                    let n = max(na, nb)
                    guard n > 0 else { break }
                    for i in 0..<n {
                        let m = i < na ? a[i] * gain : 0
                        let v: Float
                        if secondary != nil {
                            let sv = i < nb ? b[i] : 0
                            v = (m + sv) * 0.85
                        } else {
                            v = m
                        }
                        dst[i] = abs(v) > 0.9 ? tanhf(v) : v
                    }
                    buffer.frameLength = AVAudioFrameCount(n)
                    try outFile.write(from: buffer)
                }
            }
            guard let attrs = try? fm.attributesOfItem(atPath: tmpURL.path),
                  let size = attrs[.size] as? NSNumber, size.intValue > 256
            else {
                try? fm.removeItem(at: tmpURL)
                return false
            }
            try? fm.removeItem(at: destinationURL)
            try fm.moveItem(at: tmpURL, to: destinationURL)
            return true
        } catch {
            try? fm.removeItem(at: tmpURL)
            return false
        }
    }

    /// Duration in seconds of a playable audio file, or nil.
    static func audioDurationSeconds(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// Writes `waveform.json`, compact separate `mic.m4a` / `sys.m4a` archives (for lossless
    /// future re-finalization & bleed gating), and mixed `audio.m4a` playback audio, then removes
    /// the raw PCM16 WAV chunks once everything is verified on disk.
    static func archiveToCompactTier(
        in sessionDir: URL,
        micSamples: [Float],
        sysSamples: [Float],
        deleteRawWAVs: Bool = true
    ) {
        archiveToCompactTier(
            in: sessionDir, mic: MeetingAudioTrack(samples: micSamples), sys: MeetingAudioTrack(samples: sysSamples),
            deleteRawWAVs: deleteRawWAVs)
    }

    /// The same for tracks that may be on disk, a chunk at a time. Audio that cannot be read is never
    /// taken for silence: its archive is not written, so the WAV files stay.
    static func archiveToCompactTier(
        in sessionDir: URL,
        mic: MeetingAudioTrack,
        sys: MeetingAudioTrack,
        deleteRawWAVs: Bool = true
    ) {
        let fm = FileManager.default
        guard !MeetingStore.isSessionLocked(sessionDir) else { return }

        // Normalize abnormally quiet mic captures (e.g. call-app AGC ducking) before archiving
        // and mixing playback audio so your voice is balanced against remote system audio.
        guard let micGain = try? MeetingBleedGate.quietMicGain(mic) else { return }
        let mic = mic.scaled(by: micGain)

        // 1. Precompute & save waveform.json (~4 KB).
        if let wf = try? WaveformCache.compute(mic: mic, sys: sys) {
            WaveformCache.save(wf, in: sessionDir)
        }

        // 2. Write separate compact Tier 2 channel archives (24 kbps AAC-LC) for dual-channel
        // sessions so future re-finalization / bleed gating keeps separate mic & sys tracks.
        // Single-mic sessions skip the duplicate `mic.m4a` encode and keep only `audio.m4a`
        // (2× faster archival and 50% less disk space).
        let isSingleMicOnly = !mic.isEmpty && sys.isEmpty
        var micArchived = mic.isEmpty
        if !mic.isEmpty && !isSingleMicOnly {
            micArchived = writeCompactAAC(track: mic, to: sessionDir.appendingPathComponent(micArchiveName))
        }
        var sysArchived = sys.isEmpty
        if !sys.isEmpty {
            sysArchived = writeCompactAAC(track: sys, to: sessionDir.appendingPathComponent(sysArchiveName))
        }

        // 3. Ensure mixed playback audio (`audio.m4a`) exists.
        let playbackURL = MeetingStore.ensurePlaybackAudio(
            in: sessionDir,
            mic: mic,
            sys: sys,
            forceRegenerate: true
        )
        if isSingleMicOnly {
            micArchived = (playbackURL != nil)
        }

        // 4. Only delete hot PCM16 WAV chunks after transcript + playback + channel archives verify on disk.
        let hasTranscript = fm.fileExists(atPath: sessionDir.appendingPathComponent("transcript.json").path)
        guard deleteRawWAVs, hasTranscript, playbackURL != nil, micArchived, sysArchived else { return }

        removeWAVFiles(in: sessionDir.appendingPathComponent("mic", isDirectory: true))
        removeWAVFiles(in: sessionDir.appendingPathComponent("sys", isDirectory: true))
    }

    /// Archives raw WAVs for finalized collaborative room sessions after `audio.m4a` and
    /// `waveform.json` are verified on disk.
    static func archiveCollabToCompactTier(in sessionDir: URL, deleteRawWAVs: Bool = true) {
        let fm = FileManager.default
        guard !MeetingStore.isSessionLocked(sessionDir) else { return }
        let playbackURL = sessionDir.appendingPathComponent("audio.m4a")
        guard let attrs = try? fm.attributesOfItem(atPath: playbackURL.path),
              let size = attrs[.size] as? NSNumber, size.intValue > 256
        else { return }

        if WaveformCache.load(in: sessionDir) == nil,
           let wf = WaveformCache.compute(fromPlaybackURL: playbackURL)
        {
            WaveformCache.save(wf, in: sessionDir)
        }

        let hasTranscript = fm.fileExists(atPath: sessionDir.appendingPathComponent("transcript.json").path)
        guard deleteRawWAVs, hasTranscript else { return }
        removeWAVFiles(in: sessionDir.appendingPathComponent("mic", isDirectory: true))
        removeWAVFiles(in: sessionDir.appendingPathComponent("sys", isDirectory: true))
        let peersDir = sessionDir.appendingPathComponent("peers", isDirectory: true)
        if fm.fileExists(atPath: peersDir.path) {
            try? fm.removeItem(at: peersDir)
        }
    }

    static func removeWAVFiles(in dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for item in items where item.pathExtension.lowercased() == "wav" {
            try? fm.removeItem(at: item)
        }
    }
}

// MARK: - Disk-Cap LRU Audio Retention Manager

/// Enforces a configurable disk budget cap (default 2 GB) and optional audio retention age by
/// evicting audio files from the oldest unpinned meetings/episodes while preserving transcripts,
/// speaker embeddings, notes, moments, and `waveform.json` forever.
enum MeetingRetentionManager {
    static let defaultDiskBudgetGB: Double = 2.0
    static let diskBudgetOptionsGB: [Double] = [1.0, 2.0, 5.0, 10.0]

    struct StorageStats: Equatable, Sendable {
        var totalBytes: Int64 = 0
        var audioBytes: Int64 = 0
        var textBytes: Int64 = 0
        var sessionCount: Int = 0
        var pinnedCount: Int = 0
    }

    private static let audioExtensions: Set<String> = ["wav", "m4a", "caf", "aac", "mp3", "opus"]

    static func storageStats(
        root: URL = MeetingStore.rootDirectory,
        sessions: [MeetingSessionRecord]? = nil
    ) -> StorageStats {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return StorageStats() }

        let pinnedById: [String: Bool]? = sessions.map {
            Dictionary($0.map { ($0.id, $0.isPinned) }, uniquingKeysWith: { a, _ in a })
        }
        var stats = StorageStats()
        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            stats.sessionCount += 1
            if let pinnedById {
                if pinnedById[dir.lastPathComponent] == true { stats.pinnedCount += 1 }
            } else if MeetingStore.loadSummary(in: dir)?.isPinned == true {
                stats.pinnedCount += 1
            } else if !AmbientVault.isSessionEncrypted(in: dir),
                      MeetingStore.loadSummary(in: dir) == nil,
                      MeetingStore.loadTranscript(in: dir)?.isPinned == true
            {
                stats.pinnedCount += 1
            }
            let (audio, text) = measureSessionBytes(in: dir)
            stats.audioBytes += audio
            stats.textBytes += text
            stats.totalBytes += audio + text
        }
        return stats
    }

    static func measureSessionBytes(in sessionDir: URL) -> (audioBytes: Int64, textBytes: Int64) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: sessionDir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }

        var audio: Int64 = 0
        var text: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let size = vals.fileSize
            else { continue }
            if audioExtensions.contains(fileURL.pathExtension.lowercased()) {
                audio += Int64(size)
            } else {
                text += Int64(size)
            }
        }
        return (audio, text)
    }

    /// Evicts audio-only files from oldest unpinned sessions until total storage is within
    /// `budgetBytes` (and evicts unpinned audio older than `maxAudioAgeDays` when specified).
    /// Returns the number of sessions whose audio was evicted.
    @discardableResult
    static func enforcePolicy(
        budgetBytes: Int64,
        maxAudioAgeDays: Int? = nil,
        root: URL = MeetingStore.rootDirectory,
        activeSessionId: String? = nil,
        now: Date = Date()
    ) -> Int {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return 0 }

        struct Candidate {
            let id: String
            let dir: URL
            let createdDate: Date
            let isProtected: Bool
            let audioBytes: Int64
            let textBytes: Int64
        }

        let iso = ISO8601DateFormatter()
        var candidates: [Candidate] = []
        var totalBytes: Int64 = 0

        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let id = dir.lastPathComponent
            let (audio, text) = measureSessionBytes(in: dir)
            totalBytes += audio + text

            // Never touch live, locked, or unfinalized sessions.
            if id == activeSessionId || MeetingStore.isSessionLocked(dir) { continue }
            guard let doc = MeetingStore.loadTranscript(in: dir), doc.status == .completed else { continue }
            guard audio > 0 else { continue }

            let created = iso.date(from: doc.createdAt) ?? Date.distantPast
            // Saved (pinned) sessions and any session holding a saved moment / bookmarked turn
            // keep their whole audio.
            let isProtected = doc.isPinned || !MeetingStore.loadMoments(in: dir).isEmpty
            candidates.append(Candidate(
                id: id, dir: dir, createdDate: created, isProtected: isProtected,
                audioBytes: audio, textBytes: text))
        }

        // Oldest first for LRU audio eviction.
        candidates.sort { $0.createdDate < $1.createdDate }

        let ageCutoff: Date? = maxAudioAgeDays.flatMap { days in
            days > 0 ? now.addingTimeInterval(-Double(days) * 86_400) : nil
        }

        var evicted = 0
        for c in candidates where !c.isProtected {
            let overBudget = budgetBytes > 0 && totalBytes > budgetBytes
            let expired = ageCutoff.map { c.createdDate < $0 } ?? false
            guard overBudget || expired else { continue }

            // Preserve waveform.json before removing audio so the visual timeline remains intact.
            if WaveformCache.load(in: c.dir) == nil {
                let playback = c.dir.appendingPathComponent("audio.m4a")
                if fm.fileExists(atPath: playback.path),
                   let wf = WaveformCache.compute(fromPlaybackURL: playback)
                {
                    WaveformCache.save(wf, in: c.dir)
                }
            }

            evictAudioOnly(in: c.dir)
            totalBytes = max(0, totalBytes - c.audioBytes)
            evicted += 1
        }
        return evicted
    }

    /// Removes only audio files inside `sessionDir`, preserving transcripts, notes, moments,
    /// speaker embeddings, and `waveform.json`.
    static func evictAudioOnly(in sessionDir: URL) {
        let fm = FileManager.default
        for name in ["audio.m4a", "audio.wav", MeetingStorageTier.micArchiveName, MeetingStorageTier.sysArchiveName] {
            try? fm.removeItem(at: sessionDir.appendingPathComponent(name))
        }
        for sub in ["mic", "sys"] {
            let subDir = sessionDir.appendingPathComponent(sub, isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: subDir, includingPropertiesForKeys: nil) {
                for item in items where audioExtensions.contains(item.pathExtension.lowercased()) {
                    try? fm.removeItem(at: item)
                }
            }
        }
        let peersDir = sessionDir.appendingPathComponent("peers", isDirectory: true)
        if fm.fileExists(atPath: peersDir.path) {
            try? fm.removeItem(at: peersDir)
        }
    }

    /// Permanently scrubs a session directory via `unlink` / `removeItem` (never `trashItem`) for
    /// instant privacy "Forget" operations.
    static func permanentlyDeleteSession(id: String, root: URL = MeetingStore.rootDirectory) {
        let dir = MeetingStore.sessionDirectory(id: id, root: root)
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
        MeetingSearchIndex.shared.remove(id: id)
    }

    /// Toggles `isPinned` on a saved meeting so it is protected from LRU audio eviction.
    @discardableResult
    static func setPinned(
        _ pinned: Bool,
        id: String,
        root: URL = MeetingStore.rootDirectory
    ) -> MeetingTranscriptDocument? {
        let dir = MeetingStore.sessionDirectory(id: id, root: root)
        guard var doc = MeetingStore.loadTranscript(in: dir) else { return nil }
        doc.isPinned = pinned
        try? MeetingStore.saveTranscript(doc, in: dir)
        return doc
    }

    static func formattedBytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 1.0 { return String(format: "%.2f GB", gb) }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1.0 { return String(format: "%.1f MB", mb) }
        let kb = Double(bytes) / 1024.0
        return String(format: "%.0f KB", max(0, kb))
    }
}


// MARK: - Streaming PCM16 WAV chunk reader

/// Reads sorted `*.wav` 16 kHz mono PCM16 chunks in a directory sequentially, a bounded buffer at
/// a time. Frame counts come from file sizes, so a chunk still being written (header not yet
/// finalized) reads correctly.
final class PCM16ChunkStreamReader {
    private var files: [(url: URL, frames: Int)] = []
    private var fileIndex = 0
    private var handle: FileHandle?
    private var remainingInFile = 0
    private var scratch = Data()
    let totalFrames: Int

    init(directory: URL) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var list: [(URL, Int)] = []
        for url in entries.filter({ $0.pathExtension.lowercased() == "wav" })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        {
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
            let frames = max(0, size - PCM16WAVFile.headerSize) / PCM16WAVFile.bytesPerSample
            if frames > 0 { list.append((url, frames)) }
        }
        files = list
        totalFrames = list.reduce(0) { $0 + $1.1 }
    }

    deinit { try? handle?.close() }

    /// Fills up to `maxFrames` samples into `out` (which must hold `maxFrames`); returns the count.
    func read(into out: inout [Float], maxFrames: Int) -> Int {
        var written = 0
        while written < maxFrames {
            if handle == nil || remainingInFile == 0 {
                try? handle?.close()
                handle = nil
                guard fileIndex < files.count else { break }
                let f = files[fileIndex]
                fileIndex += 1
                guard let h = try? FileHandle(forReadingFrom: f.url) else { continue }
                try? h.seek(toOffset: UInt64(PCM16WAVFile.headerSize))
                handle = h
                remainingInFile = f.frames
            }
            let want = min(maxFrames - written, remainingInFile)
            guard let h = handle, let data = try? h.read(upToCount: want * PCM16WAVFile.bytesPerSample),
                  !data.isEmpty
            else {
                remainingInFile = 0
                continue
            }
            let n = data.count / PCM16WAVFile.bytesPerSample
            data.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for i in 0..<n {
                    out[written + i] = Float(Int16(littleEndian: samples[i])) / 32768.0
                }
            }
            written += n
            remainingInFile -= n
            if n < want { remainingInFile = 0 }
        }
        return written
    }
}
