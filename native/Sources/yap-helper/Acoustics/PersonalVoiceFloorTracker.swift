import Foundation

/// Learns how loudly this person talks, so quiet speech starts a take and moves the meters.
///
/// Keeps two running levels of their speech: `quietDB`, which about one in seven of their spoken
/// moments falls below, and `typicalDB`, the middle. Both come from moments already heard as
/// speech, so silence never drags them down.
///
/// A plain value of a few numbers: `observe` never allocates, locks or loops.
struct PersonalVoiceFloorTracker: Codable, Equatable, Sendable {
    static let floorRange: ClosedRange<Float> = -46 ... -16
    /// Before anything is learned: ordinary desk speech, a little on the quiet side.
    static let seedQuietDB: Float = -38
    static let seedTypicalDB: Float = -30

    private(set) var quietDB: Float = seedQuietDB
    private(set) var typicalDB: Float = seedTypicalDB
    /// Seconds of speech learned from, capped: it only decides how fast to move.
    private(set) var learnedSeconds: Float = 0

    /// The quiet end of this person's speech, always within `floorRange`.
    var floorDB: Float { min(Self.floorRange.upperBound, max(Self.floorRange.lowerBound, quietDB)) }

    /// Takes in one moment (about 20 ms) that was judged to be speech.
    mutating func observe(speechRMS rms: Float, seconds: Float) {
        guard rms.isFinite, rms > 0, seconds.isFinite, seconds > 0 else { return }
        let db = min(-3, max(-60, 20 * log10f(rms)))
        // Up to 60 dB per second of speech at first, settling to 3.
        let step = min(seconds, 0.1) * max(3, 60 / (1 + learnedSeconds * 1.5))
        quietDB += db > quietDB ? step * 0.15 : -step * 0.85
        typicalDB += db > typicalDB ? step * 0.5 : -step * 0.5
        quietDB = min(-10, max(-52, quietDB))
        typicalDB = min(-6, max(quietDB, typicalDB))
        learnedSeconds = min(600, learnedSeconds + min(seconds, 0.1))
    }

    /// The level above which sound counts as this person talking. Never above `standard` (the
    /// threshold without personalisation), and never less than 6 dB above the room.
    func onsetThreshold(standard: Float, noiseRMS: Float) -> Float {
        guard standard.isFinite else { return standard }
        let personal = powf(10, (floorDB - 6) / 20)
        let room = noiseRMS.isFinite && noiseRMS > 0 ? noiseRMS * 2 : 0
        return min(standard, max(personal, room))
    }

    /// How much to turn a meter up so ordinary speech reads near the middle, `1...5`. Fades back to
    /// 1 as the level drops towards the room or below this person's quietest speech, so an empty
    /// room stays still.
    func meterGain(rms: Float, noiseRMS: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 1 }
        let db = 20 * log10f(rms)
        let noiseDB: Float = noiseRMS.isFinite && noiseRMS > 0 ? 20 * log10f(noiseRMS) : -70
        let gate = max(noiseDB + 4, floorDB - 10)
        let open = min(1, max(0, (db - gate) / 6))
        let full = min(5, max(1, 0.4 / (Self.meterScale * powf(10, typicalDB / 20))))
        return 1 + (full - 1) * open
    }

    /// `0...1` for a level meter.
    func meterLevel(rms: Float, noiseRMS: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        return min(1, rms * Self.meterScale * meterGain(rms: rms, noiseRMS: noiseRMS))
    }

    /// What Yap's meters have always multiplied RMS by.
    static let meterScale: Float = 8
}

/// A room level that drops at once and creeps up, for callers with no noise estimate of their own.
struct RoomLevelTracker: Equatable, Sendable {
    private(set) var rms: Float = .infinity

    mutating func observe(rms level: Float, seconds: Float) {
        guard level.isFinite, level > 0, seconds > 0 else { return }
        // Up 1 dB a second.
        rms = min(level, rms.isFinite ? rms * powf(10, min(seconds, 1) / 20) : level)
    }
}

/// Remembers the learned levels between launches: a handful of decibel figures, no audio.
/// Kept apart per use, because a desk mic and a room do not hear the same person equally loudly.
enum PersonalVoiceFloorStore {
    enum Use: String { case dictation, meeting, ambient }

    static func load(
        _ use: Use, from defaults: UserDefaults = .standard,
        underTest: Bool = TestDataGuard.isRunningUnderXCTest
    ) -> PersonalVoiceFloorTracker {
        guard !(underTest && defaults === UserDefaults.standard),
              let data = defaults.data(forKey: key(use)),
              let saved = try? JSONDecoder().decode(PersonalVoiceFloorTracker.self, from: data),
              saved.quietDB.isFinite, saved.typicalDB.isFinite, saved.learnedSeconds.isFinite
        else { return PersonalVoiceFloorTracker() }
        return saved
    }

    static func save(
        _ tracker: PersonalVoiceFloorTracker, _ use: Use, to defaults: UserDefaults = .standard,
        underTest: Bool = TestDataGuard.isRunningUnderXCTest
    ) {
        guard !(underTest && defaults === UserDefaults.standard), tracker.learnedSeconds > 2,
              let data = try? JSONEncoder().encode(tracker) else { return }
        defaults.set(data, forKey: key(use))
    }

    private static func key(_ use: Use) -> String { "yap.acoustics.voiceFloor.\(use.rawValue)" }
}
