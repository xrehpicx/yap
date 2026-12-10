import AVFoundation
import Foundation

// MARK: - Curated Palette & Levels

/// User-selectable background music presence levels for Read Aloud (>20 s narration).
/// Targets are measured as post-EQ perceptual RMS (180–4000 Hz) relative to active speech RMS
/// so sub-bass-heavy beds (like Rhodes + upright bass) match the perceived loudness of guitars and pads.
enum NarrationMusicLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case subtle
    case balanced
    case present

    static let `default`: NarrationMusicLevel = .subtle

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .subtle: return "Subtle"
        case .balanced: return "Balanced"
        case .present: return "Present"
        }
    }

    /// Nominal post-EQ perceptual loudness (180–4000 Hz) relative to active voice RMS, in dB.
    /// During dense speech the ducker attenuates by an extra `-2.5 dB`; during natural sentence pauses
    /// it blooms gently by `+2.0 dB` (so `subtle` sits at `-17.5 dB` under speech and `-13.0 dB` in pauses).
    var targetRelativeDB: Float {
        switch self {
        case .subtle: return -15.0
        case .balanced: return -11.0
        case .present: return -7.5
        }
    }

    /// Active-speech ducking attenuation relative to `targetRelativeDB` (dB).
    static let speechDuckDB: Float = -2.5
    /// Natural pause bloom relative to `targetRelativeDB` (dB).
    static let pauseBloomDB: Float = 2.0

    init(configValue: String) {
        self = NarrationMusicLevel(rawValue: configValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            ?? .default
    }
}

/// Curated 6-genre narration underscore palette approved from blind perceptual taste-testing.
/// Every genre is instrumental-only and engineered to stay warm, non-fatiguing, and voice-friendly.
enum NarrationMusicGenre: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Conversational / Updates / Storytelling (default).
    case rhodesLounge
    /// Upbeat / Product News / Casual.
    case acousticFolk
    /// Late-Night / Meetings / Relaxed.
    case minimalJazz
    /// Deep Technical / Coding / Focus.
    case airyAmbient
    /// Serious / Essays / Long Analysis.
    case chamberStrings
    /// Calm / Reflective / Long Reading.
    case organicRainDrone

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .rhodesLounge: return "Warm Rhodes Lounge"
        case .acousticFolk: return "Warm Acoustic Guitar"
        case .minimalJazz: return "Late-Night Minimal Jazz"
        case .airyAmbient: return "Airy Ambient Pads"
        case .chamberStrings: return "Minimalist Chamber Strings"
        case .organicRainDrone: return "Organic Drone & Soft Rain"
        }
    }

    var prompt: String {
        switch self {
        case .rhodesLounge:
            return "Silky vintage Fender Rhodes electric piano playing warm smooth jazz seventh chords, gentle soft upright bass pulse, intimate mellow neo-soul lounge atmosphere, understated minimal groove, instrumental only, no vocals"
        case .acousticFolk:
            return "Gentle warm nylon-string acoustic guitar playing soft fingerpicked arpeggios, calm uplifting acoustic folk underscore, delicate intimate studio warmth, no drums, instrumental only, no vocals"
        case .minimalJazz:
            return "Sparse soft warm piano jazz chords, gentle mellow upright bass walking slowly, whisper-quiet brushed snare texture, cozy intimate late-night cafe jazz trio underscore, instrumental only, no vocals"
        case .airyAmbient:
            return "Warm minimal analog synthesizer pads, slow gentle harmonic drift, spacious airy atmosphere, smooth sustained chords, zero drums, calm meditative ambient underscore, instrumental only, no vocals"
        case .chamberStrings:
            return "Warm slow legato cello and soft muted viola sustained pads, minimalist modern neoclassical chamber strings, understated emotional cinematic underscore, no percussion, instrumental only, no vocals"
        case .organicRainDrone:
            return "Gentle warm harmonic cello and analog synth drone softly blended with distant light rain ambience, deeply calm meditative organic soundscape, unobtrusive steady texture, no percussion, instrumental only, no vocals"
        }
    }
}

// MARK: - Mood Selection, Duration & DSP Calibration

