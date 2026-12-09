import AVFoundation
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
}

enum AmbientVoiceSamples {
    static let limit = 3
    static let minDuration: Double = 1.2
    static let maxClipSeconds: Double = 8
    /// Kept after the turn ends so its last word is not clipped.
    static let tailSeconds: Double = 0.15

    /// The speaker's longest clean turns (non-provisional, not overlapping someone else, at least
    /// `minDuration`, with audio kept), the best `limit` of them in the order they were said.
    static func pick(
        speakerId: String,
        in doc: MeetingTranscriptDocument,
        limit: Int = limit,
        minDuration: Double = minDuration
    ) -> [AmbientVoiceSample] {
        let clock: AmbientMomentClock? = doc.isAmbient ? AmbientMomentClock(doc: doc, fallbackDuration: 0) : nil
        func audioTime(_ t: Double) -> Double? { clock.map { $0.audioTime(for: t) } ?? max(0, t) }
        func display(_ t: Double) -> Double { clock?.display(t) ?? max(0, t) }

        let candidates = doc.segments.filter { seg in
            seg.speakerId == speakerId && !seg.isProvisional && !seg.isOverlap
                && seg.end - seg.start >= minDuration
                && !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && audioTime(seg.start) != nil
        }
        let best = candidates
            .sorted { ($0.end - $0.start) != ($1.end - $1.start) ? ($0.end - $0.start) > ($1.end - $1.start) : $0.start < $1.start }
            .prefix(max(0, limit))
            .sorted { $0.start < $1.start }
        return best.compactMap { seg in
            guard let a = audioTime(seg.start) else { return nil }
            let length = min(maxClipSeconds, seg.end - seg.start + tailSeconds)
            return AmbientVoiceSample(
                id: seg.id,
                start: seg.start,
                timeLabel: AmbientFormat.clock(display(seg.start)),
                text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines),
                audioStart: a,
                audioEnd: a + length)
        }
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
    private var timer: Timer?
    private var stopAt: Double = 0

    func toggle(_ sample: AmbientVoiceSample, url: URL) {
        if playingId == sample.id {
            stop()
            return
        }
        stop()
        if self.url != url || player == nil {
            player = try? AVAudioPlayer(contentsOf: url)
            player?.prepareToPlay()
            self.url = url
        }
        guard let player, sample.audioStart < player.duration else { return }
        NotificationCenter.default.post(name: .yapVoiceSampleWillPlay, object: self)
        player.currentTime = sample.audioStart
        stopAt = min(player.duration, sample.audioEnd)
        guard player.play() else { return }
        playingId = sample.id
        let t = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.pause()
        playingId = nil
    }

    private func tick() {
        guard let player else { return stop() }
        if !player.isPlaying || player.currentTime >= stopAt { stop() }
    }

    deinit { timer?.invalidate() }
}
