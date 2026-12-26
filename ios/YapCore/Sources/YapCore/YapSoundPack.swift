import Foundation

/// The sounds Yap plays as it starts and stops listening. The same packs as Yap on the Mac, under the
/// same ids. Foundation only: YapCore is linked by the keyboard and the Live Activity,
/// which play nothing. `YapSoundEffects` in the app does the playing.
public enum YapSoundPack: String, CaseIterable, Identifiable, Sendable {
    case classic
    case shutter
    case walnut
    case detent
    case transport
    case frostTap = "frost-tap"
    case feltHalo = "felt-halo"
    case ceramic
    case brass
    case ribbon
    case typewriter
    case marimba
    case pencil
    case droplet
    case singingBowl = "singing-bowl"
    case splitFlap = "split-flap"
    case pixel

    public static let `default`: YapSoundPack = .classic

    public var id: String { rawValue }
    public var displayName: String { voice.name }
    /// One line under the name in Settings.
    public var subtitle: String { voice.subtitle }
    /// Short one-word acoustic character badge ("Tactile", "Wood", "Glass", ...).
    public var character: String { voice.character }
    /// SF Symbol representing the pack's physical material.
    public var symbolName: String { voice.symbol }
    /// Material accent color in `0xRRGGBB` sRGB.
    public var accentHex: UInt32 { voice.accentHex }

    /// 44.1 kHz mono samples in -1...1.
    public func samples(for cue: YapSoundCue) -> [Float] { SoundSynth.samples(voice, cue.voice) }

    /// Duration of `cue` in seconds.
    public func duration(for cue: YapSoundCue) -> TimeInterval {
        Double(samples(for: cue).count) / SoundSynth.sampleRate
    }

    /// How long a preview waits after `cue` before the next one: `usually`, or until a longer cue is
    /// over.
    public func previewGap(after cue: YapSoundCue, usually milliseconds: Double) -> Duration {
        .milliseconds(SoundSynth.previewGap(after: cue.voice, in: voice, usually: milliseconds))
    }

    /// Downsampled `0...1` amplitude envelope bars computed directly from the synthesized waveform.
    public func waveformBars(for cue: YapSoundCue, count: Int = 28) -> [Float] {
        SoundSynth.waveformBars(voice, cue.voice, count: count)
    }

    /// The same as a 16-bit WAV file, ready to play from memory.
    public func wav(for cue: YapSoundCue, leadInMilliseconds: Double = 0) -> Data {
        SoundSynth.wav(voice, cue.voice, leadInMilliseconds: leadInMilliseconds)
    }

    private var voice: SoundSynth.Pack { .named(rawValue) }
}

extension YapSoundPack: Codable {
    /// A pack a newer build saved that this one does not have is Classic, not an error that costs
    /// the rest of the settings.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = YapSoundPack(rawValue: raw) ?? .default
    }
}

public enum YapSoundCue: String, CaseIterable, Identifiable, Sendable {
    /// Recording starts.
    case press
    /// Recording ends.
    case release
    /// A hands-free dictation starts.
    case latch

    public var id: String { rawValue }
    public var displayName: String { voice.name }

    /// What a dictation starts with. A tap on the microphone in Yap or in Yap Keyboard locks
    /// hands-free on; holding it, the Action Button and auto-listen are a plain press.
    public static func start(source: YapDictationSource, trigger: YapDictationTrigger) -> YapSoundCue {
        trigger == .tap && (source == .app || source == .keyboard) ? .latch : .press
    }

    fileprivate var voice: SoundSynth.Cue {
        switch self {
        case .press: return .press
        case .release: return .release
        case .latch: return .latch
        }
    }
}

/// How a sound may be played without getting in the way of a recording.
public enum YapSoundRoute: Equatable, Sendable {
    /// Through the audio session that is already on, exactly as it is.
    case activeSession
    /// Nothing else owns the audio session: explicit Settings preview through a `.playback` +
    /// `.mixWithOthers` session coordinated via `YapAudioSessionClaims`, so previews always play
    /// audibly even when the iPhone hardware Silent switch is on.
    case previewSession
    /// Not at all.
    case none

    /// - Parameters:
    ///   - isEnabled: whether sound effects during dictation and meetings are enabled.
    ///   - isSessionRunning: the microphone engine is running, or Yap is playing something back.
    ///   - isMicrophoneWanted: something is recording or about to. With no session running, the
    ///     microphone is still coming up or a call has it, and the session is left alone.
    ///   - isPreview: explicitly played from Sound Pack Settings.
    public static func resolve(
        isEnabled: Bool,
        isSessionRunning: Bool,
        isMicrophoneWanted: Bool,
        isPreview: Bool
    ) -> YapSoundRoute {
        if isPreview {
            if isSessionRunning { return .activeSession }
            return isMicrophoneWanted ? .none : .previewSession
        }
        guard isEnabled else { return .none }
        return isSessionRunning ? .activeSession : .none
    }
}

public extension YapSharedStore {
    /// The sound pack in the saved settings. Classic until one is chosen.
    var soundPack: YapSoundPack { loadSettings().soundPack }

    var soundEffectsEnabled: Bool { loadSettings().soundEffectsEnabled }

    /// Saves the pack, leaving every other setting as it is.
    func saveSoundPack(_ pack: YapSoundPack) {
        var settings = loadSettings()
        guard settings.soundPack != pack else { return }
        settings.soundPack = pack
        saveSettings(settings)
    }

    func saveSoundEffectsEnabled(_ enabled: Bool) {
        var settings = loadSettings()
        guard settings.soundEffectsEnabled != enabled else { return }
        settings.soundEffectsEnabled = enabled
        saveSettings(settings)
    }
}

// MARK: - Shared synthesis
//
// Everything from the line above to the end of the file is the same, byte for byte, in
// native/Sources/yap-helper/Sounds.swift and ios/YapCore/Sources/YapCore/YapSoundPack.swift, so
// a pack sounds the same on a Mac and on an iPhone. Change both together: tests compare them.

/// The sounds Yap answers with, worked out from formulas. There is no audio file to ship, and the
/// same pack and cue always give the same samples.
enum SoundSynth {
    static let sampleRate = 44_100.0

    enum Pack: String, CaseIterable, Sendable {
        case classic
        case shutter
        case walnut
        case detent
        case transport
        case frostTap = "frost-tap"
        case feltHalo = "felt-halo"
        case ceramic
        case brass
        case ribbon
        case typewriter
        case marimba
        case pencil
        case droplet
        case singingBowl = "singing-bowl"
        case splitFlap = "split-flap"
        case pixel

        /// The pack saved under `id`, or Classic for one this build does not have.
        static func named(_ id: String) -> Pack { Pack(rawValue: id) ?? .classic }

        var name: String {
            switch self {
            case .classic: return "Classic"
            case .shutter: return "Shutter"
            case .walnut: return "Walnut"
            case .detent: return "Detent"
            case .transport: return "Transport"
            case .frostTap: return "Frost Tap"
            case .feltHalo: return "Felt Halo"
            case .ceramic: return "Ceramic"
            case .brass: return "Brass"
            case .ribbon: return "Ribbon"
            case .typewriter: return "Typewriter"
            case .marimba: return "Marimba"
            case .pencil: return "Pencil"
            case .droplet: return "Droplet"
            case .singingBowl: return "Singing Bowl"
            case .splitFlap: return "Split-Flap"
            case .pixel: return "Pixel"
            }
        }

        var subtitle: String {
            switch self {
            case .classic: return "Mechanical key switch"
            case .shutter: return "Film camera leaf shutter"
            case .walnut: return "Fingertip on hardwood"
            case .detent: return "Steel ball in a machined notch"
            case .transport: return "Studio tape machine"
            case .frostTap: return "Light tap on frosted glass"
            case .feltHalo: return "Soft felt hammer"
            case .ceramic: return "Glazed porcelain tap"
            case .brass: return "Machined horology tick"
            case .ribbon: return "Warm analog synth chirp"
            case .typewriter: return "Crisp Olympia keybar"
            case .marimba: return "Rosewood harmonic chime"
            case .pencil: return "Soft lead on paper"
            case .droplet: return "Drop into still water"
            case .singingBowl: return "Crystal that swells and shimmers"
            case .splitFlap: return "Station departure board"
            case .pixel: return "Sound chip of an old handheld"
            }
        }

        var character: String {
            switch self {
            case .classic: return "Tactile"
            case .shutter: return "Mechanical"
            case .walnut: return "Wood"
            case .detent: return "Precision"
            case .transport: return "Studio"
            case .frostTap: return "Glass"
            case .feltHalo: return "Warm"
            case .ceramic: return "Crisp"
            case .brass: return "Horology"
            case .ribbon: return "Analog"
            case .typewriter: return "Keybar"
            case .marimba: return "Harmonic"
            case .pencil: return "Paper"
            case .droplet: return "Water"
            case .singingBowl: return "Shimmer"
            case .splitFlap: return "Flurry"
            case .pixel: return "Retro"
            }
        }

        var symbol: String {
            switch self {
            case .classic: return "keyboard"
            case .shutter: return "camera.aperture"
            case .walnut: return "leaf.fill"
            case .detent: return "dial.medium.fill"
            case .transport: return "recordingtape"
            case .frostTap: return "snowflake"
            case .feltHalo: return "pianokeys"
            case .ceramic: return "circle.inset.filled"
            case .brass: return "metronome.fill"
            case .ribbon: return "waveform.path"
            case .typewriter: return "hammer.fill"
            case .marimba: return "tuningfork"
            case .pencil: return "pencil.tip"
            case .droplet: return "drop.fill"
            case .singingBowl: return "bell.fill"
            case .splitFlap: return "rectangle.split.1x2.fill"
            case .pixel: return "gamecontroller.fill"
            }
        }

