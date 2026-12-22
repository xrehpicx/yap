import Foundation

// Playing a saved meeting back, as far as it can be worked out without a speaker:
//
//   Thread       where Play picks a meeting up again, and where a released platter settles.
//   Places       how far into each meeting the user got, kept between launches.
//   Ear          when the iPhone may be held to the ear like a phone call.
//   Now Playing  what the Lock Screen and AirPods are told, and whether they are obeyed.
//   Stem         what a squeeze of an AirPods stem means while a meeting is recorded.
//
// Nothing here touches audio, a sensor or the Lock Screen: `YapMeetingAudio.swift` in the
// app carries it out. YapCore is in the keyboard and the widgets too, which must not load
// any of that, and this way all of it is unit tested.

// MARK: - Thread

/// Where playback picks up the thread. Every time is in seconds from the meeting's start.
public enum YapPlaybackThread {
    /// A pause shorter than this only goes back to the start of the sentence.
    public static let shortPause: TimeInterval = 60
    /// After a pause this long, the turn before is heard again as well.
    public static let longPause: TimeInterval = 5 * 60
    /// A platter let go of this near to where a turn begins settles on it.
    public static let snapThreshold = 0.7

    /// The furthest back the start of a sentence is looked for. A turn is one utterance, and
    /// none runs longer (`YapUtteranceSegmenter.Config.maxUtterance`, and a little).
    static let sentenceReach = 20.0
    /// The furthest back a whole turn is looked for. One said before a long silence is not
    /// what the user was in the middle of.
    static let turnReach = 90.0
    /// After a pause that is neither short nor long, at least this much is heard again.
    static let someContext = 5.0
    /// How far to go back where no turn says where a sentence begins.
    static let blindShort = 3.0
    static let blindLong = 15.0

    /// Where Play starts, for a meeting that was paused at `position`.
    ///
    /// A turn is one utterance, cut where the speaker paused: its start is the nearest place
    /// before `position` that is not in the middle of a word. The longer the pause, the
    /// further back: never later than `position`, never before 0 or after `duration`.
    public static func resume(
        from position: Double,
        pausedFor pause: TimeInterval,
        turns: [YapPlaybackTimeline.Turn],
        duration: Double
    ) -> Double {
        guard duration.isFinite, duration > 0, position.isFinite else { return 0 }
        let position = min(max(position, 0), duration)
        let spoken = turns.filter { $0.start.isFinite && $0.start >= 0 && $0.start <= position }
            .sorted { $0.start < $1.start }

        let sentence = sentenceStart(before: position, in: spoken, hasTurns: !turns.isEmpty)
        // Not a number is no pause at all.
        guard pause >= shortPause else { return sentence }

        let context = spoken.last { $0.start <= position - someContext && $0.start >= position - sentenceReach }?.start
        let some = min(sentence, context ?? (turns.isEmpty ? max(0, position - someContext) : sentence))
        guard pause >= longPause else { return some }

        guard let current = spoken.last else {
            // Before the first word there is nothing to hear again.
            return turns.isEmpty ? max(0, position - blindLong) : some
        }
        // The whole turn before the one being said, or at least the whole of this one.
        let earlier = spoken.last { $0.start < current.start }
        let whole = [earlier, current].compactMap { $0?.start }.first { $0 >= position - turnReach }
        return min(some, whole ?? some)
    }

    private static func sentenceStart(
        before position: Double, in spoken: [YapPlaybackTimeline.Turn], hasTurns: Bool
    ) -> Double {
        guard let current = spoken.last else {
            return hasTurns ? position : max(0, position - blindShort)
        }
        if current.start >= position - sentenceReach { return current.start }
        // Long after the last turn began: in a silence, where any place will do, or in a
        // monologue that nothing divides.
        let isQuiet = !(current.end.isFinite && position <= current.end + 2)
        return isQuiet ? position : max(0, position - blindShort)
    }

    /// How much audio round a place no turn vouches for is listened through for a quiet one:
    /// this long before it, and half as long after.
    public static let quietReach = 2.0

