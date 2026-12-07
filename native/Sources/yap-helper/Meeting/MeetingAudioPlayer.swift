import Accelerate
import AVFoundation
import Foundation

/// Main-thread audio player for saved meeting recordings (`audio.m4a` / `audio.wav`, generated on
/// demand from `mic/` and `sys/` chunks for older meetings) with 30 Hz playhead tracking and
/// real RMS waveform envelopes for the Multitrack timeline and word-level transcript highlighting.
final class MeetingAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var sessionId: String?
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isAvailable: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var audioURL: URL?
    @Published private(set) var waveformBins: [Float] = []
    @Published private(set) var micWaveformBins: [Float] = []
    @Published private(set) var sysWaveformBins: [Float] = []

    private static let supportedRates: [Float] = [1.0, 1.25, 1.5, 2.0]
    static let defaultWaveformBinCount = 320

    private var player: AVAudioPlayer?
    private var tickTimer: Timer?
    private var loadGeneration: UInt64 = 0
    private var loadedRevisionKey: String?
    private let prepQueue = DispatchQueue(label: "yap.meeting.audio.prep", qos: .userInitiated)

    deinit {
        stopTimer()
        player?.stop()
    }

    /// Stops playback and clears cached session metadata so the next `load(...)` reloads fresh audio
    /// and waveforms from disk (e.g., after resuming and re-finalizing an existing meeting).
    func reset() {
        stop()
        loadGeneration &+= 1
        sessionId = nil
        loadedRevisionKey = nil
        isLoading = false
        isAvailable = false
        audioURL = nil
        waveformBins = []
        micWaveformBins = []
        sysWaveformBins = []
        currentTime = 0
        duration = 0
        player = nil
    }

    func load(sessionId: String, directory: URL, fallbackDuration: Double, revision: String = "") {
        let key = "\(sessionId)|\(revision)"
        if self.sessionId == sessionId && self.loadedRevisionKey == key && (isAvailable || isLoading) {
            return
        }
        stop()
        loadGeneration &+= 1
        let gen = loadGeneration
        self.sessionId = sessionId
        self.loadedRevisionKey = key
        self.isLoading = true
        self.isAvailable = false
        self.audioURL = nil
        self.waveformBins = []
        self.micWaveformBins = []
        self.sysWaveformBins = []
        self.currentTime = 0
        self.duration = max(0, fallbackDuration)

        prepQueue.async { [weak self] in
            let url = MeetingStore.ensurePlaybackAudio(in: directory)
            let preparedPlayer: AVAudioPlayer?
            var mixedBins: [Float] = []
            var micBins: [Float] = []
            var sysBins: [Float] = []

            // Fast path (~1 ms, zero raw audio RAM): load precomputed waveform.json if present.
            if let cached = WaveformCache.load(in: directory) {
                mixedBins = cached.mixed
                micBins = cached.mic
                sysBins = cached.sys
            }

            if let url {
                let p = try? AVAudioPlayer(contentsOf: url)
                p?.enableRate = true
                p?.prepareToPlay()
                preparedPlayer = p

                if mixedBins.isEmpty {
                    // Legacy pre-v0.1.21 session: compute once and persist waveform.json for instant future opens.
                    let micDir = directory.appendingPathComponent("mic", isDirectory: true)
                    let sysDir = directory.appendingPathComponent("sys", isDirectory: true)
                    let micRaw = (try? PCM16WAVFile.loadChunksDirectly(in: micDir)) ?? []
                    let sysRaw = (try? PCM16WAVFile.loadChunksDirectly(in: sysDir)) ?? []
                    if !micRaw.isEmpty || !sysRaw.isEmpty {
                        let computed = WaveformCache.compute(mic: micRaw, sys: sysRaw, binCount: Self.defaultWaveformBinCount)
                        mixedBins = computed.mixed
                        micBins = computed.mic
                        sysBins = computed.sys
                        WaveformCache.save(computed, in: directory)
                    } else if let computed = WaveformCache.compute(fromPlaybackURL: url, binCount: Self.defaultWaveformBinCount) {
                        mixedBins = computed.mixed
                        WaveformCache.save(computed, in: directory)
                    }
                }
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
                    self.waveformBins = mixedBins
                    self.micWaveformBins = micBins
                    self.sysWaveformBins = sysBins
                    self.duration = p.duration > 0 ? p.duration : max(0, fallbackDuration)
                    self.isAvailable = true
                } else {
                    self.player = nil
                    self.audioURL = nil
                    self.waveformBins = mixedBins
                    self.micWaveformBins = micBins
                    self.sysWaveformBins = sysBins
                    self.isAvailable = false
                }
            }
        }
    }

    /// Populates deterministic playback & waveform state for UI preview rendering tests.
    func applyPreviewState(
        sessionId: String,
        duration: Double,
        currentTime: Double,
        micBins: [Float],
        sysBins: [Float]
    ) {
        stop()
        self.sessionId = sessionId
        self.duration = duration
        self.currentTime = currentTime
        self.micWaveformBins = micBins
        self.sysWaveformBins = sysBins
        let n = min(micBins.count, sysBins.count)
        self.waveformBins = n > 0 ? (0..<n).map { max(micBins[$0], sysBins[$0]) } : (micBins.isEmpty ? sysBins : micBins)
        self.isLoading = false
        self.isPlaying = false
        self.isAvailable = true
    }

    /// Returns the best real audio amplitude envelope (`0...1`) for the requested speaker channel.
    func envelopeBins(for channel: MeetingChannel) -> [Float] {
        switch channel {
        case .mic:
            return micWaveformBins.isEmpty ? waveformBins : micWaveformBins
        case .system:
            return sysWaveformBins.isEmpty ? waveformBins : sysWaveformBins
        case .mixed:
            return waveformBins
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
        waveformBins = []
        micWaveformBins = []
        sysWaveformBins = []
        currentTime = 0
        duration = 0
        sessionId = nil
    }

    // MARK: - Real Audio Waveform Envelope Extraction

    /// Computes a normalized `0...1` RMS amplitude envelope across `binCount` equal time bins from
    /// raw mono PCM float samples using vDSP. Uses 95th-percentile normalization + a gentle
    /// perceptual curve so quiet speech remains readable while peaks stay crisp.
    static func computeWaveformEnvelope(samples: [Float], binCount: Int = defaultWaveformBinCount) -> [Float] {
        guard !samples.isEmpty, binCount > 0 else { return [] }
        let count = samples.count
        let actualBins = min(binCount, count)
        var rawRMS = [Float](repeating: 0, count: actualBins)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for b in 0..<actualBins {
                let s0 = (b * count) / actualBins
                let s1 = max(s0 + 1, ((b + 1) * count) / actualBins)
                let len = min(count - s0, s1 - s0)
                guard len > 0 else { continue }
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: s0), 1, &rms, vDSP_Length(len))
                rawRMS[b] = rms
            }
        }
        let sorted = rawRMS.sorted()
        let p95Index = min(sorted.count - 1, Int(Double(sorted.count) * 0.95))
        let refPeak = max(0.012, sorted[p95Index])
        return rawRMS.map { rms in
            let norm = min(1.0, max(0.0, rms / refPeak))
            return norm > 0 ? powf(norm, 0.72) : 0
        }
    }

    /// Reads an audio file (`.m4a` / `.wav`) and computes a normalized `0...1` RMS waveform envelope.
    static func computeWaveformEnvelope(from url: URL, binCount: Int = defaultWaveformBinCount) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url) else { return [] }
        let totalFrames = Int(file.length)
        guard totalFrames > 0 else { return [] }
        let format = file.processingFormat
        let chunkFrames = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
            return []
        }
        var mono: [Float] = []
        mono.reserveCapacity(totalFrames)
        let channels = max(1, Int(format.channelCount))
        while file.framePosition < file.length {
            let remaining = Int(file.length - file.framePosition)
            let toRead = AVAudioFrameCount(min(chunkFrames, remaining))
            do {
                try file.read(into: buffer, frameCount: toRead)
            } catch {
                break
            }
            let n = Int(buffer.frameLength)
            guard n > 0, let chData = buffer.floatChannelData else { break }
            if channels == 1 {
                mono.append(contentsOf: UnsafeBufferPointer(start: chData[0], count: n))
            } else {
                let inv = 1.0 / Float(channels)
                for i in 0..<n {
                    var sum: Float = 0
                    for c in 0..<channels { sum += chData[c][i] }
                    mono.append(sum * inv)
                }
            }
        }
        return computeWaveformEnvelope(samples: mono, binCount: binCount)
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

    /// Returns the ID of the first segment actively being spoken at `time`, using a small lead/tail
    /// margin so highlighting feels snappy across consecutive turns.
    static func activeSegmentID(in segments: [MeetingSegment], at time: Double) -> String? {
        guard !segments.isEmpty, time >= 0 else { return nil }
        if let exact = segments.first(where: { time >= ($0.start - 0.05) && time <= ($0.end + 0.08) }) {
            return exact.id
        }
        return nil
    }

    /// Returns all segment IDs actively being spoken at `time` (multiple IDs during simultaneous overlap).
    static func activeSegmentIDs(in segments: [MeetingSegment], at time: Double) -> Set<String> {
        guard !segments.isEmpty, time >= 0 else { return [] }
        var out: Set<String> = []
        for seg in segments where time >= (seg.start - 0.05) && time <= (seg.end + 0.08) {
            out.insert(seg.id)
        }
        return out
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
