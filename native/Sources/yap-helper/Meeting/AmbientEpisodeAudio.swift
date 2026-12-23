import Accelerate
import Foundation

// MARK: - Cumulative Ambient Episode Audio Spool

/// Appends every committed slice of one Always-On Ambient episode into
/// `Meetings/<id>/mic/chunk_%04d.wav` (and `sys/` when dual-channel) on the zero-anchored
/// episode clock:
/// - silence between slices is **padded**, so a 3:42 chat has 3:42 of playable audio aligned
///   1:1 with wall clock, transcript times, and room cues;
/// - the rolling-cut overlap prefix (already written by the previous slice) is skipped.
///
/// Also keeps a 20 Hz RMS envelope so `waveform.json` updates without re-reading audio.
/// Not thread-safe: the controller touches it only from its serial audio I/O queue.
final class AmbientEpisodeSpool {
    static let sampleRate = 16_000
    static let chunkFrames: Int64 = 60 * 16_000
    /// 20 Hz envelope hop (800 samples @ 16 kHz).
    static let envelopeHop = 800
    /// Longest episode we spool before forcing a new episode.
    static let maxSpoolSeconds: Double = 3 * 3600

    final class ChannelWriter {
        let directory: URL
        private var file: PCM16WAVFile?
        private var chunkIndex = 0
        private var framesInChunk: Int64 = 0
        private(set) var totalFrames: Int64 = 0

        init(directory: URL) {
            self.directory = directory
        }

        private func ensureFile() throws -> PCM16WAVFile {
            if let file, framesInChunk < AmbientEpisodeSpool.chunkFrames { return file }
            file?.close(sync: false)
            let url = directory.appendingPathComponent(String(format: "chunk_%04d.wav", chunkIndex))
            chunkIndex += 1
            framesInChunk = 0
            let f = try PCM16WAVFile(creating: url, sampleRate: AmbientEpisodeSpool.sampleRate)
            file = f
            return f
        }

        func append(_ samples: ArraySlice<Float>) throws {
            var offset = samples.startIndex
            while offset < samples.endIndex {
                let f = try ensureFile()
                let room = Int(AmbientEpisodeSpool.chunkFrames - framesInChunk)
                let n = min(room, samples.endIndex - offset)
                try f.append(floats: Array(samples[offset..<(offset + n)]))
                offset += n
                framesInChunk += Int64(n)
                totalFrames += Int64(n)
            }
        }

        func appendSilence(frames: Int64) throws {
            var remaining = frames
            while remaining > 0 {
                let f = try ensureFile()
                let room = AmbientEpisodeSpool.chunkFrames - framesInChunk
                let n = min(room, remaining)
                try f.appendSilence(frames: Int(n))
                remaining -= n
                framesInChunk += n
                totalFrames += n
            }
        }

        func close() {
            file?.close(sync: true)
            file = nil
        }

        /// Zeroes episode-relative `spans` (in seconds) across already-written WAV chunks in this
        /// channel with 15 ms cosine fade edges. Closes the open chunk so subsequent appends cleanly
        /// roll onto the next `chunk_%04d.wav` without disturbing `totalFrames`.
        /// False when some of it could not be erased.
        @discardableResult
        func scrubSpans(_ spans: [(start: Double, end: Double)]) -> Bool {
            guard !spans.isEmpty else { return true }
            close()
            framesInChunk = AmbientEpisodeSpool.chunkFrames
            return Self.scrubWAVDirectory(directory, spans: spans, sampleRate: Double(AmbientEpisodeSpool.sampleRate))
        }

