import Foundation

// Answering Yap with a nod or a shake of the head, with AirPods in.
//
// It listens only while Yap is asking something: with no prompt open every sample is thrown
// away unread, so nodding along to a song does nothing. With one open, a gesture is
//
//   still → a few swings back and forth on one axis → still
//
// The stillness on both sides is what tells an answer from a head that was moving anyway: a
// listener keeping time never comes to rest, and is never an answer even while Yap asks.

// MARK: - Prompts and Answers

/// What Yap is asking.
public enum YapHeadGesturePrompt: String, Codable, CaseIterable, Sendable {
    case confirmOpenLoopReminder
    case confirmMakimaAction
    case dismissANCAlert
    case cancelDictation
}

public enum YapHeadGesture: String, Codable, CaseIterable, Sendable {
    case nod
    case shake

    /// A nod is yes to what the prompt is named after: remind me, do it, dismiss it, cancel
    /// it. A shake is no.
    public var answer: YapHeadGestureAnswer {
        self == .nod ? .yes : .no
    }
}

public enum YapHeadGestureAnswer: String, Codable, Sendable {
    case yes
    case no
}

/// How fast the head is turning. `timestamp` is in seconds on the motion clock.
public struct YapHeadMotionSample: Equatable, Sendable {
    /// Up and down.
    public var pitchRadPerSec: Double
    /// Left and right.
    public var yawRadPerSec: Double
    public var timestamp: TimeInterval

    public init(pitchRadPerSec: Double, yawRadPerSec: Double, timestamp: TimeInterval) {
        self.pitchRadPerSec = pitchRadPerSec
        self.yawRadPerSec = yawRadPerSec
        self.timestamp = timestamp
    }
}

/// A prompt was answered.
public struct YapHeadGestureEvent: Equatable, Sendable {
    /// Which asking of it, from `open`: an answer never goes to a prompt that came after.
    public let promptID: UUID
    public let prompt: YapHeadGesturePrompt
    public let gesture: YapHeadGesture
    public let timestamp: TimeInterval

    public var answer: YapHeadGestureAnswer { gesture.answer }
}

// MARK: - Controller

/// Reads a nod or a shake from head motion while a prompt is open.
public struct YapHeadGestureController: Equatable, Sendable {
    /// What counts as a gesture. Speeds are in radians per second; a small, unhurried nod
    /// peaks at about 1.3.
    public struct Tuning: Equatable, Sendable {
        /// Slower than this on both axes is still.
        public var stillSpeed = 0.35
        /// A swing reaches at least this.
        public var swingSpeed = 0.7
        /// How long still before a gesture may begin, and after one before it is read.
        public var settleSeconds = 0.2
        /// Down, up, down. Two would be a glance at the phone and back.
        public var swings = 3...8
        public var gestureSeconds = 0.25...2.5
        /// How many times faster the head turns on the gesture's axis than on the other
        /// (root mean square). Less is a tilt or a roll, and is no answer.
        public var axisDominance = 2.0
        /// After an answer, nothing is read for this long, whatever is asked next.
        public var cooldownSeconds = 1.0
        /// Motion data missing for longer than this ends whatever was being read.
        public var longestGap = 0.5

        public init() {}
    }

    /// How long a prompt waits for an answer.
    public static let promptSeconds: TimeInterval = 8

    private struct Window: Equatable, Sendable {
        var id: UUID
        var prompt: YapHeadGesturePrompt
        var opensAt: TimeInterval
        var closesAt: TimeInterval
    }

    /// The motion since the head was last still.
    private struct Burst: Equatable, Sendable {
        struct Axis: Equatable, Sendable {
            var energy = 0.0
            var swings = 0
            private var direction = 0.0

            mutating func add(_ speed: Double, seconds: Double, swingSpeed: Double) {
                energy += speed * speed * seconds
                guard abs(speed) >= swingSpeed else { return }
                let now: Double = speed > 0 ? 1 : -1
                if now != direction {
                    swings += 1
                    direction = now
                }
            }
        }

