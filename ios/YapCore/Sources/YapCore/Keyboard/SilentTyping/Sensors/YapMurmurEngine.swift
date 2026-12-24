import Foundation

// Murmur: hold the iPhone to the ear like a call, and whisper. What counts as holding it there, when
// that may start anything, and when it is over. Plain values in and answers out: Yap reads the
// sensors and has the microphone (`YapMurmurService`).

// MARK: - The two ways to whisper

/// What Murmur goes by for a whisper, and for one on the breath in.
public struct YapMurmurProfile: Equatable, Sendable {
    /// At the ear for this long without a breath of anything, nothing more is waited for.
    public var silenceLimit: TimeInterval
    /// The same where the proximity sensor cannot say that it is an ear.
    public var unsureSilenceLimit: TimeInterval
    /// How far over the room a level has to be to be a voice, on the meter's 0 to 1.
    public var margin: Double
    /// How long it has to be.
    public var onset: TimeInterval
    /// Nothing more is taken in after this.
    public var longest: TimeInterval

    public static let whisper = YapMurmurProfile(
        silenceLimit: 8, unsureSilenceLimit: 5, margin: 0.03, onset: 0.3, longest: 120
    )
    /// Experimental. There is less to hear, and a pause after each breath to let it out.
    public static let inhale = YapMurmurProfile(
        silenceLimit: 14, unsureSilenceLimit: 8, margin: 0.015, onset: 0.2, longest: 120
    )

    public static func chosen(in config: YapSilentTypingConfig) -> YapMurmurProfile {
        config.isOn(.murmurInhale) ? .inhale : .whisper
    }
}

/// Hears a whisper in the level of the microphone. Detectors of speech are made for voices, and a
/// whisper has none.
public struct YapMurmurBreath: Equatable, Sendable {
    private var room: Double?
    private var since: TimeInterval?
    private var last: TimeInterval?
    public private(set) var isHeard = false

    public init() {}

    public mutating func level(_ level: Double, at now: TimeInterval, profile: YapMurmurProfile) {
        guard level.isFinite, now.isFinite, !isHeard else { return }
        defer { last = now }
        guard let room, let last, now >= last else {
            room = level
            since = nil
            return
        }
        // Down to a quieter room at once, and up only slowly: a whisper has gaps, a fan has none.
        self.room = level < room ? level : room + (level - room) * min((now - last) * 0.15, 1)
        guard level - room >= profile.margin else {
            since = nil
            return
        }
        if since == nil { since = now }
        if let since, now - since >= profile.onset { isHeard = true }
    }
}

// MARK: - The pose

/// Whether the iPhone is at the ear.
///
/// With Yap in front the proximity sensor says so, by the same rules as Raise to Talk. iOS does not
/// run that sensor for an app that is not in front, so over another app there is only gravity. More
/// is asked of it then: that the iPhone was being looked at a moment ago, and that it is now upright,
/// edge-on and tilted to one side, as it is along a cheek and as it is not when somebody only holds
/// it up to read.
public struct YapMurmurPose: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        case raised, lowered
    }

    static let liftWindow: TimeInterval = 1.8
    static let settle: TimeInterval = 0.4
    static let lowerAfter: TimeInterval = 0.35
    /// Longer without a reading, and nobody knows what happened meanwhile.
    static let longestGap: TimeInterval = 1

    private var usesProximity: Bool?
    private var sensor = YapRaisePoseEngine()
    private var viewedAt: TimeInterval?
    private var atEarSince: TimeInterval?
    private var awaySince: TimeInterval?
    private var last: TimeInterval?
    public private(set) var isRaised = false

    public init() {}

    /// Gravity as Core Motion has it, in g.
    ///
    /// - Parameters:
    ///   - usesProximity: the sensor is there to be asked.
    ///   - isNear: what it says; `nil` while it has only just been switched on.
    public mutating func reading(
        x: Double, y: Double, z: Double, usesProximity: Bool, isNear: Bool?, uptime: TimeInterval
    ) -> Event? {
        guard x.isFinite, y.isFinite, z.isFinite, uptime.isFinite else { return nil }
        let isStale = last.map { uptime < $0 || uptime - $0 > Self.longestGap } ?? false
        if usesProximity != self.usesProximity || isStale {
            let wasRaised = isRaised
            self = YapMurmurPose()
            self.usesProximity = usesProximity
            last = uptime
            if wasRaised { return .lowered }
        }
        last = uptime
        guard usesProximity else { return gravity(x: -x, y: -y, z: -z, at: uptime) }
        if let isNear { sensor.proximity(isNear: isNear, uptime: uptime) }
        _ = sensor.deviceGravity(x: x, y: y, z: z, uptime: uptime)
        guard sensor.isRaised != isRaised else { return nil }
        isRaised = sensor.isRaised
        return isRaised ? .raised : .lowered
    }

    /// The other way round on every axis: positive on the side that is up.
    private mutating func gravity(x: Double, y: Double, z: Double, at now: TimeInterval) -> Event? {
        if isRaised {
            guard y < 0.05 || abs(z) > 0.65 || abs(x) < 0.12 else {
                awaySince = nil
                return nil
            }
            let since = awaySince ?? now
            awaySince = since
            guard now - since >= Self.lowerAfter else { return nil }
            isRaised = false
            awaySince = nil
            atEarSince = nil
            viewedAt = nil
            return .lowered
        }
        guard y > 0.2, abs(z) < 0.45, (0.3...0.97).contains(abs(x)) else {
            if z > 0.3, y > -0.1 { viewedAt = now }
            atEarSince = nil
            return nil
        }
        let since = atEarSince ?? now
        atEarSince = since
        guard let viewedAt, since - viewedAt <= Self.liftWindow, now - since >= Self.settle else { return nil }
        isRaised = true
        return .raised
    }
}