enum NarrationMusicMoodSelector {
    /// Minimum estimated narration duration (seconds) before background music activates.
    static let minimumDurationSeconds: Double = 20.0
    /// Average spoken words per second at `1.0×` narration speed.
    static let wordsPerSecondAt1x: Double = 3.1
    /// Earliest narration time (seconds) where the pause-anchored fade-in may begin.
    static let fadeInWindowStartSeconds: Double = 8.0
    /// Latest narration time (seconds) before fade-in starts even without a clear voice pause.
    static let fadeInWindowFallbackSeconds: Double = 10.2
    /// Default duration (seconds) of the smooth S-curve fade-in (`-48 dB → 0 dB`).
    static let defaultFadeInRampSeconds: Double = 5.5

    // MARK: Lexicons (~0.1 ms deterministic scoring)

    private static let airyAmbientTerms: Set<String> = [
        "algorithm", "algorithms", "api", "apis", "architecture", "async", "await", "backend", "benchmark",
        "binary", "branch", "buffer", "cache", "cli", "closure", "code", "codebase", "commit", "compile",
        "compiler", "concurrency", "container", "cpu", "database", "debug", "debugging", "deploy", "deployment",
        "docker", "endpoint", "endpoints", "enum", "framework", "frontend", "function", "functions", "git",
        "gpu", "heap", "http", "index", "inference", "interface", "javascript", "json", "kernel", "kubernetes",
        "latency", "library", "linux", "memory", "metal", "microservice", "mlx", "model", "module", "mutex",
        "neural", "node", "optimize", "parser", "pipeline", "pointer", "protocol", "python", "query", "queue",
        "refactor", "refactoring", "regex", "repo", "repository", "runtime", "rust", "schema", "sdk", "server",
        "shader", "socket", "sql", "stack", "struct", "swift", "syntax", "tensor", "thread", "threads",
        "throughput", "token", "typescript", "vector", "xcode",
    ]

    private static let acousticFolkTerms: Set<String> = [
        "adventure", "amazing", "announce", "announcement", "awesome", "boost", "bright", "casual", "celebrate",
        "celebrating", "cheers", "congrats", "congratulations", "delight", "delightful", "excited", "exciting",
        "faster", "feature", "features", "fresh", "friendly", "friends", "fun", "great", "happy", "introducing",
        "joy", "launch", "launched", "launching", "milestone", "milestones", "morning", "news", "product",
        "proud", "release", "released", "ship", "shipped", "shipping", "spark", "sunshine", "thrilled",
        "upbeat", "upgrade", "upgraded", "weekend", "welcome", "win", "winning", "wins", "wonderful",
    ]

    private static let chamberStringsTerms: Set<String> = [
        "analysis", "analytical", "argument", "arguments", "biography", "centuries", "century", "civilization",
        "consequence", "consequences", "constitution", "crisis", "critique", "democracy", "economic", "economics",
        "economy", "empire", "essay", "essays", "ethical", "ethics", "evidence", "fundamental", "geopolitics",
        "governance", "historical", "history", "ideology", "implication", "implications", "inevitable",
        "institution", "institutions", "justice", "legacy", "literature", "manifesto", "moral", "narrative",
        "perspective", "philosophical", "philosophy", "policy", "political", "politics", "research", "science",
        "scientific", "serious", "society", "structural", "theory", "thesis", "tragedy", "treatise", "war",
    ]

    private static let organicRainDroneTerms: Set<String> = [
        "breathe", "breathing", "calm", "calmly", "contemplate", "contemplation", "drift", "forest", "gentle",
        "gently", "grateful", "gratitude", "healing", "journal", "journaling", "meditate", "meditation",
        "mindful", "mindfulness", "nature", "ocean", "peace", "peaceful", "quiet", "quietly", "rain",
        "reflect", "reflection", "reflective", "rest", "restful", "serene", "serenity", "silence", "silent",
        "sleep", "slow", "slowly", "slumber", "softly", "solitude", "stillness", "tranquil", "unwind", "waves",
    ]

    private static let minimalJazzTerms: Set<String> = [
        "agenda", "attendees", "cafe", "chill", "coffee", "debrief", "discussion", "evening", "followup",
        "late", "lounge", "meeting", "meetings", "midnight", "minutes", "night", "notes", "quarter", "recap",
        "relaxed", "retro", "retrospective", "roadmap", "stakeholder", "stakeholders", "standup", "sync",
        "tonight", "unwinding",
    ]

    private static let rhodesLoungeTerms: Set<String> = [
        "chat", "conversation", "conversational", "digest", "hey", "newsletter", "overview", "podcast",
        "share", "story", "storytelling", "summary", "team", "today", "update", "updates", "walkthrough",
    ]