        var accentHex: UInt32 {
            switch self {
            case .classic: return 0xFF5A1F
            case .shutter: return 0xD97706
            case .walnut: return 0xA16236
            case .detent: return 0x64748B
            case .transport: return 0x4F46E5
            case .frostTap: return 0x0EA5E9
            case .feltHalo: return 0xB45309
            case .ceramic: return 0x0D9488
            case .brass: return 0xCA8A04
            case .ribbon: return 0xE11D48
            case .typewriter: return 0x475569
            case .marimba: return 0x16A34A
            case .pencil: return 0x78716C
            case .droplet: return 0x2563EB
            case .singingBowl: return 0x9333EA
            case .splitFlap: return 0xC2410C
            case .pixel: return 0x65A30D
            }
        }
    }

    enum Cue: String, CaseIterable, Sendable {
        /// Recording starts.
        case press
        /// Recording ends.
        case release
        /// Hands-free is on.
        case latch

        var name: String {
            switch self {
            case .press: return "Press"
            case .release: return "Release"
            case .latch: return "Latch"
            }
        }
    }

    /// 44.1 kHz mono samples in -0.95...0.95, consistently mastered across every pack.
    static func samples(_ pack: Pack, _ cue: Cue) -> [Float] {
        let raw = untrimmed(pack, cue)
        let trim = trimDecibels(pack, cue)
        guard trim != 0 else { return softLimit(raw) }
        let gain = pow(10, trim / 20)
        return softLimit(raw.map { Float(Double($0) * gain) })
    }

    /// Downsampled `0...1` amplitude envelope bars for visual waveform previews.
    static func waveformBars(_ pack: Pack, _ cue: Cue, count: Int = 28) -> [Float] {
        let barCount = max(4, count)
        let pcm = samples(pack, cue)
        guard !pcm.isEmpty else { return [Float](repeating: 0.1, count: barCount) }
        let strideSize = max(1, pcm.count / barCount)
        var bars = [Float](repeating: 0, count: barCount)
        var maxEnergy: Float = 0.0001
        for i in 0..<barCount {
            let start = min(pcm.count - 1, i * strideSize)
            let end = i == barCount - 1 ? pcm.count : min(pcm.count, start + strideSize)
            var peak: Float = 0
            var sumSq: Float = 0
            let length = max(1, end - start)
            for idx in start..<end {
                let v = abs(pcm[idx])
                if v > peak { peak = v }
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Float(length))
            // Blend peak and RMS so transient clicks and warm tails both read clearly.
            let combined = peak * 0.62 + rms * 0.38
            bars[i] = combined
            if combined > maxEnergy { maxEnergy = combined }
        }
        return bars.map { bar in
            let normalized = min(1, max(0, bar / maxEnergy))
            // Gentle perceptual curve so quiet tails stay legible without losing transient contrast.
            return pow(normalized, 0.72)
        }
    }

    static func wav(_ pack: Pack, _ cue: Cue, leadInMilliseconds: Double = 0) -> Data {
        let cueSamples = samples(pack, cue)
        guard leadInMilliseconds > 0 else { return wav(cueSamples) }
        let leadCount = max(0, Int((sampleRate * leadInMilliseconds / 1_000).rounded()))
        guard leadCount > 0 else { return wav(cueSamples) }
        return wav([Float](repeating: 0, count: leadCount) + cueSamples)
    }

    /// How long to wait after `cue` before the next one in a preview, in milliseconds: the usual
    /// pause, or longer for a cue that would still be sounding. The next cue cuts it off.
    static func previewGap(after cue: Cue, in pack: Pack, usually milliseconds: Double) -> Double {
        max(milliseconds, Double(samples(pack, cue).count) / sampleRate * 1_000 + 45)
    }

    /// Gentle safety ceiling keeping all samples strictly within [-0.94, 0.94] without hard clipping.
    private static func softLimit(_ samples: [Float]) -> [Float] {
        let ceiling = 0.94
        let knee = 0.84
        var peak = 0.0
        for s in samples {
            let a = abs(Double(s))
            if a > peak { peak = a }
        }
        guard peak > knee else { return samples }
        let span = ceiling - knee
        return samples.map { sample in
            let v = Double(sample)
            let a = abs(v)
            guard a > knee else { return sample }
            let shaped = knee + span * tanh((a - knee) / span)
            return Float(v >= 0 ? shaped : -shaped)
        }
    }

    /// Calibrated loudness trims (dB) so every pack sits at clear, balanced perceptual loudness
    /// across real iPhone and MacBook speakers without burying subtle cues.
    static func trimDecibels(_ pack: Pack, _ cue: Cue) -> Double {
        let trims: (press: Double, release: Double, latch: Double)
        switch pack {
        case .classic: trims = (0.0, 0.0, 0.0)
        case .shutter: trims = (-1.2, -2.0, -1.3)
        case .walnut: trims = (-2.2, -2.1, -3.3)
        case .detent: trims = (-0.6, 0.1, 0.4)
        case .transport: trims = (-0.5, 0.2, -1.6)
        case .frostTap: trims = (-4.3, -6.8, -5.8)
        case .feltHalo: trims = (-5.5, -4.7, -8.0)
        case .ceramic: trims = (-6.7, -6.9, -5.5)
        case .brass: trims = (-4.5, -4.2, -4.0)
        case .ribbon: trims = (-7.5, -7.5, -8.9)
        case .typewriter: trims = (0.0, 0.9, -3.4)
        case .marimba: trims = (-5.3, -4.5, -7.7)
        case .pencil: trims = (-5.0, -7.2, -4.5)
        case .droplet: trims = (-6.6, -6.1, -8.2)
        case .singingBowl: trims = (-2.3, -4.9, -1.5)
        case .splitFlap: trims = (-4.2, -0.9, -1.5)
        case .pixel: trims = (-5.6, -5.8, -7.6)
        }
        switch cue {
        case .press: return trims.press
        case .release: return trims.release
        case .latch: return trims.latch
        }
    }

    private static func untrimmed(_ pack: Pack, _ cue: Cue) -> [Float] {
        switch (pack, cue) {
        case (.classic, .press): return Classic.press()
        case (.classic, .release): return Classic.release()
        case (.classic, .latch): return Classic.latch()
        case (.shutter, .press): return Shutter.press()
        case (.shutter, .release): return Shutter.release()
        case (.shutter, .latch): return Shutter.latch()
        case (.walnut, .press): return Walnut.press()
        case (.walnut, .release): return Walnut.release()
        case (.walnut, .latch): return Walnut.latch()
        case (.detent, .press): return Detent.press()
        case (.detent, .release): return Detent.release()
        case (.detent, .latch): return Detent.latch()
        case (.transport, .press): return Transport.press()
        case (.transport, .release): return Transport.release()
        case (.transport, .latch): return Transport.latch()
        case (.frostTap, .press): return FrostTap.press()
        case (.frostTap, .release): return FrostTap.release()
        case (.frostTap, .latch): return FrostTap.latch()
        case (.feltHalo, .press): return FeltHalo.press()
        case (.feltHalo, .release): return FeltHalo.release()
        case (.feltHalo, .latch): return FeltHalo.latch()
        case (.ceramic, .press): return Ceramic.press()
        case (.ceramic, .release): return Ceramic.release()
        case (.ceramic, .latch): return Ceramic.latch()
        case (.brass, .press): return Brass.press()
        case (.brass, .release): return Brass.release()
        case (.brass, .latch): return Brass.latch()
        case (.ribbon, .press): return Ribbon.press()
        case (.ribbon, .release): return Ribbon.release()
        case (.ribbon, .latch): return Ribbon.latch()
        case (.typewriter, .press): return Typewriter.press()
        case (.typewriter, .release): return Typewriter.release()
        case (.typewriter, .latch): return Typewriter.latch()
        case (.marimba, .press): return Marimba.press()
        case (.marimba, .release): return Marimba.release()
        case (.marimba, .latch): return Marimba.latch()
        case (.pencil, .press): return Pencil.press()
        case (.pencil, .release): return Pencil.release()
        case (.pencil, .latch): return Pencil.latch()
        case (.droplet, .press): return Droplet.press()
        case (.droplet, .release): return Droplet.release()
        case (.droplet, .latch): return Droplet.latch()
        case (.singingBowl, .press): return SingingBowl.press()
        case (.singingBowl, .release): return SingingBowl.release()
        case (.singingBowl, .latch): return SingingBowl.latch()
        case (.splitFlap, .press): return SplitFlap.press()
        case (.splitFlap, .release): return SplitFlap.release()
        case (.splitFlap, .latch): return SplitFlap.latch()
        case (.pixel, .press): return Pixel.press()
        case (.pixel, .release): return Pixel.release()
        case (.pixel, .latch): return Pixel.latch()
        }
    }

