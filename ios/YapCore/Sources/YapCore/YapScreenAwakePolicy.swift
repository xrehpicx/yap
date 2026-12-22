import Foundation

// Whether the screen stays on while Yap records, and whether it goes dark when the iPhone is
// put face-down. Plain values in, a decision out: nothing here reads a sensor or touches the
// screen. `YapScreenAwakeCoordinator` in the app does both.

/// What the screen should do.
public struct YapScreenAwakeDecision: Equatable, Sendable {
    /// The iPhone does not lock itself (`isIdleTimerDisabled`).
    public var keepAwake: Bool
    /// The screen goes dark and ignores touches while something covers it
    /// (`isProximityMonitoringEnabled`).
    public var enableProximityDimming: Bool

    public init(keepAwake: Bool, enableProximityDimming: Bool) {
        self.keepAwake = keepAwake
        self.enableProximityDimming = enableProximityDimming
    }

    /// The screen as iOS has it without Yap: what everything ends on.
    public static let released = YapScreenAwakeDecision(keepAwake: false, enableProximityDimming: false)

    /// The same, with the proximity sensor on for as long as a meeting is played back that may
    /// be held to the ear. There is one switch for the two, and either is enough.
    public func watchingForEar(_ isWatching: Bool) -> YapScreenAwakeDecision {
        YapScreenAwakeDecision(
            keepAwake: keepAwake, enableProximityDimming: enableProximityDimming || isWatching
        )
    }
}

/// Where Yap is, as iOS tells it.
public enum YapAppActivity: CaseIterable, Sendable {
    /// On screen, and the one being used.
    case active
    /// On its way in or out, or under Control Center, a call or the app switcher.
    case inactive
    case background
}

public enum YapScreenAwakePolicy {
    /// Gravity along the screen's axis, in g: -1 on its back, 0 upright, 1 face-down. Past
    /// this the iPhone is lying on its screen.
    public static let faceDownGravityZ = 0.90
    /// Closer to flat than this, either way up, it is lying down and not propped up.
    public static let proppedGravityZ = 0.85

    /// - Parameters:
    ///   - isRecordingMeetingOrVideo: a meeting or a clip is being recorded right now.
    ///   - isCharging: on power.
    ///   - gravityZ: gravity along the screen's axis. `nil` when it is not known; a value
    ///     that is not a number, or that no resting iPhone can have, counts as not known.
    ///   - isTiltedSteady: the iPhone has been held in one position for a while: on a stand,
    ///     not in a hand (`YapSteadyTilt`).
    ///   - isCameraActive: Yap's viewfinder is on screen.
    ///   - isFilming: a clip is being recorded. A viewfinder left open in a meeting is not
    ///     that, and does not by itself keep the screen, and the camera, on for an hour.
    ///     Not said, recording with the viewfinder up is taken to be filming.
    ///   - appActivity: only an active Yap has a say over the screen.
    public static func decide(
        isRecordingMeetingOrVideo: Bool,
        isCharging: Bool,
        gravityZ: Double?,
        isTiltedSteady: Bool,
        isCameraActive: Bool,
        isFilming: Bool? = nil,
        appActivity: YapAppActivity = .active
    ) -> YapScreenAwakeDecision {
        guard isRecordingMeetingOrVideo, appActivity == .active else { return .released }
        if isFilming ?? isCameraActive {
            return YapScreenAwakeDecision(keepAwake: true, enableProximityDimming: false)
        }
        let gravity = known(gravityZ)
        // On its screen: nobody is reading it, on power or not. The recording carries on.
        // Not with the viewfinder up: held over a page on a desk, the iPhone is face-down too.
        if !isCameraActive, let gravity, gravity > faceDownGravityZ {
            return YapScreenAwakeDecision(keepAwake: false, enableProximityDimming: true)
        }
        let isPropped = isTiltedSteady && gravity.map { abs($0) < proppedGravityZ } == true
        return YapScreenAwakeDecision(keepAwake: isCharging || isPropped, enableProximityDimming: false)
    }

    /// Whether how the iPhone lies is worth reading: only when `decide` would use it.
    public static func readsMotion(isRecording: Bool, isFilming: Bool, appActivity: YapAppActivity) -> Bool {
        isRecording && !isFilming && appActivity == .active
    }

    /// A reading that can be gravity. A little over 1 is the sensor's own error.
    private static func known(_ gravityZ: Double?) -> Double? {
        guard let gravityZ, gravityZ.isFinite, abs(gravityZ) <= 1.5 else { return nil }
        return gravityZ
    }
}

/// Tells an iPhone on a stand from one in a hand: it is steady once gravity has pointed the
/// same way for several readings in a row.
public struct YapSteadyTilt: Sendable {
    /// Three seconds, at the two readings a second the app takes.
    public static let readingsNeeded = 6
    /// How far gravity may turn and still be the same position, in degrees.
    public static let toleranceDegrees = 3.0

    private var anchor: (x: Double, y: Double, z: Double)?
    private var readings = 0

    public init() {}

    public var isSteady: Bool { readings >= Self.readingsNeeded }

    /// Takes the next reading of gravity. One that is not a direction starts it over.
    public mutating func add(x: Double, y: Double, z: Double) {
        let length = (x * x + y * y + z * z).squareRoot()
        guard length.isFinite, length > 0.1 else {
            reset()
            return
        }
        let next = (x: x / length, y: y / length, z: z / length)
        if let anchor {
            let cosine = anchor.x * next.x + anchor.y * next.y + anchor.z * next.z
            if cosine >= cos(Self.toleranceDegrees * .pi / 180) {
                readings = min(readings + 1, Self.readingsNeeded)
                return
            }
        }
        // Moved: this is the position the next readings are measured against.
        anchor = next
        readings = 1
    }

    public mutating func reset() {
        anchor = nil
        readings = 0
    }
}
