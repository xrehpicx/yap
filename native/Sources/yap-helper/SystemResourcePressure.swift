import Darwin
import Foundation

/// Represents whether the Mac is currently experiencing resource contention that may make
/// on-device dictation, transcription, or Read Aloud slower than usual.
enum ResourcePressureState: Equatable, Sendable {
    case normal
    case constrained(reason: String)

    var reason: String? {
        switch self {
        case .normal: return nil
        case .constrained(let reason): return reason
        }
    }

    var isConstrained: Bool {
        reason != nil
    }
}

/// Context describing the active HUD phase and how long it has been waiting, used to strictly
/// gate the amber slow-processing warning icon on actual observed latency.
enum HUDLatencyWarningContext: Equatable, Sendable {
    /// Active microphone recording — NEVER displays the slow-processing warning icon.
    case listening
    /// Post-key-up dictation transcription waiting for the transcript/paste.
    case transcribing(elapsedSeconds: TimeInterval)
    /// Read Aloud startup waiting for the first audio frame to begin playing.
    case readAloudStartup(elapsedSeconds: TimeInterval, hasStartedAudio: Bool)
    /// Idle, finished, copy prompt, or status message — NEVER displays the warning icon.
    case inactive
}

/// Lightweight, zero-overhead evaluator for system resource contention shown as a subtle
/// warning icon in Yap's HUD chip ONLY when processing is actually taking longer than normal.
/// Designed to be queried on-demand while waiting (no background threads or idle timers).
enum SystemResourcePressureMonitor {
    /// 1-minute load average ratio (`load1m / activeProcessorCount`) at or above which
    /// the system is considered under heavy CPU contention.
    static let highLoadRatioThreshold: Double = 1.15

    /// Minimum transcribing wait (seconds) before revealing the warning icon when resource
    /// pressure is detected. Instant/fast dictations (`< 1.0 s`) NEVER show the icon.
    static let transcribingPressureDelaySeconds: TimeInterval = 1.0
    /// Minimum transcribing wait (seconds) before revealing a generic slow-processing warning
    /// even when no OS sensor flag is raised.
    static let transcribingUnexplainedSlowDelaySeconds: TimeInterval = 1.5
    /// Minimum Read Aloud synthesis wait (seconds) before first audio arrives before revealing
    /// the warning icon. Clears immediately once voice starts playing.
    static let readAloudStartupDelaySeconds: TimeInterval = 1.2

    static let thermalReason = "Mac is thermally throttled — taking longer than usual"
    static let migrationReason = "Updating older meeting transcripts — taking longer than usual"
    static let lowPowerReason = "Low Power Mode active — taking longer than usual"
    static let heavyLoadReason = "System under heavy load — taking longer than usual"
    static let genericSlowReason = "Taking longer than usual"

    /// Latency-gated HUD warning evaluator: NEVER reveals the amber warning icon during normal
    /// recording or fast runs (`< 1.0 s` transcribing / `< 1.2 s` Read Aloud startup), even when
    /// system load is high.
    static func latencyGatedWarningReason(
        context: HUDLatencyWarningContext,
        pressure: ResourcePressureState
    ) -> String? {
        switch context {
        case .listening, .inactive:
            return nil
        case .transcribing(let elapsed):
            guard elapsed.isFinite, elapsed >= transcribingPressureDelaySeconds else {
                return nil
            }
            if let reason = pressure.reason {
                return reason
            }
            return elapsed >= transcribingUnexplainedSlowDelaySeconds ? genericSlowReason : nil
        case .readAloudStartup(let elapsed, let hasStartedAudio):
            guard !hasStartedAudio, elapsed.isFinite, elapsed >= readAloudStartupDelaySeconds else {
                return nil
            }
            return pressure.reason ?? genericSlowReason
        }
    }

    /// Pure deterministic evaluator for unit tests and live sampling.
    /// Priority order:
    /// 1. Serious / critical macOS thermal throttling
    /// 2. Background older-meeting transcript migration actively refinalizing
    /// 3. macOS Low Power Mode
    /// 4. High 1-minute system CPU load average (`>= activeProcessorCount * 1.15`)
    static func evaluate(
        thermalState: ProcessInfo.ThermalState,
        isLowPowerMode: Bool,
        load1m: Double?,
        coreCount: Int,
        isMigratingMeetings: Bool
    ) -> ResourcePressureState {
        if thermalState == .serious || thermalState == .critical {
            return .constrained(reason: thermalReason)
        }
        if isMigratingMeetings {
            return .constrained(reason: migrationReason)
        }
        if isLowPowerMode {
            return .constrained(reason: lowPowerReason)
        }
        if let load1m, coreCount > 0, load1m.isFinite,
           load1m >= Double(coreCount) * highLoadRatioThreshold
        {
            return .constrained(reason: heavyLoadReason)
        }
        return .normal
    }

    /// Fast, non-blocking 1-minute system load average via `getloadavg(3)`.
    static func currentLoadAverage1m() -> Double? {
        var loads: [Double] = [0]
        let count = getloadavg(&loads, 1)
        guard count == 1, loads[0].isFinite, loads[0] >= 0 else { return nil }
        return loads[0]
    }

    /// Samples current macOS thermal state, Low Power Mode, 1-minute load average, and
    /// active background meeting migration status without blocking.
    static func currentState(isMigratingMeetings: Bool) -> ResourcePressureState {
        let info = ProcessInfo.processInfo
        return evaluate(
            thermalState: info.thermalState,
            isLowPowerMode: info.isLowPowerModeEnabled,
            load1m: currentLoadAverage1m(),
            coreCount: max(1, info.activeProcessorCount),
            isMigratingMeetings: isMigratingMeetings
        )
    }
}