        /// Zeroes `spans` in the chunks of one channel. False when some of that audio may still be there.
        /// A chunk that cannot be read or replaced does not keep the others from being erased. One of
        /// unknown length does, for those after it: where they belong is not known either.
        static func scrubWAVDirectory(
            _ directory: URL,
            spans: [(start: Double, end: Double)],
            sampleRate: Double = Double(AmbientEpisodeSpool.sampleRate)
        ) -> Bool {
            guard !spans.isEmpty, !AmbientEpisodeArchiver.isAbsent(directory) else { return true }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
                Log.info("ambient: could not look for audio to erase in \(directory.lastPathComponent)")
                return false
            }
            var isErased = true
            var frameCursor: Int64 = 0
            // Yap hides what it has not finished writing, and `MeetingAudioTrack` leaves it out as well.
            for name in names.sorted()
            where !name.hasPrefix(".") && (name as NSString).pathExtension.lowercased() == "wav" {
                let url = directory.appendingPathComponent(name)
                PCM16WAVFile.repairHeaderIfNeeded(at: url)
                // The length is known even when the sound cannot be read, so what follows keeps its place.
                guard let frames = plainFrames(at: url) else {
                    Log.info("ambient: \(name) is not a plain recording, so audio from there on was not erased")
                    return false
                }
                let chunkStartSec = Double(frameCursor) / sampleRate
                let chunkEndSec = Double(frameCursor + Int64(frames)) / sampleRate
                frameCursor += Int64(frames)

                let localSpans: [(start: Double, end: Double)] = spans.compactMap { s in
                    let lo = max(chunkStartSec, s.start) - chunkStartSec
                    let hi = min(chunkEndSec, s.end) - chunkStartSec
                    return hi > lo ? (lo, hi) : nil
                }
                guard !localSpans.isEmpty else { continue }
                if !scrubWAVFile(url, spans: localSpans, sampleRate: sampleRate) { isErased = false }
            }
            return isErased
        }

        /// Zeroes `spans` (from the start of the file) in one WAV file, which is replaced in one step or
        /// left as it was. False when that did not work.
        static func scrubWAVFile(_ url: URL, spans: [(start: Double, end: Double)], sampleRate: Double) -> Bool {
            let name = url.lastPathComponent
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(name).scrub.tmp.wav")
            do {
                guard let frames = plainFrames(at: url) else { throw MeetingAudioTrack.Failure.unreadable(name) }
                var samples = try PCM16WAVFile.readFloats(from: url)
                // Never a part of it for the whole: the rest would be lost.
                guard samples.count == frames else { throw MeetingAudioTrack.Failure.unreadable(name) }
                guard !samples.isEmpty else { return true }
                AmbientSliceScrubber.zeroAudioSpans(&samples, spans: spans, sampleRate: sampleRate)
                try? FileManager.default.removeItem(at: tmp)
                let rewritten = try PCM16WAVFile(creating: tmp, sampleRate: Int(sampleRate))
                defer { rewritten.close(sync: false) }
                try rewritten.append(floats: samples)
                rewritten.close(sync: true)
                guard rename(tmp.path, url.path) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                return true
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                Log.info("ambient: could not erase audio in \(name): \(error.localizedDescription)")
                return false
            }
        }

