import Foundation

// What Yap's camera does when iOS takes it away, when it fails, and when the iPhone gets too
// hot for it. Plain values, so all of it is tested without a camera: `YapCameraController`
// hands in what AVFoundation says and does what comes back.

/// Why iOS has paused the camera.
public enum YapCameraInterruption: Equatable, Sendable {
    /// Yap is in the background, where no app has a camera.
    case background
    /// A call or an alarm has the microphone a clip was using.
    case soundInUse
    case cameraInUse
    /// Beside another app on the screen.
    case sharedScreen
    /// Too hot, or too little battery for it.
    case systemPressure
    case other

    /// From `AVCaptureSession.InterruptionReason`, by its raw value.
    public init(reasonCode: Int?) {
        switch reasonCode {
        case 1: self = .background
        case 2: self = .soundInUse
        case 3: self = .cameraInUse
        case 4: self = .sharedScreen
        case 5: self = .systemPressure
        default: self = .other
        }
    }

    /// The chip over the viewfinder. `nil` when there is nobody to read it.
    public var statusText: String? {
        switch self {
        case .background: return nil
        case .soundInUse: return "Paused during a call or alarm"
        case .cameraInUse: return "Camera in use by another app"
        case .sharedScreen: return "Camera needs the full screen"
        case .systemPressure: return "Paused to cool down"
        case .other: return "Camera paused"
        }
    }
}

/// How hard the camera is on the iPhone right now, as `AVCaptureDevice.SystemPressureState`
/// counts it.
public enum YapCameraPressure: Int, Comparable, CaseIterable, Sendable {
    case nominal
    /// Slightly elevated.
    case fair
    /// Highly elevated: a lower frame rate is advised.
    case serious
    case critical
    /// iOS stops the camera.
    case shutdown

    public static func < (lhs: YapCameraPressure, rhs: YapCameraPressure) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum YapCameraResiliencePolicy {
    // MARK: Frame Rate

    /// The most frames a second the camera takes under `pressure`. `nil`: no limit.
    ///
    /// A camera that has been open for a while is slightly warm, and iOS advises fewer frames only
    /// above that. The viewfinder stays at 60 there; the page's edge is looked for less often instead.
    public static func frameRateCap(for pressure: YapCameraPressure) -> Double? {
        switch pressure {
        case .nominal, .fair: return nil
        case .serious, .critical, .shutdown: return 24
        }
    }

    /// The frame rate to run at: the camera's own (`base`), lowered to what the pressure
    /// allows. In the middle of a clip it only ever goes down from `current`: a clip that
    /// changes pace each time the iPhone cools a little looks worse than a slower one.
    public static func frameRate(
        base: Double,
        pressure: YapCameraPressure,
        current: Double,
        isRecording: Bool
    ) -> Double {
        guard base.isFinite, base > 0 else { return base }
        let allowed = min(base, frameRateCap(for: pressure) ?? base)
        guard isRecording, current.isFinite, current > 0 else { return allowed }
        return min(allowed, current)
    }

    /// `wanted`, or the nearest frame rate the camera can be set to: a whole number, so that
    /// its frame duration is exact. A device that is set to a rate it does not support throws,
    /// so `nil` means leave it as it is.
    ///
    /// - Parameters:
    ///   - ranges: what the format supports.
    ///   - limits: what effects that are on (Center Stage, Portrait) allow. All of them hold.
    public static func supportedFrameRate(
        _ wanted: Double,
        ranges: [ClosedRange<Double>],
        limits: [ClosedRange<Double>] = []
    ) -> Double? {
        guard wanted.isFinite, wanted > 0 else { return nil }
        let candidates = ranges.compactMap { range -> Double? in
            var low = range.lowerBound
            var high = range.upperBound
            for limit in limits {
                low = max(low, limit.lowerBound)
                high = min(high, limit.upperBound)
            }
            low = max(1, low.rounded(.up))
            high = high.rounded(.down)
            guard low <= high else { return nil }
            return min(max(wanted.rounded(), low), high)
        }
        return candidates.min { abs($0 - wanted) < abs($1 - wanted) }
    }

    // MARK: Clips

    /// Whether the file a recording left behind is a clip to keep. A clip that a call, the
    /// lock button or the heat cut short ends with an error and is whole all the same: iOS
    /// says so in the error (`AVErrorRecordingSuccessfullyFinishedKey`).
    public static func keepsClip(hasError: Bool, finishedSuccessfully: Bool?) -> Bool {
        !hasError || finishedSuccessfully == true
    }
}

/// How often, and how soon, the camera is started again after it failed. It gives up after a
/// few tries in a row and leaves "Try Again" to the user, so a camera that is really broken
/// is not restarted for ever.
public struct YapCameraRetryBudget: Equatable, Sendable {
    public struct Attempt: Equatable, Sendable {
        /// Seconds to wait first.
        public var delay: TimeInterval
        /// Take the camera out of the session and put it back in, not only start it again.
        public var rebuilds: Bool

        public init(delay: TimeInterval, rebuilds: Bool) {
            self.delay = delay
            self.rebuilds = rebuilds
        }
    }

    public static let delays: [TimeInterval] = [0.3, 0.8, 2, 4]
    /// A failure this long after the last try is a new one, with all its tries. It is well
    /// over the longest delay, so tries that keep failing always run out.
    public static let stableAfter: TimeInterval = 30

    public private(set) var used = 0
    private var lastAttempt: TimeInterval?

    public init() {}

    /// The next try, or `nil` when there have been enough. `now` is in seconds, from a clock
    /// that does not go back.
    ///
    /// - Parameter mediaServicesWereReset: everything the session had is gone, and starting
    ///   it again is not enough.
    public mutating func next(now: TimeInterval, mediaServicesWereReset: Bool) -> Attempt? {
        if let lastAttempt, now - lastAttempt >= Self.stableAfter {
            used = 0
        }
        guard used < Self.delays.count else { return nil }
        let attempt = Attempt(delay: Self.delays[used], rebuilds: mediaServicesWereReset || used > 0)
        used += 1
        lastAttempt = now + attempt.delay
        return attempt
    }

    public mutating func reset() {
        self = YapCameraRetryBudget()
    }
}
