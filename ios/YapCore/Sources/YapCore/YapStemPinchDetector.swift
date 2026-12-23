import Foundation

/// Tells two squeezes in quick succession from two that have nothing to do with each other.
///
/// It only tells. What waits for a second squeeze, and what does not, is `YapStemMute`'s to say.
public struct YapStemPinchDetector: Equatable, Sendable {
    /// The longest time between the two squeezes of a pair.
    public static let doublePinchWindow: TimeInterval = 0.6

    public let window: TimeInterval
    private var first: TimeInterval?

    public init(window: TimeInterval = YapStemPinchDetector.doublePinchWindow) {
        self.window = window
    }

    /// A squeeze, at a time that only goes forward (`ProcessInfo.systemUptime`). Returns whether
    /// it is the second of a pair. A third begins the next pair.
    public mutating func pinch(at time: TimeInterval) -> Bool {
        if let first, time >= first, time - first <= window {
            self.first = nil
            return true
        }
        first = time
        return false
    }

    public mutating func reset() {
        first = nil
    }
}

/// Keeps a meeting's Pause button and iOS's own input mute, which a squeeze of an AirPods
/// stem switches, saying the same thing, and says when a squeeze is a mark instead.
///
/// iOS mutes the whole app, not one recording. A dictation during a paused meeting would hear
/// nothing, so the mute is lifted for as long as the dictation has the microphone.
///
/// Where two quick squeezes mark the moment, a squeeze that mutes does so at once, and the second
/// one unmutes again. One that is to unmute waits (`isUnmuteHeld`) until no second one can come:
/// whoever is muted is not heard for the length of a pair just because they marked something.
///
/// With no `mode` it wants nothing muted and answers no squeeze. Nor does it answer one while
/// Privacy Lock is on: the meeting stays as it is, recorded or paused, and nothing is marked.
public struct YapStemMute: Equatable, Sendable {
    /// What a squeeze has asked for.
    public struct Response: Equatable, Sendable {
        /// What the meeting's Pause is to be set to. `nil` when it is not to be touched.
        public var pause: Bool?
        /// The moment is to be marked.
        public var marks: Bool

        public init(pause: Bool? = nil, marks: Bool = false) {
            self.pause = pause
            self.marks = marks
        }
    }

    /// What a squeeze does. `nil` while "AirPods Stem Pinch" is off, which is the default.
    public var mode: YapAirPodsStemPinchMode? {
        didSet {
            if mode != oldValue { endPair() }
        }
    }
    public var isRecording = false {
        didSet {
            if isRecording != oldValue { endPair() }
        }
    }
    public var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            if isPaused, awaitsPause {
                // The first squeeze of a pair has done this. The second may undo it.
                awaitsPause = false
            } else {
                // Somebody pressed Pause or Resume, and no squeeze undoes that as half of a pair.
                endPair()
            }
        }
    }
    /// A dictation or a voice caption has the microphone.
    public var isDictating = false {
        didSet {
            if isDictating != oldValue { endPair() }
        }
    }
    /// Privacy Lock is on. AirPods can be squeezed by anybody, without unlocking anything.
    public var isPrivacyLocked = false {
        didSet {
            if isPrivacyLocked != oldValue { endPair() }
        }
    }
    /// A squeeze is to unmute the meeting, unless a second one makes it a mark. The meeting stays
    /// muted meanwhile. Whoever asks calls `releaseHeldUnmute` once a pair's time is up.
    public private(set) var isUnmuteHeld = false
    /// A squeeze has asked for Pause, and it has not been switched yet.
    private var awaitsPause = false
    private var detector = YapStemPinchDetector()

    public init(mode: YapAirPodsStemPinchMode? = nil) {
        self.mode = mode
    }

    /// What the app's input mute is to be.
    public var wantsInputMuted: Bool {
        mode?.mutes == true && isRecording && isPaused && !isDictating
    }

    /// The input mute has been switched to `muted`, by a squeeze or by Yap itself. When it is
    /// what it is to be already, it was Yap, or the notice is late, and nothing follows from it.
    public mutating func squeeze(inputMuted muted: Bool, at time: TimeInterval) -> Response {
        guard let mode, isRecording, !isPrivacyLocked else { return Response() }
        guard mode.mutes else {
            // The mute is lifted again at once by whoever asks: only a muted input was squeezed.
            return Response(marks: muted)
        }
        guard !isDictating, muted != isPaused else { return Response() }
        guard mode.marksOnDoublePinch else { return Response(pause: muted) }
        if muted {
            endPair()
            _ = detector.pinch(at: time)
            awaitsPause = true
            return Response(pause: true)
        }
        if isUnmuteHeld { return squeezeAgain(at: time) }
        // The first squeeze of this pair muted a meeting that was being heard.
        if detector.pinch(at: time) { return Response(pause: false, marks: true) }
        isUnmuteHeld = true
        return Response()
    }

    /// Another squeeze while an unmute is held, whatever it made of the input mute. The meeting
    /// stays muted. It is a mark, unless it came too late for one and was meant to mute again.
    public mutating func squeezeAgain(at time: TimeInterval) -> Response {
        guard isUnmuteHeld else { return Response() }
        let marks = detector.pinch(at: time)
        endPair()
        return Response(marks: marks)
    }

    /// No second squeeze has come. Returns whether the meeting is to go on now.
    public mutating func releaseHeldUnmute() -> Bool {
        guard isUnmuteHeld else { return false }
        endPair()
        return true
    }

    private mutating func endPair() {
        detector.reset()
        isUnmuteHeld = false
        awaitsPause = false
    }

    /// A dictation has given the microphone back, with the input mute at `muted`. A squeeze
    /// during it was not the dictation's to answer: the meeting is paused now, and does not
    /// go on recording somebody who was told that they are muted.
    public func pause(afterDictationWithInputMuted muted: Bool) -> Bool {
        mode?.mutes == true && isRecording && !isPaused && !isPrivacyLocked && muted
    }
}
