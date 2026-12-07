import AVFoundation
import Foundation

/// Main-thread audio player for saved meeting recordings (`audio.m4a` / `audio.wav`, generated on
/// demand from `mic/` and `sys/` chunks for older meetings) with 30 Hz playhead tracking for live
/// word- and turn-level transcript highlighting.
final class MeetingAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var sessionId: String?
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isAvailable: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var audioURL: URL?

    private static let supportedRates: [Float] = [1.0, 1.25, 1.5, 2.0]

    private var player: AVAudioPlayer?
    private var tickTimer: Timer?
    private var loadGeneration: UInt64 = 0
    private let prepQueue = DispatchQueue(label: "yap.meeting.audio.prep", qos: .userInitiated)

    deinit {
        stopTimer()
        player?.stop()
    }

    func load(sessionId: String, directory: URL, fallbackDuration: Double) {
        if self.sessionId == sessionId && (isAvailable || isLoading) {
            return
        }
        stop()
        loadGeneration &+= 1
        let gen = loadGeneration
        self.sessionId = sessionId
        self.isLoading = true
        self.isAvailable = false
        self.audioURL = nil
        self.currentTime = 0
        self.duration = max(0, fallbackDuration)

        prepQueue.async { [weak self] in
            let url = MeetingStore.ensurePlaybackAudio(in: directory)
            let preparedPlayer: AVAudioPlayer?
            if let url {
                let p = try? AVAudioPlayer(contentsOf: url)
                p?.enableRate = true
                p?.prepareToPlay()
                preparedPlayer = p
            } else {
                preparedPlayer = nil
            }
            DispatchQueue.main.async {
                guard let self, self.loadGeneration == gen else { return }
                self.isLoading = false
                if let p = preparedPlayer, let url {
                    p.delegate = self
                    p.rate = self.playbackRate
                    self.player = p
                    self.audioURL = url
                    self.duration = p.duration > 0 ? p.duration : max(0, fallbackDuration)
                    self.isAvailable = true
                } else {
                    self.player = nil
                    self.audioURL = nil
                    self.isAvailable = false
                }
            }
        }
    }

    func togglePlayPause() {
        guard let player, isAvailable else { return }
        if isPlaying {
            player.pause()
            currentTime = player.currentTime
            isPlaying = false
            stopTimer()
        } else {
            if duration > 0 && currentTime >= duration - 0.08 {
                player.currentTime = 0
                currentTime = 0
            }
            player.rate = playbackRate
            if player.play() {
                isPlaying = true
                startTimer()
            }
        }
    }

    func play(from seconds: Double) {
        guard let player, isAvailable else { return }
        let clamped = min(max(0, seconds), max(0, duration))
        player.currentTime = clamped
        currentTime = clamped
        player.rate = playbackRate
        if player.play() {
            isPlaying = true
            startTimer()
        }
    }

    func seek(to seconds: Double) {
        let clamped = min(max(0, seconds), max(0, duration))
        currentTime = clamped
        player?.currentTime = clamped
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func cyclePlaybackRate() {
        let nextIdx: Int
        if let idx = Self.supportedRates.firstIndex(where: { abs($0 - playbackRate) < 0.01 }) {
            nextIdx = (idx + 1) % Self.supportedRates.count
        } else {
            nextIdx = 0
        }
        playbackRate = Self.supportedRates[nextIdx]
        if let player {
            player.rate = playbackRate
        }
    }

    func stop() {
        loadGeneration &+= 1
        stopTimer()
        player?.stop()
        player = nil
        isLoading = false
        isPlaying = false
        isAvailable = false
        audioURL = nil
        currentTime = 0
        duration = 0
        sessionId = nil
    }

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player === player else { return }
            self.stopTimer()
            self.isPlaying = false
            self.currentTime = self.duration
        }
    }

    // MARK: - Synchronized Transcript Matching

    /// Returns the ID of the segment actively being spoken at `time`, using a small lead/tail
    /// margin so highlighting feels snappy across consecutive turns.
    static func activeSegmentID(in segments: [MeetingSegment], at time: Double) -> String? {
        guard !segments.isEmpty, time >= 0 else { return nil }
        if let exact = segments.first(where: { time >= ($0.start - 0.05) && time <= ($0.end + 0.08) }) {
            return exact.id
        }
        return nil
    }

    /// Returns the index of the word actively being spoken at `time` within a turn's `words`.
    static func activeWordIndex(in words: [MeetingWord], at time: Double) -> Int? {
        guard !words.isEmpty else { return nil }
        if let exact = words.firstIndex(where: { time >= ($0.start - 0.04) && time <= ($0.end + 0.06) }) {
            return exact
        }
        // Between words inside the same active turn: keep the most recently started word lit.
        var lastStarted: Int?
        for (idx, w) in words.enumerated() {
            if w.start <= time {
                lastStarted = idx
            } else {
                break
            }
        }
        return lastStarted
    }

    private func startTimer() {
        stopTimer()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let player = self.player, self.isPlaying else { return }
            self.currentTime = player.currentTime
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }
}
