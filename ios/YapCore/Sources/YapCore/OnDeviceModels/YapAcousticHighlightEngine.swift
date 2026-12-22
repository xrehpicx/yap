import Foundation

// What the sound tagger (CED-Tiny, AudioSet's 527 classes) hears over time, turned into
// three things: marks on the timeline where people laughed or clapped, the stretches with
// music in them, and a quiet word to somebody in headphones that the doorbell rang.
//
// The model runs in the app (`YapSoundEventDetector`), which hands over one window of class
// probabilities after another. The labels and thresholds for laughter, applause, the
// doorbell and the dog are those of `YapSoundEventRules`.

/// One window of the tagger's output.
public struct YapAcousticFrame: Equatable, Sendable {
    /// Seconds from the start of the recording.
    public var start: TimeInterval
    public var duration: TimeInterval
    /// Probability by AudioSet label, 0 to 1. Labels that are missing were not heard.
    public var probabilities: [String: Float]

    public init(
        start: TimeInterval,
        duration: TimeInterval = Double(YapSoundEventRules.windowSamples) / Double(YapSoundEventRules.sampleRate),
        probabilities: [String: Float]
    ) {
        self.start = start
        self.duration = duration
        self.probabilities = probabilities
    }
}

/// Something worth a mark on the timeline.
public enum YapAcousticHighlight: Equatable, Sendable {
    case laughter(at: TimeInterval, confidence: Float)
    case applause(at: TimeInterval, confidence: Float)
    /// Reported once the music has stopped.
    case musicSpan(start: TimeInterval, end: TimeInterval)
}

/// A sound around the user that headphones may keep from them.
public enum YapEnvironmentalSound: String, Codable, CaseIterable, Sendable {
    case doorbell
    case alarm
    case siren
    case dogBark

    public var displayName: String {
        switch self {
        case .doorbell: return "Doorbell"
        case .alarm: return "Alarm"
        case .siren: return "Siren"
        case .dogBark: return "Dog barking"
        }
    }
}

public struct YapEnvironmentalAlert: Equatable, Sendable {
    public var sound: YapEnvironmentalSound
    public var confidence: Float
    /// Names the sound and nothing else, so it reads the same with Privacy Lock on.
    public var message: String { "\(sound.displayName) nearby" }
}

/// Which alerts the user asked for. None, until they do.
public struct YapEnvironmentalAlertSettings: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var sounds: Set<YapEnvironmentalSound>

    public init(isEnabled: Bool = false, sounds: Set<YapEnvironmentalSound> = Set(YapEnvironmentalSound.allCases)) {
        self.isEnabled = isEnabled
        self.sounds = sounds
    }
}

/// What one window changed.
public struct YapAcousticUpdate: Equatable, Sendable {
    public var highlights: [YapAcousticHighlight] = []
    public var alerts: [YapEnvironmentalAlert] = []
    /// This window is music with nobody talking over it: what the recognizer makes of it
    /// would be lyrics at best and made up at worst.
    public var shouldSuppressSpeechTranscription = false

    public init() {}
}

public struct YapAcousticHighlightEngine: Sendable {
    public struct Config: Equatable, Sendable {
        /// Laughter that picks up again within this long is the same laugh.
        public var highlightDebounce: TimeInterval = 4
        /// How sure the tagger has to be for music to begin, and to go on.
        public var musicOnset: Float = 0.60
        public var musicSustain: Float = 0.40
        /// A quiet bar this short does not end the music.
        public var musicGap: TimeInterval = 3
        /// Music shorter than this (a ringtone, a jingle) is not a span of its own.
        public var minimumMusicSpan: TimeInterval = 5
        /// Somebody this clearly talking over the music is still written down.
        public var speechOverMusic: Float = 0.50
        /// A sound that set off an alert stays quiet for this long.
        public var alertCooldown: TimeInterval = 20

        public init() {}
    }

    public let config: Config
    /// What the last window said. For anything heard earlier, or not yet covered by a window,
    /// ask `shouldSuppressSpeechTranscription(at:)`.
    public private(set) var shouldSuppressSpeechTranscription = false

    /// When speech is to be left out, in order and apart from each other. A time belongs to
    /// one of these when a window said so and no other window over the same time was to be
    /// written down. Kept after `finish()` for what is still being transcribed, until the
    /// next recording begins.
    public private(set) var suppressedIntervals: [Range<TimeInterval>] = []
    /// The end of the last window that was to be written down.
    private var transcribedUntil = -TimeInterval.infinity

    /// Whether speech heard at `time` should be left out: what was decided for that moment,
    /// whatever has been heard since. Never for a time no window has covered.
    public func shouldSuppressSpeechTranscription(at time: TimeInterval) -> Bool {
        suppressedIntervals.last { $0.lowerBound <= time }?.contains(time) ?? false
    }

