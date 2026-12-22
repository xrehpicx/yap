import Foundation

/// The sounds Yap plays as it starts and stops listening. The same seven packs as Yap on the Mac,
/// under the same ids. Foundation only: YapCore is linked by the keyboard and the Live Activity,
/// which play nothing. `YapSoundEffects` in the app does the playing.
public enum YapSoundPack: String, CaseIterable, Identifiable, Sendable {
    case classic
    case shutter
    case walnut
    case detent
    case transport
    case frostTap = "frost-tap"
    case feltHalo = "felt-halo"

    public static let `default`: YapSoundPack = .classic

    public var id: String { rawValue }
    public var displayName: String { voice.name }
    /// One line under the name in Settings.
    public var subtitle: String { voice.subtitle }

    /// 44.1 kHz mono samples in -1...1.
    public func samples(for cue: YapSoundCue) -> [Float] { SoundSynth.samples(voice, cue.voice) }

    /// The same as a 16-bit WAV file, ready to play from memory.
    public func wav(for cue: YapSoundCue) -> Data { SoundSynth.wav(voice, cue.voice) }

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
    /// Nothing else is going on: through an `.ambient` session, which mixes with other apps'
    /// audio and is silent when the iPhone is.
    case ambientSession
    /// Not at all.
    case none

    /// - Parameters:
    ///   - isSessionRunning: the microphone engine is running, or Yap is playing something back.
    ///   - isMicrophoneWanted: something is recording or about to. With no session running, the
    ///     microphone is still coming up or a call has it, and the session is left alone.
    ///   - isPreview: played from Settings.
    public static func resolve(
        isEnabled: Bool,
        isSessionRunning: Bool,
        isMicrophoneWanted: Bool,
        isPreview: Bool
    ) -> YapSoundRoute {
        guard isEnabled else { return .none }
        if isSessionRunning { return .activeSession }
        return isPreview && !isMicrophoneWanted ? .ambientSession : .none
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

    /// 44.1 kHz mono samples in -1...1, as loud as the same cue in Classic.
    static func samples(_ pack: Pack, _ cue: Cue) -> [Float] {
        let raw = untrimmed(pack, cue)
        let trim = trimDecibels(pack, cue)
        // Classic is the reference, and is never touched.
        guard trim != 0 else { return raw }
        let gain = pow(10, trim / 20)
        return raw.map { Float(Double($0) * gain) }
    }

    static func wav(_ pack: Pack, _ cue: Cue) -> Data { wav(samples(pack, cue)) }

    /// What brings each cue to the loudness of the same cue in Classic, so that changing packs
    /// never changes the volume. Measured as A-weighted energy over the whole cue: the ear adds up
    /// sounds this short, so of two at the same level the longer one is louder.
    static func trimDecibels(_ pack: Pack, _ cue: Cue) -> Double {
        let trims: (press: Double, release: Double, latch: Double)
        switch pack {
        case .classic: trims = (0, 0, 0)
        case .shutter: trims = (-5.9, -7.2, -8.8)
        case .walnut: trims = (-7.8, -7.2, -10.8)
        case .detent: trims = (-4.1, -3.2, -6.7)
        case .transport: trims = (-3.5, -3.1, -8.0)
        case .frostTap: trims = (-11.5, -13.9, -14.9)
        case .feltHalo: trims = (-8.1, -8.1, -13.5)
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
    /// A mechanical key switch: a short click as the key goes down, a softer and lower one as it
    /// comes back up, and a brighter one, like a latch catching, for hands-free.
    enum Classic {
        /// Long enough for the body of the click to die away.
        static let duration = 0.045

        static func press() -> [Float] { samples(tone: 2_600, body: 190, level: 0.55) }

        static func release() -> [Float] { samples(tone: 1_900, body: 150, level: 0.35) }

        /// One click, higher than the press click, so a double tap is heard as two different clicks.
        static func latch() -> [Float] { samples(tone: 3_400, body: 250, level: 0.45) }

        /// Three parts, each dying away fast: a burst of high-passed noise for the tick of plastic on
        /// plastic, a short ring at `tone` for the switch, and a low `body` thump for the key bottoming out.
        static func samples(tone: Double, body: Double, level: Double) -> [Float] {
            let count = Int(sampleRate * duration)
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
            var previousNoise = 0.0
            var raw = [Double](repeating: 0, count: count)
            for n in 0..<count {
                let t = Double(n) / sampleRate
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let white = Double(seed >> 11) / Double(UInt64(1) << 53) * 2 - 1
                // The difference of successive samples keeps only the bright part of the noise.
                let noise = white - previousNoise
                previousNoise = white
                let attack = 1 - exp(-t / 0.0004)
                let tick = 0.5 * noise * exp(-t / 0.0010)
                let ring = 0.45 * sin(2 * .pi * tone * t) * exp(-t / 0.0035) * attack
                let thump = 0.5 * sin(2 * .pi * body * t) * exp(-t / 0.009) * attack
                raw[n] = tick + ring + thump
            }
            let peak = raw.map(abs).max() ?? 1
            let fade = Int(sampleRate * 0.005)
            return raw.enumerated().map { n, value in
                let tail = n >= count - fade ? Double(count - n) / Double(fade) : 1
                return Float(value / peak * level * tail)
            }
        }
    }

    /// The leaf shutter of a small film camera. Pressing fires it: the blades trip, the clockwork
    /// runs for an instant and the blades shut again, too close together to hear as two sounds.
    /// Releasing is the button coming back up against its spring. The latch is the shutter being
    /// cocked: one click, then a smaller, brighter one as the catch drops in.
    enum Shutter {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0x5348_5554_0001)
            var buffer = Struck.silence(seconds: 0.056)
            // The blades trip: a bright tick, two thin steel rings, and the camera body in the hand.
            Struck.add(
                .init(
                    at: 0, gain: 1, attack: 0.00012,
                    partials: [
                        .init(frequency: 3_150, amplitude: 0.40, decay: 0.0032),
                        .init(frequency: 4_720, amplitude: 0.20, decay: 0.0020),
                        .init(frequency: 1_240, amplitude: 0.34, decay: 0.0050),
                        .init(frequency: 310, amplitude: 0.72, decay: 0.0120),
                    ],
                    contact: .init(amplitude: 0.70, decay: 0.0009, centre: 4_200, sharpness: 0.7)),
                to: &buffer, noise: &noise)
            // The clockwork that times the exposure, running for a hundredth of a second.
            Struck.add(
                .init(
                    at: 0.0008, gain: 1, attack: 0,
                    partials: [],
                    contact: .init(amplitude: 0.13, decay: 0.0042, centre: 5_600, sharpness: 1.4)),
                to: &buffer, noise: &noise)
            // The blades shut, softer and a little lower than they opened.
            Struck.add(
                .init(
                    at: 0.0115, gain: 0.46, attack: 0.00015,
                    partials: [
                        .init(frequency: 2_650, amplitude: 0.40, decay: 0.0026),
                        .init(frequency: 880, amplitude: 0.30, decay: 0.0045),
                    ],
                    contact: .init(amplitude: 0.60, decay: 0.0010, centre: 3_300, sharpness: 0.8)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.585, warmth: 1.9)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0x5348_5554_0002)
            var buffer = Struck.silence(seconds: 0.060)
            // The button coming back up: the same parts, duller and lower, with more body than tick.
            Struck.add(
                .init(
                    at: 0, gain: 1, attack: 0.00030,
                    partials: [
                        .init(frequency: 1_850, amplitude: 0.24, decay: 0.0034),
                        .init(frequency: 760, amplitude: 0.40, decay: 0.0060),
                        .init(frequency: 235, amplitude: 0.52, decay: 0.0115),
                    ],
                    contact: .init(amplitude: 0.42, decay: 0.0015, centre: 1_700, sharpness: 0.7)),
                to: &buffer, noise: &noise)
            // The return spring settling.
            Struck.add(
                .init(
                    at: 0.0070, gain: 0.22, attack: 0.00020,
                    partials: [.init(frequency: 1_400, amplitude: 0.40, decay: 0.0030)],
                    contact: .init(amplitude: 0.50, decay: 0.0012, centre: 2_400, sharpness: 0.9)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.45, warmth: 1.0)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0x5348_5554_0003)
            var buffer = Struck.silence(seconds: 0.110)
            // The lever reaches its stop: the press click, tuned a third higher.
            Struck.add(
                .init(
                    at: 0, gain: 1, attack: 0.00012,
                    partials: [
                        .init(frequency: 3_900, amplitude: 0.40, decay: 0.0030),
                        .init(frequency: 5_850, amplitude: 0.20, decay: 0.0018),
                        .init(frequency: 1_560, amplitude: 0.34, decay: 0.0046),
                        .init(frequency: 390, amplitude: 0.58, decay: 0.0110),
                    ],
                    contact: .init(amplitude: 0.70, decay: 0.0009, centre: 5_000, sharpness: 0.7)),
                to: &buffer, noise: &noise)
            // The catch drops in behind it: smaller, brighter, and late enough to hear as a second click.
            Struck.add(
                .init(
                    at: 0.0440, gain: 0.66, attack: 0.00010,
                    partials: [
                        .init(frequency: 5_200, amplitude: 0.42, decay: 0.0028),
                        .init(frequency: 7_350, amplitude: 0.16, decay: 0.0016),
                        .init(frequency: 2_080, amplitude: 0.30, decay: 0.0040),
                        .init(frequency: 520, amplitude: 0.42, decay: 0.0090),
                    ],
                    contact: .init(amplitude: 0.66, decay: 0.0008, centre: 6_400, sharpness: 0.8)),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.46, warmth: 1.9)
        }
    }

    /// A fingertip on a small block of hardwood. The block rings the way a wooden bar does, with
    /// overtones that are not whole multiples of the note, and they die away within a few
    /// thousandths of a second, so the ear hears wood rather than a pitch. Pressing taps it,
    /// releasing taps a block a fourth lower, and the latch is two taps rising a fifth.
    enum Walnut {
        static func press() -> [Float] {
            var noise = Struck.Noise(seed: 0x57_414C_0001)
            var buffer = Struck.silence(seconds: 0.070)
            Struck.add(
                tap(at: 0, note: 523.25, gain: 1, brightness: 1.0, table: 170), to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.60, warmth: 1.7)
        }

        static func release() -> [Float] {
            var noise = Struck.Noise(seed: 0x57_414C_0002)
            var buffer = Struck.silence(seconds: 0.076)
            // The pad of the finger rather than the nail: a slower start and far less overtone.
            Struck.add(
                tap(at: 0, note: 392.00, gain: 1, brightness: 0.55, table: 135, knock: 0.24, attack: 0.00025),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.40, warmth: 1.0)
        }

        static func latch() -> [Float] {
            var noise = Struck.Noise(seed: 0x57_414C_0003)
            var buffer = Struck.silence(seconds: 0.126)
            Struck.add(
                tap(at: 0, note: 783.99, gain: 1, brightness: 1.25, table: 200), to: &buffer, noise: &noise)
            // The second tap, a fifth above the first, on a smaller block.
            Struck.add(
                tap(at: 0.0460, note: 1_174.66, gain: 0.64, brightness: 1.35, table: 260),
                to: &buffer, noise: &noise)
            return Struck.master(buffer, level: 0.44, warmth: 1.7)
        }

        /// One tap on a block tuned to `note`. A wooden bar's overtones sit at 2.76, 5.40 and 8.93
        /// times the note. `brightness` scales how loud they are, and `knock` is the level of the
        /// low sound, at `table` hertz, of whatever the block is resting on.
        private static func tap(
            at start: Double, note: Double, gain: Double, brightness: Double, table: Double,
            knock: Double = 0.34, attack: Double = 0.00014
        ) -> Struck.Strike {
            // A higher block is a smaller one, and a smaller one stops ringing sooner.
            let size = (523.25 / note).squareRoot()
            // Every part is timed to reach a crest together, a quarter of the note's cycle in (half
            // a millisecond for the press). That shared crest is the tap itself, and it is always
            // the loudest instant, so the cue never seems to arrive late.
            func part(_ frequency: Double, _ amplitude: Double, _ decay: Double) -> Struck.Partial {
                .init(
                    frequency: frequency, amplitude: amplitude, decay: decay,
                    phase: Double.pi / 2 * (1 - frequency / note))
            }
            return .init(
                at: start, gain: gain, attack: attack,
                partials: [
                    part(note, 1.00, 0.0180 * size),
                    part(note * 2.756, 0.40 * brightness, 0.0055 * size),
                    part(note * 5.404, 0.22 * brightness, 0.0024 * size),
                    part(note * 8.933, 0.07 * brightness, 0.0012 * size),
                    part(table, knock, 0.0095),
                ],
                contact: .init(
                    amplitude: 0.42 * brightness, decay: 0.0008, centre: 3_000 * brightness, sharpness: 0.6))
        }
    }

    /// A machined rotary switch: a steel ball dropping into its notch. Dry, small and exact.
    enum Detent {
        /// The ball drops into the notch and settles against the far wall 6 ms later. The two contacts
        /// are too close to hear apart; together they give the click its grain.
        static func press() -> [Float] {
            var s = Hardware(milliseconds: 56)
            s.scrape(at: 0, gain: 0.55, decay: 0.7, centre: 5_200, seed: 0xD37E_0001)
            s.ring(at: 0, gain: 1.0, rise: 0.12, modes: [
                Mode(248, 0.80, decay: 13, glide: 0.25),
                Mode(655, 0.36, decay: 7),
                Mode(1_730, 0.46, decay: 3.8),
                Mode(2_890, 0.40, decay: 2.8),
                Mode(4_610, 0.22, decay: 1.6),
            ])
            s.scrape(at: 6.2, gain: 0.16, decay: 0.5, centre: 4_300, seed: 0xD37E_0002)
            s.ring(at: 6.2, gain: 0.30, rise: 0.15, modes: [
                Mode(655, 0.45, decay: 6),
                Mode(1_910, 0.50, decay: 2.6),
                Mode(3_140, 0.28, decay: 1.6),
            ])
            return s.rendered(peak: 0.59, drive: 1.5)
        }

        /// The ball rolls back out: one rounder contact, lower, with most of the steel gone.
        static func release() -> [Float] {
            var s = Hardware(milliseconds: 52)
            s.scrape(at: 0, gain: 0.26, decay: 0.8, centre: 3_100, seed: 0xD37E_0003)
            s.ring(at: 0, gain: 1.0, rise: 0.30, modes: [
                Mode(205, 0.80, decay: 12, glide: 0.20),
                Mode(540, 0.38, decay: 6.5),
                Mode(1_340, 0.42, decay: 3.6),
                Mode(2_210, 0.24, decay: 2.3),
            ])
            return s.rendered(peak: 0.36, drive: 1.4)
        }

        /// Two notches in one turn: a light one, then a brighter one that holds.
        static func latch() -> [Float] {
            var s = Hardware(milliseconds: 98)
            s.scrape(at: 0, gain: 0.34, decay: 0.6, centre: 5_200, seed: 0xD37E_0004)
            s.ring(at: 0, gain: 0.66, rise: 0.12, modes: [
                Mode(290, 0.60, decay: 8, glide: 0.25),
                Mode(760, 0.45, decay: 5),
                Mode(2_040, 0.42, decay: 2.6),
                Mode(3_380, 0.26, decay: 1.7),
            ])
            s.scrape(at: 41, gain: 0.55, decay: 0.7, centre: 6_400, seed: 0xD37E_0005)
            s.ring(at: 41, gain: 1.0, rise: 0.10, modes: [
                Mode(335, 0.62, decay: 11, glide: 0.20),
                Mode(905, 0.46, decay: 7.5),
                Mode(2_480, 0.46, decay: 4.6),
                Mode(3_970, 0.30, decay: 3.2),
                Mode(6_150, 0.14, decay: 1.6),
            ])
            return s.rendered(peak: 0.44, drive: 1.4)
        }
    }

    /// The transport of a studio tape machine: a solenoid pulls a rubber roller onto the capstan.
    /// Deep, padded and sure of itself.
    enum Transport {
        /// The solenoid pulls in. The pitch falls as the armature closes, and rubber lands 9 ms later.
        static func press() -> [Float] {
            var s = Hardware(milliseconds: 78)
            s.scrape(at: 0, gain: 0.34, decay: 1.1, centre: 2_300, seed: 0x7A9E_0001)
            s.ring(at: 0, gain: 1.0, rise: 0.25, modes: [
                Mode(128, 0.95, decay: 19, glide: 0.75),
                Mode(312, 0.52, decay: 11, glide: 0.30),
                Mode(735, 0.42, decay: 5),
                Mode(1_460, 0.18, decay: 2.4),
            ])
            s.scrape(at: 9, gain: 0.13, decay: 2.6, centre: 900, seed: 0x7A9E_0002)
            s.ring(at: 9, gain: 0.26, rise: 0.8, modes: [
                Mode(226, 0.70, decay: 12),
                Mode(498, 0.45, decay: 6),
            ])
            return s.rendered(peak: 0.58, drive: 1.7)
        }

        /// The solenoid lets go: the roller lifts off, and the felt takes what is left.
        static func release() -> [Float] {
            var s = Hardware(milliseconds: 72)
            s.scrape(at: 0, gain: 0.20, decay: 1.6, centre: 1_350, seed: 0x7A9E_0003)
            s.ring(at: 0, gain: 1.0, rise: 0.45, modes: [
                Mode(108, 0.90, decay: 17, glide: 0.55),
                Mode(262, 0.55, decay: 10, glide: 0.20),
                Mode(590, 0.38, decay: 4.6),
                Mode(1_120, 0.11, decay: 2.2),
            ])
            return s.rendered(peak: 0.43, drive: 1.5)
        }

        /// The same thunk, tighter, and then a steel pawl drops behind the key to hold it down.
        static func latch() -> [Float] {
            var s = Hardware(milliseconds: 124)
            s.scrape(at: 0, gain: 0.26, decay: 1.0, centre: 2_300, seed: 0x7A9E_0004)
            s.ring(at: 0, gain: 0.90, rise: 0.25, modes: [
                Mode(146, 0.90, decay: 13, glide: 0.65),
                Mode(350, 0.50, decay: 8, glide: 0.25),
                Mode(820, 0.32, decay: 4),
            ])
            s.scrape(at: 54, gain: 0.42, decay: 0.8, centre: 4_400, seed: 0x7A9E_0005)
            s.ring(at: 54, gain: 0.80, rise: 0.12, modes: [
                Mode(284, 0.55, decay: 12, glide: 0.20),
                Mode(1_085, 0.50, decay: 7),
                Mode(1_890, 0.42, decay: 4.8),
                Mode(3_260, 0.26, decay: 2.8),
            ])
            return s.rendered(peak: 0.44, drive: 1.5)
        }
    }

    /// Minimal glass-like taps with a clean, frosted transient and small harmonic catches.
    enum FrostTap {
        static func press() -> [Float] {
            Tone.render(duration: 0.072, level: 0.49) { t, noise in
                let attack = Tone.attack(t, milliseconds: 0.65)
                let tick = 0.22 * noise * exp(-t / 0.00125)
                let ping = 0.83 * sin(2 * .pi * 2_760 * t) * exp(-t / 0.026)
                let fifth = 0.34 * sin(2 * .pi * 4_140 * t + 0.12) * exp(-t / 0.018)
                return attack * (tick + ping + fifth)
            }
        }

        static func release() -> [Float] {
            Tone.render(duration: 0.084, level: 0.35) { t, noise in
                let attack = Tone.attack(t, milliseconds: 0.9)
                let tick = 0.12 * noise * exp(-t / 0.0017)
                let ping = 0.84 * sin(2 * .pi * 2_180 * t + 0.10) * exp(-t / 0.031)
                let third = 0.27 * sin(2 * .pi * 3_270 * t) * exp(-t / 0.022)
                return attack * (tick + ping + third)
            }
        }

        static func latch() -> [Float] {
            Tone.render(duration: 0.116, level: 0.50) { t, noise in
                let first = Tone.attack(t, milliseconds: 0.55)
                let secondTime = max(0, t - 0.014)
                let second = Tone.attack(secondTime, milliseconds: 0.55)
                let firstNote = (0.72 * sin(2 * .pi * 2_920 * t) +
                    0.28 * sin(2 * .pi * 4_380 * t + 0.10)) * exp(-t / 0.027)
                let secondNote = (0.68 * sin(2 * .pi * 4_380 * secondTime) +
                    0.25 * sin(2 * .pi * 6_570 * secondTime)) * exp(-secondTime / 0.024)
                let tick = 0.16 * noise * exp(-t / 0.0014)
                return first * firstNote + second * secondNote + first * tick
            }
        }
    }

    /// Soft felt-hammer harmonics, voiced like a very small Rhodes tone without a tail-heavy ring.
    enum FeltHalo {
        static func press() -> [Float] {
            Tone.render(duration: 0.086, level: 0.50) { t, noise in
                let attack = Tone.attack(t, milliseconds: 1.0)
                let felt = 0.10 * noise * exp(-t / 0.0022)
                let fundamental = 0.92 * sin(2 * .pi * 392 * t) * exp(-t / 0.034)
                let octave = 0.43 * sin(2 * .pi * 784 * t + 0.08) * exp(-t / 0.024)
                let fifth = 0.18 * sin(2 * .pi * 1_176 * t) * exp(-t / 0.017)
                return attack * (felt + fundamental + octave + fifth)
            }
        }

        static func release() -> [Float] {
            Tone.render(duration: 0.096, level: 0.36) { t, noise in
                let attack = Tone.attack(t, milliseconds: 1.25)
                let felt = 0.07 * noise * exp(-t / 0.0028)
                let fundamental = 0.92 * sin(2 * .pi * 294 * t + 0.08) * exp(-t / 0.041)
                let octave = 0.34 * sin(2 * .pi * 588 * t) * exp(-t / 0.029)
                let fifth = 0.12 * sin(2 * .pi * 882 * t) * exp(-t / 0.021)
                return attack * (felt + fundamental + octave + fifth)
            }
        }

        static func latch() -> [Float] {
            Tone.render(duration: 0.124, level: 0.51) { t, noise in
                let first = Tone.attack(t, milliseconds: 0.85)
                let secondTime = max(0, t - 0.018)
                let second = Tone.attack(secondTime, milliseconds: 0.85)
                let firstTone = (0.82 * sin(2 * .pi * 440 * t) +
                    0.32 * sin(2 * .pi * 660 * t + 0.06)) * exp(-t / 0.039)
                let secondTone = (0.74 * sin(2 * .pi * 660 * secondTime) +
                    0.27 * sin(2 * .pi * 990 * secondTime)) * exp(-secondTime / 0.032)
                let felt = 0.08 * noise * exp(-t / 0.002)
                return first * firstTone + second * secondTone + first * felt
            }
        }
    }
}

// MARK: - What the packs are made of

extension SoundSynth {
    /// What Shutter and Walnut are made of: a repeatable noise source, a strike built from
    /// ringing partials and a burst of filtered noise, and the finishing every cue goes through.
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

