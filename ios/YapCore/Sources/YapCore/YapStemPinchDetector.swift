import Foundation

/// Tells two squeezes in quick succession from two that have nothing to do with each other.
///
/// Every squeeze is acted on as it comes: the second of a pair undoes what the first did, and
/// nobody waits to find out whether there will be a second.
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
            if mode != oldValue { detector.reset() }
        }
    }
    public var isRecording = false {
        didSet {
            if isRecording != oldValue { detector.reset() }
        }
    }
    public var isPaused = false
    /// A dictation or a voice caption has the microphone.
    public var isDictating = false
    /// Privacy Lock is on. AirPods can be squeezed by anybody, without unlocking anything.
    public var isPrivacyLocked = false {
        didSet {
            if isPrivacyLocked != oldValue { detector.reset() }
        }
    }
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
        return Response(pause: muted, marks: mode.marksOnDoublePinch && detector.pinch(at: time))
    }

    /// A dictation has given the microphone back, with the input mute at `muted`. A squeeze
    /// during it was not the dictation's to answer: the meeting is paused now, and does not
    /// go on recording somebody who was told that they are muted.
    public func pause(afterDictationWithInputMuted muted: Bool) -> Bool {
        mode?.mutes == true && isRecording && !isPaused && !isPrivacyLocked && muted
    }
}