    /// Deterministically selects one of the 6 curated genres and a stable FNV-1a text-hash seed.
    /// Pass `hourOfDay` (`0...23`) when you want late-night hours (`21...23`, `0...4`) to nudge neutral/relaxed
    /// text toward `.minimalJazz`; leaving it `nil` keeps selection independent of wall-clock time.
    static func select(for text: String, hourOfDay: Int? = nil) -> (genre: NarrationMusicGenre, seed: UInt64) {
        let lower = text.lowercased()
        let tokens = tokenizeWords(lower)

        var scores: [NarrationMusicGenre: Double] = [
            .rhodesLounge: 0,
            .acousticFolk: 0,
            .minimalJazz: 0,
            .airyAmbient: 0,
            .chamberStrings: 0,
            .organicRainDrone: 0,
        ]

        for token in tokens {
            if airyAmbientTerms.contains(token) { scores[.airyAmbient, default: 0] += 1.0 }
            if acousticFolkTerms.contains(token) { scores[.acousticFolk, default: 0] += 1.0 }
            if chamberStringsTerms.contains(token) { scores[.chamberStrings, default: 0] += 1.0 }
            if organicRainDroneTerms.contains(token) { scores[.organicRainDrone, default: 0] += 1.0 }
            if minimalJazzTerms.contains(token) { scores[.minimalJazz, default: 0] += 1.0 }
            if rhodesLoungeTerms.contains(token) { scores[.rhodesLounge, default: 0] += 0.85 }
        }

        // Structural code / technical punctuation cues boost airyAmbient.
        if text.contains("```") || text.contains("`") { scores[.airyAmbient, default: 0] += 2.0 }
        if text.contains("->") || text.contains("=>") || text.contains("::") { scores[.airyAmbient, default: 0] += 1.5 }
        if lower.contains("pull request") || lower.contains("unit test") || lower.contains("stack trace") {
            scores[.airyAmbient, default: 0] += 1.5
        }
        // Multi-word phrase cues.
        if lower.contains("action items") || lower.contains("follow-up") || lower.contains("late night")
            || lower.contains("one-on-one") || lower.contains("1:1")
        {
            scores[.minimalJazz, default: 0] += 1.5
        }
        if lower.contains("great news") || lower.contains("excited to share") || lower.contains("just shipped") {
            scores[.acousticFolk, default: 0] += 1.5
        }

        // Gentle late-night nudge (21:00–04:59) when hourOfDay is supplied.
        if let hour = hourOfDay {
            let normalizedHour = ((hour % 24) + 24) % 24
            if normalizedHour >= 21 || normalizedHour <= 4 {
                scores[.minimalJazz, default: 0] += 1.5
            }
        }

        // Pick highest-scoring genre with deterministic tie-breaking; default to `.rhodesLounge` when neutral.
        let tieOrder: [NarrationMusicGenre] = [
            .rhodesLounge, .airyAmbient, .acousticFolk, .chamberStrings, .organicRainDrone, .minimalJazz,
        ]
        var bestGenre: NarrationMusicGenre = .rhodesLounge
        var bestScore: Double = 0
        for genre in tieOrder {
            let s = scores[genre, default: 0]
            if s > bestScore {
                bestScore = s
                bestGenre = genre
            }
        }
        if bestScore < 1.0 {
            bestGenre = .rhodesLounge
        }

        let seed = deterministicSeed(for: text)
        return (bestGenre, seed)
    }

    /// Stable FNV-1a 64-bit hash mapped into `1...UInt32.max` so seeds are compact, non-zero, and identical
    /// across runs and Replay invocations for the same normalized text.
    static func deterministicSeed(for text: String) -> UInt64 {
        let normalized = text
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        let folded = (hash ^ (hash >> 32)) & 0xFFFF_FFFF
        return folded == 0 ? 42 : folded
    }

    /// Estimates spoken duration in seconds at `playbackRate` (`~3.1 words/sec / rate`).
    static func estimatedDurationSeconds(for text: String, playbackRate: Float = 1.0) -> Double {
        let wordCount = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        guard wordCount > 0 else { return 0 }
        let safeRate = Double(Speaker.clampedRate(playbackRate))
        return (Double(wordCount) / wordsPerSecondAt1x) / safeRate
    }

