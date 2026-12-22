import Foundation

// Whisper-to-Text: notices that someone is whispering, in bed or in a quiet room, and says
// how much louder to make them, how low the voice gate may go and how much longer to wait
// after the last sound. Fed one buffer at a time; the audio itself is never kept.

/// What one audio buffer sounded like.
public struct YapWhisperAudioFrame: Equatable, Sendable {
    /// Root mean square level, dB relative to full scale.
    public var rmsDBFS: Double
    /// Zero crossings per second. Voiced speech sits around 500–2,500; a whisper is breath
    /// noise and sits well above. Per second, so it means the same at any sample rate.
    public var zeroCrossingsPerSecond: Double
    /// How periodic the sound is, 0…1: the vocal cords' hum. A whisper has none. `nil` when
    /// it was not measured.
    public var voicing: Double?
    /// The level of the room with nobody talking. `nil` lets the detector work it out.
    public var ambientNoiseFloorDBFS: Double?
    /// The phone is held to the mouth, or a headset microphone is in use.
    public var isCloseMic: Bool
    public var duration: TimeInterval

    public init(
        rmsDBFS: Double,
        zeroCrossingsPerSecond: Double,
        voicing: Double? = nil,
        ambientNoiseFloorDBFS: Double? = nil,
        isCloseMic: Bool = false,
        duration: TimeInterval
    ) {
        self.rmsDBFS = rmsDBFS
        self.zeroCrossingsPerSecond = zeroCrossingsPerSecond
        self.voicing = voicing
        self.ambientNoiseFloorDBFS = ambientNoiseFloorDBFS
        self.isCloseMic = isCloseMic
        self.duration = duration
    }

    /// Measures mono samples in -1…1. `nil` for an empty buffer or an impossible rate.
    public init?(
        samples: [Float],
        sampleRate: Double,
        ambientNoiseFloorDBFS: Double? = nil,
        isCloseMic: Bool = false
    ) {
        guard samples.count > 1, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let count = Double(samples.count)
        // A microphone's constant offset would hide every crossing.
        let mean = samples.reduce(0) { $0 + Double($1) } / count
        var energy = 0.0
        var crossings = 0
        var previous = Double(samples[0]) - mean
        for sample in samples {
            let value = Double(sample) - mean
            energy += value * value
            if (value >= 0) != (previous >= 0) { crossings += 1 }
            previous = value
        }
        guard energy.isFinite else { return nil }
        let duration = count / sampleRate
        self.init(
            rmsDBFS: 10 * log10(max(energy / count, 1e-12)),
            zeroCrossingsPerSecond: Double(crossings) / duration,
            voicing: Self.voicing(samples, mean: mean, sampleRate: sampleRate),
            ambientNoiseFloorDBFS: ambientNoiseFloorDBFS,
            isCloseMic: isCloseMic,
            duration: duration
        )
    }

    /// The strongest normalized autocorrelation at a pitch between 70 and 400 Hz. `nil` when
    /// the buffer is too short to hold two periods of the lowest.
    private static func voicing(_ samples: [Float], mean: Double, sampleRate: Double) -> Double? {
        // Pitch needs no more than about 8 kHz. Averaging down keeps a 48 kHz buffer cheap.
        let step = max(1, Int(sampleRate / 8_000))
        let rate = sampleRate / Double(step)
        let reduced = stride(from: 0, to: samples.count - step + 1, by: step).map { start in
            samples[start..<(start + step)].reduce(0) { $0 + Double($1) } / Double(step) - mean
        }
        let shortest = max(1, Int(rate / 400))
        let longest = Int(rate / 70)
        guard shortest < longest, reduced.count >= longest * 2 else { return nil }
        var best = 0.0
        for lag in shortest...longest {
            var product = 0.0, first = 0.0, second = 0.0
            for index in 0..<(reduced.count - lag) {
                let a = reduced[index], b = reduced[index + lag]
                product += a * b
                first += a * a
                second += b * b
            }
            let scale = (first * second).squareRoot()
            if scale > 1e-12 { best = max(best, product / scale) }
        }
        return min(1, best)
    }
}

/// How to treat the audio right now.
public struct YapWhisperAudioProfile: Equatable, Sendable {
    public var isWhisperDetected: Bool
    /// Gain to add before the recognizer hears it, 0…14 dB.
    public var gainBoostDB: Double
    /// The level the voice gate should open at.
    public var vadFloorDB: Double
    /// Stretches the wait after the last sound: a whispered sentence trails off below the
    /// gate before it is over.
    public var releaseTailMultiplier: Double

