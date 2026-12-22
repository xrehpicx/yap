import Foundation

// Match My Volume: Yap answers about as loudly as it was spoken to. A whisper in a quiet room
// gets a tick that only its owner hears; in a loud place the same tick can still be heard.
//
// How loudly somebody speaks says something about them, so it stays in memory for a few
// seconds, cannot be encoded or printed, and is dropped the moment a lock or mute goes on.

/// How loud to play something, from 0 (not at all) to 1 (as loud as it was made).
/// The volume the user has set still applies on top.
public struct YapMatchedVolume: Equatable, Sendable {
    /// Start, stop and confirmation sounds.
    public let sounds: Double
    /// Summaries that are read aloud. Never as soft as a tick: words have to be understood.
    public let spokenBrief: Double

    public static let silent = YapMatchedVolume(sounds: 0, spokenBrief: 0)
}

public enum YapVolumeReading: Equatable, Sendable {
    /// While the user was speaking.
    case voice
    /// While nobody was.
    case room
}

public struct YapMatchMyVolume: Sendable, YapFablePrivate {
    /// Below this a reading is digital silence, and nobody's voice.
    static let floor = -80.0
    static let quietestVoice = -70.0
    /// A reading older than this says nothing about now.
    static let memory: TimeInterval = 30

    private struct Level {
        var decibels: Double
        var at: TimeInterval
    }

    private var voice: Level?
    private var room: Level?
    private var privacy: YapFablePrivacy

    public init(privacy: YapFablePrivacy) {
        self.privacy = privacy
    }

    public var hasReading: Bool { voice != nil || room != nil }

    /// Anything but wide open forgets what was measured, at once.
    public mutating func setPrivacy(_ new: YapFablePrivacy) {
        privacy = new
        if !new.isOpen { forget() }
    }

    public mutating func forget() {
        voice = nil
        room = nil
    }

    /// Takes the average level of a short stretch of audio, 0 to 1.
    @discardableResult
    public mutating func observe(rms: Double, as reading: YapVolumeReading, at time: TimeInterval) -> Bool {
        guard rms.isFinite, rms >= 0 else { return false }
        return observe(decibels: rms > 0 ? 20 * log10(rms) : Self.floor, as: reading, at: time)
    }

    /// The same in dBFS, where 0 is as loud as audio gets. Returns whether it was used.
    @discardableResult
    public mutating func observe(decibels: Double, as reading: YapVolumeReading, at time: TimeInterval) -> Bool {
        // Minus infinity is how a meter writes silence. The other two are mistakes.
        guard privacy.isOpen, YapFableTime.isValid(time), !decibels.isNaN, decibels != .infinity else { return false }
        let level = min(0, max(Self.floor, decibels))
        switch reading {
        case .voice:
            guard level >= Self.quietestVoice else { return false }
            return Self.follow(&voice, level, at: time, settling: 0.6)
        case .room:
            return Self.follow(&room, level, at: time, settling: 2)
        }
    }

    /// How loud to play now.
    ///
    /// - Parameter isSilenced: the silent switch, a muted output, or sounds turned off. There is
    ///   no default: whoever plays something has to have looked.
    public func volume(isSilenced: Bool, at time: TimeInterval) -> YapMatchedVolume {
        guard !isSilenced else { return .silent }
        let voice = current(voice, at: time), room = current(room, at: time)
        // Nothing measured lately: as if spoken to normally.
        let voiceGain = voice.map { Self.gain($0, from: Self.voiceCurve) }
        let roomGain = room.map { Self.gain($0, from: Self.roomCurve) }
        // The louder of the two: a whisper in a loud place still has to be answered audibly.
        let gain = max(voiceGain ?? (roomGain == nil ? Self.usualGain : Self.softestGain), roomGain ?? Self.softestGain)
        return YapMatchedVolume(
            sounds: Self.linear(gain),
            // Reading a summary aloud is showing it.
            spokenBrief: privacy.hidesContent ? 0 : Self.linear(max(gain, Self.softestBriefGain))
        )
    }

    // MARK: - Arithmetic

    static let softestGain = -26.0
    static let softestBriefGain = -16.0
    static let usualGain = -6.0

    /// Level heard, and gain to answer with, both in decibels and both rising.
    private static let voiceCurve = [(-52.0, softestGain), (-30.0, usualGain), (-16.0, 0.0)]
    private static let roomCurve = [(-58.0, softestGain), (-40.0, usualGain - 4), (-24.0, 0.0)]

    private static func gain(_ level: Double, from curve: [(level: Double, gain: Double)]) -> Double {
        guard var low = curve.first else { return usualGain }
        if level <= low.level { return low.gain }
        for high in curve.dropFirst() {
            if level <= high.level {
                return low.gain + (high.gain - low.gain) * (level - low.level) / (high.level - low.level)
            }
            low = high
        }
        return low.gain
    }

    private static func linear(_ decibels: Double) -> Double {
        min(1, max(0, pow(10, decibels / 20)))
    }

    private func current(_ level: Level?, at time: TimeInterval) -> Double? {
        guard privacy.isOpen, let level, YapFableTime.isValid(time), time - level.at <= Self.memory else { return nil }
        return level.decibels
    }

    /// Moves towards the new reading, further the longer it has been, so that one loud
    /// syllable changes little and the number of readings a second changes nothing.
    private static func follow(
        _ level: inout Level?, _ decibels: Double, at time: TimeInterval, settling: TimeInterval
    ) -> Bool {
        guard let old = level, time - old.at <= memory else {
            level = Level(decibels: decibels, at: time)
            return true
        }
        let elapsed = time - old.at
        guard elapsed > 0 else { return false }
        let share = 1 - exp(-elapsed / settling)
        level = Level(decibels: old.decibels + (decibels - old.decibels) * share, at: time)
        return true
    }
}