    /// Background music only activates for long narrations (`>= 20.0 s`).
    static func shouldEnableMusic(estimatedSeconds: Double) -> Bool {
        estimatedSeconds >= minimumDurationSeconds
    }

    /// Normalized cosine S-curve progress (`0.0...1.0`) for the fade-in ramp, matching the perceptual
    /// dB sweep of `fadeInGain` so UI indicators bloom in sync with audible loudness.
    static func fadeInProgress(
        elapsedSeconds: Double,
        anchorSeconds: Double,
        rampDuration: Double = defaultFadeInRampSeconds
    ) -> Float {
        guard elapsedSeconds > anchorSeconds else { return 0 }
        guard rampDuration > 0 else { return 1 }
        let t = min(1.0, max(0.0, (elapsedSeconds - anchorSeconds) / rampDuration))
        if t >= 1.0 { return 1 }
        let s = 0.5 - 0.5 * cos(Double.pi * t)
        return Float(min(1.0, max(0.0, s)))
    }

    /// Smooth cosine S-curve fade-in mapped over `-48 dB → 0 dB` (normalized to start cleanly at `0.0`
    /// with zero click and reach `1.0` at `anchorSeconds + rampDuration`).
    static func fadeInGain(
        elapsedSeconds: Double,
        anchorSeconds: Double,
        rampDuration: Double = defaultFadeInRampSeconds
    ) -> Float {
        guard elapsedSeconds > anchorSeconds else { return 0 }
        guard rampDuration > 0 else { return 1 }
        let t = min(1.0, max(0.0, (elapsedSeconds - anchorSeconds) / rampDuration))
        if t >= 1.0 { return 1 }
        // Cosine S-curve (zero slope at endpoints) driving a perceptual -48 dB → 0 dB curve.
        let s = Double(fadeInProgress(elapsedSeconds: elapsedSeconds, anchorSeconds: anchorSeconds, rampDuration: rampDuration))
        let floorLin = pow(10.0, -48.0 / 20.0)
        let rawLin = pow(10.0, (-48.0 * (1.0 - s)) / 20.0)
        let normalized = (rawLin - floorLin) / (1.0 - floorLin)
        return Float(min(1.0, max(0.0, normalized)))
    }

    // MARK: Perceptual Loudness & Speech-Scoop EQ

    /// Band-limited perceptual RMS (180 Hz – 4000 Hz) using a cascaded 4th-order HPF @ 180 Hz
    /// and 2nd-order LPF @ 4000 Hz. Rejects sub-bass energy (20–120 Hz) that vanishes on laptop speakers
    /// and after our HPF, ensuring bass-heavy Rhodes/jazz beds calibrate to the exact same audible loudness
    /// as acoustic guitar or synth pads.
    static func perceptualRMS(samples: [Float], sampleRate: Int = 44_100) -> Float {
        guard !samples.isEmpty, sampleRate > 0 else { return 0 }
        let sr = Double(sampleRate)
        let hpf1 = BiquadFilter.highPass(cutoff: 180.0, q: 0.7071, sampleRate: sr)
        let hpf2 = BiquadFilter.highPass(cutoff: 180.0, q: 0.7071, sampleRate: sr)
        let lpf = BiquadFilter.lowPass(cutoff: min(4_000.0, sr * 0.45), q: 0.7071, sampleRate: sr)

        var f1 = hpf1
        var f2 = hpf2
        var f3 = lpf
        var sumSq: Double = 0
        for sample in samples {
            var y = Double(sample)
            y = f1.process(y)
            y = f2.process(y)
            y = f3.process(y)
            sumSq += y * y
        }
        return Float(sqrt(sumSq / Double(samples.count)))
    }

    /// Applies Yap's speech-band EQ scoop offline (matching the live `AVAudioUnitEQ` in `Speaker`):
    /// HPF 85 Hz, `-2.5 dB` @ 500 Hz (Q=1.0), `-3.5 dB` @ 2.2 kHz (Q=0.8), LPF 10 kHz.
    static func applySpeechScoopEQ(samples: [Float], sampleRate: Int = 44_100) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        let sr = Double(sampleRate)
        var hpf = BiquadFilter.highPass(cutoff: 85.0, q: 0.7071, sampleRate: sr)
        var scoopLow = BiquadFilter.peaking(center: 500.0, gainDB: -2.5, q: 1.0, sampleRate: sr)
        var scoopPresence = BiquadFilter.peaking(center: 2_200.0, gainDB: -3.5, q: 0.8, sampleRate: sr)
        var lpf = BiquadFilter.lowPass(cutoff: min(10_000.0, sr * 0.45), q: 0.7071, sampleRate: sr)