    /// The quietest tenth of a second in `samples`, counted from their beginning: between two
    /// words, where speech can start again without cutting into one. The last of several as
    /// quiet as each other. `nil` when there is too little to tell.
    public static func quietPoint(in samples: [Float], sampleRate: Double) -> Double? {
        guard sampleRate.isFinite, sampleRate >= 100 else { return nil }
        let step = Int(sampleRate / 50)
        let width = step * 5
        guard step > 0, samples.count >= width else { return nil }
        let levels = stride(from: 0, through: samples.count - width, by: step).map { start -> (start: Int, level: Float) in
            let sum = samples[start..<(start + width)].reduce(Float(0)) { $0 + ($1.isFinite ? $1 * $1 : 1) }
            return (start, (sum / Float(width)).squareRoot())
        }
        guard let quietest = levels.map(\.level).min(),
              let last = levels.last(where: { $0.level <= quietest * 1.05 + 0.0005 }) else { return nil }
        return Double(last.start + width / 2) / sampleRate
    }

    /// Where a platter let go of at `seconds` settles: on the nearest turn's start when one
    /// is within `threshold`, and otherwise exactly where it was let go of. Only for the
    /// release: a playhead that jumped under a moving finger would feel broken.
    public static func settle(
        _ seconds: Double,
        starts: [Double],
        duration: Double,
        threshold: Double = snapThreshold
    ) -> Double {
        guard duration.isFinite, duration > 0, seconds.isFinite else { return 0 }
        let seconds = min(max(seconds, 0), duration)
        guard threshold.isFinite, threshold > 0 else { return seconds }
        let nearest = starts
            .filter { $0.isFinite && $0 >= 0 && $0 <= duration }
            .min { abs($0 - seconds) < abs($1 - seconds) }
        guard let nearest, abs(nearest - seconds) <= threshold else { return seconds }
        return nearest
    }
}

// MARK: - Places

/// How far into each meeting the user got: which meeting, how many seconds in, and when they
/// stopped. No title and no word of it.
public struct YapPlaybackPlaces: Codable, Equatable, Sendable {
    public struct Place: Codable, Equatable, Sendable {
        public var meeting: UUID
        public var position: Double
        public var pausedAt: Date

        public init(meeting: UUID, position: Double, pausedAt: Date) {
            self.meeting = meeting
            self.position = position
            self.pausedAt = pausedAt
        }
    }

    /// No more meetings than this are remembered. The one left longest ago goes first.
    public static let limit = 100
    /// Nearer than this to either end of a meeting there is no place to keep.
    static let margin = 1.0

    /// The one left most recently first.
    public private(set) var places: [Place]

    public init(places: [Place] = []) {
        self.places = Array(places.prefix(Self.limit))
    }

    public func place(for meeting: UUID) -> Place? {
        places.first { $0.meeting == meeting && $0.position.isFinite && $0.position > 0 }
    }

    /// `meeting` was left at `position`. One that was heard to its end, or hardly begun,
    /// starts from the beginning next time.
    public mutating func note(meeting: UUID, position: Double, duration: Double, at date: Date) {
        forget(meeting)
        guard position.isFinite, duration.isFinite,
              position >= Self.margin, position <= duration - Self.margin else { return }
        places.insert(Place(meeting: meeting, position: position, pausedAt: date), at: 0)
        places.removeLast(max(0, places.count - Self.limit))
    }

    public mutating func forget(_ meeting: UUID) {
        places.removeAll { $0.meeting == meeting }
    }
}

public extension YapSharedStore {
    func playbackPlace(for meeting: UUID) -> YapPlaybackPlaces.Place? {
        loadPlaybackPlaces().place(for: meeting)
    }

    /// `meeting` was left at `position`, `duration` seconds being all of it.
    func notePlaybackPlace(meeting: UUID, position: Double, duration: Double, at date: Date) {
        updatePlaybackPlaces { $0.note(meeting: meeting, position: position, duration: duration, at: date) }
    }

    /// The meeting has been deleted.
    func forgetPlaybackPlace(of meeting: UUID) {
        updatePlaybackPlaces { $0.forget(meeting) }
    }

    /// Every meeting's audio has been deleted.
    func forgetPlaybackPlaces() {
        updatePlaybackPlaces { $0 = YapPlaybackPlaces() }
    }
}

// MARK: - Ear