        /// How many samples a WAV file holds, without opening it. Nil unless it is a plain file with one
        /// name: replacing a link, or one of two names, would leave the sound where it is.
        private static func plainFrames(at url: URL) -> Int? {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
            return max(0, Int(info.st_size) - PCM16WAVFile.headerSize) / PCM16WAVFile.bytesPerSample
        }
    }

    let sessionDir: URL
    private let mic: ChannelWriter
    private var sys: ChannelWriter?
    /// 20 Hz RMS values over the mic channel (silence padding included).
    private(set) var envelope: [Float] = []
    private var envSumSquares: Float = 0
    private var envCount = 0

    var micDirectory: URL { sessionDir.appendingPathComponent("mic", isDirectory: true) }
    var sysDirectory: URL { sessionDir.appendingPathComponent("sys", isDirectory: true) }
    var totalFrames: Int64 { max(mic.totalFrames, sys?.totalFrames ?? 0) }
    var hasSystemChannel: Bool { sys != nil }
    var durationSeconds: Double { Double(totalFrames) / Double(Self.sampleRate) }

    init(sessionDir: URL) {
        self.sessionDir = sessionDir
        self.mic = ChannelWriter(directory: sessionDir.appendingPathComponent("mic", isDirectory: true))
    }

    /// Places one slice on the episode clock. `startSample` is the slice's episode-relative first
    /// sample; the first `overlapPrefixSamples` were already spooled by the previous rolling slice.
    func append(
        primary: [Float],
        secondary: [Float]?,
        startSample: Int64,
        overlapPrefixSamples: Int64
    ) throws {
        let target = max(0, startSample) + max(0, overlapPrefixSamples)
        try place(primary, target: target, overlap: overlapPrefixSamples, into: mic, trackEnvelope: true)
        if let secondary, !secondary.isEmpty {
            if sys == nil { sys = ChannelWriter(directory: sysDirectory) }
            try place(secondary, target: target, overlap: overlapPrefixSamples, into: sys!, trackEnvelope: false)
        }
    }

    private func place(
        _ samples: [Float], target: Int64, overlap: Int64, into writer: ChannelWriter, trackEnvelope: Bool
    ) throws {
        var dropFront = Int(max(0, overlap))
        let cursor = writer.totalFrames
        if target > cursor {
            let pad = target - cursor
            try writer.appendSilence(frames: pad)
            if trackEnvelope { feedEnvelopeSilence(pad) }
        } else if target < cursor {
            // Rounding / overlap drift: never write the same instant twice.
            dropFront += Int(cursor - target)
        }
        guard dropFront < samples.count else { return }
        let tail = samples[dropFront...]
        try writer.append(tail)
        if trackEnvelope { feedEnvelope(tail) }
    }

    func close() {
        mic.close()
        sys?.close()
    }

    /// Retroactively zeroes episode-relative `spans` (in seconds) across spooled mic/sys WAV chunks
    /// and zeroes the matching bins of the in-memory 20 Hz RMS waveform envelope.
    /// False when some of the audio could not be erased.
    @discardableResult
    func scrubSpans(_ spans: [(start: Double, end: Double)]) -> Bool {
        guard !spans.isEmpty else { return true }
        let isMicErased = mic.scrubSpans(spans)
        let isSysErased = sys?.scrubSpans(spans) ?? true
        let sr = Double(Self.sampleRate)
        let hop = Double(Self.envelopeHop)
        for span in spans {
            let b0 = max(0, Int((span.start * sr / hop).rounded(.down)))
            let b1 = min(envelope.count, Int((span.end * sr / hop).rounded(.up)))
            if b1 > b0 {
                for i in b0..<b1 { envelope[i] = 0 }
            }
        }
        return isMicErased && isSysErased
    }

    // MARK: Envelope

    private func feedEnvelope(_ samples: ArraySlice<Float>) {
        for v in samples {
            envSumSquares += v * v
            envCount += 1
            if envCount == Self.envelopeHop {
                envelope.append(sqrtf(envSumSquares / Float(envCount)))
                envSumSquares = 0
                envCount = 0
            }
        }
    }

    private func feedEnvelopeSilence(_ frames: Int64) {
        var remaining = frames
        if envCount > 0 {
            let fill = min(Int64(Self.envelopeHop - envCount), remaining)
            envCount += Int(fill)
            remaining -= fill
            if envCount == Self.envelopeHop {
                envelope.append(sqrtf(envSumSquares / Float(envCount)))
                envSumSquares = 0
                envCount = 0
            }
        }
        guard remaining > 0 else { return }
        let whole = Int(remaining / Int64(Self.envelopeHop))
        if whole > 0 { envelope.append(contentsOf: repeatElement(0, count: whole)) }
        envCount = Int(remaining % Int64(Self.envelopeHop))
    }

    /// 320-bin normalized waveform from the running envelope (same curve as
    /// `MeetingAudioPlayer.computeWaveformEnvelope`).
    func waveformCache(binCount: Int = MeetingAudioPlayer.defaultWaveformBinCount) -> WaveformCache? {
        var env = envelope
        if envCount > 0 { env.append(sqrtf(envSumSquares / Float(envCount))) }
        let bins = Self.downsampleEnvelope(env, binCount: binCount)
        guard !bins.isEmpty else { return nil }
        return WaveformCache(binCount: bins.count, mic: bins, sys: [], mixed: bins)
    }

    static func downsampleEnvelope(_ env: [Float], binCount: Int) -> [Float] {
        guard !env.isEmpty, binCount > 0 else { return [] }
        let n = env.count
        let bins = min(binCount, n)
        var raw = [Float](repeating: 0, count: bins)
        for b in 0..<bins {
            let s0 = (b * n) / bins
            let s1 = max(s0 + 1, ((b + 1) * n) / bins)
            var sum: Float = 0
            for i in s0..<min(n, s1) { sum += env[i] * env[i] }
            raw[b] = sqrtf(sum / Float(max(1, min(n, s1) - s0)))
        }
        let sorted = raw.sorted()
        let refPeak = max(0.012, sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))])
        return raw.map { rms in
            let norm = min(1.0, max(0.0, rms / refPeak))
            return norm > 0 ? powf(norm, 0.72) : 0
        }
    }

    /// Free space for "important" writes on the volume holding `url`, in bytes (nil if unknown).
    static func availableCapacity(at url: URL) -> Int64? {
        let probe = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        guard let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let available = values.volumeAvailableCapacity {
            return Int64(available)
        }
        return nil
    }

    static let minimumFreeBytes: Int64 = 1024 * 1024 * 1024
}

