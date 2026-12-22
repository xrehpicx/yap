import AVFoundation
import Combine
import Foundation

// MARK: - Voice samples ("Hear this voice")

/// One short clip of a single speaker, to hear who a voice is before naming or confirming it.
struct AmbientVoiceSample: Identifiable, Equatable, Sendable {
    let id: String
    /// Transcript-clock start of the turn.
    let start: Double
    /// `0:09`: where the turn sits in the moment or meeting.
    let timeLabel: String
    let text: String
    /// The clip in the playback file: just this speaker's turn, capped at `maxClipSeconds`.
    let audioStart: Double
    let audioEnd: Double
    /// True when this clip fell back to an overlapping turn because no clean solo turn existed.
    var isOverlap: Bool = false
    var isProvisional: Bool = false
}

enum AmbientVoiceSamples {
    static let limit = 3
    static let minDuration: Double = 1.2
    /// Minimum duration for Tier 2 (short clean) and Tier 3 (overlap) fallback clips.
    static let minFallbackDuration: Double = 0.2
    static let maxClipSeconds: Double = 8
    /// Kept after a normal (`>= 1.0 s`) turn ends so its last word is not clipped.
    static let tailSeconds: Double = 0.15
    /// Turns shorter than this receive gentle lead-in and extra tail padding for voice legibility.
    static let shortClipThreshold: Double = 1.0
    static let shortLeadSeconds: Double = 0.15
    static let shortTailSeconds: Double = 0.25

    /// Estimate speech only in the playable part of a turn. A punctuated word can span
    /// several seconds of quiet. Limit its contribution to 600 ms and pad word edges by
    /// 200 ms for soft consonants. Playback and redaction keep the original timestamps.
    static func speechScore(_ segment: MeetingSegment) -> Double {
        guard !segment.isPeerMuted, segment.end > segment.start else { return 0 }
        let duration = min(maxClipSeconds, segment.end - segment.start)
        guard !segment.words.isEmpty else { return duration }
        let stop = segment.start + duration
        var previousStart = segment.start
        var coveredUntil = segment.start
        var speech = 0.0
        for word in segment.words {
            guard word.start >= previousStart, word.end >= word.start, word.end <= segment.end else {
                return duration
            }
            previousStart = word.start
            let start = max(coveredUntil, word.start - 0.2)
            let end = min(stop, word.end + 0.2, word.start + 0.6)
            if end > start {
                speech += end - start
                coveredUntil = end
            }
        }
        return speech
    }

