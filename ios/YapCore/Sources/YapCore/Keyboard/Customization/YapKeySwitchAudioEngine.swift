import CoreGraphics
import Foundation

// The sound and the feel of the keys, made from Yap's sound packs. This works out the
// samples and how loud, how strong and how often; the keyboard plays them.

// MARK: - The mixer

/// The parts of the deck that sound different.
public enum YapKeyZone: String, CaseIterable, Codable, Sendable {
    case alphas
    case space
    case `return`
    case delete
    case modifiers

    public init(role: YapKeyRole) {
        switch role {
        case .character: self = .alphas
        case .space: self = .space
        case .return: self = .return
        case .delete: self = .delete
        case .shift, .layerToggle, .globe, .mic, .blank: self = .modifiers
        }
    }
}

public struct YapKeyZoneMix: Codable, Equatable, Hashable, Sendable {
    public static let gainRange = 0.0...1.5
    public static let pitchRange = 0.5...2.0

    /// 1 is the pack as it is.
    public var gain: Double
    /// 1 is the pack's own pitch, 2 an octave up.
    public var pitch: Double

    public init(gain: Double = 1, pitch: Double = 1) {
        self.gain = YapBounds.clamp(gain, to: Self.gainRange, or: 1)
        self.pitch = YapBounds.clamp(pitch, to: Self.pitchRange, or: 1)
    }

    private enum CodingKeys: String, CodingKey {
        case gain, pitch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(gain: c.value(.gain, or: 1), pitch: c.value(.pitch, or: 1))
    }
}

/// A strip for each zone. A long key is lower than a short one, as on a real keyboard.
public struct YapKeyZoneMixer: Codable, Equatable, Sendable {
    public var alphas: YapKeyZoneMix
    public var space: YapKeyZoneMix
    public var `return`: YapKeyZoneMix
    public var delete: YapKeyZoneMix
    public var modifiers: YapKeyZoneMix

    public init(
        alphas: YapKeyZoneMix = YapKeyZoneMix(),
        space: YapKeyZoneMix = YapKeyZoneMix(gain: 1.1, pitch: 0.8),
        return returnKey: YapKeyZoneMix = YapKeyZoneMix(gain: 1.05, pitch: 0.88),
        delete: YapKeyZoneMix = YapKeyZoneMix(gain: 0.9, pitch: 1.08),
        modifiers: YapKeyZoneMix = YapKeyZoneMix(gain: 0.8, pitch: 0.94)
    ) {
        self.alphas = alphas
        self.space = space
        self.return = returnKey
        self.delete = delete
        self.modifiers = modifiers
    }

    private enum CodingKeys: String, CodingKey {
        case alphas, space, `return`, delete, modifiers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = YapKeyZoneMixer()
        self.init(
            alphas: c.value(.alphas, or: d.alphas), space: c.value(.space, or: d.space),
            return: c.value(.return, or: d.return), delete: c.value(.delete, or: d.delete),
            modifiers: c.value(.modifiers, or: d.modifiers)
        )
    }

    public subscript(zone: YapKeyZone) -> YapKeyZoneMix {
        get {
            switch zone {
            case .alphas: return alphas
            case .space: return space
            case .return: return self.return
            case .delete: return delete
            case .modifiers: return modifiers
            }
        }
        set {
            switch zone {
            case .alphas: alphas = newValue
            case .space: space = newValue
            case .return: self.return = newValue
            case .delete: delete = newValue
            case .modifiers: modifiers = newValue
            }
        }
    }
}

public struct YapKeySwitchVoiceConfig: Codable, Equatable, Sendable {
    public static let `default` = YapKeySwitchVoiceConfig()

    /// Off, the keys have the system's own click.
    public var isEnabled: Bool
    /// `nil` is the pack chosen for the rest of Yap.
    public var pack: YapSoundPack?
    public var volume: Double
    public var mixer: YapKeyZoneMixer
    /// Each key a little off the last, as no two presses are the same.
    public var humanizesPitch: Bool
    /// A key on the left is heard on the left.
    public var pansStereo: Bool
    /// A quieter sound as the key comes up.
    public var playsUpStroke: Bool
    public var headphonesOnly: Bool
    /// Silent while a meeting is recorded or Ambient listens.
    public var hushesWhileRecording: Bool
    /// Held Delete ticks faster and higher: `YapDeleteGeiger`.
    public var deleteGeiger: Bool
    /// Softer through steady typing: `YapFlowFade`.
    public var flowFade: Bool
    /// Haptics follow how hard a key seems to be hit: `YapStrikeProxy`.
    public var strikeProxy: Bool

