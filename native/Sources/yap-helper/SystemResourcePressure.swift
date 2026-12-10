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

/// Lightweight, zero-overhead evaluator for system resource contention shown as a subtle
/// warning icon in Yap's HUD chip. Designed to be queried on-demand while the HUD is active
/// (no background threads or idle timers).
enum SystemResourcePressureMonitor {
    /// 1-minute load average ratio (`load1m / activeProcessorCount`) at or above which
    /// the system is considered under heavy CPU contention.
    static let highLoadRatioThreshold: Double = 1.15

    static let thermalReason = "Mac is thermally throttled — processing may be slower"
    static let migrationReason = "Updating older meeting transcripts — may be slightly slower"
    static let lowPowerReason = "Low Power Mode active — processing may be slower"
    static let heavyLoadReason = "System under heavy load — processing may be slower"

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