    /// The music playing now, up to the last window it was heard in.
    public var currentMusicSpan: (start: TimeInterval, end: TimeInterval)? { music }

    private var lastFrameStart: TimeInterval?
    private var laughterHeardUntil: TimeInterval?
    private var applauseHeardUntil: TimeInterval?
    private var music: (start: TimeInterval, end: TimeInterval)?
    private var lastAlert: [YapEnvironmentalSound: Date] = [:]

    public init(config: Config = Config()) {
        self.config = config
    }

    // MARK: Labels

    private static func rule(_ tag: YapSoundTag) -> (labels: Set<String>, threshold: Float) {
        guard let rule = YapSoundEventRules.curatedRules.first(where: { $0.tag == tag }) else { return ([], .infinity) }
        return (rule.rawLabels, rule.threshold)
    }

    private static let laughter = rule(.laughter)
    private static let applause = rule(.applause)
    private static let singingLabels: Set<String> = [
        "Singing", "Male singing", "Female singing", "Child singing", "Synthetic singing", "Rapping", "Choir", "Chant",
        "A capella", "Song", "Vocal music",
    ]
    /// Humming and whistling are the user's own as often as not, and hide no lyrics.
    private static let musicLabels = rule(.music).labels.union(singingLabels).subtracting(["Humming", "Whistling"])
    /// Both spellings: AudioSet's own, and the short one `YapSoundEventRules` knows.
    private static let speechLabels: Set<String> = [
        "Speech", "Conversation", "Male speech", "Female speech", "Child speech", "Narration",
        "Male speech, man speaking", "Female speech, woman speaking", "Child speech, kid speaking", "Narration, monologue",
    ]
    private static let sirenLabels: Set<String> = [
        "Siren", "Police car (siren)", "Ambulance (siren)", "Fire engine", "Fire engine, fire truck (siren)", "Civil defense siren",
    ]
    private static let environmental: [(sound: YapEnvironmentalSound, labels: Set<String>, threshold: Float)] = {
        let doorbell = rule(.doorbell)
        let alarm = rule(.alarm)
        let dog = rule(.dogBark)
        let alarmLabels = alarm.labels.subtracting(sirenLabels).subtracting(["Reversing beeps"])
            .union(["Smoke detector, smoke alarm"])
        return [
            (.doorbell, doorbell.labels, doorbell.threshold),
            (.alarm, alarmLabels, alarm.threshold),
            (.siren, sirenLabels, alarm.threshold),
            (.dogBark, dog.labels, dog.threshold),
        ]
    }()

    /// The strongest of `labels` in a window. A number that is not one counts as silence.
    private static func strongest(_ labels: Set<String>, in probabilities: [String: Float]) -> Float {
        var best: Float = 0
        for label in labels {
            if let value = probabilities[label], value.isFinite, value > best { best = value }
        }
        return min(1, best)
    }

    // MARK: Taking windows in

    /// - Parameters:
    ///   - isHeadphonesOrANCActive: whether the user may not hear the room.
    ///   - now: the clock the alerts' cooldown runs on, which a new recording does not reset.
    public mutating func process(
        _ frame: YapAcousticFrame,
        isHeadphonesOrANCActive: Bool = false,
        alertSettings: YapEnvironmentalAlertSettings = YapEnvironmentalAlertSettings(),
        now: Date = Date()
    ) -> YapAcousticUpdate {
        var update = YapAcousticUpdate()
        guard frame.start.isFinite, frame.duration.isFinite, frame.duration > 0 else {
            update.shouldSuppressSpeechTranscription = shouldSuppressSpeechTranscription
            return update
        }
        // Time went back: another recording has begun.
        if let last = lastFrameStart, frame.start < last {
            update.highlights += finish()
        }
        if lastFrameStart == nil {
            suppressedIntervals = []
            transcribedUntil = -.infinity
        }
        lastFrameStart = frame.start
        let end = frame.start + frame.duration

        let laugh = Self.strongest(Self.laughter.labels, in: frame.probabilities)
        if laugh >= Self.laughter.threshold, beginsBurst(frame.start, end, heardUntil: &laughterHeardUntil) {
            update.highlights.append(.laughter(at: frame.start, confidence: laugh))
        }
        let clap = Self.strongest(Self.applause.labels, in: frame.probabilities)
        if clap >= Self.applause.threshold, beginsBurst(frame.start, end, heardUntil: &applauseHeardUntil) {
            update.highlights.append(.applause(at: frame.start, confidence: clap))
        }

        update.highlights += followMusic(frame, end: end)
        update.shouldSuppressSpeechTranscription = shouldSuppressSpeechTranscription

        if isHeadphonesOrANCActive, alertSettings.isEnabled {
            update.alerts = alerts(in: frame, sounds: alertSettings.sounds, now: now)
        }
        return update
    }

