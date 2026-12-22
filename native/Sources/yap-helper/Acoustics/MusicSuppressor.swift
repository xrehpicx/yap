import Accelerate
import Foundation

// MARK: - Streaming music detector

/// Tells "this stretch is music or singing" from "somebody is talking", 16 kHz mono in, 32 ms hops.
///
/// Two things separate them well enough to act on:
/// - **Held tones.** Notes sit on one frequency for a quarter of a second or more. The harmonics
///   of a speaking voice glide, so almost none of its energy does.
/// - **Gaps.** Talking drops 15 dB or more between syllables and phrases many times a second.
///   Music that is playing on its own rarely lets the level fall that far.
///
/// Both have to agree for a whole window before a stretch counts as music, so speech over music
/// (which keeps its gaps and its glides) is left alone. The detector errs towards keeping audio:
/// it catches sustained notes and misses percussive or busy music and close chords below about
/// 300 Hz, whose notes it cannot tell apart. Yap itself therefore always asks the bundled sound
/// classifier, and never falls back to this when that has no answer: it silences nothing instead.
///
/// Every buffer is allocated in `init`. `push` allocates nothing, takes no lock and does a bounded
/// amount of work per sample, so it may run on an audio thread.
final class MusicDominanceDetector {
    static let sampleRate = 16_000.0
    static let fftSize = 1024
    static let hop = 512
    static let hopSeconds = Double(hop) / sampleRate
    /// Frames the verdict looks back over (~4 s).
    static let windowFrames = 125
    /// Frames of the newest stretch, checked on its own so speech that has just begun is not
    /// judged by the music before it (~1 s).
    static let recentFrames = 31

    struct Thresholds: Sendable {
        /// Mean share of energy on held tones, over the window.
        var minHeldShare: Float = 0.42
        /// The same over the newest second.
        var minRecentHeldShare: Float = 0.30
        /// Share of frames that fall `gapDepthDB` below the loud frames.
        var maxGapShare: Float = 0.10
        var gapDepthDB: Float = 15
        /// Quieter than this is silence, not music.
        var minLevelDB: Float = -58
    }

    struct Frame: Equatable, Sendable {
        var levelDB: Float = -120
        /// Energy on tones held for at least `heldFrames`, over all energy in the band.
        var heldShare: Float = 0
    }

    let thresholds: Thresholds

    // ~256 ms on the same bin.
    private static let heldFrames: Int32 = 8
    private static let loBin = 6      // ~94 Hz
    private static let hiBin = 288    // ~4.5 kHz
    private static let half = fftSize / 2

    private let fft: FFTSetup
    private let window: UnsafeMutablePointer<Float>
    private let input: UnsafeMutablePointer<Float>
    private let windowed: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imag: UnsafeMutablePointer<Float>
    private let power: UnsafeMutablePointer<Float>
    private let age: UnsafeMutablePointer<Int32>
    private let origin: UnsafeMutablePointer<Int32>
    private let nextAge: UnsafeMutablePointer<Int32>
    private let nextOrigin: UnsafeMutablePointer<Int32>
    private let history: UnsafeMutablePointer<Frame>
    private let histogram: UnsafeMutablePointer<Int32>
    private static let histogramBins = 128

    private var filled = 0
    private var historyCursor = 0
    private(set) var historyCount = 0
    private(set) var framesSeen = 0