        var start: TimeInterval
        var lastMotion: TimeInterval
        var pitch = Axis()
        var yaw = Axis()
    }

    public let tuning: Tuning
    private var window: Window?
    private var burst: Burst?
    private var lastTimestamp: TimeInterval?
    private var stillSince: TimeInterval?
    /// The head has been still since the prompt opened, so what moves next is a reaction.
    private var isArmed = false
    private var coolsDownAt: TimeInterval?

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    /// What is being asked. `nil` when head motion is ignored.
    public var activePrompt: YapHeadGesturePrompt? { window?.prompt }

    /// Yap asks `prompt`, in place of whatever it was asking. Returns the id the answer
    /// carries. `now` is on the clock the samples are on.
    @discardableResult
    public mutating func open(
        _ prompt: YapHeadGesturePrompt,
        at now: TimeInterval,
        for seconds: TimeInterval = YapHeadGestureController.promptSeconds
    ) -> UUID {
        forgetMotion()
        let id = UUID()
        window = Window(id: id, prompt: prompt, opensAt: now, closesAt: now + max(0, seconds))
        return id
    }

    /// The prompt went away, or was answered by hand.
    public mutating func close() {
        window = nil
        forgetMotion()
    }

    /// The head moved. Returns the answer when this sample completes one, and closes the
    /// prompt: one prompt gets one answer.
    public mutating func process(_ sample: YapHeadMotionSample) -> YapHeadGestureEvent? {
        guard let window else { return nil }
        let now = sample.timestamp
        guard now.isFinite, sample.pitchRadPerSec.isFinite, sample.yawRadPerSec.isFinite else { return nil }
        guard now <= window.closesAt else {
            close()
            return nil
        }
        guard now >= window.opensAt else { return nil }
        if let coolsDownAt, now < coolsDownAt { return nil }

        var elapsed = 0.0
        if let lastTimestamp {
            guard now > lastTimestamp else { return nil }
            elapsed = now - lastTimestamp
            if elapsed > tuning.longestGap {
                forgetMotion()
                elapsed = 0
            }
        }
        lastTimestamp = now

        let speed = max(abs(sample.pitchRadPerSec), abs(sample.yawRadPerSec))
        if speed < tuning.stillSpeed {
            let since = stillSince ?? now
            stillSince = since
            guard now - since >= tuning.settleSeconds else {
                // Between two swings the head is slow for a moment. That is not the end.
                return nil
            }
            let finished = burst
            burst = nil
            isArmed = true
            guard let gesture = finished.flatMap(classify) else { return nil }
            close()
            coolsDownAt = now + tuning.cooldownSeconds
            return YapHeadGestureEvent(promptID: window.id, prompt: window.prompt, gesture: gesture, timestamp: now)
        }

        stillSince = nil
        guard burst != nil || isArmed else { return nil }
        isArmed = false
        var motion = burst ?? Burst(start: now, lastMotion: now)
        motion.lastMotion = now
        motion.pitch.add(sample.pitchRadPerSec, seconds: elapsed, swingSpeed: tuning.swingSpeed)
        motion.yaw.add(sample.yawRadPerSec, seconds: elapsed, swingSpeed: tuning.swingSpeed)
        // One that goes on and on is a song, or a walk. The head has to come to rest first.
        burst = now - motion.start > tuning.gestureSeconds.upperBound ? nil : motion
        return nil
    }

    private func classify(_ burst: Burst) -> YapHeadGesture? {
        guard tuning.gestureSeconds.contains(burst.lastMotion - burst.start) else { return nil }
        // Energy is the square of speed.
        let dominance = tuning.axisDominance * tuning.axisDominance
        if tuning.swings.contains(burst.pitch.swings), burst.pitch.energy >= burst.yaw.energy * dominance {
            return .nod
        }
        if tuning.swings.contains(burst.yaw.swings), burst.yaw.energy >= burst.pitch.energy * dominance {
            return .shake
        }
        return nil
    }

    private mutating func forgetMotion() {
        burst = nil
        lastTimestamp = nil
        stillSince = nil
        isArmed = false
    }
}