        /// One ringing part of a struck object: a sine that dies away, falling to about a third of
        /// its level every `decay` seconds. `phase`, in radians, is where in its cycle it starts.
        struct Partial: Sendable {
            var frequency: Double
            var amplitude: Double
            var decay: Double
            var phase: Double = 0
        }

        /// The sound of the two surfaces meeting: noise kept to a band around `centre` hertz.
        /// A higher `sharpness` keeps the band narrower. `amplitude` is the burst's loudest sample
        /// on the scale partial amplitudes use, whatever the band.
        struct Contact: Sendable {
            var amplitude: Double
            var decay: Double
            var centre: Double
            var sharpness: Double
        }

        /// One thing hitting another, `at` seconds into the cue. `attack` is how long the partials
        /// take to swell, which is what tells a fingernail from the pad of a finger. Zero is instant,
        /// and only suits partials that start at zero or a strike with none.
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

        /// Mixes a strike into `buffer`. Whatever has not died away by the end of the buffer is cut
        /// there, and `master` fades it out.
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
                    // A hundred decibels down: nothing left to hear, so stop paying for it.
                    if envelope < 1e-5 { break }
                    let swell = strike.attack > 0 ? 1 - exp(-t / strike.attack) : 1
                    buffer[start + i] += level * sin(step * Double(i) + partial.phase) * envelope * swell
                }
            }

            guard let contact = strike.contact, contact.decay > 0, contact.amplitude > 0 else { return }
            let burstLength = min(length, Int(contact.decay * 12 * sampleRate))
            guard burstLength > 0 else { return }
            // A band-pass filter with a peak gain of one (the constant-peak form from the Audio EQ
            // Cookbook), so the band can move without the burst getting louder.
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

        /// Finishes a cue: takes out any standing offset, rounds off the loudest instant, fades the
        /// end to silence and sets the peak to `level`.
        ///
        /// `warmth` is how hard the first instant is pressed into a soft limit, the way tape rounds
        /// off a drum hit. It brings the body of the sound up towards the transient, so a cue can be
        /// as loud as the Classic click without a higher peak. Zero leaves the shape alone.
        static func master(
            _ raw: [Double], level: Double, warmth: Double = 0, fade: Double = 0.008
        ) -> [Float] {
            let count = raw.count
            guard count > 1 else { return [Float](repeating: 0, count: count) }

            // Block anything below about 30 Hz. Each partial starts at zero and swings one way
            // first, which leaves the sum sitting slightly off centre.
            let pole = 1 - 2 * Double.pi * 30 / sampleRate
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

            // A raised-cosine fade that reaches exactly zero on the last sample, so the buffer can
            // end without a pop.
            let fadeLength = min(count - 1, max(1, Int(fade * sampleRate)))
            for n in (count - fadeLength)..<count {
                let remaining = Double(count - 1 - n) / Double(fadeLength)
                shaped[n] *= 0.5 - 0.5 * cos(Double.pi * remaining)
            }

            // Whatever offset is left is spread across the cue under a window that is zero at both
            // ends: far below hearing, and the first and last samples stay where they were.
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

    /// What Detent and Transport are made of: a buffer that parts are struck into. All times are
    /// in milliseconds.
    struct Hardware {
        private static let glideTime = 0.0045
        private var buffer: [Double]

        init(milliseconds: Double) {
            buffer = [Double](repeating: 0, count: Int(sampleRate * milliseconds / 1_000))
        }

        /// Damped resonances, all set off by one contact that takes `rise` ms.
        mutating func ring(at start: Double, gain: Double, rise: Double, modes: [Mode]) {
            let first = Int(sampleRate * start / 1_000)
            for mode in modes {
                let decay = mode.decay / 1_000
                var phase = 0.0
                for n in first..<buffer.count {
                    let t = Double(n - first) / sampleRate
                    let onset = 1 - exp(-t * 1_000 / rise)
                    buffer[n] += gain * mode.gain * onset * exp(-t / decay) * sin(phase)
                    let pitch = mode.frequency * (1 + mode.glide * exp(-t / Self.glideTime))
                    phase += 2 * .pi * pitch / sampleRate
                }
            }
        }

        /// The surfaces touching: a very short burst of noise in a wide band around `centre`.
        mutating func scrape(at start: Double, gain: Double, decay: Double, centre: Double, seed: UInt64) {
            let first = Int(sampleRate * start / 1_000)
            // A state-variable band-pass, which stays stable at any centre below half the sample rate.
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

        /// Rounds the peaks off, removes any offset, fades the tail to silence and sets the level.
        /// `drive` adds the low overtones that let a small speaker suggest a note it cannot play.
        func rendered(peak: Double, drive: Double) -> [Float] {
            let count = buffer.count
            let loudest = max(buffer.reduce(0) { max($0, abs($1)) }, 1e-9)
            let fade = Int(sampleRate * 0.010)
            var out = buffer.enumerated().map { n, value -> Double in
                let left = Double(count - 1 - n) / Double(fade)
                let tail = left < 1 ? 0.5 - 0.5 * cos(.pi * left) : 1
                return tanh(drive * value / loudest) * tail
            }
            // Take the offset out under a window that is zero at both ends, so neither end steps.
            let window = (0..<count).map { n -> Double in
                let s = sin(.pi * Double(n) / Double(count - 1))
                return s * s
            }
            let offset = out.reduce(0, +) / window.reduce(0, +)
            for n in 0..<count { out[n] -= offset * window[n] }
            let top = max(out.reduce(0) { max($0, abs($1)) }, 1e-9)
            return out.map { Float($0 / top * peak) }
        }

        /// SplitMix64, scaled to -1...1.
        private static func noise(_ state: inout UInt64) -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return Double(z >> 11) / Double(UInt64(1) << 53) * 2 - 1
        }
    }

    /// What Frost Tap and Felt Halo are made of: one formula, evaluated a sample at a time.
    enum Tone {
        static func attack(_ t: Double, milliseconds: Double) -> Double {
            1 - exp(-t / (milliseconds * 0.001))
        }

        static func render(
            duration: Double,
            level: Double,
            body: (Double, Double) -> Double
        ) -> [Float] {
            let count = max(1, Int(sampleRate * duration))
            let fadeSamples = max(1, Int(sampleRate * 0.005))
            var seed: UInt64 = 0xD1B5_4A32_9C7E_1085
            var previous = 0.0
            var raw = [Double](repeating: 0, count: count)
            var peak = 0.0
            for index in 0..<count {
                let t = Double(index) / sampleRate
                seed = seed &* 2_862_933_555_777_941_757 &+ 3_037_000_493
                let white = Double(seed >> 11) / Double(UInt64(1) << 53) * 2 - 1
                let differentiated = white - previous
                previous = white
                let value = body(t, differentiated)
                raw[index] = value.isFinite ? value : 0
            }
            // Remove the tiny deterministic bias introduced by the differentiated noise source.
            let dc = raw.reduce(0, +) / Double(count)
            for index in raw.indices {
                raw[index] -= dc
                peak = max(peak, abs(raw[index]))
            }
            guard peak > 0, peak.isFinite else { return raw.map { _ in 0 } }
            return raw.enumerated().map { index, value in
                let fadeDenominator = Double(max(1, fadeSamples - 1))
                let tail = index >= count - fadeSamples
                    ? Double(count - 1 - index) / fadeDenominator
                    : 1.0
                let output = value / peak * level * tail
                return Float(output.isFinite ? output : 0)
            }
        }
    }
}