    public init(
        isEnabled: Bool = false,
        pack: YapSoundPack? = nil,
        volume: Double = 0.6,
        mixer: YapKeyZoneMixer = YapKeyZoneMixer(),
        humanizesPitch: Bool = true,
        pansStereo: Bool = true,
        playsUpStroke: Bool = true,
        headphonesOnly: Bool = false,
        hushesWhileRecording: Bool = true,
        deleteGeiger: Bool = false,
        flowFade: Bool = false,
        strikeProxy: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.pack = pack
        self.volume = YapBounds.clamp(volume, to: 0...1, or: 0.6)
        self.mixer = mixer
        self.humanizesPitch = humanizesPitch
        self.pansStereo = pansStereo
        self.playsUpStroke = playsUpStroke
        self.headphonesOnly = headphonesOnly
        self.hushesWhileRecording = hushesWhileRecording
        self.deleteGeiger = deleteGeiger
        self.flowFade = flowFade
        self.strikeProxy = strikeProxy
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, pack, volume, mixer, humanizesPitch, pansStereo, playsUpStroke, headphonesOnly
        case hushesWhileRecording, deleteGeiger, flowFade, strikeProxy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.init(
            isEnabled: c.value(.isEnabled, or: d.isEnabled),
            pack: c.value(.pack, or: d.pack),
            volume: c.value(.volume, or: d.volume),
            mixer: c.value(.mixer, or: d.mixer),
            humanizesPitch: c.value(.humanizesPitch, or: d.humanizesPitch),
            pansStereo: c.value(.pansStereo, or: d.pansStereo),
            playsUpStroke: c.value(.playsUpStroke, or: d.playsUpStroke),
            headphonesOnly: c.value(.headphonesOnly, or: d.headphonesOnly),
            hushesWhileRecording: c.value(.hushesWhileRecording, or: d.hushesWhileRecording),
            deleteGeiger: c.value(.deleteGeiger, or: d.deleteGeiger),
            flowFade: c.value(.flowFade, or: d.flowFade),
            strikeProxy: c.value(.strikeProxy, or: d.strikeProxy)
        )
    }
}

// MARK: - Whether to sound at all

public enum YapKeySoundGate {
    /// What the iPhone is doing just now.
    public struct Conditions: Equatable, Sendable {
        public var isRecordingMeeting: Bool
        public var isAmbientListening: Bool
        /// A dictation has the microphone. The keys are never heard in one, whatever is set.
        public var isDictating: Bool
        public var isOnHeadphones: Bool

        public init(
            isRecordingMeeting: Bool = false, isAmbientListening: Bool = false, isDictating: Bool = false,
            isOnHeadphones: Bool = false
        ) {
            self.isRecordingMeeting = isRecordingMeeting
            self.isAmbientListening = isAmbientListening
            self.isDictating = isDictating
            self.isOnHeadphones = isOnHeadphones
        }
    }

    public static func isAudible(_ config: YapKeySwitchVoiceConfig, in conditions: Conditions) -> Bool {
        guard config.isEnabled, config.volume > 0, !conditions.isDictating else { return false }
        if config.hushesWhileRecording, conditions.isRecordingMeeting || conditions.isAmbientListening { return false }
        return conditions.isOnHeadphones || !config.headphonesOnly
    }
}

// MARK: - The sound

public enum YapKeyStroke: String, CaseIterable, Sendable {
    case down
    case up
}

/// One stroke, ready to play. Both channels are as long as each other.
public struct YapKeySwitchSound: Equatable, Sendable {
    public var left: [Float]
    public var right: [Float]
    public static let sampleRate = SoundSynth.sampleRate

    public var duration: TimeInterval { Double(left.count) / Self.sampleRate }
}

/// Makes the strokes of the chosen pack, and keeps the ones it has made.
///
/// The strokes are `YapSoundPack.keySamples`, at the zone's own pitch.
/// The first of a kind takes a millisecond or so to work out, so call `prepare` when the
/// keyboard appears. Safe from any thread.
public final class YapKeySwitchAudioEngine: @unchecked Sendable {
    /// How many cents a key may be off, either way, and in how many steps.
    static let humanCents = 28.0
    static let humanSteps = 5
    /// A pan is never hard over: the other ear still hears the key.
    static let panWidth = 0.7
    static let upStrokeGain = 0.45
    private static let ceiling: Float = 0.94

    private struct Key: Hashable {
        var pack: YapSoundPack
        var stroke: YapKeyStroke
        /// In cents, so nearly equal pitches are one entry.
        var cents: Int
    }

    private let lock = NSLock()
    private var made: [Key: [Float]] = [:]
    private var noise: SoundSynth.Struck.Noise
    /// Five zones, five steps and two strokes of one pack, and a little over.
    private static let capacity = 64

    public init(seed: UInt64 = 0x59_4150) {
        noise = SoundSynth.Struck.Noise(seed: seed)
    }

