import Foundation

// Raise to Talk and Flip to Pause: how the iPhone is being held, and what that may do. Plain
// values in, answers out: nothing here reads a sensor. `YapScreenAwakeCoordinator` in the app
// does, and `YapRaiseToTalk` there does what is decided here.

/// Works out how the phone is being held from gravity and the proximity sensor. The same
/// sequence and the same thresholds as Android's `PoseDetector`.
///
/// Raised is: the screen was being looked at, and within a moment the phone is upright and
/// covered. Needing that sequence is what keeps pockets, bags and tables from setting it off.
public struct YapRaisePoseEngine: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        case raised, lowered, faceDown, faceUp
    }

    // Gravity as Android has it, in m/s²: x to the right, y up, z out of the screen, and
    // positive on the side that is up. Times are in milliseconds.
    static let viewingZ = 3.0
    static let earMinimumY = 2.0
    static let earMaximumZ = 5.0
    static let raiseAfter = 200
    static let lowerAfter = 250
    static let liftWindow = 1_800
    static let faceDownZ = -8.3
    static let faceUpZ = -5.0
    static let settle = 400

    /// How long a sensor that was just switched on is given to say that it is covered, in
    /// seconds. iOS reads "not covered" until it knows better.
    public static let sensorWarmUp: TimeInterval = 0.5
    /// A dictation at the ear in which nobody speaks is over after this long, in seconds.
    public static let silenceLimit: TimeInterval = 12

    private static let never = Int.min / 2
    private static let standardGravity = 9.80665

    private var isNear = false
    private var nearSince = Self.never
    private var farSince = Self.never
    private var sawFar = false
    private var lastViewingAt = Self.never
    /// At the ear, since `.raised` and until `.lowered`.
    public private(set) var isRaised = false

    /// Which way up it was last settled on; `nil` before the first time.
    public private(set) var isFaceDown: Bool?
    private var faceCandidate = false
    private var faceCandidateSince = Self.never

    public init() {}

    // MARK: From an iPhone

    /// Gravity as Core Motion has it, in g: the other way round on every axis.
    ///
    /// - Parameter uptime: by the clock of `ProcessInfo.systemUptime`, like `proximity`'s.
    public mutating func deviceGravity(x: Double, y: Double, z: Double, uptime: TimeInterval) -> Event? {
        guard x.isFinite, y.isFinite, z.isFinite, let time = Self.milliseconds(uptime) else { return nil }
        let scale = -Self.standardGravity
        return gravity(x: x * scale, y: y * scale, z: z * scale, at: time)
    }

    public mutating func proximity(isNear: Bool, uptime: TimeInterval) {
        guard let time = Self.milliseconds(uptime) else { return }
        proximity(isNear: isNear, at: time)
    }

    private static func milliseconds(_ uptime: TimeInterval) -> Int? {
        guard uptime.isFinite, abs(uptime) < 1e12 else { return nil }
        return Int((uptime * 1_000).rounded())
    }

    // MARK: The State Machine

    mutating func proximity(isNear: Bool, at time: Int) {
        if !isNear { sawFar = true }
        if isNear == self.isNear, nearSince != Self.never || farSince != Self.never { return }
        self.isNear = isNear
        if isNear { nearSince = time } else { farSince = time }
    }

    mutating func gravity(x: Double, y: Double, z: Double, at time: Int) -> Event? {
        if let event = face(z: z, at: time) { return event }

        if isRaised {
            let isAway = !isNear && time - farSince >= Self.lowerAfter
            guard isAway || isFaceDown == true else { return nil }
            isRaised = false
            return .lowered
        }
        if !isNear, z > Self.viewingZ, y > -1 { lastViewingAt = time }

        let isAtEar = y > Self.earMinimumY && abs(z) < Self.earMaximumZ
        let covered = time - nearSince
        let isJustCovered = isNear && sawFar && (Self.raiseAfter...Self.liftWindow).contains(covered)
        let cameFromViewing = lastViewingAt != Self.never
            && (0...Self.liftWindow).contains(nearSince - lastViewingAt)
        guard isAtEar, isJustCovered, cameFromViewing else { return nil }
        isRaised = true
        return .raised
    }

    private mutating func face(z: Double, at time: Int) -> Event? {
        let isDown: Bool
        if z < Self.faceDownZ {
            isDown = true
        } else if z > Self.faceUpZ {
            isDown = false
        } else {
            // In between: whatever was last settled on.
            return nil
        }
        if faceCandidateSince == Self.never || isDown != faceCandidate {
            faceCandidate = isDown
            faceCandidateSince = time
        }
        guard isDown != isFaceDown, time - faceCandidateSince >= Self.settle else { return nil }
        let isFirst = isFaceDown == nil
        isFaceDown = isDown
        // The first one is not a flip: a phone that already lies face down stays as it is.
        return isFirst ? nil : (isDown ? .faceDown : .faceUp)
    }
}