    public init(isWhisperDetected: Bool, gainBoostDB: Double, vadFloorDB: Double, releaseTailMultiplier: Double) {
        self.isWhisperDetected = isWhisperDetected
        self.gainBoostDB = gainBoostDB
        self.vadFloorDB = vadFloorDB
        self.releaseTailMultiplier = releaseTailMultiplier
    }

    /// Ordinary speech: nothing is changed.
    public static let normal = YapWhisperAudioProfile(
        isWhisperDetected: false,
        gainBoostDB: 0,
        vadFloorDB: YapWhisperModeDetector.normalVADFloorDB,
        releaseTailMultiplier: 1
    )
}

/// Tells whispering from speaking softly, from an "s" and from a fan.
///
/// A whisper is quiet, but so is a soft voice; what sets it apart is that the vocal cords
/// are still, so it is all breath noise. An "s" is breath noise too, but over in a moment,
/// and a fan is breath noise that never pauses. So each buffer gets a score for being quiet
/// *and* unvoiced, the score has to hold up for longer than any consonant before whisper
/// mode starts, and only a run of real voice ends it. Pauses count as neither.
public struct YapWhisperModeDetector: Equatable, Sendable {
    public static let maximumGainDB = 14.0
    /// `YapAdaptiveNoiseGate.minimumThreshold`, about -44 dBFS.
    public static let normalVADFloorDB = 20 * log10(YapAdaptiveNoiseGate.minimumThreshold)
    /// The gate never goes below this, however quiet the room is.
    public static let minimumVADFloorDB = -58.0
    public static let whisperReleaseTailMultiplier = 1.25
    /// A whole sentence can have pauses this long in it without dropping out of whisper mode.
    public static let pauseHold: TimeInterval = 4

    static let enterEvidence = 0.7
    static let exitEvidence = 0.25
    /// Sound has to be this far above the room to be a voice at all.
    static let activityMarginDB = 4.0
    /// The gate stays this far above the room, so the room alone never opens it.
    static let vadMarginDB = 5.0
    /// The level a whisper is brought up to, and the level the room must stay under.
    static let targetSpeechDB = -26.0
    static let loudestBoostedRoomDB = -38.0

    public private(set) var profile = YapWhisperAudioProfile.normal
    /// 0…1: how sure the detector is that this is a whisper.
    public private(set) var evidence = 0.0

    private var estimatedFloorDB = -60.0
    private var whisperLevelDB: Double?
    private var quietFor: TimeInterval = 0

    // Speech rises and falls with every syllable. These follow the level's swings, so that
    // a steady hiss can be told from a voice when nobody supplied the room's level.
    private var swingExtremeDB: Double?
    private var isFalling = false
    private var sinceSwing = TimeInterval.infinity
    private static let swingDB = 5.0
    private static let swingMemory: TimeInterval = 1.2

    public init() {}

    /// Back to ordinary speech, for the start of a new dictation.
    public mutating func reset() {
        self = YapWhisperModeDetector()
    }

    /// Takes one buffer and returns how to treat the audio from here on.
    @discardableResult
    public mutating func ingest(_ frame: YapWhisperAudioFrame) -> YapWhisperAudioProfile {
        // Not even -infinity: `YapWhisperAudioFrame(samples:)` gives silence a real level.
        guard frame.rmsDBFS.isFinite,
              frame.zeroCrossingsPerSecond.isFinite,
              frame.duration.isFinite, frame.duration > 0 else { return profile }
        let level = min(0, max(-120, frame.rmsDBFS))
        // One late, long buffer must not decide everything by itself.
        let duration = min(frame.duration, 0.25)

        followSwings(level, duration: duration)
        let suppliedFloor = frame.ambientNoiseFloorDBFS.flatMap { $0.isFinite ? min(0, max(-120, $0)) : nil }
        if suppliedFloor == nil { followRoom(level, duration: duration) }
        let floor = suppliedFloor ?? estimatedFloorDB

        if level > floor + Self.activityMarginDB {
            quietFor = 0
            let isVoiceLike = suppliedFloor != nil || sinceSwing < Self.swingMemory
            let score = isVoiceLike ? Self.score(frame, level: level, floor: floor) : 0
            let settling = profile.isWhisperDetected && score < evidence ? 0.5 : 0.35
            evidence += (score - evidence) * Self.blend(duration, settling)
            if score > 0.5 {
                let previous = whisperLevelDB ?? level
                whisperLevelDB = previous + (level - previous) * Self.blend(duration, 0.4)
            }
        } else {
            quietFor += duration
            if quietFor > Self.pauseHold { evidence = 0 }
        }

        if profile.isWhisperDetected {
            profile.isWhisperDetected = evidence > Self.exitEvidence
        } else {
            profile.isWhisperDetected = evidence >= Self.enterEvidence
        }
        if !profile.isWhisperDetected, evidence < Self.exitEvidence { whisperLevelDB = nil }
        updateProfile(floor: floor, duration: duration)
        return profile
    }