        var out = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            var y = Double(samples[i])
            y = hpf.process(y)
            y = scoopLow.process(y)
            y = scoopPresence.process(y)
            y = lpf.process(y)
            out[i] = Float(y)
        }
        return out
    }

    /// Measures perceptual RMS (180–4000 Hz) *after* Yap's speech-band EQ scoop, so gain calibration
    /// directly targets the exact perceived level the listener hears out of `musicEQNode`.
    static func postEQPerceptualRMS(samples: [Float], sampleRate: Int = 44_100) -> Float {
        let eq = applySpeechScoopEQ(samples: samples, sampleRate: sampleRate)
        return perceptualRMS(samples: eq, sampleRate: sampleRate)
    }

    /// Computes linear gain to place a bed with `bedPerceptualRMS` at `level.targetRelativeDB` below `voiceRMS`.
    static func recommendedBedGain(
        bedPerceptualRMS: Float,
        voiceRMS: Float,
        level: NarrationMusicLevel
    ) -> Float {
        guard bedPerceptualRMS > 1e-6, voiceRMS > 1e-6 else { return 0 }
        let targetLinear = pow(10.0, level.targetRelativeDB / 20.0)
        let gain = (voiceRMS * targetLinear) / bedPerceptualRMS
        return min(4.0, max(0.0, gain))
    }

    /// Converts filter Q factor to octave bandwidth for Apple's `AVAudioUnitEQFilterParameters.bandwidth`.
    static func octaveBandwidth(forQ q: Float) -> Float {
        let safeQ = max(0.1, Double(q))
        let octaves = (2.0 / log(2.0)) * asinh(1.0 / (2.0 * safeQ))
        return Float(octaves)
    }

    private static func tokenizeWords(_ lowercased: String) -> [String] {
        var words: [String] = []
        var current = ""
        current.reserveCapacity(16)
        for scalar in lowercased.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }
}

// MARK: - RBJ Biquad Filter

struct BiquadFilter: Sendable {
    private let b0: Double
    private let b1: Double
    private let b2: Double
    private let a1: Double
    private let a2: Double
    private var x1: Double = 0
    private var x2: Double = 0
    private var y1: Double = 0
    private var y2: Double = 0

    init(b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double) {
        self.b0 = b0 / a0
        self.b1 = b1 / a0
        self.b2 = b2 / a0
        self.a1 = a1 / a0
        self.a2 = a2 / a0
    }

    static func highPass(cutoff: Double, q: Double, sampleRate: Double) -> BiquadFilter {
        let w0 = 2.0 * Double.pi * cutoff / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        return BiquadFilter(
            b0: (1.0 + cosW0) / 2.0,
            b1: -(1.0 + cosW0),
            b2: (1.0 + cosW0) / 2.0,
            a0: 1.0 + alpha,
            a1: -2.0 * cosW0,
            a2: 1.0 - alpha)
    }

    static func lowPass(cutoff: Double, q: Double, sampleRate: Double) -> BiquadFilter {
        let w0 = 2.0 * Double.pi * cutoff / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        return BiquadFilter(
            b0: (1.0 - cosW0) / 2.0,
            b1: 1.0 - cosW0,
            b2: (1.0 - cosW0) / 2.0,
            a0: 1.0 + alpha,
            a1: -2.0 * cosW0,
            a2: 1.0 - alpha)
    }

    static func peaking(center: Double, gainDB: Double, q: Double, sampleRate: Double) -> BiquadFilter {
        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * center / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        return BiquadFilter(
            b0: 1.0 + alpha * a,
            b1: -2.0 * cosW0,
            b2: 1.0 - alpha * a,
            a0: 1.0 + alpha / a,
            a1: -2.0 * cosW0,
            a2: 1.0 - alpha / a)
    }

    mutating func process(_ x0: Double) -> Double {
        let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1
        x1 = x0
        y2 = y1
        y1 = y0
        return y0
    }
}

// MARK: - Seamless Looping & Generated Bed

