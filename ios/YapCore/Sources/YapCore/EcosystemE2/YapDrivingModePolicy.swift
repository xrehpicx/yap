import Foundation

/// What says that the user is driving.
public struct YapDrivingContext: Codable, Equatable, Sendable {
    public var isCarPlayConnected: Bool
    public var isAutomotiveBluetooth: Bool
    /// Set by the user, and then it decides: a passenger is not driving, and an old car says
    /// nothing. `nil` leaves it to the car.
    public var manualDrivingOverride: Bool?

    public init(isCarPlayConnected: Bool = false, isAutomotiveBluetooth: Bool = false, manualDrivingOverride: Bool? = nil) {
        self.isCarPlayConnected = isCarPlayConnected
        self.isAutomotiveBluetooth = isAutomotiveBluetooth
        self.manualDrivingOverride = manualDrivingOverride
    }

    public var isDriving: Bool {
        manualDrivingOverride ?? (isCarPlayConnected || isAutomotiveBluetooth)
    }
}

/// How Yap behaves while the user drives.
public struct YapDrivingModeProfile: Equatable, Sendable {
    public let isDrivingActive: Bool
    /// How much larger what is tapped to talk is.
    public let voiceTargetScale: Double
    /// How much longer a pause may be before a dictation ends: people stop talking at a
    /// junction, not at the end of a sentence.
    public let dictationEndpointingMultiplier: Double
    public let preferVoiceOverTyping: Bool
    public let suppressSwipeNudges: Bool
    /// Yap may say back what it did.
    public let spokenConfirmationAllowed: Bool
}

public enum YapDrivingModePolicy {
    public static let drivingVoiceTargetScale = 1.35
    public static let drivingEndpointingMultiplier = 1.4

    /// - Parameter allowCarSpeakerConfirmation: the user has turned this on. Everybody in the car
    ///   hears its speakers, so without it Yap confirms only into headphones.
    public static func profile(
        for context: YapDrivingContext,
        route: YapAudioOutputRoute,
        isPrivacyLocked: Bool,
        allowCarSpeakerConfirmation: Bool = false
    ) -> YapDrivingModeProfile {
        let isDriving = context.isDriving
        return YapDrivingModeProfile(
            isDrivingActive: isDriving,
            voiceTargetScale: isDriving ? drivingVoiceTargetScale : 1,
            dictationEndpointingMultiplier: isDriving ? drivingEndpointingMultiplier : 1,
            preferVoiceOverTyping: isDriving,
            suppressSwipeNudges: isDriving,
            spokenConfirmationAllowed: isDriving && !isPrivacyLocked
                && (route.isPrivateHeadphones || (route == .carAudio && allowCarSpeakerConfirmation))
        )
    }
}
