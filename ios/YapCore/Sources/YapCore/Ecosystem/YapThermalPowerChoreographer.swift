import Foundation

// How hard Yap works while the iPhone is warm or short of power. Nothing is announced: the
// camera, the swipe trail and Ambient Listening ease off, and come back once the iPhone has
// been cooler for a while.

public enum YapThermalLevel: Int, Codable, CaseIterable, Comparable, Sendable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: YapThermalLevel, rhs: YapThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        // A state added after this was written is not a cooler one.
        @unknown default: self = .serious
        }
    }
}

public struct YapPowerReading: Equatable, Sendable {
    public var thermalState: YapThermalLevel
    public var isLowPowerMode: Bool
    /// 0 to 1. `nil` when iOS does not say; `UIDevice` says so with -1, which is taken too.
    public var batteryLevel: Double?
    public var isCharging: Bool
    /// There is a paired Mac to hand work to.
    public var isMacPaired: Bool

    public init(
        thermalState: YapThermalLevel,
        isLowPowerMode: Bool = false,
        batteryLevel: Double? = nil,
        isCharging: Bool = false,
        isMacPaired: Bool = false
    ) {
        self.thermalState = thermalState
        self.isLowPowerMode = isLowPowerMode
        self.batteryLevel = batteryLevel.flatMap { $0.isFinite && $0 >= 0 ? min($0, 1) : nil }
        self.isCharging = isCharging
        self.isMacPaired = isMacPaired
    }
}

public struct YapChoreographyProfile: Equatable, Sendable {
    public var cameraMaxFPS: Int
    public var keyboardTrailMaxHz: Int
    public var keyboardSpecularEnabled: Bool
    /// Ambient Listening's pauses between passes are this many times as long.
    public var ambientCadenceMultiplier: Double
    /// Hand work to the paired Mac when there is a choice. It does not overrule "This iPhone
    /// Only": `YapComputeRouter` still decides where audio may go.
    public var preferMacOffload: Bool

    public init(
        cameraMaxFPS: Int,
        keyboardTrailMaxHz: Int,
        keyboardSpecularEnabled: Bool,
        ambientCadenceMultiplier: Double,
        preferMacOffload: Bool
    ) {
        self.cameraMaxFPS = cameraMaxFPS
        self.keyboardTrailMaxHz = keyboardTrailMaxHz
        self.keyboardSpecularEnabled = keyboardSpecularEnabled
        self.ambientCadenceMultiplier = ambientCadenceMultiplier
        self.preferMacOffload = preferMacOffload
    }

    /// A cool iPhone with power to spare.
    public static let full = YapChoreographyProfile(
        cameraMaxFPS: 60, keyboardTrailMaxHz: 120, keyboardSpecularEnabled: true,
        ambientCadenceMultiplier: 1, preferMacOffload: false
    )
}

/// Turns readings into a profile, one step at a time.
///
/// Getting warmer counts at once. Getting cooler counts after `recoveryDwell`, and then by
/// one level: an iPhone going back and forth between two states settles on the warmer one
/// and the camera does not change its frame rate each time. Low Power Mode is a switch the
/// user or iOS turned, and is followed at once both ways.
public struct YapThermalPowerChoreographer: Equatable, Sendable {
    public static let defaultRecoveryDwell: TimeInterval = 30
    /// No iPhone takes longer than this to be trusted again.
    public static let maxRecoveryDwell: TimeInterval = 3600
    /// The battery is low at this level, and no longer low at `batteryRecovered`.
    public static let batteryLow = 0.20
    public static let batteryRecovered = 0.25

    public let recoveryDwell: TimeInterval
    /// The level Yap goes by. Never below the last reading.
    public private(set) var heldThermalLevel: YapThermalLevel = .nominal
    public private(set) var isBatteryLow = false
    public private(set) var profile = YapChoreographyProfile.full
    private var coolerSince: Date?

    /// - Parameter recoveryDwell: 1 second to an hour. What is outside is brought inside, and
    ///   what is not a number of seconds at all is the default.
    public init(recoveryDwell: TimeInterval = defaultRecoveryDwell) {
        self.recoveryDwell = recoveryDwell.isFinite
            ? min(max(1, recoveryDwell), Self.maxRecoveryDwell) : Self.defaultRecoveryDwell
    }

    /// When to call `update` again though nothing was reported: iOS says when the thermal
    /// state changes and is silent while it stays, and that is when Yap recovers. `nil`
    /// when there is nothing to recover from.
    public var nextReviewAt: Date? {
        coolerSince?.addingTimeInterval(recoveryDwell)
    }

    /// At a date that is none (not finite) only what needs no clock is followed: getting
    /// warmer, the battery and Low Power Mode. The wait for recovery stays as it was.
    @discardableResult
    public mutating func update(_ reading: YapPowerReading, at now: Date) -> YapChoreographyProfile {
        updateThermalLevel(reading.thermalState, at: now)
        updateBattery(reading)
        profile = Self.profile(
            thermal: heldThermalLevel,
            isLowPowerMode: reading.isLowPowerMode,
            isBatteryLow: isBatteryLow,
            isMacPaired: reading.isMacPaired
        )
        return profile
    }

    private mutating func updateThermalLevel(_ level: YapThermalLevel, at now: Date) {
        guard level < heldThermalLevel else {
            heldThermalLevel = level
            coolerSince = nil
            return
        }
        guard now.timeIntervalSince1970.isFinite else { return }
        guard let since = coolerSince, since <= now else {
            // The first cooler reading, or the clock was set back.
            coolerSince = now
            return
        }
        // One level for each full wait, so a late call catches up.
        let steps = Int(min(now.timeIntervalSince(since) / recoveryDwell, 3))
        guard steps > 0 else { return }
        heldThermalLevel = max(level, YapThermalLevel(rawValue: heldThermalLevel.rawValue - steps) ?? .nominal)
        coolerSince = heldThermalLevel > level ? since.addingTimeInterval(Double(steps) * recoveryDwell) : nil
    }

    private mutating func updateBattery(_ reading: YapPowerReading) {
        guard !reading.isCharging, let level = reading.batteryLevel else {
            isBatteryLow = false
            return
        }
        isBatteryLow = level <= Self.batteryLow || (isBatteryLow && level < Self.batteryRecovered)
    }

    /// The profile for a state that has lasted, without any history.
    ///
    /// `fair` is where an iPhone in use spends much of its time: it only makes the Mac the
    /// better place for work. What can be seen changes from `serious` on.
    public static func profile(
        thermal: YapThermalLevel, isLowPowerMode: Bool, isBatteryLow: Bool, isMacPaired: Bool
    ) -> YapChoreographyProfile {
        var profile = YapChoreographyProfile.full
        if thermal == .critical {
            profile.cameraMaxFPS = 24
            profile.ambientCadenceMultiplier = 2
        } else if thermal == .serious || isLowPowerMode {
            profile.cameraMaxFPS = 30
            profile.ambientCadenceMultiplier = 1.5
        }
        if thermal >= .serious || isLowPowerMode {
            profile.keyboardTrailMaxHz = 60
            profile.keyboardSpecularEnabled = false
        }
        profile.preferMacOffload = isMacPaired && (thermal >= .fair || isLowPowerMode || isBatteryLow)
        return profile
    }
}