struct NarrationMusicBed: Sendable {
    let genre: NarrationMusicGenre
    let seed: UInt64
    let sampleRate: Double
    /// Seamless equal-power crossfaded stereo loop buffers (`left.count == right.count`).
    let left: [Float]
    let right: [Float]
    /// Measured post-EQ perceptual RMS (180–4000 Hz) of this bed's mono sum.
    let postEQPerceptualRMS: Float

    var frameCount: Int { min(left.count, right.count) }
    var durationSeconds: Double { sampleRate > 0 ? Double(frameCount) / sampleRate : 0 }

    /// Converts the seamless stereo arrays into an `AVAudioPCMBuffer` ready for `.loops` scheduling.
    func makePCMBuffer() -> AVAudioPCMBuffer? {
        let count = frameCount
        guard count > 0,
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
            let channels = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(count)
        left.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { channels[0].update(from: base, count: count) }
        }
        right.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { channels[1].update(from: base, count: count) }
        }
        return buffer
    }
}

enum NarrationMusicLoopBuilder {
    /// Folds the trailing `crossfadeSeconds` into the leading `crossfadeSeconds` using equal-power
    /// cosine/sine weights so looping from the end back to frame `0` has zero click or energy dip.
    static func makeLoopableStereo(
        left: [Float],
        right: [Float],
        sampleRate: Double = 44_100,
        crossfadeSeconds: Double = 2.0
    ) -> (left: [Float], right: [Float]) {
        let n = min(left.count, right.count)
        guard n > 0 else { return ([], []) }
        let xfade = min(max(0, Int((crossfadeSeconds * sampleRate).rounded())), n / 4)
        guard xfade > 0 else {
            return (Array(left.prefix(n)), Array(right.prefix(n)))
        }
        let outLen = n - xfade
        var outL = [Float](repeating: 0, count: outLen)
        var outR = [Float](repeating: 0, count: outLen)

        // Head [0 ..< xfade]: blend original head (fading in) with original tail [outLen ..< n] (fading out).
        // At i = 0: out[0] == orig[outLen], seamlessly continuing from out[outLen - 1] == orig[outLen - 1].
        let denom = Float(xfade)
        for i in 0..<xfade {
            let u = Float(i) / denom
            let fadeIn = sin(0.5 * Float.pi * u)
            let fadeOut = cos(0.5 * Float.pi * u)
            outL[i] = left[i] * fadeIn + left[outLen + i] * fadeOut
            outR[i] = right[i] * fadeIn + right[outLen + i] * fadeOut
        }
        // Body [xfade ..< outLen]: untouched interior.
        for i in xfade..<outLen {
            outL[i] = left[i]
            outR[i] = right[i]
        }
        return (outL, outR)
    }

    /// Convenience helper building a loopable `AVAudioPCMBuffer` directly from raw stereo PCM arrays.
    static func makeLoopableBuffer(
        from stereoPCM: (left: [Float], right: [Float]),
        sampleRate: Double = 44_100,
        crossfadeSeconds: Double = 2.0
    ) -> AVAudioPCMBuffer? {
        let looped = makeLoopableStereo(
            left: stereoPCM.left, right: stereoPCM.right,
            sampleRate: sampleRate, crossfadeSeconds: crossfadeSeconds)
        let count = looped.left.count
        guard count > 0,
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
            let channels = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(count)
        looped.left.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { channels[0].update(from: base, count: count) }
        }
        looped.right.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { channels[1].update(from: base, count: count) }
        }
        return buffer
    }
}

// MARK: - SA3 Music Generation & Model Lifecycle Client

enum NarrationMusicError: LocalizedError, Sendable {
    case binaryUnavailable
    case modelNotCached
    case generationFailed(String)
    case unreadableAudio(String)

    var errorDescription: String? {
        switch self {
        case .binaryUnavailable: return "The MLX helper (`yap-mlx`) is not available in this build."
        case .modelNotCached: return "Background music model is not downloaded."
        case .generationFailed(let detail): return "Could not generate background music: \(detail)"
        case .unreadableAudio(let detail): return "Could not decode generated music audio: \(detail)"
        }
    }
}

