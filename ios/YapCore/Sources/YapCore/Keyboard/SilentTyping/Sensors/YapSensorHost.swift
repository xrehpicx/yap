import Foundation

/// What Yap listens for on behalf of a keyboard, and when it stops. `YapMurmurService` does what this
/// says and decides nothing itself.
///
/// It fails closed. With Privacy Lock on, or not known to be off, nothing is listened for. When Yap
/// goes to the background everything stops, and what was asked for by then is void: the field it was
/// for is gone. Behind another app something starts again only when a keyboard there asks, and only
/// while Voice Bridge or Ambient Listening is on.
public struct YapSensorHost: Equatable, Sendable {
    /// Which sensors are read.
    public struct Listening: Equatable, Sendable {
        public static let nothing = Listening()

        public var hearsTaps: Bool
        /// How the iPhone is watched for being raised to the ear. `nil` when it is not.
        public var murmur: YapPoseWatch?

        public init(hearsTaps: Bool = false, murmur: YapPoseWatch? = nil) {
            self.hearsTaps = hearsTaps
            self.murmur = murmur
        }
    }

    public struct Circumstances: Equatable, Sendable {
        public var config: YapSilentTypingConfig
        /// By what is saved (`YapSharedStore.isPrivacyLockConfirmedOff`), and by Yap itself.
        public var isPrivacyLockConfirmedOff: Bool
        /// The keyboard's own word in the App Group: it is up, in an ordinary field.
        public var isKeyboardUp: Bool
        /// Voice Bridge or Ambient Listening is on.
        public var hasVoiceSession: Bool

        public init(config: YapSilentTypingConfig, isPrivacyLockConfirmedOff: Bool, isKeyboardUp: Bool, hasVoiceSession: Bool) {
            self.config = config
            self.isPrivacyLockConfirmedOff = isPrivacyLockConfirmedOff
            self.isKeyboardUp = isKeyboardUp
            self.hasVoiceSession = hasVoiceSession
        }
    }

    public private(set) var lease: YapSensorLease?
    public private(set) var isInFront: Bool
    /// The field there was before the app in front changed. Its keyboard may ask once more.
    private var goneField: UInt32?

    public init(isInFront: Bool) { self.isInFront = isInFront }

    /// What a keyboard said, which may be that it asks for nothing any more.
    public mutating func asked(_ rawValue: UInt64, at now: TimeInterval) {
        let next = YapSensorLease(rawValue, now: now)
        if let next, next.field == goneField { return }
        lease = next
    }

    /// Another app is in front now, or Yap is, and with it another field. All sensors stop.
    public mutating func moved(toFront isInFront: Bool) {
        self.isInFront = isInFront
        goneField = lease?.field
        lease = nil
    }

    /// Privacy Lock went on. All sensors stop.
    public mutating func locked() { lease = nil }

    /// - Parameter circumstances: read from files, and so only asked for when a keyboard wants something.
    public mutating func listening(at now: TimeInterval, in circumstances: () -> Circumstances) -> Listening {
        if let lease, now >= lease.until { self.lease = nil }
        guard let lease else { return .nothing }
        let circumstances = circumstances()
        guard isInFront || circumstances.hasVoiceSession else {
            self.lease = nil
            return .nothing
        }
        guard circumstances.isKeyboardUp else { return .nothing }
        func runs(_ sensor: YapSilentFeature) -> Bool {
            circumstances.config.runs(sensor, isPrivacyLockConfirmedOff: circumstances.isPrivacyLockConfirmedOff)
        }
        // In front the proximity sensor is there to be asked. Behind another app iOS does not run it.
        return Listening(
            hearsTaps: lease.wants.contains(.backbeat) && runs(.backbeat),
            murmur: lease.wants.contains(.murmur) && runs(.murmur) ? (isInFront ? .raise : .flip) : nil
        )
    }
}

public extension YapSilentTypingConfig {
    /// Whether something that goes by a sensor may read it: it is switched on, and Privacy Lock is
    /// known to be off. Murmur, Backbeat, Lip Sync Taps and Glance Repair all ask this.
    func runs(_ sensor: YapSilentFeature, isPrivacyLockConfirmedOff: Bool) -> Bool {
        sensor.isBeta && isPrivacyLockConfirmedOff && isOn(sensor)
    }
}

public extension YapSharedStore {
    /// Privacy Lock is on by what is saved, or there is no telling. For what works on a new install
    /// too, where nothing was saved yet and `isPrivacyLockConfirmedOff` is not true either.
    var isPrivacyLockOnOrUnknown: Bool { savedPrivacyLock() == .onOrUnknown }

    /// No settings were ever saved here, so nobody switched Privacy Lock on.
    var hasNeverSavedSettings: Bool { savedPrivacyLock() == .neverSaved }
}