// MARK: - Episode close + crash sweep archival

enum AmbientEpisodeArchiver {
    /// Builds the final compact audio for a closed (or crashed) ambient episode from its spooled
    /// WAV chunks, refreshes `waveform.json`, and deletes the spool once verified.
    /// Single-mic episodes keep only `audio.m4a` (no duplicate `mic.m4a`).
    @discardableResult
    static func archiveSpool(in sessionDir: URL, gain: Float, waveform: WaveformCache?) -> Bool {
        let fm = FileManager.default
        let micDir = sessionDir.appendingPathComponent("mic", isDirectory: true)
        let sysDir = sessionDir.appendingPathComponent("sys", isDirectory: true)
        // A channel that cannot be read is not one without audio: nothing is archived without it, so the
        // spool stays. Opening them repairs what a crash left.
        guard let hasMic = try? MeetingAudioTrack(wavFilesIn: micDir).map({ _ in true }) ?? false,
              let hasSys = try? MeetingAudioTrack(wavFilesIn: sysDir).map({ _ in true }) ?? false
        else {
            Log.info("ambient: a recording could not be read, so it was not archived")
            return false
        }
        guard hasMic || hasSys else { return false }

        let playback = sessionDir.appendingPathComponent("audio.m4a")
        let primaryDir = hasMic ? micDir : sysDir
        guard MeetingStorageTier.writeCompactAAC(
            streamingFromWAVChunksIn: primaryDir,
            mixingWith: hasMic && hasSys ? sysDir : nil,
            to: playback,
            gain: hasMic ? gain : 1.0)
        else { return false }

        // Dual-channel episodes keep separate channel archives for future re-finalization.
        if hasMic && hasSys {
            guard MeetingStorageTier.writeCompactAAC(
                streamingFromWAVChunksIn: micDir, to: sessionDir.appendingPathComponent(MeetingStorageTier.micArchiveName)),
                MeetingStorageTier.writeCompactAAC(
                    streamingFromWAVChunksIn: sysDir,
                    to: sessionDir.appendingPathComponent(MeetingStorageTier.sysArchiveName))
            else { return false }
        }

        if let waveform {
            WaveformCache.save(waveform, in: sessionDir)
        } else if let wf = WaveformCache.compute(fromPlaybackURL: playback) {
            WaveformCache.save(wf, in: sessionDir)
        }
        guard fm.fileExists(atPath: sessionDir.appendingPathComponent("transcript.json").path) else { return true }
        MeetingStorageTier.removeWAVFiles(in: micDir)
        MeetingStorageTier.removeWAVFiles(in: sysDir)
        return true
    }