/// Manages the on-device Stable Audio 3 Small-Music weights (`~/Library/Application Support/yap/models/sa3-small-music/`)
/// and generates mood-tuned 44.1 kHz stereo beds out-of-process via `yap-mlx --generate-music` (0 idle RAM).
/// Keeps a 3-entry in-RAM LRU replay cache so Replay starts instantaneously.
actor NarrationMusicClient {
    static let shared = NarrationMusicClient()

    static let modelCacheDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/yap/models/sa3-small-music", isDirectory: true)

    static let requiredRelativeFiles: [String] = [
        "dit_sm_music/model.safetensors",
        "same_s_decoder/model.safetensors",
        "t5gemma/model.safetensors",
    ]

    /// Approximate download footprint displayed in Settings before the weights are cached.
    static let approximateModelSizeLabel = "1.05 GB"

    private struct CacheKey: Hashable {
        let genre: NarrationMusicGenre
        let seed: UInt64
    }

    private static let maxCachedBeds = 3
    private var lruCache: [(key: CacheKey, bed: NarrationMusicBed)] = []

    private var downloadTask: Task<Bool, Never>?
    private var downloadObservers: [UUID: @Sendable (Double) -> Void] = [:]
    private var downloadProcess: Process?

    // MARK: - Static status helpers (safe from any thread)

    nonisolated static func isModelCached(in directory: URL = modelCacheDirectory) -> Bool {
        let fm = FileManager.default
        for rel in requiredRelativeFiles {
            let fileURL = directory.appendingPathComponent(rel)
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                let size = attrs[.size] as? NSNumber,
                size.int64Value > 1_000_000
            else { return false }
        }
        return true
    }

    nonisolated static func cachedModelBytes(in directory: URL = modelCacheDirectory) -> Int64? {
        guard isModelCached(in: directory) else { return nil }
        let fm = FileManager.default
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                total += Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total > 0 ? total : nil
    }

    nonisolated static func isBinaryAvailable() -> Bool {
        LocalLLMPaths.mlxBinary() != nil
    }

    // MARK: - Generation & Replay LRU Cache

    func cachedBed(genre: NarrationMusicGenre, seed: UInt64) -> NarrationMusicBed? {
        let key = CacheKey(genre: genre, seed: seed)
        guard let idx = lruCache.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = lruCache.remove(at: idx)
        lruCache.append(entry)
        return entry.bed
    }

    /// Generates (or retrieves from the 3-entry replay LRU cache) a seamless loopable stereo music bed.
    /// Runs `yap-mlx --generate-music` out-of-process so GPU/RAM memory returns to macOS immediately on exit.
    func generateBed(
        genre: NarrationMusicGenre,
        seed: UInt64,
        seconds: Double = 22.0
    ) async throws -> NarrationMusicBed {
        if let hit = cachedBed(genre: genre, seed: seed) {
            return hit
        }
        guard Self.isModelCached() else { throw NarrationMusicError.modelNotCached }
        guard let binary = LocalLLMPaths.mlxBinary() else { throw NarrationMusicError.binaryUnavailable }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-music-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let process = Process()
        process.executableURL = binary
        process.arguments = [
            "--generate-music", genre.prompt,
            "--seconds", String(format: "%.1f", max(8.0, min(47.0, seconds))),
            "--seed", String(seed),
            "--output", tempURL.path,
            "--parent-pid", String(getpid()),
        ]
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe

        let exited = AsyncExit()
        process.terminationHandler = { _ in exited.signal() }

        let holder = ProcessHolder(process: process)
        try await withTaskCancellationHandler {
            do {
                try process.run()
            } catch {
                throw NarrationMusicError.generationFailed(error.localizedDescription)
            }
            await exited.wait()
        } onCancel: {
            holder.terminate()
        }

        try Task.checkCancellation()

        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: stderrData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw NarrationMusicError.generationFailed(
                detail.isEmpty ? "exit status \(process.terminationStatus)" : detail)
        }

        let bed = try Self.decodeAndPrepareBed(from: tempURL, genre: genre, seed: seed)
        insertIntoCache(bed, key: CacheKey(genre: genre, seed: seed))
        return bed
    }

    private func insertIntoCache(_ bed: NarrationMusicBed, key: CacheKey) {
        lruCache.removeAll { $0.key == key }
        lruCache.append((key: key, bed: bed))
        while lruCache.count > Self.maxCachedBeds {
            lruCache.removeFirst()
        }
    }

    private static func decodeAndPrepareBed(
        from url: URL,
        genre: NarrationMusicGenre,
        seed: UInt64
    ) throws -> NarrationMusicBed {
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            throw NarrationMusicError.unreadableAudio(error.localizedDescription)
        }

        let sr = audioFile.processingFormat.sampleRate
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard frameCount > 0,
            let readFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2),
            let pcm = AVAudioPCMBuffer(pcmFormat: readFormat, frameCapacity: frameCount)
        else {
            throw NarrationMusicError.unreadableAudio("empty WAV buffer")
        }

        do {
            try audioFile.read(into: pcm)
        } catch {
            throw NarrationMusicError.unreadableAudio(error.localizedDescription)
        }

        let n = Int(pcm.frameLength)
        guard n > 0, let channels = pcm.floatChannelData else {
            throw NarrationMusicError.unreadableAudio("no channel data")
        }
        let rawLeft = Array(UnsafeBufferPointer(start: channels[0], count: n))
        let rawRight: [Float]
        if readFormat.channelCount >= 2 {
            rawRight = Array(UnsafeBufferPointer(start: channels[1], count: n))
        } else {
            rawRight = rawLeft
        }

        // Seamless equal-power 2.0 s crossfade loop.
        let looped = NarrationMusicLoopBuilder.makeLoopableStereo(
            left: rawLeft, right: rawRight, sampleRate: sr, crossfadeSeconds: 2.0)

        // Compute post-EQ perceptual RMS (180–4000 Hz) on mono sum of the looped bed.
        let count = looped.left.count
        var mono = [Float](repeating: 0, count: count)
        for i in 0..<count {
            mono[i] = 0.5 * (looped.left[i] + looped.right[i])
        }
        let rms = NarrationMusicMoodSelector.postEQPerceptualRMS(samples: mono, sampleRate: Int(sr.rounded()))

        return NarrationMusicBed(
            genre: genre,
            seed: seed,
            sampleRate: sr,
            left: looped.left,
            right: looped.right,
            postEQPerceptualRMS: rms)
    }

    // MARK: - Model Download & Delete

    func isDownloading() -> Bool {
        downloadTask != nil
    }

    /// Downloads the ~1.05 GB SA3 Small-Music weights using `yap-mlx --download-music`,
    /// coalescing concurrent callers and streaming JSON progress lines (`0...1`).
    func downloadModel(progress: (@Sendable (Double) -> Void)? = nil) async -> Bool {
        if Self.isModelCached() { return true }
        guard let binary = LocalLLMPaths.mlxBinary() else {
            Log.info("narration music: yap-mlx is not available to download SA3 model")
            return false
        }

        let token = UUID()
        if let progress { downloadObservers[token] = progress }

        let task: Task<Bool, Never>
        if let running = downloadTask {
            task = running
        } else {
            task = Task { await self.runDownload(binary: binary) }
            downloadTask = task
        }

        let ok = await task.value
        downloadObservers[token] = nil
        if downloadTask == task { downloadTask = nil }
        return ok
    }

    func cancelDownload() {
        downloadProcess?.terminate()
    }

    func deleteModel() throws {
        cancelDownload()
        lruCache.removeAll()
        let dir = Self.modelCacheDirectory
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    private func reportDownloadProgress(_ fraction: Double) {
        let clamped = min(1.0, max(0.0, fraction))
        for observer in downloadObservers.values {
            observer(clamped)
        }
    }

    private func runDownload(binary: URL) async -> Bool {
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--download-music", "--parent-pid", String(getpid())]
        let stdout = Pipe()
        let lines = JSONLineReader { [weak self] object in
            guard let self else { return }
            if object["event"] as? String == "progress", let fraction = object["fraction"] as? Double {
                Task { await self.reportDownloadProgress(fraction) }
            } else if object["event"] as? String == "error", let message = object["message"] as? String {
                Log.info("narration music: download failed: \(message)")
            }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { lines.append(chunk) }
        }
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        let exited = AsyncExit()
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            Log.info("narration music: could not start yap-mlx --download-music: \(error.localizedDescription)")
            return false
        }
        downloadProcess = process
        await exited.wait()
        downloadProcess = nil
        stdout.fileHandleForReading.readabilityHandler = nil

        let ok = process.terminationStatus == 0 && Self.isModelCached()
        if ok {
            reportDownloadProgress(1.0)
            Log.info("narration music: downloaded SA3 Small-Music weights")
        }
        return ok
    }
}

private final class ProcessHolder: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process

    init(process: Process) {
        self.process = process
    }

    func terminate() {
        lock.lock()
        let running = process.isRunning
        lock.unlock()
        if running {
            process.terminate()
        }
    }
}