    init?(thresholds: Thresholds = Thresholds()) {
        guard let setup = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2)) else { return nil }
        self.thresholds = thresholds
        fft = setup
        func floats(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        func ints(_ n: Int) -> UnsafeMutablePointer<Int32> {
            let p = UnsafeMutablePointer<Int32>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        window = floats(Self.fftSize)
        input = floats(Self.fftSize)
        windowed = floats(Self.fftSize)
        real = floats(Self.half)
        imag = floats(Self.half)
        power = floats(Self.half)
        age = ints(Self.half)
        origin = ints(Self.half)
        nextAge = ints(Self.half)
        nextOrigin = ints(Self.half)
        histogram = ints(Self.histogramBins)
        history = .allocate(capacity: Self.windowFrames)
        history.initialize(repeating: Frame(), count: Self.windowFrames)
        vDSP_hann_window(window, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
    }

    deinit {
        vDSP_destroy_fftsetup(fft)
        window.deallocate()
        input.deallocate()
        windowed.deallocate()
        real.deallocate()
        imag.deallocate()
        power.deallocate()
        age.deallocate()
        origin.deallocate()
        nextAge.deallocate()
        nextOrigin.deallocate()
        histogram.deallocate()
        history.deallocate()
    }

    func reset() {
        filled = 0
        historyCursor = 0
        historyCount = 0
        framesSeen = 0
        age.update(repeating: 0, count: Self.half)
        origin.update(repeating: 0, count: Self.half)
    }

    /// Feeds samples and calls `onFrame` after each finished hop.
    func push(_ samples: UnsafePointer<Float>, count: Int, onFrame: (Frame) -> Void = { _ in }) {
        var offset = 0
        while offset < count {
            let n = min(count - offset, Self.fftSize - filled)
            for i in 0..<n {
                let s = samples[offset + i]
                // A NaN would otherwise poison every later frame.
                input[filled + i] = s.isFinite ? max(-4, min(4, s)) : 0
            }
            filled += n
            offset += n
            if filled == Self.fftSize {
                onFrame(analyze())
                input.update(from: input + Self.hop, count: Self.fftSize - Self.hop)
                filled = Self.fftSize - Self.hop
            }
        }
    }

    private func analyze() -> Frame {
        vDSP_vmul(input, 1, window, 1, windowed, 1, vDSP_Length(Self.fftSize))
        for i in 0..<Self.half {
            real[i] = windowed[2 * i]
            imag[i] = windowed[2 * i + 1]
        }
        var split = DSPSplitComplex(realp: real, imagp: imag)
        vDSP_fft_zrip(fft, &split, 1, 10, FFTDirection(FFT_FORWARD))
        vDSP_zvmags(&split, 1, power, 1, vDSP_Length(Self.half))

        var total: Float = 0
        vDSP_sve(power + Self.loBin, 1, &total, vDSP_Length(Self.hiBin - Self.loBin))
        // vDSP's real FFT is scaled by 2; the Hann-normalised window has unit power.
        let meanSquare = total / Float(2 * Self.fftSize * Self.fftSize)
        let level = 10 * log10f(max(meanSquare, 1e-12))

        nextAge.update(repeating: 0, count: Self.half)
        var held: Float = 0
        if total > 0 {
            for b in Self.loBin..<Self.hiBin {
                let p = power[b]
                guard p > power[b - 1], p >= power[b + 1] else { continue }
                // Stands clear of the dip on each side, so the notes of a close chord still count.
                let below = min(power[b - 2], power[b - 3], power[b - 4])
                let above = min(power[b + 2], power[b + 3], power[b + 4])
                guard p > max(below, above) * 8, p > total * 0.0008 else { continue }
                var bestAge: Int32 = 0
                var bestOrigin = Int32(b)
                for d in -1...1 where age[b + d] > bestAge && abs(origin[b + d] - Int32(b)) <= 1 {
                    bestAge = age[b + d]
                    bestOrigin = origin[b + d]
                }
                nextAge[b] = min(bestAge + 1, 10_000)
                nextOrigin[b] = bestOrigin
                if nextAge[b] >= Self.heldFrames {
                    held += power[b - 1] + p + power[b + 1]
                }
            }
        }
        age.update(from: nextAge, count: Self.half)
        origin.update(from: nextOrigin, count: Self.half)

        let frame = Frame(levelDB: level, heldShare: total > 0 ? min(1, held / total) : 0)
        history[historyCursor] = frame
        historyCursor = (historyCursor + 1) % Self.windowFrames
        historyCount = min(historyCount + 1, Self.windowFrames)
        framesSeen += 1
        return frame
    }

    struct Summary: Equatable, Sendable {
        var levelDB: Float
        var heldShare: Float
        var recentHeldShare: Float
        var gapShare: Float
    }

    /// The last ~4 s in numbers, or nil until a full window has been heard.
    func summary() -> Summary? {
        guard historyCount == Self.windowFrames else { return nil }
        histogram.update(repeating: 0, count: Self.histogramBins)
        var held: Float = 0
        var recent: Float = 0
        for i in 0..<Self.windowFrames {
            let f = history[(historyCursor + i) % Self.windowFrames]
            held += f.heldShare
            if i >= Self.windowFrames - Self.recentFrames { recent += f.heldShare }
            histogram[SafeSampleIndex.clamp(Double(-f.levelDB), limit: Self.histogramBins - 1)] += 1
        }
        // Loud level = 85th percentile, read off a 1 dB histogram (no sort, no allocation).
        var seen: Int32 = 0
        var loud = 0
        let target = Int32(Float(Self.windowFrames) * 0.15)
        for b in 0..<Self.histogramBins {
            seen += histogram[b]
            if seen > target { loud = b; break }
        }
        var gaps: Int32 = 0
        let gapFrom = min(
            Self.histogramBins,
            loud + SafeSampleIndex.clamp(Double(thresholds.gapDepthDB), limit: Self.histogramBins))
        for b in gapFrom..<Self.histogramBins { gaps += histogram[b] }
        return Summary(
            levelDB: -Float(loud),
            heldShare: held / Float(Self.windowFrames),
            recentHeldShare: recent / Float(Self.recentFrames),
            gapShare: Float(gaps) / Float(Self.windowFrames))
    }

    /// True when the last ~4 s were music or singing with nobody talking over it.
    var isMusicDominant: Bool {
        guard let s = summary() else { return false }
        return s.levelDB >= thresholds.minLevelDB
            && s.heldShare >= thresholds.minHeldShare
            && s.recentHeldShare >= thresholds.minRecentHeldShare
            && s.gapShare <= thresholds.maxGapShare
    }
}

// MARK: - Lyric guard

/// Silences stretches where only music or singing is playing, so lyrics never reach the
/// transcript and never become a speaker. Runs on the copy that goes to diarization and speech
/// recognition; the recording on disk is never touched.
///
/// Speech over music is left exactly as it was: taking the music out from under a voice is
/// LocalVQE's job (`MeetingFinalizer.denoiseForTranscription`), and silencing it here would lose
/// words. A moment is silenced only when *every* window that covers it was judged music with
/// nobody talking, so a word spoken near a boundary is always inside at least one window that
/// keeps it.
enum MusicSuppressor {
    struct Verdict: Equatable, Sendable {
        var start: Int
        var end: Int
        var isMusicOnly: Bool
    }

    /// Below this the sound classifier hears no speech. Speech on its own scores 0.48 or more;
    /// speech under equally loud music scores under 0.15 about once in a thousand windows.
    static let maxSpeechScore: Float = 0.15
    static let minMusicScore: Float = 0.45
    /// Ramp at each edge of a silenced stretch.
    static let fadeSamples = 320
    /// Kept at the end of every silenced stretch. Somebody who starts talking in the last moment of
    /// a window is too short in it to be heard by the classifier.
    static let attackGraceSamples = 4_000

    /// How long to wait for the classifier, which usually needs 2 ms for each 1.3 s of audio.
    struct Patience: Sendable {
        /// Longest wait for one window, or for the model to load.
        var stallSeconds: Double
        var totalSeconds: Double

        /// A finished recording, `seconds` long.
        static func recording(seconds: Double) -> Patience {
            Patience(stallSeconds: 20, totalSeconds: 30 + 0.05 * max(0, seconds))
        }
        /// Captions wait for this. The first chunks go through while the model is still loading.
        static let live = Patience(stallSeconds: 0.5, totalSeconds: 0.75)
    }

    static func isMusicOnly(speech: Float, music: Float) -> Bool {
        speech.isFinite && music.isFinite && speech < maxSpeechScore && music >= minMusicScore
    }

    /// Sample ranges covered by a music verdict and by no other kind.
    static func musicOnlyRanges(_ verdicts: [Verdict]) -> [Range<Int>] {
        func merged(_ isMusic: Bool) -> [Range<Int>] {
            var out: [Range<Int>] = []
            for v in verdicts.sorted(by: { $0.start < $1.start }) where v.isMusicOnly == isMusic && v.end > v.start {
                if let last = out.last, v.start <= last.upperBound {
                    out[out.count - 1] = last.lowerBound..<max(last.upperBound, v.end)
                } else {
                    out.append(v.start..<v.end)
                }
            }
            return out
        }
        return subtracting(merged(false), from: merged(true))
    }

    /// `ranges` without the parts in `holes`. Both in order and not overlapping; so is the result.
    static func subtracting(_ holes: [Range<Int>], from ranges: [Range<Int>]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var first = 0
        for r in ranges {
            while first < holes.count, holes[first].upperBound <= r.lowerBound { first += 1 }
            var start = r.lowerBound
            var i = first
            while i < holes.count, holes[i].lowerBound < r.upperBound {
                if holes[i].lowerBound > start { out.append(start..<holes[i].lowerBound) }
                start = max(start, holes[i].upperBound)
                i += 1
            }
            if start < r.upperBound { out.append(start..<r.upperBound) }
        }
        return out
    }

    /// Music-only stretches of 16 kHz mono `samples`, less a moment at the end of each. Empty, so
    /// that every sound is kept, whenever `classifier` has no answer: not installed, would not load,
    /// too slow. Pass `classifier: nil` to use the tone detector.
    static func musicOnlyRanges(
        in samples: [Float], classifier: MeetingSoundEventDetector? = .shared, patience: Patience? = nil
    ) -> [Range<Int>] {
        if let classifier {
            return musicOnlyRanges(in: MeetingAudioTrack(samples: samples), classifier: classifier, patience: patience)
        }
        return samples.count >= 16_000 ? withAttackGrace(toneVerdicts(in: samples)) : []
    }

    /// The same for a track that may be on disk, one window at a time.
    static func musicOnlyRanges(
        in track: MeetingAudioTrack, classifier: MeetingSoundEventDetector, patience: Patience? = nil
    ) -> [Range<Int>] {
        guard track.count >= 16_000 else { return [] }
        return withAttackGrace(
            classifier.musicVerdicts(in: track, patience: patience ?? .recording(seconds: track.durationSeconds)) ?? [])
    }

    private static func withAttackGrace(_ verdicts: [Verdict]) -> [Range<Int>] {
        musicOnlyRanges(verdicts).compactMap { r in
            r.count > attackGraceSamples ? r.lowerBound..<(r.upperBound - attackGraceSamples) : nil
        }
    }

    static func toneVerdicts(in samples: [Float]) -> [Verdict] {
        guard let detector = MusicDominanceDetector() else { return [] }
        let span = MusicDominanceDetector.windowFrames * MusicDominanceDetector.hop
        var out: [Verdict] = []
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            detector.push(base, count: buf.count) { _ in
                guard detector.historyCount == MusicDominanceDetector.windowFrames,
                      detector.framesSeen % 8 == 0 else { return }
                let end = (detector.framesSeen + 1) * MusicDominanceDetector.hop
                out.append(Verdict(start: max(0, end - span), end: end, isMusicOnly: detector.isMusicDominant))
            }
        }
        return out
    }

    /// `samples` with `ranges` faded to silence. Same length, so every timestamp still holds.
    static func silencing(_ ranges: [Range<Int>], in samples: [Float]) -> [Float] {
        guard !ranges.isEmpty else { return samples }
        var out = samples
        for range in ranges {
            let r = range.clamped(to: 0..<out.count)
            guard !r.isEmpty else { continue }
            let fade = min(fadeSamples, r.count / 2)
            for i in r {
                let edge = min(i - r.lowerBound, r.upperBound - 1 - i)
                out[i] = edge < fade ? out[i] * (1 - Float(edge + 1) / Float(fade + 1)) : 0
            }
        }
        return out
    }

    static func seconds(_ ranges: [Range<Int>]) -> Double {
        Double(ranges.reduce(0) { $0 + $1.count }) / MusicDominanceDetector.sampleRate
    }
}