    /// 16-bit mono PCM in a WAV container, which both platforms play from memory.
    static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let rate = UInt32(sampleRate)
        let payload = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        append(36 + payload)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(UInt16(1))  // mono
        append(rate)
        append(rate * 2)  // bytes per second
        append(UInt16(2))  // bytes per frame
        append(UInt16(16))  // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append(payload)
        for sample in samples {
            append(Int16(max(-1, min(1, sample)) * Float(Int16.max)))
        }
        return data
    }
}

// MARK: - The packs

extension SoundSynth {
    /// A sculpted mechanical key switch: crisp leaf-spring snap + PBT housing cavity + bottom-out
    /// thock on Press, lighter top-out return on Release, and a crisp double-stage catch on Latch.
    enum Classic {
        static func press() -> [Float] {
            var s = Hardware(milliseconds: 58)
            s.scrape(at: 0, gain: 0.72, decay: 0.85, centre: 3_750, seed: 0xC1A5_0001)
            s.ring(at: 0, gain: 1.0, rise: 0.14, modes: [
                Mode(268, 0.88, decay: 12.5, glide: 0.22),
                Mode(560, 0.56, decay: 8.5),
                Mode(1_480, 0.42, decay: 4.5),
                Mode(2_580, 0.52, decay: 3.4),
                Mode(4_120, 0.24, decay: 2.0),
            ])
            // Subtle bottom-out rebound against the plate 5.5 ms later.
            s.scrape(at: 5.5, gain: 0.18, decay: 0.65, centre: 2_600, seed: 0xC1A5_0002)
            s.ring(at: 5.5, gain: 0.28, rise: 0.18, modes: [
                Mode(340, 0.52, decay: 7.5),
                Mode(1_920, 0.36, decay: 2.8),
            ])
            return s.rendered(peak: 0.82, drive: 1.75)
        }

        static func release() -> [Float] {
            var s = Hardware(milliseconds: 54)
            s.scrape(at: 0, gain: 0.40, decay: 1.0, centre: 2_350, seed: 0xC1A5_0003)
            s.ring(at: 0, gain: 1.0, rise: 0.26, modes: [
                Mode(208, 0.82, decay: 12.0, glide: 0.14),
                Mode(450, 0.54, decay: 7.5),
                Mode(1_180, 0.36, decay: 4.2),
                Mode(1_840, 0.30, decay: 3.0),
            ])
            return s.rendered(peak: 0.58, drive: 1.45)
        }

        static func latch() -> [Float] {
            var s = Hardware(milliseconds: 112)
            // First decisive switch click.
            s.scrape(at: 0, gain: 0.54, decay: 0.80, centre: 3_650, seed: 0xC1A5_0004)
            s.ring(at: 0, gain: 0.84, rise: 0.14, modes: [
                Mode(276, 0.78, decay: 10.0, glide: 0.20),
                Mode(590, 0.48, decay: 7.0),
                Mode(2_560, 0.48, decay: 3.2),
            ])
            // Second brighter lock-in catch 46 ms later.
            s.scrape(at: 46, gain: 0.70, decay: 0.75, centre: 5_150, seed: 0xC1A5_0005)
            s.ring(at: 46, gain: 1.0, rise: 0.12, modes: [
                Mode(348, 0.72, decay: 11.5, glide: 0.18),
                Mode(780, 0.52, decay: 7.8),
                Mode(3_380, 0.54, decay: 4.4),
                Mode(5_080, 0.24, decay: 2.4),
            ])
            return s.rendered(peak: 0.80, drive: 1.70)
        }
    }