    /// Makes the strokes of `pack` before they are needed.
    public func prepare(pack: YapSoundPack, config: YapKeySwitchVoiceConfig = .default) {
        for zone in YapKeyZone.allCases {
            for stroke in YapKeyStroke.allCases where stroke == .down || config.playsUpStroke {
                for step in config.humanizesPitch ? Array(0..<Self.humanSteps) : [Self.humanSteps / 2] {
                    _ = samples(pack: pack, stroke: stroke, cents: Self.cents(config.mixer[zone].pitch, step: step))
                }
            }
        }
    }

    /// Forgets what was made, as on a memory warning.
    public func purge() {
        lock.lock()
        made.removeAll()
        lock.unlock()
    }

    /// The sound of one stroke. `nil` for one that is silent.
    ///
    /// - Parameters:
    ///   - x: where the key is across the deck, -1 at the left to 1 at the right.
    ///   - level: how loud besides what is set: `YapFlowFade.level`, or a strike's.
    ///   - pitchFactor: on top of the zone's: `YapDeleteGeiger.Tick.pitch`.
    public func sound(
        zone: YapKeyZone, stroke: YapKeyStroke, pack: YapSoundPack, config: YapKeySwitchVoiceConfig,
        x: Double = 0, level: Double = 1, pitchFactor: Double = 1
    ) -> YapKeySwitchSound? {
        guard stroke == .down || config.playsUpStroke else { return nil }
        let mix = config.mixer[zone]
        let gain = config.volume * mix.gain * YapBounds.clamp(level, to: 0...1, or: 1)
            * (stroke == .up ? Self.upStrokeGain : 1)
        guard gain > 0 else { return nil }

        let step: Int
        if config.humanizesPitch {
            lock.lock()
            step = min(Int((noise.next() + 1) / 2 * Double(Self.humanSteps)), Self.humanSteps - 1)
            lock.unlock()
        } else {
            step = Self.humanSteps / 2
        }
        let pitch = mix.pitch * YapBounds.clamp(pitchFactor, to: 0.5...2, or: 1)
        let mono = samples(pack: pack, stroke: stroke, cents: Self.cents(pitch, step: step))
        let pan = Self.pan(x: config.pansStereo ? x : 0)
        func channel(_ side: Double) -> [Float] {
            let scale = Float(gain * side)
            return mono.map { min(max($0 * scale, -Self.ceiling), Self.ceiling) }
        }
        return YapKeySwitchSound(left: channel(pan.left), right: channel(pan.right))
    }

    /// Equal power, and 1 in both ears for a key in the middle.
    static func pan(x: Double) -> (left: Double, right: Double) {
        let position = YapBounds.clamp(x, to: -1...1, or: 0) * panWidth
        let angle = (position + 1) * .pi / 4
        return (cos(angle) * 2.0.squareRoot(), sin(angle) * 2.0.squareRoot())
    }

    /// Where `key` is across its deck, -1 to 1.
    public static func panPosition(of key: YapKeySpec, in snapshot: YapKeyLayoutSnapshot) -> Double {
        guard snapshot.size.width > 0 else { return 0 }
        return YapBounds.clamp(Double(key.visualFrame.midX / snapshot.size.width) * 2 - 1, to: -1...1, or: 0)
    }

    private static func cents(_ pitch: Double, step: Int) -> Int {
        let middle = Double(humanSteps / 2)
        return Int((1_200 * log2(pitch) + (Double(step) - middle) / middle * humanCents).rounded())
    }

    private func samples(pack: YapSoundPack, stroke: YapKeyStroke, cents: Int) -> [Float] {
        let key = Key(pack: pack, stroke: stroke, cents: cents)
        lock.lock()
        let known = made[key]
        lock.unlock()
        if let known { return known }
        let sound = Self.resampled(
            pack.keySamples(for: stroke), by: pow(2, Double(cents) / 1_200)
        )
        lock.lock()
        // Another pack, or another mix: start over rather than keep what is no longer played.
        if made.count >= Self.capacity { made.removeAll() }
        made[key] = sound
        lock.unlock()
        return sound
    }

    /// The samples played `rate` times as fast, which is as many times higher and shorter.
    static func resampled(_ samples: [Float], by rate: Double) -> [Float] {
        guard samples.count > 1, rate.isFinite, rate > 0, rate != 1 else { return samples }
        let count = max(Int(Double(samples.count - 1) / rate) + 1, 1)
        return (0..<count).map { index in
            let place = Double(index) * rate
            let low = min(Int(place), samples.count - 1)
            let high = min(low + 1, samples.count - 1)
            return samples[low] + (samples[high] - samples[low]) * Float(place - Double(low))
        }
    }
}

// MARK: - Delete Geiger