    /// The recording stopped: closes music that was still playing and starts the timeline
    /// over. The alerts' cooldowns go on.
    public mutating func finish() -> [YapAcousticHighlight] {
        let span = closeMusic()
        lastFrameStart = nil
        laughterHeardUntil = nil
        applauseHeardUntil = nil
        shouldSuppressSpeechTranscription = false
        return span
    }

    /// Whether a sound heard now is a new one and not more of the last. A minute of laughter
    /// is one mark, where it began.
    private func beginsBurst(_ start: TimeInterval, _ end: TimeInterval, heardUntil: inout TimeInterval?) -> Bool {
        let isNew = heardUntil.map { start - $0 > config.highlightDebounce } ?? true
        heardUntil = max(heardUntil ?? end, end)
        return isNew
    }

    private mutating func followMusic(_ frame: YapAcousticFrame, end: TimeInterval) -> [YapAcousticHighlight] {
        let level = Self.strongest(Self.musicLabels, in: frame.probabilities)
        var closed: [YapAcousticHighlight] = []
        // Nothing came in for a while (Ambient was paused): that music is over.
        if let playing = music, frame.start - playing.end > config.musicGap { closed = closeMusic() }

        let isMusic = level >= (music == nil ? config.musicOnset : config.musicSustain)
        if isMusic {
            music = (music?.start ?? frame.start, end)
        }
        // A window that is not music is transcribed even inside the gap, and so is one with
        // somebody talking. A voice that is singing sounds a little like speech as well, so
        // there the stronger of the two says which it is.
        let speech = Self.strongest(Self.speechLabels, in: frame.probabilities)
        let singing = Self.strongest(Self.singingLabels, in: frame.probabilities)
        let isSpokenOver = speech >= config.speechOverMusic && speech >= singing
        shouldSuppressSpeechTranscription = isMusic && !isSpokenOver
        note(frame.start..<end, isSuppressed: shouldSuppressSpeechTranscription)
        return closed
    }

    /// Windows come in the order they begin, and may overlap. Where two disagree the time is
    /// written down: lyrics can be deleted, and what somebody said cannot be had back.
    private mutating func note(_ window: Range<TimeInterval>, isSuppressed: Bool) {
        if isSuppressed {
            let start = max(window.lowerBound, transcribedUntil)
            guard start < window.upperBound else { return }
            if let last = suppressedIntervals.last, start <= last.upperBound {
                suppressedIntervals[suppressedIntervals.count - 1] = last.lowerBound..<max(last.upperBound, window.upperBound)
            } else {
                suppressedIntervals.append(start..<window.upperBound)
            }
            return
        }
        transcribedUntil = max(transcribedUntil, window.upperBound)
        var after: [Range<TimeInterval>] = []
        while let last = suppressedIntervals.last, last.upperBound > window.lowerBound {
            suppressedIntervals.removeLast()
            if last.upperBound > window.upperBound { after.insert(max(last.lowerBound, window.upperBound)..<last.upperBound, at: 0) }
            if last.lowerBound < window.lowerBound { after.insert(last.lowerBound..<window.lowerBound, at: 0) }
        }
        suppressedIntervals += after
    }

    private mutating func closeMusic() -> [YapAcousticHighlight] {
        guard let span = music else { return [] }
        music = nil
        guard span.end - span.start >= config.minimumMusicSpan else { return [] }
        return [.musicSpan(start: span.start, end: span.end)]
    }

    private mutating func alerts(
        in frame: YapAcousticFrame, sounds: Set<YapEnvironmentalSound>, now: Date
    ) -> [YapEnvironmentalAlert] {
        var heard: [YapEnvironmentalAlert] = []
        for rule in Self.environmental where sounds.contains(rule.sound) {
            let confidence = Self.strongest(rule.labels, in: frame.probabilities)
            if confidence >= rule.threshold {
                heard.append(YapEnvironmentalAlert(sound: rule.sound, confidence: confidence))
            }
        }
        // One wail in one window is an alarm or a siren, not both.
        if let alarm = heard.first(where: { $0.sound == .alarm }), let siren = heard.first(where: { $0.sound == .siren }) {
            let weaker: YapEnvironmentalSound = siren.confidence > alarm.confidence ? .alarm : .siren
            heard.removeAll { $0.sound == weaker }
        }
        return heard.filter { alert in
            if let last = lastAlert[alert.sound] {
                let elapsed = now.timeIntervalSince(last)
                // A clock set back must not silence the doorbell for hours.
                if elapsed >= 0, elapsed < config.alertCooldown { return false }
            }
            lastAlert[alert.sound] = now
            return true
        }
    }
}