    /// The leaf shutter of a precision film camera. Pressing trips the steel blades, runs a tiny
    /// clockwork escapement, and shuts cleanly. Releasing lets the shutter button settle against
    /// its damped spring. Latching cocks the advance lever with a crisp two-step metallic catch.
    enum Shutter {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0x5348_5554_0001)
            var buffer = Struck.silence(seconds: 0.068)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00012,
                    partials: [
                        .init(frequency: 3_220, amplitude: 0.44, decay: 0.0038),
                        .init(frequency: 4_860, amplitude: 0.24, decay: 0.0024),
                        .init(frequency: 1_320, amplitude: 0.42, decay: 0.0062),
                        .init(frequency: 345, amplitude: 0.82, decay: 0.0135),
                    ],
                    contact: .init(amplitude: 0.78, decay: 0.00095, centre: 4_350, sharpness: 0.75)),
                to: &buffer, noise: &noise)
            // Tiny clockwork escapement whirr during exposure.
            Struck.add(
                .init(
                    at: 0.0010, gain: 1.0, attack: 0,
                    partials: [],
                    contact: .init(amplitude: 0.16, decay: 0.0046, centre: 5_500, sharpness: 1.35)),
                to: &buffer, noise: &noise)
            // Blades close cleanly 12.5 ms later.
            Struck.add(
                .init(
                    at: 0.0125, gain: 0.54, attack: 0.00014,
                    partials: [
                        .init(frequency: 2_620, amplitude: 0.42, decay: 0.0030),
                        .init(frequency: 960, amplitude: 0.36, decay: 0.0055),
                        .init(frequency: 280, amplitude: 0.48, decay: 0.0095),
                    ],
                    contact: .init(amplitude: 0.64, decay: 0.0010, centre: 3_350, sharpness: 0.80)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.82, warmth: 2.0)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0x5348_5554_0002)
            var buffer = Struck.silence(seconds: 0.062)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00028,
                    partials: [
                        .init(frequency: 1_780, amplitude: 0.28, decay: 0.0038),
                        .init(frequency: 740, amplitude: 0.48, decay: 0.0068),
                        .init(frequency: 255, amplitude: 0.64, decay: 0.0125),
                    ],
                    contact: .init(amplitude: 0.46, decay: 0.0014, centre: 1_850, sharpness: 0.72)),
                to: &buffer, noise: &noise)
            Struck.add(
                .init(
                    at: 0.0080, gain: 0.28, attack: 0.00020,
                    partials: [.init(frequency: 1_360, amplitude: 0.42, decay: 0.0036)],
                    contact: .init(amplitude: 0.48, decay: 0.0012, centre: 2_450, sharpness: 0.90)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.58, warmth: 1.4)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0x5348_5554_0003)
            var buffer = Struck.silence(seconds: 0.122)
            Struck.add(
                .init(
                    at: 0, gain: 0.90, attack: 0.00012,
                    partials: [
                        .init(frequency: 3_550, amplitude: 0.42, decay: 0.0034),
                        .init(frequency: 5_200, amplitude: 0.22, decay: 0.0020),
                        .init(frequency: 1_420, amplitude: 0.38, decay: 0.0052),
                        .init(frequency: 380, amplitude: 0.68, decay: 0.0115),
                    ],
                    contact: .init(amplitude: 0.72, decay: 0.0009, centre: 4_800, sharpness: 0.75)),
                to: &buffer, noise: &noise)
            // Bright twin-blade cocking catch 48 ms later.
            Struck.add(
                .init(
                    at: 0.0480, gain: 0.84, attack: 0.00010,
                    partials: [
                        .init(frequency: 4_720, amplitude: 0.46, decay: 0.0036),
                        .init(frequency: 6_840, amplitude: 0.20, decay: 0.0020),
                        .init(frequency: 1_960, amplitude: 0.36, decay: 0.0048),
                        .init(frequency: 520, amplitude: 0.52, decay: 0.0100),
                    ],
                    contact: .init(amplitude: 0.72, decay: 0.0008, centre: 6_100, sharpness: 0.82)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.80, warmth: 1.9)
        }
    }

    /// A fingertip tapping a small block of resonant American walnut. Free-bar modal overtones
    /// give an unmistakable hardwood knock; Press taps C5, Release settles a fourth lower on G4,
    /// and Latch rises a clean fifth from G5 to D6.
    enum Walnut {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0x57_414C_0001)
            var buffer = Struck.silence(seconds: 0.078)
            Struck.add(
                tap(at: 0, note: 523.25, gain: 1.0, brightness: 1.05, table: 262), to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.82, warmth: 1.85)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0x57_414C_0002)
            var buffer = Struck.silence(seconds: 0.082)
            Struck.add(
                tap(at: 0, note: 392.00, gain: 1.0, brightness: 0.62, table: 196, knock: 0.34, attack: 0.00024),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.58, warmth: 1.35)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0x57_414C_0003)
            var buffer = Struck.silence(seconds: 0.136)
            Struck.add(
                tap(at: 0, note: 783.99, gain: 0.92, brightness: 1.15, table: 262), to: &buffer, noise: &noise)
            Struck.add(
                tap(at: 0.0500, note: 1_174.66, gain: 0.82, brightness: 1.25, table: 330),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.78, warmth: 1.80)
        }

        private static func tap(
            at start: Double, note: Double, gain: Double, brightness: Double, table: Double,
            knock: Double = 0.42, attack: Double = 0.00014
        ) -> Struck.Strike {
            let size = (523.25 / note).squareRoot()
            func part(_ frequency: Double, _ amplitude: Double, _ decay: Double) -> Struck.Partial {
                .init(
                    frequency: frequency, amplitude: amplitude, decay: decay,
                    phase: Double.pi / 2 * (1 - frequency / note))
            }
            return .init(
                at: start, gain: gain, attack: attack,
                partials: [
                    part(note, 1.00, 0.0195 * size),
                    part(note * 2.756, 0.44 * brightness, 0.0062 * size),
                    part(note * 5.404, 0.22 * brightness, 0.0028 * size),
                    part(note * 8.933, 0.08 * brightness, 0.0014 * size),
                    part(table, knock, 0.0115),
                ],
                contact: .init(
                    amplitude: 0.48 * brightness, decay: 0.00085, centre: 2_900 * brightness, sharpness: 0.65))
        }
    }

    /// A CNC-machined rotary encoder: a hardened steel ball dropping into a precision notch.
    /// Dry, surgical, and crisp on phone and laptop speakers alike.
    enum Detent {
        static func press() -> [Float] {
            var s = Hardware(milliseconds: 62)
            s.scrape(at: 0, gain: 0.62, decay: 0.70, centre: 5_350, seed: 0xD37E_0001)
            s.ring(at: 0, gain: 1.0, rise: 0.11, modes: [
                Mode(285, 0.84, decay: 13.5, glide: 0.24),
                Mode(760, 0.44, decay: 7.5),
                Mode(1_860, 0.50, decay: 4.2),
                Mode(3_120, 0.44, decay: 3.0),
                Mode(4_900, 0.24, decay: 1.8),
            ])
            s.scrape(at: 6.5, gain: 0.20, decay: 0.55, centre: 4_350, seed: 0xD37E_0002)
            s.ring(at: 6.5, gain: 0.34, rise: 0.14, modes: [
                Mode(760, 0.48, decay: 6.2),
                Mode(2_080, 0.50, decay: 2.8),
                Mode(3_360, 0.28, decay: 1.7),
            ])
            return s.rendered(peak: 0.82, drive: 1.70)
        }

        static func release() -> [Float] {
            var s = Hardware(milliseconds: 56)
            s.scrape(at: 0, gain: 0.32, decay: 0.85, centre: 3_150, seed: 0xD37E_0003)
            s.ring(at: 0, gain: 1.0, rise: 0.28, modes: [
                Mode(225, 0.84, decay: 12.5, glide: 0.18),
                Mode(610, 0.44, decay: 6.8),
                Mode(1_420, 0.44, decay: 3.8),
                Mode(2_340, 0.26, decay: 2.4),
            ])
            return s.rendered(peak: 0.58, drive: 1.45)
        }

        static func latch() -> [Float] {
            var s = Hardware(milliseconds: 112)
            s.scrape(at: 0, gain: 0.40, decay: 0.65, centre: 5_100, seed: 0xD37E_0004)
            s.ring(at: 0, gain: 0.72, rise: 0.12, modes: [
                Mode(310, 0.64, decay: 8.5, glide: 0.24),
                Mode(840, 0.48, decay: 5.2),
                Mode(2_140, 0.44, decay: 2.8),
                Mode(3_520, 0.28, decay: 1.8),
            ])
            s.scrape(at: 44, gain: 0.64, decay: 0.72, centre: 6_350, seed: 0xD37E_0005)
            s.ring(at: 44, gain: 1.0, rise: 0.10, modes: [
                Mode(355, 0.68, decay: 11.5, glide: 0.20),
                Mode(1_040, 0.52, decay: 7.5),
                Mode(2_680, 0.50, decay: 4.8),
                Mode(4_350, 0.34, decay: 3.2),
                Mode(6_400, 0.18, decay: 1.8),
            ])
            return s.rendered(peak: 0.80, drive: 1.65)
        }
    }

    /// The solenoid transport of a studio reel-to-reel tape machine: weighted pull-in with rich
    /// upper harmonics so small phone speakers still feel the heavy mechanism, padded roller
    /// release, and a stainless-steel pawl locking in for hands-free.
    enum Transport {
        static func press() -> [Float] {
            var s = Hardware(milliseconds: 88)
            s.scrape(at: 0, gain: 0.44, decay: 1.15, centre: 2_450, seed: 0x7A9E_0001)
            s.ring(at: 0, gain: 1.0, rise: 0.22, modes: [
                Mode(175, 0.94, decay: 19.5, glide: 0.65),
                Mode(350, 0.68, decay: 12.5, glide: 0.28),
                Mode(780, 0.54, decay: 6.2),
                Mode(1_560, 0.28, decay: 3.0),
            ])
            // Rubber pinch-roller seating onto the capstan 10 ms later.
            s.scrape(at: 10, gain: 0.18, decay: 2.4, centre: 1_050, seed: 0x7A9E_0002)
            s.ring(at: 10, gain: 0.34, rise: 0.75, modes: [
                Mode(260, 0.74, decay: 12.5),
                Mode(540, 0.48, decay: 6.5),
            ])
            return s.rendered(peak: 0.84, drive: 1.95)
        }

        static func release() -> [Float] {
            var s = Hardware(milliseconds: 80)
            s.scrape(at: 0, gain: 0.26, decay: 1.5, centre: 1_450, seed: 0x7A9E_0003)
            s.ring(at: 0, gain: 1.0, rise: 0.42, modes: [
                Mode(145, 0.90, decay: 17.5, glide: 0.48),
                Mode(295, 0.64, decay: 11.0, glide: 0.20),
                Mode(640, 0.44, decay: 5.4),
                Mode(1_180, 0.18, decay: 2.6),
            ])
            return s.rendered(peak: 0.62, drive: 1.65)
        }

        static func latch() -> [Float] {
            var s = Hardware(milliseconds: 134)
            s.scrape(at: 0, gain: 0.34, decay: 1.05, centre: 2_400, seed: 0x7A9E_0004)
            s.ring(at: 0, gain: 0.92, rise: 0.22, modes: [
                Mode(185, 0.92, decay: 14.0, glide: 0.58),
                Mode(380, 0.62, decay: 9.0, glide: 0.24),
                Mode(840, 0.42, decay: 4.8),
            ])
            // Steel hold pawl drops cleanly behind the key at 54 ms.
            s.scrape(at: 54, gain: 0.52, decay: 0.80, centre: 4_550, seed: 0x7A9E_0005)
            s.ring(at: 54, gain: 0.92, rise: 0.12, modes: [
                Mode(320, 0.64, decay: 12.5, glide: 0.20),
                Mode(1_180, 0.56, decay: 7.8),
                Mode(2_120, 0.48, decay: 5.2),
                Mode(3_600, 0.32, decay: 3.0),
            ])
            return s.rendered(peak: 0.82, drive: 1.75)
        }
    }

    /// Etched crystal glass taps: a crisp frosted micro-transient exciting luminous glass-plate
    /// harmonic partials with subtle glass-body warmth so it sparkles cleanly without piercing.
    enum FrostTap {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0xF205_0001)
            var buffer = Struck.silence(seconds: 0.072)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00028,
                    partials: [
                        .init(frequency: 520, amplitude: 0.32, decay: 0.012),
                        .init(frequency: 1_760, amplitude: 0.86, decay: 0.016),
                        .init(frequency: 2_640, amplitude: 0.44, decay: 0.011, phase: 0.14),
                        .init(frequency: 4_280, amplitude: 0.24, decay: 0.007, phase: 0.28),
                    ],
                    contact: .init(amplitude: 0.52, decay: 0.0010, centre: 4_600, sharpness: 1.05)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.72, warmth: 1.35)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0xF205_0002)
            var buffer = Struck.silence(seconds: 0.076)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00045,
                    partials: [
                        .init(frequency: 440, amplitude: 0.34, decay: 0.014),
                        .init(frequency: 1_320, amplitude: 0.86, decay: 0.018, phase: 0.08),
                        .init(frequency: 1_980, amplitude: 0.36, decay: 0.012),
                        .init(frequency: 3_120, amplitude: 0.16, decay: 0.007),
                    ],
                    contact: .init(amplitude: 0.32, decay: 0.0013, centre: 3_500, sharpness: 1.0)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.52, warmth: 1.15)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0xF205_0003)
            var buffer = Struck.silence(seconds: 0.122)
            Struck.add(
                .init(
                    at: 0, gain: 0.86, attack: 0.00025,
                    partials: [
                        .init(frequency: 587, amplitude: 0.26, decay: 0.010),
                        .init(frequency: 1_975.5, amplitude: 0.82, decay: 0.015),
                        .init(frequency: 2_960, amplitude: 0.36, decay: 0.010, phase: 0.10),
                    ],
                    contact: .init(amplitude: 0.44, decay: 0.0009, centre: 4_800, sharpness: 1.1)),
                to: &buffer, noise: &noise)
            // Luminous crystal fifth lock-in 46 ms later.
            Struck.add(
                .init(
                    at: 0.0460, gain: 0.96, attack: 0.00022,
                    partials: [
                        .init(frequency: 740, amplitude: 0.24, decay: 0.011),
                        .init(frequency: 2_960, amplitude: 0.82, decay: 0.018),
                        .init(frequency: 4_440, amplitude: 0.34, decay: 0.012, phase: 0.16),
                    ],
                    contact: .init(amplitude: 0.48, decay: 0.00085, centre: 5_600, sharpness: 1.15)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.72, warmth: 1.35)
        }
    }

    /// Warm felt-hammer studio Rhodes harmonics: wool hammer thump meeting a tuned metal tine
    /// with gentle tube saturation and zero harshness.
    enum FeltHalo {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0xFE17_0001)
            var buffer = Struck.silence(seconds: 0.098)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00075,
                    partials: [
                        .init(frequency: 392.00, amplitude: 0.94, decay: 0.034),
                        .init(frequency: 784.00, amplitude: 0.54, decay: 0.024, phase: 0.08),
                        .init(frequency: 1_176.00, amplitude: 0.26, decay: 0.016),
                        .init(frequency: 1_568.00, amplitude: 0.14, decay: 0.009, phase: 0.20),
                    ],
                    contact: .init(amplitude: 0.24, decay: 0.0022, centre: 1_350, sharpness: 0.70)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.78, warmth: 1.65)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0xFE17_0002)
            var buffer = Struck.silence(seconds: 0.104)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00105,
                    partials: [
                        .init(frequency: 293.66, amplitude: 0.96, decay: 0.039, phase: 0.06),
                        .init(frequency: 587.33, amplitude: 0.46, decay: 0.027),
                        .init(frequency: 881.00, amplitude: 0.20, decay: 0.018),
                    ],
                    contact: .init(amplitude: 0.16, decay: 0.0028, centre: 1_050, sharpness: 0.65)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.56, warmth: 1.40)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0xFE17_0003)
            var buffer = Struck.silence(seconds: 0.148)
            Struck.add(
                .init(
                    at: 0, gain: 0.88, attack: 0.00065,
                    partials: [
                        .init(frequency: 440.00, amplitude: 0.90, decay: 0.032),
                        .init(frequency: 880.00, amplitude: 0.44, decay: 0.022, phase: 0.06),
                        .init(frequency: 1_320.00, amplitude: 0.18, decay: 0.014),
                    ],
                    contact: .init(amplitude: 0.20, decay: 0.0020, centre: 1_450, sharpness: 0.72)),
                to: &buffer, noise: &noise)
            // Warm Rhodes fifth dyad lock-in at 52 ms.
            Struck.add(
                .init(
                    at: 0.0520, gain: 0.96, attack: 0.00060,
                    partials: [
                        .init(frequency: 659.25, amplitude: 0.92, decay: 0.038),
                        .init(frequency: 1_318.50, amplitude: 0.46, decay: 0.024, phase: 0.10),
                        .init(frequency: 1_977.75, amplitude: 0.20, decay: 0.015),
                    ],
                    contact: .init(amplitude: 0.22, decay: 0.0018, centre: 1_850, sharpness: 0.78)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.78, warmth: 1.65)
        }
    }

    /// Kiln-fired glazed porcelain: vitreous high-Q rim modes over a small hollow stoneware cavity.
    /// Crisp, clean, and unmistakably ceramic.
    enum Ceramic {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0xCE2A_0001)
            var buffer = Struck.silence(seconds: 0.082)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00012,
                    partials: [
                        .init(frequency: 465, amplitude: 0.34, decay: 0.012),
                        .init(frequency: 1_480, amplitude: 0.92, decay: 0.018),
                        .init(frequency: 2_710, amplitude: 0.52, decay: 0.012, phase: 0.24),
                        .init(frequency: 4_580, amplitude: 0.26, decay: 0.007, phase: 0.42),
                    ],
                    contact: .init(amplitude: 0.62, decay: 0.0007, centre: 5_100, sharpness: 1.15)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.76, warmth: 1.55)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0xCE2A_0002)
            var buffer = Struck.silence(seconds: 0.078)
            Struck.add(
                .init(
                    at: 0, gain: 1.0, attack: 0.00024,
                    partials: [
                        .init(frequency: 345, amplitude: 0.42, decay: 0.014),
                        .init(frequency: 1_120, amplitude: 0.88, decay: 0.019, phase: 0.12),
                        .init(frequency: 2_060, amplitude: 0.40, decay: 0.012),
                        .init(frequency: 3_420, amplitude: 0.14, decay: 0.006),
                    ],
                    contact: .init(amplitude: 0.36, decay: 0.0010, centre: 3_200, sharpness: 0.90)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.56, warmth: 1.30)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0xCE2A_0003)
            var buffer = Struck.silence(seconds: 0.132)
            Struck.add(
                .init(
                    at: 0, gain: 0.88, attack: 0.00012,
                    partials: [
                        .init(frequency: 510, amplitude: 0.30, decay: 0.011),
                        .init(frequency: 1_660, amplitude: 0.88, decay: 0.016),
                        .init(frequency: 3_040, amplitude: 0.44, decay: 0.010),
                    ],
                    contact: .init(amplitude: 0.54, decay: 0.0007, centre: 5_100, sharpness: 1.15)),
                to: &buffer, noise: &noise)
            // Crisp glazed lid-lock clink 46 ms later.
            Struck.add(
                .init(
                    at: 0.0460, gain: 0.96, attack: 0.00010,
                    partials: [
                        .init(frequency: 640, amplitude: 0.28, decay: 0.012),
                        .init(frequency: 2_490, amplitude: 0.90, decay: 0.022),
                        .init(frequency: 4_480, amplitude: 0.44, decay: 0.013, phase: 0.20),
                        .init(frequency: 6_720, amplitude: 0.18, decay: 0.007),
                    ],
                    contact: .init(amplitude: 0.58, decay: 0.00065, centre: 6_200, sharpness: 1.25)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.76, warmth: 1.50)
        }
    }

    /// Swiss horology escapement and machined brass crown: bright jewel-pallet impulse with
    /// golden brass gear-train partials and a classic double-beat latch.
    enum Brass {
        static func press() -> [Float] {
            var s = Hardware(milliseconds: 72)
            s.scrape(at: 0, gain: 0.56, decay: 0.62, centre: 5_800, seed: 0xB2A5_0001)
            s.ring(at: 0, gain: 1.0, rise: 0.10, modes: [
                Mode(410, 0.58, decay: 13.0, glide: 0.14),
                Mode(1_620, 0.72, decay: 14.0),
                Mode(3_240, 0.44, decay: 8.5),
                Mode(5_180, 0.26, decay: 4.5),
            ])
            // Micro pallet rebound 8 ms later.
            s.scrape(at: 8.0, gain: 0.20, decay: 0.50, centre: 4_900, seed: 0xB2A5_0002)
            s.ring(at: 8.0, gain: 0.34, rise: 0.12, modes: [
                Mode(1_890, 0.48, decay: 7.0),
                Mode(3_780, 0.26, decay: 3.8),
            ])
            return s.rendered(peak: 0.78, drive: 1.60)
        }

        static func release() -> [Float] {
            var s = Hardware(milliseconds: 68)
            s.scrape(at: 0, gain: 0.30, decay: 0.85, centre: 3_400, seed: 0xB2A5_0003)
            s.ring(at: 0, gain: 1.0, rise: 0.24, modes: [
                Mode(310, 0.66, decay: 14.0, glide: 0.12),
                Mode(1_210, 0.68, decay: 13.0),
                Mode(2_380, 0.34, decay: 7.5),
                Mode(3_840, 0.16, decay: 3.8),
            ])
            return s.rendered(peak: 0.56, drive: 1.40)
        }

        static func latch() -> [Float] {
            var s = Hardware(milliseconds: 128)
            // First escapement tick.
            s.scrape(at: 0, gain: 0.48, decay: 0.60, centre: 5_600, seed: 0xB2A5_0004)
            s.ring(at: 0, gain: 0.80, rise: 0.10, modes: [
                Mode(420, 0.52, decay: 10.5, glide: 0.12),
                Mode(1_620, 0.66, decay: 11.0),
                Mode(3_240, 0.36, decay: 6.5),
            ])
            // Resonant brass chime-lock a major third higher at 48 ms.
            s.scrape(at: 48, gain: 0.56, decay: 0.65, centre: 6_500, seed: 0xB2A5_0005)
            s.ring(at: 48, gain: 1.0, rise: 0.10, modes: [
                Mode(510, 0.56, decay: 15.0, glide: 0.10),
                Mode(2_040, 0.76, decay: 18.0),
                Mode(4_080, 0.46, decay: 11.0),
                Mode(6_120, 0.24, decay: 5.5),
            ])
            return s.rendered(peak: 0.78, drive: 1.55)
        }
    }

    /// Warm analog synth chirp inspired by classic low-pass-gate plucks: smooth upward pitch
    /// sweep on Press, gentle settling sigh on Release, and a radiant rising fifth on Latch.
    enum Ribbon {
        static func press() -> [Float] {
            var buffer = Struck.silence(seconds: 0.086)
            addChirp(
                to: &buffer, at: 0, startHz: 460, endHz: 659.25,
                glideMs: 11, decayMs: 26, attackMs: 1.1, gain: 1.0, brightness: 1.0)
            return Struck.master(buffer, level: 0.76, warmth: 1.65)
        }

        static func release() -> [Float] {
            var buffer = Struck.silence(seconds: 0.084)
            addChirp(
                to: &buffer, at: 0, startHz: 523.25, endHz: 392.00,
                glideMs: 14, decayMs: 28, attackMs: 1.4, gain: 1.0, brightness: 0.68)
            return Struck.master(buffer, level: 0.56, warmth: 1.40)
        }

        static func latch() -> [Float] {
            var buffer = Struck.silence(seconds: 0.142)
            addChirp(
                to: &buffer, at: 0, startHz: 523.25, endHz: 659.25,
                glideMs: 9, decayMs: 24, attackMs: 1.0, gain: 0.88, brightness: 0.95)
            addChirp(
                to: &buffer, at: 0.050, startHz: 783.99, endHz: 987.77,
                glideMs: 10, decayMs: 32, attackMs: 0.9, gain: 1.0, brightness: 1.15)
            return Struck.master(buffer, level: 0.76, warmth: 1.65)
        }

        private static func addChirp(
            to buffer: inout [Double], at startSeconds: Double,
            startHz: Double, endHz: Double, glideMs: Double,
            decayMs: Double, attackMs: Double, gain: Double, brightness: Double
        ) {
            let start = max(0, Int((startSeconds * sampleRate).rounded()))
            guard start < buffer.count else { return }
            let glide = glideMs / 1_000
            let decay = decayMs / 1_000
            let attack = attackMs / 1_000
            var phase1 = 0.0
            var phase2 = 0.0
            var phase3 = 0.0
            for i in 0..<(buffer.count - start) {
                let t = Double(i) / sampleRate
                let tail = exp(-t / decay)
                if tail < 1e-5 { break }
                let env = (1 - exp(-t / attack)) * tail
                // Low-pass-gate brightness closes faster than the fundamental.
                let lpg = exp(-t / (decay * 0.52))
                let freq = endHz + (startHz - endHz) * exp(-t / glide)
                let step = 2 * Double.pi * freq / sampleRate
                phase1 += step
                phase2 += step * 2.0
                phase3 += step * 3.0
                let sample = sin(phase1)
                    + 0.44 * brightness * lpg * sin(phase2 + 0.15)
                    + 0.18 * brightness * lpg * lpg * sin(phase3 + 0.30)
                buffer[start + i] += gain * env * sample
            }
        }
    }

    /// Vintage Olympia mechanical typewriter: decisive steel keybar striking a rubber platen plus
    /// escapement advance on Press, felt-rest return on Release, and a crisp miniature carriage
    /// bell lock-in on Latch.
    enum Typewriter {
        static func press() -> [Float] {
            var s = Hardware(milliseconds: 76)
            // Typebar strikes the inked ribbon and rubber platen.
            s.scrape(at: 0, gain: 0.74, decay: 0.95, centre: 3_600, seed: 0x719E_0001)
            s.ring(at: 0, gain: 1.0, rise: 0.11, modes: [
                Mode(295, 0.86, decay: 11.5, glide: 0.28),
                Mode(685, 0.58, decay: 7.2),
                Mode(2_840, 0.46, decay: 4.0),
                Mode(4_620, 0.28, decay: 2.4),
            ])
            // Carriage escapement ratchets forward 14 ms later.
            s.scrape(at: 14, gain: 0.34, decay: 0.65, centre: 4_850, seed: 0x719E_0002)
            s.ring(at: 14, gain: 0.44, rise: 0.12, modes: [
                Mode(920, 0.46, decay: 5.5),
                Mode(3_380, 0.42, decay: 3.0),
            ])
            return s.rendered(peak: 0.84, drive: 1.85)
        }

        static func release() -> [Float] {
            var s = Hardware(milliseconds: 64)
            // Keybar drops softly back onto its felt basket rest.
            s.scrape(at: 0, gain: 0.36, decay: 1.25, centre: 1_900, seed: 0x719E_0003)
            s.ring(at: 0, gain: 1.0, rise: 0.30, modes: [
                Mode(215, 0.88, decay: 13.0, glide: 0.16),
                Mode(495, 0.50, decay: 7.2),
                Mode(1_450, 0.32, decay: 3.8),
            ])
            return s.rendered(peak: 0.58, drive: 1.50)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0x719E_0004)
            var buffer = Struck.silence(seconds: 0.146)
            // Crisp keybar strike at 0 ms.
            Struck.add(
                .init(
                    at: 0, gain: 0.88, attack: 0.00012,
                    partials: [
                        .init(frequency: 300, amplitude: 0.78, decay: 0.011),
                        .init(frequency: 710, amplitude: 0.50, decay: 0.007),
                        .init(frequency: 2_880, amplitude: 0.40, decay: 0.004),
                    ],
                    contact: .init(amplitude: 0.72, decay: 0.0009, centre: 3_700, sharpness: 0.80)),
                to: &buffer, noise: &noise)
            // Crisp miniature carriage-bell ping at 52 ms.
            Struck.add(
                .init(
                    at: 0.052, gain: 0.72, attack: 0.00015,
                    partials: [
                        .init(frequency: 2_637.0, amplitude: 0.74, decay: 0.019),
                        .init(frequency: 5_274.0, amplitude: 0.30, decay: 0.011, phase: 0.18),
                        .init(frequency: 7_280.0, amplitude: 0.14, decay: 0.006),
                        .init(frequency: 660.0, amplitude: 0.28, decay: 0.010),
                    ],
                    contact: .init(amplitude: 0.46, decay: 0.0007, centre: 5_900, sharpness: 1.2)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.80, warmth: 1.70)
        }
    }

    /// Honduran rosewood marimba bar over a tuned resonator: warm yarn-mallet F4 on Press,
    /// settling C4 on Release, and a crisp rising rosewood triad lock-in on Latch.
    enum Marimba {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0xAA41_0001)
            var buffer = Struck.silence(seconds: 0.096)
            Struck.add(bar(at: 0, fundamental: 349.23, gain: 1.0, bright: 1.0), to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.80, warmth: 1.60)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0xAA41_0002)
            var buffer = Struck.silence(seconds: 0.098)
            Struck.add(bar(at: 0, fundamental: 261.63, gain: 1.0, bright: 0.72), to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.58, warmth: 1.35)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0xAA41_0003)
            var buffer = Struck.silence(seconds: 0.150)
            Struck.add(bar(at: 0, fundamental: 523.25, gain: 0.88, bright: 1.05), to: &buffer, noise: &noise)
            Struck.add(bar(at: 0.052, fundamental: 783.99, gain: 0.96, bright: 1.15), to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.78, warmth: 1.60)
        }

        /// Marimba bars are arch-cut to tune their second bending mode to a clean 4:1 double octave.
        private static func bar(at start: Double, fundamental: Double, gain: Double, bright: Double) -> Struck.Strike {
            let scale = (349.23 / fundamental).squareRoot()
            return .init(
                at: start, gain: gain, attack: 0.00055,
                partials: [
                    .init(frequency: fundamental, amplitude: 1.00, decay: 0.032 * scale),
                    .init(frequency: fundamental * 2.0, amplitude: 0.34 * bright, decay: 0.020 * scale, phase: 0.08),
                    .init(frequency: fundamental * 4.0, amplitude: 0.42 * bright, decay: 0.011 * scale, phase: 0.16),
                    .init(frequency: fundamental * 9.2, amplitude: 0.10 * bright, decay: 0.004 * scale),
                ],
                contact: .init(amplitude: 0.28 * bright, decay: 0.0016, centre: 1_900, sharpness: 0.75))
        }
    }

    // The twelve packs above are all one gesture: something is tapped, and rings for a few
    // hundredths of a second. The five below each move differently in time, which the ear tells
    // apart long before it tells one tap's overtones from another's.

    /// A soft pencil on paper: no pitch at all, only grain. Press is one upward stroke, Release a
    /// shorter one falling away, and Latch the two strokes of a check mark.
    enum Pencil {
        static func press() -> [Float] {
            var buffer = Struck.silence(seconds: 0.118)
            addStroke(to: &buffer, at: 0, length: 0.112, from: 1_700, to: 4_300, lean: 0.34, gain: 1, seed: 0x9E_4C11_0001)
            return Struck.master(buffer, level: 0.80, fade: 0.012)
        }

        static func release() -> [Float] {
            var buffer = Struck.silence(seconds: 0.104)
            addStroke(to: &buffer, at: 0, length: 0.098, from: 2_900, to: 1_050, lean: 0.24, gain: 1, seed: 0x9E_4C11_0002)
            return Struck.master(buffer, level: 0.60, fade: 0.012)
        }

        static func latch() -> [Float] {
            var buffer = Struck.silence(seconds: 0.252)
            addStroke(to: &buffer, at: 0, length: 0.070, from: 3_000, to: 1_500, lean: 0.40, gain: 0.72, seed: 0x9E_4C11_0003)
            addStroke(to: &buffer, at: 0.094, length: 0.152, from: 1_500, to: 5_200, lean: 0.52, gain: 1, seed: 0x9E_4C11_0004)
            return Struck.master(buffer, level: 0.80, fade: 0.012)
        }

        /// Noise through a band that slides from one frequency to another as the hand moves, broken
        /// up by the tooth of the paper. `lean` is where in the stroke the pressure is greatest.
        static func addStroke(
            to buffer: inout [Double], at startSeconds: Double, length: Double,
            from startHz: Double, to endHz: Double, lean: Double, gain: Double, seed: UInt64
        ) {
            var noise = Struck.Noise(seed: seed)
            let start = Int((startSeconds * sampleRate).rounded())
            let count = min(buffer.count - start, Int(length * sampleRate))
            guard count > 1 else { return }
            let damping = 1.15
            var low = 0.0, band = 0.0, tooth = 0.0, target = 0.0
            for i in 0..<count {
                let progress = Double(i) / Double(count - 1)
                // The paper catches the lead some six hundred times a second, never evenly.
                if i % 73 == 0 { target = 0.30 + 0.70 * abs(noise.next()) }
                tooth += (target - tooth) * 0.045
                // Both halves of the stroke start and end level, so neither end can click.
                let pressure = progress < lean
                    ? 0.5 - 0.5 * cos(.pi * progress / lean)
                    : 0.5 + 0.5 * cos(.pi * (progress - lean) / (1 - lean))
                let g = tan(.pi * startHz * pow(endHz / startHz, progress) / sampleRate)
                let a1 = 1 / (1 + g * (g + damping))
                let v3 = noise.next() - low
                let v1 = a1 * band + a1 * g * v3
                let v2 = low + g * v1
                band = 2 * v1 - band
                low = 2 * v2 - low
                buffer[start + i] += gain * damping * v1 * tooth * pressure
            }
        }
    }

    /// Water falling into a still bowl. A drop shuts a bubble under the surface, and the bubble's
    /// one pure note climbs as it shrinks. Press is a drop and its splash, Release a deeper drop
    /// and its drip, and Latch three drops, each higher than the last.
    enum Droplet {
        static func press() -> [Float] {
            var buffer = Struck.silence(seconds: 0.142)
            addBubble(to: &buffer, at: 0, from: 560, to: 1_720, over: 0.062, decay: 0.030, gain: 1)
            addBubble(to: &buffer, at: 0.070, from: 1_250, to: 2_900, over: 0.040, decay: 0.014, gain: 0.42)
            return Struck.master(buffer, level: 0.60, fade: 0.020)
        }

        static func release() -> [Float] {
            var buffer = Struck.silence(seconds: 0.146)
            addBubble(to: &buffer, at: 0, from: 360, to: 1_000, over: 0.058, decay: 0.024, gain: 1)
            addBubble(to: &buffer, at: 0.082, from: 620, to: 1_050, over: 0.036, decay: 0.014, gain: 0.50)
            return Struck.master(buffer, level: 0.50, fade: 0.024)
        }

        static func latch() -> [Float] {
            var buffer = Struck.silence(seconds: 0.300)
            addBubble(to: &buffer, at: 0, from: 460, to: 1_250, over: 0.060, decay: 0.026, gain: 0.90)
            addBubble(to: &buffer, at: 0.088, from: 700, to: 1_950, over: 0.056, decay: 0.024, gain: 0.85)
            addBubble(to: &buffer, at: 0.176, from: 1_060, to: 3_000, over: 0.056, decay: 0.026, gain: 0.80)
            return Struck.master(buffer, level: 0.60, fade: 0.024)
        }

        static func addBubble(
            to buffer: inout [Double], at startSeconds: Double, from startHz: Double, to endHz: Double,
            over rise: Double, decay: Double, gain: Double, swell: Double = 0.0028
        ) {
            let start = Int((startSeconds * sampleRate).rounded())
            var phase = 0.0
            for i in 0..<max(0, buffer.count - start) {
                let t = Double(i) / sampleRate
                let tail = exp(-t / decay)
                if tail < 1e-5 { break }
                let onset = 1 - exp(-t / swell)
                buffer[start + i] += gain * onset * onset * tail * (sin(phase) + 0.07 * sin(2 * phase))
                phase += 2 * .pi * startHz * pow(endHz / startHz, min(t / rise, 1.25)) / sampleRate
            }
        }
    }

    /// A crystal singing bowl, touched and not struck. It swells instead of clicking, and holds:
    /// no bowl is perfectly round, so each of its notes is two a little apart, and they shimmer.
    enum SingingBowl {
        static func press() -> [Float] {
            var buffer = Struck.silence(seconds: 0.184)
            addBowl(to: &buffer, at: 0, note: 1_567.98, hum: 196.00, swell: 0.011, decay: 0.125, gain: 1)
            return Struck.master(buffer, level: 0.40, fade: 0.070)
        }

        static func release() -> [Float] {
            var buffer = Struck.silence(seconds: 0.176)
            addBowl(to: &buffer, at: 0, note: 1_046.50, hum: 130.81, swell: 0.016, decay: 0.095, gain: 1)
            return Struck.master(buffer, level: 0.40, fade: 0.070)
        }

        static func latch() -> [Float] {
            var buffer = Struck.silence(seconds: 0.330)
            addBowl(to: &buffer, at: 0, note: 1_567.98, hum: 196.00, swell: 0.011, decay: 0.110, gain: 0.85)
            addBowl(to: &buffer, at: 0.112, note: 2_349.32, hum: 293.66, swell: 0.014, decay: 0.130, gain: 0.85)
            return Struck.master(buffer, level: 0.40, fade: 0.090)
        }

        static func addBowl(
            to buffer: inout [Double], at startSeconds: Double, note: Double, hum: Double,
            swell: Double, decay: Double, gain: Double
        ) {
            let start = Int((startSeconds * sampleRate).rounded())
            // The body's hum, then the rim's three notes with how far apart each pair is.
            let voices: [(frequency: Double, spread: Double, level: Double, decay: Double)] = [
                (hum, 0, 0.62, decay),
                (note, 27, 0.72, decay),
                (note * 2.71, 41, 0.17, decay * 0.62),
                (note * 4.18, 58, 0.05, decay * 0.36),
            ]
            for voice in voices {
                let lower = 2 * Double.pi * (voice.frequency - voice.spread / 2) / sampleRate
                let upper = 2 * Double.pi * (voice.frequency + voice.spread / 2) / sampleRate
                for i in 0..<max(0, buffer.count - start) {
                    let t = Double(i) / sampleRate
                    let rise = 1 - exp(-t / swell)
                    let level = gain * voice.level * rise * rise * exp(-t / voice.decay)
                    let n = Double(i)
                    buffer[start + i] += level * (0.62 * sin(lower * n) + 0.38 * sin(upper * n))
                }
            }
        }
    }

    /// The departure board of a railway station: not one click but a flurry of card flaps, turning
    /// over fast and slowing until the last one drops home. Press is a short turn, Release three
    /// cards coming to rest, and Latch a whole row finding its letter.
    enum SplitFlap {
        static func press() -> [Float] {
            render([0, 13, 27, 44, 66, 95], gains: [0.70, 0.50, 0.54, 0.60, 0.70, 1], tone: 1, seconds: 0.136, level: 0.80, seed: 0xF1A9_0001)
        }

        static func release() -> [Float] {
            render([0, 27, 66], gains: [1, 0.66, 0.46], tone: 0.66, seconds: 0.112, level: 0.60, seed: 0xF1A9_0002)
        }

        static func latch() -> [Float] {
            render(
                [0, 12, 24, 36, 48, 61, 75, 91, 110, 134, 165, 206],
                gains: [0.62, 0.44, 0.48, 0.44, 0.50, 0.48, 0.54, 0.54, 0.60, 0.66, 0.76, 1],
                tone: 1.12, seconds: 0.250, level: 0.80, seed: 0xF1A9_0003)
        }

        /// - Parameter tone: how high the cards sound. No two are cut quite alike.
        static func render(
            _ milliseconds: [Double], gains: [Double], tone: Double, seconds: Double, level: Double, seed: UInt64
        ) -> [Float] {
            var noise = Struck.Noise(seed: seed)
            var buffer = Struck.silence(seconds: seconds)
            for (index, time) in milliseconds.enumerated() {
                let cut = tone * (1 + 0.13 * noise.next())
                // The loudest card is the one that lands on the stop, with the board behind it.
                let isStop = gains[index] == 1
                Struck.add(
                    .init(
                        at: time / 1_000, gain: gains[index], attack: 0.00022,
                        partials: [
                            .init(frequency: 940 * cut, amplitude: 0.62, decay: 0.0042),
                            .init(frequency: 2_150 * cut, amplitude: 0.34, decay: 0.0024),
                            .init(frequency: 390 * tone, amplitude: isStop ? 0.70 : 0.10, decay: 0.0085),
                        ],
                        contact: .init(amplitude: 0.58, decay: 0.0019, centre: 1_900 * cut, sharpness: 0.62)),
                    to: &buffer, noise: &noise)
            }
            return Struck.master(buffer, level: level, warmth: 1.2, fade: 0.012)
        }
    }

    /// The sound chip of an old handheld: a hollow pulse wave that is on or off, and jumps between
    /// notes where everything else here rings and fades. Press steps up a fifth, Release back down,
    /// and Latch runs up a major chord.
    enum Pixel {
        static func press() -> [Float] {
            render([(659.26, 0.030), (987.77, 0.046)], width: 0.25, level: 0.50)
        }

        static func release() -> [Float] {
            render([(493.88, 0.030), (329.63, 0.050)], width: 0.25, level: 0.40)
        }

        static func latch() -> [Float] {
            render([(659.26, 0.034), (830.61, 0.034), (987.77, 0.034), (1_318.51, 0.066)], width: 0.25, level: 0.50)
        }

        /// Made of its harmonics, and only those the sample rate has room for, so none fold back.
        static func render(
            _ notes: [(frequency: Double, length: Double)], width: Double, level: Double
        ) -> [Float] {
            let edge = 0.0016
            let total = notes.reduce(0) { $0 + $1.length } + 0.004
            var buffer = Struck.silence(seconds: total)
            var start = 0
            for (index, note) in notes.enumerated() {
                let count = Int(note.length * sampleRate)
                let harmonics = (1...24).filter { Double($0) * note.frequency < 9_500 }.map { k -> (step: Double, level: Double) in
                    let frequency = Double(k) * note.frequency
                    // A little rounding off, as from the handheld's own small speaker.
                    let speaker = 1 / (1 + pow(frequency / 3_200, 2))
                    return (2 * .pi * frequency / sampleRate, sin(.pi * Double(k) * width) / Double(k) * speaker)
                }
                for i in 0..<count {
                    let t = Double(i) / sampleRate
                    let left = note.length - t
                    let gate = min(1, t / edge, left / edge)
                    // The chip has few volume steps, and the last note goes down them.
                    let step = index == notes.count - 1 ? (1 - 0.8 * t / note.length) : 1
                    let volume = (step * 8).rounded(.up) / 8
                    let wave = harmonics.reduce(0) { $0 + $1.level * cos($1.step * Double(i)) }
                    buffer[start + i] = wave * volume * (0.5 - 0.5 * cos(.pi * max(0, gate)))
                }
                start += count
            }
            return Struck.master(buffer, level: level, fade: 0.006)
        }
    }
}