/// Holding the iPhone to the ear plays a meeting through the earpiece, as a phone call.
public enum YapPlaybackEar {
    /// The iPhone's own speaker and earpiece, as `AVAudioSession.Port` spells them.
    public static let ownOutputs: Set<String> = ["Speaker", "Receiver"]

    /// Where nobody else hears it: the earpiece, and what is worn.
    public static let privateOutputs: Set<String> = [
        "Receiver", "Headphones", "BluetoothA2DPOutput", "BluetoothHFP", "BluetoothLE"
    ]

    /// Whether a meeting that belongs at the ear may be heard through `outputs`. Not when it is
    /// not known where the sound goes.
    public static func isPrivate(outputs: [String]) -> Bool {
        !outputs.isEmpty && outputs.allSatisfy(privateOutputs.contains)
    }

    /// Whether the proximity sensor is on. Only while a meeting's audio is playing out of the
    /// iPhone itself, through a session that is the player's: with headphones, a car or a
    /// speaker connected there is nothing to be private about, and while Yap has the
    /// microphone the audio session is the recorder's and is left alone.
    ///
    /// - Parameter outputs: the kinds of port the sound goes to. Not asked for unless needed.
    public static func watchesProximity(
        isPlaying: Bool,
        hasAudio: Bool,
        ownsSession: Bool,
        isMicrophoneInUse: Bool,
        outputs: @autoclosure () -> [String]
    ) -> Bool {
        guard isPlaying, hasAudio, ownsSession, !isMicrophoneInUse else { return false }
        let outputs = outputs()
        return !outputs.isEmpty && outputs.allSatisfy(ownOutputs.contains)
    }
}

// MARK: - Now Playing

/// What the Lock Screen, Control Center and AirPods are told about the meeting being played.
///
/// Never its title: they show it to whoever picks the iPhone up. Nothing at all while Privacy
/// Lock is on, and nothing they ask for is done then.
public struct YapNowPlaying: Equatable, Sendable {
    public static let title = "Yap Meeting"
    /// How far the skip buttons go, as those on the deck do.
    public static let skipSeconds = 15.0

    public var elapsed: Double
    public var duration: Double
    public var rate: Double

    /// `nil` when nothing is to be shown: Privacy Lock is on, or there is no audio.
    public init?(isLocked: Bool, hasAudio: Bool, isPlaying: Bool, position: Double, duration: Double) {
        guard Self.accepts(isLocked: isLocked, hasAudio: hasAudio),
              duration.isFinite, duration > 0 else { return nil }
        elapsed = position.isFinite ? min(max(position, 0), duration) : 0
        self.duration = duration
        rate = isPlaying ? 1 : 0
    }

    /// Whether a command from the Lock Screen or from AirPods is carried out.
    public static func accepts(isLocked: Bool, hasAudio: Bool) -> Bool {
        !isLocked && hasAudio
    }
}

// MARK: - Stem

/// Keeps a meeting's Pause button and iOS's own input mute, which a squeeze of an AirPods
/// stem switches, saying the same thing.
///
/// iOS mutes the whole app, not one recording. A dictation during a paused meeting would hear
/// nothing, so the mute is lifted for as long as the dictation has the microphone.
public struct YapStemMute: Equatable, Sendable {
    public var isRecording = false
    public var isPaused = false
    /// A dictation or a voice caption has the microphone.
    public var isDictating = false

    public init() {}

    /// What the app's input mute is to be.
    public var wantsInputMuted: Bool {
        isRecording && isPaused && !isDictating
    }

    /// The input mute has been switched to `muted`, by a squeeze or by Yap itself. Returns
    /// what the meeting's Pause is to be set to, or `nil` when it is not to be touched.
    public func pause(forInputMuted muted: Bool) -> Bool? {
        guard isRecording, !isDictating, muted != isPaused else { return nil }
        return muted
    }

    /// A dictation has given the microphone back, with the input mute at `muted`. A squeeze
    /// during it was not the dictation's to answer: the meeting is paused now, and does not
    /// go on recording somebody who was told that they are muted.
    public func pause(afterDictationWithInputMuted muted: Bool) -> Bool {
        isRecording && !isPaused && muted
    }
}