// MARK: - Raise to Talk

/// The dictation that lifting the iPhone started, if there is one. Lowering it finishes that
/// one and no other: not one that was tapped, and not one that took its place.
public struct YapRaiseDictation: Equatable, Sendable {
    /// What is so at the moment the iPhone is lifted. A tap is meant; a lift may not be, so
    /// more stands in its way.
    public struct Circumstances: Equatable, Sendable {
        public var isMicrophoneAllowed: Bool
        /// On the phone, the iPhone goes to the ear for the call.
        public var isOnCall: Bool
        /// With Privacy Lock on nothing is recorded that nobody asked for by hand.
        public var isPrivacyLocked: Bool
        /// Something is to be heard, from Yap or another app, on whatever it is heard.
        public var isAudioPlaying: Bool

        public init(isMicrophoneAllowed: Bool, isOnCall: Bool, isPrivacyLocked: Bool, isAudioPlaying: Bool) {
            self.isMicrophoneAllowed = isMicrophoneAllowed
            self.isOnCall = isOnCall
            self.isPrivacyLocked = isPrivacyLocked
            self.isAudioPlaying = isAudioPlaying
        }

        public var allowDictation: Bool {
            isMicrophoneAllowed && !isOnCall && !isPrivacyLocked && !isAudioPlaying
        }
    }

    /// It is being recorded. Over once the recording is, and not only once it has been read.
    public private(set) var isRunning = false
    /// Nobody has spoken in it yet: `YapRaisePoseEngine.silenceLimit` applies.
    public private(set) var awaitsSpeech = false

    public init() {}

    /// The iPhone is at the ear. Returns whether a dictation is to be started.
    public mutating func raise(isDictating: Bool, in circumstances: Circumstances) -> Bool {
        guard !isRunning, !isDictating, circumstances.allowDictation else { return false }
        isRunning = true
        awaitsSpeech = true
        return true
    }

    /// Somebody spoke: from here on it is never thrown away for being silent.
    public mutating func heardSpeech() {
        awaitsSpeech = false
    }

    /// The iPhone is down again, or is no longer watched. Returns whether to finish the
    /// dictation.
    ///
    /// - Parameter isOwnDictation: the dictation running now is still the one that was started.
    public mutating func lower(isOwnDictation: Bool) -> Bool {
        defer { recordingEnded() }
        return isRunning && isOwnDictation
    }

    /// Nothing more is to be recorded, whatever ended it: Stop, a cancel, another dictation. What
    /// was recorded may still be waiting to be read, and is not thrown away for being silent any
    /// more. Whose it is stays known until it has been (`YapRaisedDictations`).
    public mutating func recordingEnded() {
        isRunning = false
        awaitsSpeech = false
    }
}

/// Which dictations a raise started, from their start until their words have been delivered, or
/// never will be. Longer than `YapRaiseDictation` goes on, which is over with the recording:
/// Privacy Lock throws away what a raise recorded wherever it has got to, the last word still
/// being waited for, the reading and the clean-up after it included.
///
/// By id and not "the one there is now": the next one, which was tapped, may be running already.
public struct YapRaisedDictations: Equatable, Sendable {
    private var open: Set<UUID> = []
    /// Thrown away, and whoever is still working on one has yet to ask.
    private var discarded: Set<UUID> = []

    public init() {}

    public mutating func started(_ id: UUID) {
        open.insert(id)
    }

    /// Privacy Lock came on. Returns the dictations to call off; none of them may be kept.
    public mutating func discardAll() -> Set<UUID> {
        defer { open = [] }
        discarded.formUnion(open)
        return open
    }

    /// It is over: its words are in, or it was cancelled, failed or replaced. Returns whether
    /// they may be kept, which is so for every dictation that no raise started.
    @discardableResult
    public mutating func settle(_ id: UUID) -> Bool {
        open.remove(id)
        return discarded.remove(id) == nil
    }
}

// MARK: - Flip to Pause