// MARK: - What the packs are made of

extension SoundSynth {
    /// Modal strike synthesis: a repeatable noise source, ringing partials + filtered contact
    /// bursts, and clean mastering with DC removal, soft warmth, and exact-zero fade-out.
    enum Struck {
        /// SplitMix64. The same seed always gives the same noise, so a cue never varies between
        /// launches or devices.
        struct Noise: Sendable {
            private var state: UInt64

            init(seed: UInt64) { state = seed }

            /// The next value in -1..<1.
            mutating func next() -> Double {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                z ^= z >> 31
                return Double(z >> 11) / Double(UInt64(1) << 53) * 2 - 1
            }
        }

        struct Partial: Sendable {
            var frequency: Double
            var amplitude: Double
            var decay: Double
            var phase: Double = 0
        }

        struct Contact: Sendable {
            var amplitude: Double
            var decay: Double
            var centre: Double
            var sharpness: Double
        }

        struct Strike: Sendable {
            var at: Double
            var gain: Double
            var attack: Double
            var partials: [Partial]
            var contact: Contact?
        }

        static func silence(seconds: Double) -> [Double] {
            [Double](repeating: 0, count: Int((seconds * sampleRate).rounded()))
        }

        static func add(_ strike: Strike, to buffer: inout [Double], noise: inout Noise) {
            let start = max(0, Int((strike.at * sampleRate).rounded()))
            guard start < buffer.count else { return }
            let length = buffer.count - start

            for partial in strike.partials where partial.decay > 0 {
                let step = 2 * Double.pi * partial.frequency / sampleRate
                let level = strike.gain * partial.amplitude
                for i in 0..<length {
                    let t = Double(i) / sampleRate
                    let envelope = exp(-t / partial.decay)
                    if envelope < 1e-5 { break }
                    let swell = strike.attack > 0 ? 1 - exp(-t / strike.attack) : 1
                    buffer[start + i] += level * sin(step * Double(i) + partial.phase) * envelope * swell
                }
            }

            guard let contact = strike.contact, contact.decay > 0, contact.amplitude > 0 else { return }
            let burstLength = min(length, Int(contact.decay * 12 * sampleRate))
            guard burstLength > 0 else { return }
            let w0 = 2 * Double.pi * min(contact.centre, sampleRate * 0.45) / sampleRate
            let alpha = sin(w0) / (2 * max(contact.sharpness, 0.1))
            let a0 = 1 + alpha
            let b0 = alpha / a0
            let a1 = -2 * cos(w0) / a0
            let a2 = (1 - alpha) / a0
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            var burst = [Double](repeating: 0, count: burstLength)
            var loudest = 0.0
            for i in 0..<burstLength {
                let x0 = noise.next()
                let y0 = b0 * (x0 - x2) - a1 * y1 - a2 * y2
                x2 = x1
                x1 = x0
                y2 = y1
                y1 = y0
                let value = y0 * exp(-Double(i) / sampleRate / contact.decay)
                burst[i] = value
                loudest = max(loudest, abs(value))
            }
            guard loudest > 0 else { return }
            let scale = strike.gain * contact.amplitude / loudest
            for i in 0..<burstLength {
                buffer[start + i] += burst[i] * scale
            }
        }