/// The ticks of a held Delete: slow at first, then faster and higher, as a counter carried
/// toward something.
public struct YapDeleteGeiger: Equatable, Sendable {
    /// Between two ticks at first, and at the fastest.
    public static let slowest: TimeInterval = 0.12
    public static let fastest: TimeInterval = 0.028
    /// How long it takes to get there.
    public static let ramp: TimeInterval = 2.4
    public static let highestPitch = 1.6

    public struct Tick: Equatable, Sendable {
        /// Seconds since Delete went down.
        public var time: TimeInterval
        public var pitch: Double
        public var level: Double
    }

    private static func progress(_ held: TimeInterval) -> Double {
        YapBounds.clamp(held / ramp, to: 0...1, or: 0)
    }

    /// Between the tick at `held` and the next. The rate grows evenly, not the time between.
    public static func interval(held: TimeInterval) -> TimeInterval {
        let rate = 1 / slowest + (1 / fastest - 1 / slowest) * progress(held)
        return 1 / rate
    }

    public static func tick(at held: TimeInterval) -> Tick {
        let t = progress(held)
        return Tick(time: max(held, 0), pitch: 1 + (highestPitch - 1) * t, level: 0.7 + 0.3 * t)
    }

    private var next: TimeInterval = 0

    public init() {}

    /// The ticks due since the last call. Call it with how long Delete has been down; after a
    /// long gap only the last few are given, not a burst of everything missed.
    public mutating func due(held: TimeInterval) -> [Tick] {
        guard held.isFinite else { return [] }
        var ticks: [Tick] = []
        next = max(next, held - 0.25)
        while next <= held {
            ticks.append(Self.tick(at: next))
            next += Self.interval(held: next)
        }
        return ticks
    }
}

// MARK: - Flow fade

/// Feedback that steps back while the typing is steady, and returns the moment it is not.
public struct YapFlowFade: Equatable, Sendable {
    /// Where it settles in full flow.
    public static let quietest = 0.35
    /// Steady is this fast, and this even: the spread of the gaps over their mean.
    static let flowInterval: TimeInterval = 0.26
    static let flowSpread = 0.45
    static let keysToTell = 6
    /// A gap this long is a stumble or a thought.
    static let pause: TimeInterval = 0.7
    static let fadePerKey = 0.07

    public private(set) var level = 1.0
    private var gaps: [TimeInterval] = []
    private var lastKey: TimeInterval?

    public init() {}

    /// - Parameter isCorrection: Delete, or a word put back.
    /// - Returns: how strong this key's own feedback is, from `quietest` to 1.
    @discardableResult
    public mutating func keyPressed(at now: TimeInterval, isCorrection: Bool = false) -> Double {
        defer { lastKey = now }
        guard let lastKey, now.isFinite else { return level }
        let gap = now - lastKey
        guard !isCorrection, gap >= 0, gap <= Self.pause else {
            gaps = []
            level = 1
            return level
        }
        gaps.append(gap)
        if gaps.count > Self.keysToTell { gaps.removeFirst() }
        guard gaps.count == Self.keysToTell else { return level }
        let mean = gaps.reduce(0, +) / Double(gaps.count)
        let spread = (gaps.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(gaps.count)).squareRoot()
        let isFlowing = mean <= Self.flowInterval && spread <= mean * Self.flowSpread
        level = isFlowing ? max(level - Self.fadePerKey, Self.quietest) : min(level + 2 * Self.fadePerKey, 1)
        return level
    }

    public mutating func reset() {
        self = YapFlowFade()
    }
}

// MARK: - Strike proxy

/// How hard a key was hit, guessed from what the screen does tell: a harder tap flattens the
/// fingertip more and is over sooner.
public enum YapStrikeProxy {
    static let radiusRange = 6.0...22.0
    static let dwellRange = 0.04...0.18
    public static let intensityRange = 0.35...1.0

    /// - Parameters:
    ///   - majorRadius: `UITouch.majorRadius`, in points.
    ///   - dwell: how long the finger was down. `nil` as it lands, before that is known.
    /// - Returns: a haptic intensity from 0.35 to 1.
    public static func intensity(majorRadius: Double, dwell: TimeInterval? = nil) -> Double {
        func share(_ value: Double, _ range: ClosedRange<Double>, or fallback: Double) -> Double {
            let held = YapBounds.clamp(value, to: range, or: fallback)
            return (held - range.lowerBound) / (range.upperBound - range.lowerBound)
        }
        let size = share(majorRadius, radiusRange, or: 14)
        let strength = dwell.map { 0.65 * size + 0.35 * (1 - share($0, dwellRange, or: 0.11)) } ?? size
        return intensityRange.lowerBound + (intensityRange.upperBound - intensityRange.lowerBound) * strength
    }
}