    static func wavFiles(in dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "wav" }
    }

    /// True only when there is certainly nothing at `url`, not when it cannot be looked at.
    static func isAbsent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    /// Retroactively zeroes `spans` (episode-relative seconds) in an archived session's audio
    /// (`mic/`/`sys/` spool WAVs if present, plus `audio.m4a`, `audio.wav`, `mic.m4a`, `sys.m4a`),
    /// then refreshes `waveform.json`.
    ///
    /// True only when every one of those that is there was erased. Whatever can be erased is, also when
    /// something else cannot, and each failure is logged. False as well when there was no audio.
    @discardableResult
    static func scrubArchivedAudio(
        in sessionDir: URL,
        spans: [(start: Double, end: Double)],
        sampleRate: Double = Double(AmbientEpisodeSpool.sampleRate)
    ) -> Bool {
        guard !spans.isEmpty else { return false }
        typealias Writer = AmbientEpisodeSpool.ChannelWriter
        var scrubbedAny = false
        var failed = false
        func note(_ isErased: Bool) {
            if isErased { scrubbedAny = true } else { failed = true }
        }

        let micDir = sessionDir.appendingPathComponent("mic", isDirectory: true)
        let sysDir = sessionDir.appendingPathComponent("sys", isDirectory: true)
        for dir in [micDir, sysDir] {
            let isErased = Writer.scrubWAVDirectory(dir, spans: spans, sampleRate: sampleRate)
            if !isErased || !wavFiles(in: dir).isEmpty { note(isErased) }
        }

        func scrubCompressed(_ url: URL) -> Bool {
            do {
                var decoded = try MeetingStorageTier.decodeAudioFileTo16kMono(at: url)
                guard !decoded.isEmpty else { throw MeetingAudioTrack.Failure.unreadable(url.lastPathComponent) }
                AmbientSliceScrubber.zeroAudioSpans(&decoded, spans: spans, sampleRate: sampleRate)
                if MeetingStorageTier.writeCompactAAC(samples16k: decoded, to: url) { return true }
                Log.info("ambient: could not write \(url.lastPathComponent) after erasing audio in it")
            } catch {
                Log.info("ambient: could not erase audio in \(url.lastPathComponent): \(error.localizedDescription)")
            }
            return false
        }

        let playbackURL = sessionDir.appendingPathComponent("audio.m4a")
        if !isAbsent(playbackURL) {
            // Made anew from the chunks only when all of them were erased: it would get back what is left.
            let isRebuilt = !failed && !wavFiles(in: micDir).isEmpty && MeetingStorageTier.writeCompactAAC(
                streamingFromWAVChunksIn: micDir,
                mixingWith: wavFiles(in: sysDir).isEmpty ? nil : sysDir,
                to: playbackURL)
            note(isRebuilt || scrubCompressed(playbackURL))
        }

        for extraName in ["audio.wav", MeetingStorageTier.micArchiveName, MeetingStorageTier.sysArchiveName] {
            let url = sessionDir.appendingPathComponent(extraName)
            guard !isAbsent(url) else { continue }
            note(url.pathExtension.lowercased() == "wav"
                ? Writer.scrubWAVFile(url, spans: spans, sampleRate: sampleRate) : scrubCompressed(url))
        }

        if scrubbedAny, FileManager.default.fileExists(atPath: playbackURL.path),
           let wf = WaveformCache.compute(fromPlaybackURL: playbackURL)
        {
            WaveformCache.save(wf, in: sessionDir)
        }
        return scrubbedAny && !failed
    }

    /// Crash sweep: any unlocked ambient session with leftover `mic/*.wav` spool (the app quit or
    /// crashed mid-episode) gets its `audio.m4a` rebuilt from the spool. Every half-finished
    /// episode (leftover spool, stale `recording.lock`, or a non-completed status) is then
    /// completed: lock cleared, status `.completed`, episode-close speaker consolidation applied.
    /// `onRecovered` receives each recovered transcript (for the final title / finalized hook).
    /// Returns sessions whose audio was rebuilt.
    @discardableResult
    static func sweepOrphanedSpools(
        root: URL = MeetingStore.rootDirectory, excluding: Set<String> = [],
        onRecovered: ((MeetingTranscriptDocument) -> Void)? = nil
    ) -> Int {
        guard !TestDataGuard.refusesToTouch(root) else {
            Log.info("ambient: crash sweep refused — real Meetings folder under XCTest")
            return 0
        }
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return 0 }
        var swept = 0
        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  !excluding.contains(dir.lastPathComponent),
                  !MeetingStore.isSessionLocked(dir)
            else { continue }
            let hasSpool = !wavFiles(in: dir.appendingPathComponent("mic", isDirectory: true)).isEmpty
            let staleLock = fm.fileExists(atPath: dir.appendingPathComponent("recording.lock").path)
            guard hasSpool || staleLock else { continue }
            // Vault-sealed episodes have no readable transcript; just clear the stale lock.
            guard let doc = MeetingStore.loadTranscript(in: dir), doc.isAmbient else {
                if staleLock, AmbientVault.isSessionEncrypted(in: dir) {
                    MeetingStore.clearStaleSessionLock(in: dir)
                }
                continue
            }
            guard hasSpool else {
                if let recovered = completeInterruptedEpisode(in: dir) { onRecovered?(recovered) }
                continue
            }
            // Held while the spool is replaced. Without the lock nothing is touched, and a crash in
            // here leaves the lock file, so the next sweep still finds the episode.
            guard let lock = MeetingStore.acquireSessionLock(in: dir) else { continue }
            let gain = MeetingBleedGate.normalizeQuietMicIfNeeded(
                (try? PCM16WAVFile.readFloats(
                    from: wavFiles(in: dir.appendingPathComponent("mic", isDirectory: true))
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }[0],
                    maxFrames: 16_000 * 60)) ?? []
            ).gain
            let archived = archiveSpool(in: dir, gain: gain, waveform: nil)
            lock.release()
            if archived {
                swept += 1
                Log.info("ambient: crash sweep rebuilt audio for \(dir.lastPathComponent)")
                if let recovered = completeInterruptedEpisode(in: dir) { onRecovered?(recovered) }
            }
        }
        return swept
    }

    /// Finishes an episode the daemon never closed (crash / quit / update restart): removes the
    /// stale `recording.lock`, runs episode-close speaker consolidation (short orphans, duplicate
    /// You clusters, `?` guesses naming a confirmed speaker), and marks it `.completed` so the
    /// background mood scan and Vibes treat it like any other finished episode. Caller verified
    /// no live writer holds the lock. Returns the saved transcript, or nil when unreadable.
    @discardableResult
    static func completeInterruptedEpisode(in dir: URL) -> MeetingTranscriptDocument? {
        guard !TestDataGuard.refusesToTouch(dir), MeetingStore.clearStaleSessionLock(in: dir) else { return nil }
        guard var doc = MeetingStore.loadTranscript(in: dir), doc.isAmbient else { return nil }
        let merges = AmbientSpeakerCleanup.consolidateRecovered(
            &doc, savedEmbeddings: MeetingStore.loadSpeakerEmbeddings(in: dir))
        if doc.status != .completed { doc.status = .completed }
        do {
            try MeetingStore.saveTranscript(doc, in: dir)
        } catch {
            Log.info("ambient: crash recovery could not save \(dir.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
        MeetingSpeakerCollapseMigrator.stampFinalized(sessionId: doc.id, root: dir.deletingLastPathComponent())
        Log.info("ambient: crash recovery completed \(dir.lastPathComponent) (\(merges.count) speaker merge(s))")
        return doc
    }
}

// MARK: - Legacy Ambient clock repair (`ambientClockVersion = 2`)

enum AmbientLegacyClockRepair {
    /// Legacy ambient transcripts stored segment times on the daemon's absolute ambient clock
    /// (minutes since Ambient was switched on), so moments showed inflated durations ("23m") and
    /// could not seek. Shifts everything so the first word sits at 0.5 s, recomputes the duration,
    /// and records `audioStartOffsetSeconds` because old archives only kept the last slice's audio.
    static func repaired(_ doc: MeetingTranscriptDocument, audioDurationSeconds: Double?) -> MeetingTranscriptDocument {
        var out = doc
        out.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        let starts = doc.segments.map(\.start) + doc.soundEvents.map(\.start)
        guard let minStart = starts.min() else { return out }
        let shift = max(0, minStart - 0.5)
        if shift > 0 {
            for i in out.segments.indices {
                out.segments[i].start -= shift
                out.segments[i].end -= shift
                for w in out.segments[i].words.indices {
                    out.segments[i].words[w].start -= shift
                    out.segments[i].words[w].end -= shift
                }
            }
            for i in out.soundEvents.indices {
                out.soundEvents[i].start -= shift
                out.soundEvents[i].end -= shift
            }
        }
        let maxEnd = max(
            out.segments.map(\.end).max() ?? 0,
            out.soundEvents.map(\.end).max() ?? 0)
        out.metrics.durationSeconds = maxEnd
        if let audio = audioDurationSeconds, audio > 0 {
            out.audioStartOffsetSeconds = max(0, maxEnd - audio)
        }
        return out
    }

    /// One-time, idempotent on-disk repair of every unlocked legacy ambient transcript.
    @discardableResult
    static func repairAll(root: URL = MeetingStore.rootDirectory) -> Int {
        guard !TestDataGuard.refusesToTouch(root) else { return 0 }
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return 0 }
        var count = 0
        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  !MeetingStore.isSessionLocked(dir),
                  let doc = MeetingStore.loadTranscript(in: dir),
                  doc.isAmbient, doc.ambientClockVersion == nil
            else { continue }
            var audioDuration: Double? = nil
            for name in ["audio.m4a", "audio.wav"] {
                let url = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: url.path), let d = MeetingStorageTier.audioDurationSeconds(of: url) {
                    audioDuration = d
                    break
                }
            }
            let fixed = repaired(doc, audioDurationSeconds: audioDuration)
            if (try? MeetingStore.saveTranscript(fixed, in: dir)) != nil { count += 1 }
        }
        if count > 0 { Log.info("ambient: repaired \(count) legacy ambient transcript clock(s)") }
        return count
    }
}