        static func master(
            _ raw: [Double], level: Double, warmth: Double = 0, fade: Double = 0.008
        ) -> [Float] {
            let count = raw.count
            guard count > 1 else { return [Float](repeating: 0, count: count) }

            let pole = 1 - 2 * Double.pi * 35 / sampleRate
            var shaped = [Double](repeating: 0, count: count)
            var previousInput = 0.0
            var previousOutput = 0.0
            for n in 0..<count {
                let output = raw[n] - previousInput + pole * previousOutput
                previousInput = raw[n]
                previousOutput = output
                shaped[n] = output
            }

            var peak = shaped.reduce(0) { max($0, abs($1)) }
            guard peak > 0, peak.isFinite else { return [Float](repeating: 0, count: count) }
            if warmth > 0 {
                let ceiling = tanh(warmth)
                for n in 0..<count {
                    shaped[n] = tanh(shaped[n] / peak * warmth) / ceiling
                }
            }

            let fadeLength = min(count - 1, max(1, Int(fade * sampleRate)))
            for n in (count - fadeLength)..<count {
                let remaining = Double(count - 1 - n) / Double(fadeLength)
                shaped[n] *= 0.5 - 0.5 * cos(Double.pi * remaining)
            }

            let mean = shaped.reduce(0, +) / Double(count)
            var windowSum = 0.0
            var window = [Double](repeating: 0, count: count)
            for n in 0..<count {
                window[n] = 0.5 - 0.5 * cos(2 * Double.pi * Double(n) / Double(count - 1))
                windowSum += window[n]
            }
            if windowSum > 0 {
                let correction = mean * Double(count) / windowSum
                for n in 0..<count {
                    shaped[n] -= correction * window[n]
                }
            }

            peak = shaped.reduce(0) { max($0, abs($1)) }
            guard peak > 0 else { return [Float](repeating: 0, count: count) }
            let gain = level / peak
            return shaped.map { Float($0 * gain) }
        }
    }