    // MARK: One buffer

    /// 0…1: quiet, unvoiced and in a room quiet enough to whisper in.
    static func score(_ frame: YapWhisperAudioFrame, level: Double, floor: Double) -> Double {
        // Close to the mouth, a whisper is louder and stands further out of the room.
        let nearness = frame.isCloseMic ? 5.0 : 0
        let quiet = ramp(level, zeroAt: -26 + nearness, oneAt: -36 + nearness)
        let room = ramp(floor, zeroAt: -36 + nearness, oneAt: -42 + nearness)
        var breath = ramp(frame.zeroCrossingsPerSecond, zeroAt: 2_200, oneAt: 3_600)
        if let voicing = frame.voicing, voicing.isFinite {
            // The hum decides. A bright voice can cross zero as often as a whisper does.
            breath = min(ramp(voicing, zeroAt: 0.6, oneAt: 0.4), 0.4 + 0.6 * breath)
        }
        return quiet * room * breath
    }

    private static func ramp(_ value: Double, zeroAt: Double, oneAt: Double) -> Double {
        min(1, max(0, (value - zeroAt) / (oneAt - zeroAt)))
    }

    /// How far to move toward a new value in `duration`, for a given time constant.
    private static func blend(_ duration: TimeInterval, _ timeConstant: TimeInterval) -> Double {
        1 - exp(-duration / timeConstant)
    }

    // MARK: The room

    private mutating func followSwings(_ level: Double, duration: TimeInterval) {
        sinceSwing += duration
        guard let extreme = swingExtremeDB else {
            swingExtremeDB = level
            return
        }
        if isFalling {
            swingExtremeDB = min(extreme, level)
            if level > extreme + Self.swingDB {
                isFalling = false
                swingExtremeDB = level
            }
        } else {
            swingExtremeDB = max(extreme, level)
            if level < extreme - Self.swingDB {
                isFalling = true
                swingExtremeDB = level
                sinceSwing = 0
            }
        }
    }

    private mutating func followRoom(_ level: Double, duration: TimeInterval) {
        if level < estimatedFloorDB {
            estimatedFloorDB += (level - estimatedFloorDB) * Self.blend(duration, 0.25)
        } else if sinceSwing >= Self.swingMemory {
            // Nothing has moved for a while: this is the room.
            estimatedFloorDB += (level - estimatedFloorDB) * Self.blend(duration, 0.5)
        } else {
            estimatedFloorDB = min(level, estimatedFloorDB + duration)
        }
    }

    // MARK: The result

    private mutating func updateProfile(floor: Double, duration: TimeInterval) {
        var gain = 0.0
        var gate = Self.normalVADFloorDB
        if profile.isWhisperDetected {
            let wanted = Self.targetSpeechDB - (whisperLevelDB ?? Self.targetSpeechDB)
            // Louder is no use once it is the room that is being made louder.
            let allowed = Self.loudestBoostedRoomDB - floor
            gain = min(Self.maximumGainDB, max(0, min(wanted, allowed)))
            gate = min(gate, max(Self.minimumVADFloorDB, floor + Self.vadMarginDB))
        }
        profile.gainBoostDB = min(Self.maximumGainDB, max(0, Self.glide(profile.gainBoostDB, to: gain, duration)))
        profile.vadFloorDB = Self.glide(profile.vadFloorDB, to: gate, duration)
        profile.releaseTailMultiplier = profile.isWhisperDetected ? Self.whisperReleaseTailMultiplier : 1
    }

    /// Moves smoothly, so a change of gain is never heard as a click.
    private static func glide(_ value: Double, to target: Double, _ duration: TimeInterval) -> Double {
        let next = value + (target - value) * blend(duration, 0.2)
        return abs(next - target) < 0.01 ? target : next
    }
}