/// Whether Ambient Listening is paused because the iPhone was turned face down. Knows of its
/// own pause and no other, so turning the iPhone back over can only ever lift that one.
public struct YapFlipPause: Equatable, Sendable {
    public struct Situation: Equatable, Sendable {
        public var isEnabled: Bool
        public var isAmbientListening: Bool
        public var isMeetingActive: Bool
        public var isPrivacyLocked: Bool

        public init(isEnabled: Bool, isAmbientListening: Bool, isMeetingActive: Bool, isPrivacyLocked: Bool) {
            self.isEnabled = isEnabled
            self.isAmbientListening = isAmbientListening
            self.isMeetingActive = isMeetingActive
            self.isPrivacyLocked = isPrivacyLocked
        }

        /// Whether how the iPhone lies is worth reading. In a meeting on top of Ambient Listening
        /// too: it is what Ambient Listening comes back to when the meeting ends.
        public var isWatching: Bool { isEnabled && isAmbientListening }
    }

    /// Ambient Listening is to be paused. A meeting is not (`YapAmbientHolds`): under one this
    /// is what holds once it is over.
    public private(set) var isPaused = false
    /// It has kept Ambient Listening from hearing, and not only waited under a meeting.
    private var hasHeldAmbient = false

    public init() {}

    /// Returns `true` to pause, `false` to carry on, and `nil` when nothing changes.
    ///
    /// Only a flip pauses, or lying face down in a meeting; but any reading that is not face down
    /// lifts it, as the flip back may have been missed. With Privacy Lock on nothing starts to
    /// listen by itself: the pause is kept until the lock is off, or Ambient Listening is.
    public mutating func update(
        event: YapRaisePoseEngine.Event?, isFaceDown: Bool?, in situation: Situation
    ) -> Bool? {
        guard isPaused else {
            guard situation.isWatching,
                  event == .faceDown || (situation.isMeetingActive && isFaceDown == true) else { return nil }
            isPaused = true
            hasHeldAmbient = !situation.isMeetingActive
            return true
        }
        if !situation.isMeetingActive { hasHeldAmbient = true }
        if situation.isAmbientListening {
            if situation.isPrivacyLocked, hasHeldAmbient { return nil }
            // Switched off, nobody would be there to notice the iPhone being turned back.
            guard !situation.isEnabled || isFaceDown == false else { return nil }
        }
        isPaused = false
        hasHeldAmbient = false
        return false
    }
}

/// The ways a capture is held with `.user`: the Pause button of a meeting, the iPhone lying face
/// down, and somebody nearby in Ghost Mode. The capture is held for as long as any of them holds.
///
/// Kept here and not as a `YapRecordingPauseReason` of its own: those are saved and sent to a
/// paired Mac, and one that does not know the reason could not read what it is in. That somebody
/// in Ghost Mode was near is not to be saved or sent at all.
public struct YapAmbientHolds: Equatable, Sendable {
    public private(set) var isHeldByUser = false
    /// Stays through a meeting, in which it holds nothing: the iPhone may lie face down still
    /// when Ambient Listening comes back.
    public private(set) var isHeldByFlip = false
    /// Holds a meeting as well: whoever is near does not want to be in that either.
    public private(set) var isHeldByGhost = false
    private var isMeetingActive = false

    public init() {}

    public var isHeld: Bool { isHeldByUser || isHeldByGhost || (isHeldByFlip && !isMeetingActive) }

    /// Returns whether the capture is held, all told.
    public mutating func set(_ isHeld: Bool, byFlip: Bool) -> Bool {
        if byFlip { isHeldByFlip = isHeld } else { isHeldByUser = isHeld }
        return self.isHeld
    }

    /// Somebody nearby is in Ghost Mode, or no longer. Returns whether the capture is held, all told.
    public mutating func setGhost(_ isHeld: Bool) -> Bool {
        isHeldByGhost = isHeld
        return self.isHeld
    }

    /// A capture begins, paused for `reasons`. Returns everything it is paused for.
    public mutating func begin(pausedFor reasons: Set<YapRecordingPauseReason>) -> Set<YapRecordingPauseReason> {
        isHeldByUser = reasons.contains(.user)
        return isHeld ? reasons.union([.user]) : reasons
    }

    /// A meeting begins, and is recorded whichever way up the iPhone lies, or ends, and a flip
    /// holds again. Returns whether the capture is held, all told.
    public mutating func setMeeting(isActive: Bool) -> Bool {
        isMeetingActive = isActive
        return isHeld
    }
}