    /// One resonance of a struck part. `decay` is the time in ms to fall to 1/e. `glide` starts the
    /// pitch that fraction above `frequency`, and it settles within a few ms, as a heavy part does.
    struct Mode {
        let frequency: Double
        let gain: Double
        let decay: Double
        let glide: Double

        init(_ frequency: Double, _ gain: Double, decay: Double, glide: Double = 0) {
            self.frequency = frequency
            self.gain = gain
            self.decay = decay
            self.glide = glide
        }
    }

    /// Mechanical resonance synthesizer with pitch-gliding modes and state-variable contact bursts.
    struct Hardware {
        private static let glideTime = 0.0045
        private var buffer: [Double]

        init(milliseconds: Double) {
            buffer = [Double](repeating: 0, count: Int(sampleRate * milliseconds / 1_000))
        }

        mutating func ring(at start: Double, gain: Double, rise: Double, modes: [Mode]) {
            let first = Int(sampleRate * start / 1_000)
            for mode in modes {
                let decay = mode.decay / 1_000
                var phase = 0.0
                for n in first..<buffer.count {
                    let t = Double(n - first) / sampleRate
                    let decayEnv = exp(-t / decay)
                    if decayEnv < 1e-5 { break }
                    let onset = 1 - exp(-t * 1_000 / rise)
                    buffer[n] += gain * mode.gain * onset * decayEnv * sin(phase)
                    let pitch = mode.frequency * (1 + mode.glide * exp(-t / Self.glideTime))
                    phase += 2 * .pi * pitch / sampleRate
                }
            }
        }