// MARK: - What may start

/// How things stand at the moment the iPhone is lifted. A lift may not have been meant, so everything
/// has to be known, and to be as it should.
public struct YapMurmurCircumstances: Equatable, Sendable {
    public var isSwitchedOn: Bool
    /// Every saved copy of the settings says that Privacy Lock is off.
    public var isPrivacyLockConfirmedOff: Bool
    public var isMicrophoneAllowed: Bool
    /// Yap is in front, or has the microphone running: iOS lets no app start it from behind another.
    public var canStartMicrophone: Bool
    public var isOnCall: Bool
    public var isAudioPlaying: Bool
    public var isDictating: Bool
    /// A dictation would pause it.
    public var isRecordingMeeting: Bool
    /// A turn of a meeting was picked to be heard at the ear, or a meeting is playing there.
    public var isEarForListening: Bool

    public init(
        isSwitchedOn: Bool, isPrivacyLockConfirmedOff: Bool, isMicrophoneAllowed: Bool, canStartMicrophone: Bool,
        isOnCall: Bool, isAudioPlaying: Bool, isDictating: Bool, isRecordingMeeting: Bool, isEarForListening: Bool
    ) {
        self.isSwitchedOn = isSwitchedOn
        self.isPrivacyLockConfirmedOff = isPrivacyLockConfirmedOff
        self.isMicrophoneAllowed = isMicrophoneAllowed
        self.canStartMicrophone = canStartMicrophone
        self.isOnCall = isOnCall
        self.isAudioPlaying = isAudioPlaying
        self.isDictating = isDictating
        self.isRecordingMeeting = isRecordingMeeting
        self.isEarForListening = isEarForListening
    }

    public var allowMurmur: Bool {
        isSwitchedOn && isPrivacyLockConfirmedOff && isMicrophoneAllowed && canStartMicrophone && !isOnCall
            && !isAudioPlaying && !isDictating && !isRecordingMeeting && !isEarForListening
    }
}

// MARK: - From the lift to the words

/// One Murmur, from the lift until its words are handed over or thrown away.
public struct YapMurmurSession: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case listening
        /// The microphone is off, and what was said is being read.
        case reading
    }

    public enum Command: Equatable, Sendable {
        /// Close the microphone and have it read.
        case finish
        /// Close it and keep nothing.
        case discard
    }

    /// Words that take longer than this to be read are not waited for.
    public static let readingLimit: TimeInterval = 30

    public private(set) var phase = Phase.idle
    /// The field it was started from.
    public private(set) var field: UInt32 = 0
    private var since: TimeInterval = 0
    private var limit: TimeInterval = 0
    private var profile = YapMurmurProfile.whisper
    private var breath = YapMurmurBreath()

    public init() {}

    /// - Parameter isSure: the proximity sensor was asked as well.
    /// - Returns: whether to start listening.
    public mutating func raise(
        field: UInt32, isSure: Bool, profile: YapMurmurProfile, at now: TimeInterval, in circumstances: YapMurmurCircumstances
    ) -> Bool {
        guard phase == .idle, circumstances.allowMurmur else { return false }
        self = YapMurmurSession()
        phase = .listening
        self.field = field
        self.profile = profile
        since = now
        limit = isSure ? profile.silenceLimit : profile.unsureSilenceLimit
        return true
    }

    public mutating func level(_ level: Double, at now: TimeInterval) {
        guard phase == .listening else { return }
        breath.level(level, at: now, profile: profile)
    }

    /// The iPhone is down again. What was said is read, also when nothing was heard: a whisper may
    /// have been too quiet for the meter.
    public mutating func lower(at now: TimeInterval) -> Command? {
        guard phase == .listening else { return nil }
        recordingEnded(at: now)
        return .finish
    }

    /// Nothing more is recorded, whoever saw to that. The words are still to come.
    public mutating func recordingEnded(at now: TimeInterval) {
        guard phase == .listening else { return }
        phase = .reading
        since = now
    }

    /// - Parameter hasHeardSpeech: the recognizer, or the detector of voices, heard something.
    public mutating func tick(at now: TimeInterval, hasHeardSpeech: Bool) -> Command? {
        switch phase {
        case .idle: return nil
        case .listening:
            // What there is is read all the same: a whisper may have been too quiet for the meter,
            // and where there was none no words come of it.
            let isSilent = !hasHeardSpeech && !breath.isHeard && now - since >= limit
            return isSilent || now - since >= profile.longest ? lower(at: now) : nil
        case .reading:
            if now - since >= Self.readingLimit { self = YapMurmurSession() }
            return nil
        }
    }

    /// The field or the keyboard went, Privacy Lock came on, Yap left the front, or a finger was
    /// still typing. Words that come after this belong to nothing.
    public mutating func end() -> Command? {
        defer { self = YapMurmurSession() }
        return phase == .listening ? .discard : nil
    }

    /// The words are read. Returns the field they are for, `nil` when nobody waits for them.
    public mutating func wordsArrived(isEmpty: Bool) -> UInt32? {
        guard phase != .idle else { return nil }
        defer { self = YapMurmurSession() }
        return isEmpty ? nil : field
    }
}