    /// Picks up to `limit` playable clips of `speakerId` in spoken order, preferring clean turns
    /// with speech in the playable prefix and relaxing tiers so short, overlapping,
    /// or live provisional speakers still have a playable voice clip:
    /// - Tier 1: non-provisional, non-overlap, duration >= `minDuration` (default 1.2 s)
    /// - Tier 2: non-provisional, non-overlap, duration >= 0.2 s
    /// - Tier 3: non-provisional (allowing overlap), duration >= 0.2 s
    /// - Tier 4: any spoken turn for `speakerId` with audio kept (including provisional or < 0.2 s)
    static func pick(
        speakerId: String,
        in doc: MeetingTranscriptDocument,
        limit: Int = limit,
        minDuration: Double = minDuration
    ) -> [AmbientVoiceSample] {
        guard limit > 0 else { return [] }
        let clock: AmbientMomentClock? = doc.isAmbient ? AmbientMomentClock(doc: doc, fallbackDuration: 0) : nil
        func audioTime(_ t: Double) -> Double? { clock.map { $0.audioTime(for: t) } ?? max(0, t) }
        func display(_ t: Double) -> Double { clock?.display(t) ?? max(0, t) }

        let eligible = doc.segments.filter { seg in
            seg.speakerId == speakerId
                && !seg.isPeerMuted
                && seg.end > seg.start
                && !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && audioTime(seg.start) != nil
        }
        guard !eligible.isEmpty else { return [] }

        let tier1 = eligible.filter { !$0.isProvisional && !$0.isOverlap && ($0.end - $0.start) >= minDuration }
        let candidates: [MeetingSegment]
        if !tier1.isEmpty {
            candidates = tier1
        } else {
            let tier2 = eligible.filter { !$0.isProvisional && !$0.isOverlap && ($0.end - $0.start) >= minFallbackDuration }
            if !tier2.isEmpty {
                candidates = tier2
            } else {
                let tier3 = eligible.filter { !$0.isProvisional && ($0.end - $0.start) >= minFallbackDuration }
                candidates = !tier3.isEmpty ? tier3 : eligible
            }
        }

        let scored = candidates.map { seg in
            (segment: seg, score: doc.isAmbient ? speechScore(seg) : seg.end - seg.start)
        }
        let best = scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                let a = lhs.segment, b = rhs.segment
                return a.end - a.start != b.end - b.start ? a.end - a.start > b.end - b.start : a.start < b.start
            }
            .prefix(limit)
            .map(\.segment)
            .sorted { $0.start < $1.start }
        return best.compactMap { seg in
            guard let a = audioTime(seg.start) else { return nil }
            let duration = seg.end - seg.start
            let clipStart: Double
            let clipEnd: Double
            if duration < shortClipThreshold {
                let lead = min(shortLeadSeconds, a)
                clipStart = max(0, a - lead)
                let length = min(maxClipSeconds, lead + duration + shortTailSeconds)
                clipEnd = clipStart + length
            } else {
                clipStart = a
                let length = min(maxClipSeconds, duration + tailSeconds)
                clipEnd = clipStart + length
            }
            return AmbientVoiceSample(
                id: seg.id,
                start: seg.start,
                timeLabel: AmbientFormat.clock(display(seg.start)),
                text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines),
                audioStart: clipStart,
                audioEnd: clipEnd,
                isOverlap: seg.isOverlap, isProvisional: seg.isProvisional)
        }
    }

    /// Total duration (seconds) currently available in raw `mic/*.wav` or `sys/*.wav` spool chunks,
    /// inspected read-only via file sizes so an actively recording chunk is never mutated.
    static func spoolDurationSeconds(in sessionDir: URL, sampleRate: Double = Double(AmbientEpisodeSpool.sampleRate)) -> Double {
        max(
            channelSpoolDurationSeconds(in: sessionDir.appendingPathComponent("mic", isDirectory: true), sampleRate: sampleRate),
            channelSpoolDurationSeconds(in: sessionDir.appendingPathComponent("sys", isDirectory: true), sampleRate: sampleRate)
        )
    }

    /// Extracts `[start, end]` seconds from raw `mic/*.wav` (and `sys/*.wav` if present) into a
    /// self-contained 16 kHz PCM16 mono WAV `Data` purely read-only, without repairing or touching
    /// any open WAV headers on disk. Used for live/in-progress recordings whose `audio.m4a` does
    /// not yet cover a newly spoken clip.
    static func extractLiveSpoolClipWAV(
        in sessionDir: URL,
        start: Double,
        end: Double,
        sampleRate: Int = AmbientEpisodeSpool.sampleRate
    ) -> Data? {
        guard end > start, sampleRate > 0 else { return nil }
        let startFrame = max(0, Int((start * Double(sampleRate)).rounded(.down)))
        let endFrame = max(startFrame + 1, Int((end * Double(sampleRate)).rounded(.up)))
        let wantedFrames = endFrame - startFrame

        let rawMic = readChannelSlice(
            in: sessionDir.appendingPathComponent("mic", isDirectory: true),
            startFrame: startFrame,
            frameCount: wantedFrames)
        let (mic, _) = MeetingBleedGate.normalizeQuietMicIfNeeded(rawMic)
        let sys = readChannelSlice(
            in: sessionDir.appendingPathComponent("sys", isDirectory: true),
            startFrame: startFrame,
            frameCount: wantedFrames)
        let mixed = MeetingStore.mixForPlayback(mic: mic, sys: sys)
        guard !mixed.isEmpty else { return nil }
        return encodePCM16WAV(samples: mixed, sampleRate: sampleRate)
    }

    private static func sortedWAVChunks(in dir: URL) -> [(url: URL, frames: Int)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
            return []
        }
        let headerSize = 44
        let bytesPerSample = 2
        return entries
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                    ?? ((try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0)
                let frames = max(0, (size - headerSize) / bytesPerSample)
                return frames > 0 ? (url, frames) : nil
            }
    }

    private static func channelSpoolDurationSeconds(in dir: URL, sampleRate: Double) -> Double {
        let totalFrames = sortedWAVChunks(in: dir).reduce(0) { $0 + $1.frames }
        return totalFrames > 0 && sampleRate > 0 ? Double(totalFrames) / sampleRate : 0
    }

    private static func readChannelSlice(in dir: URL, startFrame: Int, frameCount: Int) -> [Float] {
        guard frameCount > 0 else { return [] }
        let chunks = sortedWAVChunks(in: dir)
        guard !chunks.isEmpty else { return [] }
        let endFrame = startFrame + frameCount
        var cursor = 0
        var out: [Float] = []
        out.reserveCapacity(frameCount)
        for (url, chunkFrames) in chunks {
            let chunkStart = cursor
            let chunkEnd = cursor + chunkFrames
            cursor = chunkEnd
            guard chunkEnd > startFrame else { continue }
            guard chunkStart < endFrame else { break }
            let localOffset = max(0, startFrame - chunkStart)
            let localCount = min(chunkEnd, endFrame) - (chunkStart + localOffset)
            if localCount > 0, let slice = try? PCM16WAVFile.readFloats(from: url, offsetFrames: localOffset, maxFrames: localCount) {
                out.append(contentsOf: slice)
            }
        }
        return out
    }

    static func encodePCM16WAV(samples: [Float], sampleRate: Int = AmbientEpisodeSpool.sampleRate) -> Data {
        let dataBytes = UInt32(min(UInt64(UInt32.max - 36), UInt64(samples.count * 2)))
        var data = Data(capacity: 44 + Int(dataBytes))
        data.append(PCM16WAVFile.makeHeader(dataBytes: dataBytes, sampleRate: sampleRate))
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in samples.indices {
            let clamped = max(-1.0, min(1.0, samples[i]))
            let scaled = clamped >= 1.0 ? Float(Int16.max) : clamped * 32768.0
            pcm[i] = Int16(scaled).littleEndian
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

extension Notification.Name {
    /// Posted just before a voice-sample clip plays, so any other Yap playback pauses first.
    static let yapVoiceSampleWillPlay = Notification.Name("yap.voiceSampleWillPlay")
}

/// Plays one short clip of a session's audio and stops itself at the clip's end. Owned by the
/// speaker popover, which stops it when it closes.
final class AmbientClipPlayer: ObservableObject {
    @Published private(set) var playingId: String?

    private var player: AVAudioPlayer?
    private var url: URL?
    private var dataRef: Data?
    private var clipIdForPlayer: String?
    private var timer: Timer?
    private var stopAt: Double = 0
    private var ticket = 0
    private var handoffObservation: AnyCancellable?

    init() {
        handoffObservation = NotificationCenter.default.publisher(for: .yapHandoffWillOpen)
            .sink { [weak self] _ in self?.stop() }
    }

    func toggle(_ sample: AmbientVoiceSample, url: URL) {
        if playingId == sample.id {
            stop()
            return
        }
        stop()
        if self.url != url || self.dataRef != nil || self.clipIdForPlayer != nil || player == nil {
            player = try? AVAudioPlayer(contentsOf: url)
            player?.prepareToPlay()
            self.url = url
            self.dataRef = nil
            self.clipIdForPlayer = nil
        }
        startPlayback(sample, start: sample.audioStart, end: sample.audioEnd)
    }

    /// Plays one clip directly from in-memory session audio (e.g. an unlocked `AmbientVault`
    /// moment) without ever writing plaintext audio to disk.
    func toggle(_ sample: AmbientVoiceSample, data: Data) {
        if playingId == sample.id {
            stop()
            return
        }
        stop()
        guard !data.isEmpty else { return }
        if self.url != nil || self.clipIdForPlayer != nil || self.dataRef != data || player == nil {
            player = try? AVAudioPlayer(data: data)
            player?.prepareToPlay()
            self.url = nil
            self.dataRef = data
            self.clipIdForPlayer = nil
        }
        startPlayback(sample, start: sample.audioStart, end: sample.audioEnd)
    }

    /// Taken before a clip's audio is read, and shown again before it plays. Whatever stops the
    /// player in between, or asks it for another clip, voids it: a handoff, or a closed popover.
    func takeTicket() -> Int {
        ticket &+= 1
        return ticket
    }

    func honours(_ ticket: Int) -> Bool { ticket == self.ticket }

    /// Plays a pre-sliced single-clip audio buffer (e.g. extracted read-only from a live spool)
    /// from `0` to the end of the buffer.
    func toggleClip(_ sample: AmbientVoiceSample, wavData: Data) {
        if playingId == sample.id {
            stop()
            return
        }
        stop()
        guard !wavData.isEmpty else { return }
        if self.clipIdForPlayer != sample.id || self.dataRef != wavData || player == nil {
            player = try? AVAudioPlayer(data: wavData)
            player?.prepareToPlay()
            self.url = nil
            self.dataRef = wavData
            self.clipIdForPlayer = sample.id
        }
        guard let player else { return }
        startPlayback(sample, start: 0, end: player.duration)
    }

    private func startPlayback(_ sample: AmbientVoiceSample, start: Double, end: Double) {
        guard let player, start < player.duration else { return }
        let targetStop = min(player.duration, end)
        guard targetStop > start else { return }
        NotificationCenter.default.post(name: .yapVoiceSampleWillPlay, object: self)
        player.currentTime = start
        stopAt = targetStop
        guard player.play() else { return }
        playingId = sample.id
        let t = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        ticket &+= 1
        halt()
    }

    /// The clip is over. One that is still being read plays after it.
    private func halt() {
        timer?.invalidate()
        timer = nil
        player?.pause()
        playingId = nil
    }

    /// Stops playback and immediately drops any buffered in-memory audio (such as decrypted vault bytes).
    func reset() {
        stop()
        player = nil
        url = nil
        dataRef = nil
        clipIdForPlayer = nil
    }

    private func tick() {
        guard let player else { return halt() }
        if !player.isPlaying || player.currentTime >= stopAt { halt() }
    }

    deinit { timer?.invalidate() }
}