        mutating func scrape(at start: Double, gain: Double, decay: Double, centre: Double, seed: UInt64) {
            let first = Int(sampleRate * start / 1_000)
            let g = tan(.pi * centre / sampleRate)
            let k = 1.25
            let a1 = 1 / (1 + g * (g + k))
            var low = 0.0
            var band = 0.0
            var state = seed
            for n in first..<buffer.count {
                let t = Double(n - first) / sampleRate
                let v3 = Self.noise(&state) - low
                let v1 = a1 * band + a1 * g * v3
                let v2 = low + g * v1
                band = 2 * v1 - band
                low = 2 * v2 - low
                buffer[n] += gain * k * v1 * exp(-t * 1_000 / decay)
            }
        }

        func rendered(peak: Double, drive: Double) -> [Float] {
            let count = buffer.count
            guard count > 1 else { return [Float](repeating: 0, count: count) }
            // High-pass at 35 Hz to remove subsonic offset before soft saturation.
            let pole = 1 - 2 * Double.pi * 35 / sampleRate
            var filtered = [Double](repeating: 0, count: count)
            var prevIn = 0.0
            var prevOut = 0.0
            for n in 0..<count {
                let y = buffer[n] - prevIn + pole * prevOut
                prevIn = buffer[n]
                prevOut = y
                filtered[n] = y
            }
            let loudest = max(filtered.reduce(0) { max($0, abs($1)) }, 1e-9)
            let fade = Int(sampleRate * 0.009)
            var out = filtered.enumerated().map { n, value -> Double in
                let left = Double(count - 1 - n) / Double(fade)
                let tail = left < 1 ? 0.5 - 0.5 * cos(.pi * left) : 1
                return tanh(drive * value / loudest) * tail
            }
            let window = (0..<count).map { n -> Double in
                let s = sin(.pi * Double(n) / Double(count - 1))
                return s * s
            }
            let offset = out.reduce(0, +) / window.reduce(0, +)
            for n in 0..<count { out[n] -= offset * window[n] }
            let top = max(out.reduce(0) { max($0, abs($1)) }, 1e-9)
            return out.map { Float($0 / top * peak) }
        }

        private static func noise(_ state: inout UInt64) -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return Double(z >> 11) / Double(UInt64(1) << 53) * 2 - 1
        }
    }
}