/// The lyric guard for live captions, which arrive a second or two at a time: each chunk is judged
/// together with the few seconds before it. Not for an audio thread (it runs a model).
///
/// The newest moment is covered by one window only, and a voice that has just started is a small part
/// of it. So the last quarter second always goes through (`MusicSuppressor.attackGraceSamples`), and
/// the last three quarters do when they are louder than the music before them. Captions are provisional; the finished transcript sees
/// both sides of every moment.
final class LiveMusicGate {
    private static let contextSamples = MeetingSoundEventDetector.windowSamples * 2
    private static let recentSamples = 12_000
    private static let riseRatio: Float = 1.12
    private let classifier: MeetingSoundEventDetector?
    private var context: [Float] = []

    init(classifier: MeetingSoundEventDetector? = .cpuOnly) {
        self.classifier = classifier
    }

    func reset() { context.removeAll(keepingCapacity: true) }

    /// The loudest 50 ms of the newest stretch stand above everything before it.
    private static func risesAtTheEnd(_ x: [Float]) -> Bool {
        let block = 800
        let split = x.count - recentSamples
        guard split >= block else { return true }
        var before: Float = 0
        var recent: Float = 0
        x.withUnsafeBufferPointer { buf in
            var o = 0
            while o + block <= buf.count {
                var rms: Float = 0
                vDSP_rmsqv(buf.baseAddress! + o, 1, &rms, vDSP_Length(block))
                if o + block <= split { before = max(before, rms) } else { recent = max(recent, rms) }
                o += block
            }
        }
        // Written so that a level that is not a number counts as a rise.
        return !(recent <= before * riseRatio)
    }

    func process(_ chunk: [Float]) -> [Float] {
        guard !chunk.isEmpty else { return chunk }
        let offset = context.count
        context.append(contentsOf: chunk)
        var ranges = MusicSuppressor.musicOnlyRanges(in: context, classifier: classifier, patience: .live)
        if Self.risesAtTheEnd(context) {
            ranges = MusicSuppressor.subtracting([max(0, context.count - Self.recentSamples)..<context.count], from: ranges)
        }
        if context.count > Self.contextSamples { context.removeFirst(context.count - Self.contextSamples) }
        let local = ranges.compactMap { r -> Range<Int>? in
            let lo = max(0, r.lowerBound - offset), hi = min(chunk.count, r.upperBound - offset)
            return hi > lo ? lo..<hi : nil
        }
        return MusicSuppressor.silencing(local, in: chunk)
    }
}
