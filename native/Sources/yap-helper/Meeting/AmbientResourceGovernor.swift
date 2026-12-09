import Darwin
import Foundation
import IOKit.ps

// MARK: - Resource-Aware Progressive Finalization

/// How aggressively Always-On Ambient finalizes sealed slices right now.
/// Ordered slowest → fastest so tiers compare by how much work they allow.
enum AmbientResourceTier: Int, Comparable, Sendable, CaseIterable {
    /// Low Power Mode, battery < 20 %, or thermal >= `.serious`: queue only, finalize nothing.
    case deferred = 0
    /// Battery 20–30 %: long slices, minimal duty cycle.
    case saver = 1
    /// Battery >= 30 % or `.fair` thermal: moderate cadence.
    case balanced = 2
    /// AC power, `.nominal`, idle CPU, empty backlog, fast jobs: near-live progressive slices.
    case fast = 3

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var label: String {
        switch self {
        case .fast: return "Fast"
        case .balanced: return "Balanced"
        case .saver: return "Saver"
        case .deferred: return "Deferred"
        }
    }

    /// Whether this tier may spend an LLM call on an early (first-minute) episode title.
    var allowsEarlyTitle: Bool { self == .fast || self == .balanced }
}

/// Slice cadence + process priority for one tier.
struct AmbientCadence: Equatable, Sendable {
    /// Soft / hard cut for the first slice of an episode (short so the moment appears quickly).
    var firstSliceSoftMaxSeconds: Double
    var firstSliceHardMaxSeconds: Double
    /// Soft / hard cut for every later slice.
    var softMaxSliceSeconds: Double
    var hardMaxSliceSeconds: Double
    /// Audio carried into the next slice on rolling cuts (speaker + word seam matching).
    var overlapSeconds: Double
    /// Silence that seals a slice once it holds `minSpeechForShortSilenceSealSeconds` of speech.
    var silenceSliceSeconds: Double
    /// Short-slice guard: a silence seal before `longSilenceSealSeconds` needs this much speech.
    var minSpeechForShortSilenceSealSeconds: Double
    /// Silence that always seals a slice, whatever its speech content.
    var longSilenceSealSeconds: Double
    var qos: DispatchQoS.QoSClass
    /// Warm worker idle TTL (shorter on battery so ML RAM is returned sooner).
    var workerIdleTTLSeconds: Double

    static func forTier(_ tier: AmbientResourceTier, onACPower: Bool = true) -> AmbientCadence {
        let ttl: Double = onACPower ? 120 : 60
        switch tier {
        case .fast:
            return AmbientCadence(
                firstSliceSoftMaxSeconds: 40, firstSliceHardMaxSeconds: 60,
                softMaxSliceSeconds: 90, hardMaxSliceSeconds: 120,
                overlapSeconds: 10, silenceSliceSeconds: 12,
                minSpeechForShortSilenceSealSeconds: 8, longSilenceSealSeconds: 35,
                qos: .utility, workerIdleTTLSeconds: ttl)
        case .balanced:
            return AmbientCadence(
                firstSliceSoftMaxSeconds: 60, firstSliceHardMaxSeconds: 90,
                softMaxSliceSeconds: 180, hardMaxSliceSeconds: 240,
                overlapSeconds: 12, silenceSliceSeconds: 20,
                minSpeechForShortSilenceSealSeconds: 8, longSilenceSealSeconds: 35,
                qos: .background, workerIdleTTLSeconds: ttl)
        case .saver, .deferred:
            // Deferred keeps capturing on the Saver cadence; it just doesn't finalize.
            return AmbientCadence(
                firstSliceSoftMaxSeconds: 120, firstSliceHardMaxSeconds: 180,
                softMaxSliceSeconds: 600, hardMaxSliceSeconds: 720,
                overlapSeconds: 20, silenceSliceSeconds: 35,
                minSpeechForShortSilenceSealSeconds: 8, longSilenceSealSeconds: 35,
                qos: .background, workerIdleTTLSeconds: ttl)
        }
    }
}

enum AmbientResourceGovernor {
    struct Inputs: Equatable, Sendable {
        var onACPower: Bool = true
        /// 0–100, nil when the Mac has no battery.
        var batteryPercent: Int? = nil
        var thermal: ProcessInfo.ThermalState = .nominal
        var lowPowerMode: Bool = false
        /// 1-minute load average divided by active CPU count (0 = idle, 1 = saturated).
        var normalizedLoad: Double = 0
        /// Sealed slices waiting to be finalized (excluding the one in flight).
        var backlog: Int = 0
        /// Recent finalize real-time factor (processing seconds / audio seconds), nil = unknown.
        var jobRTF: Double? = nil
        /// `Config.ambientDeferOnBatteryThermal`; when off, Deferred degrades to Saver.
        var allowDeferral: Bool = true

        /// Fixed "everything idle on AC" inputs (tests and hardware-less controllers).
        static let nominal = Inputs()
    }

    /// Pure tier decision (no hysteresis).
    static func decide(_ i: Inputs) -> AmbientResourceTier {
        let lowBattery = !i.onACPower && (i.batteryPercent.map { $0 < 20 } ?? false)
        let hot = i.thermal == .serious || i.thermal == .critical
        if i.lowPowerMode || lowBattery || hot {
            return i.allowDeferral ? .deferred : .saver
        }
        if !i.onACPower, let pct = i.batteryPercent, pct < 30 {
            return .saver
        }
        if i.onACPower, i.thermal == .nominal, i.normalizedLoad < 0.6, i.backlog == 0, (i.jobRTF ?? 0) < 0.15 {
            return .fast
        }
        return .balanced
    }

    // MARK: Live inputs

    /// 1-minute load average normalized by active CPU count.
    static func currentNormalizedLoad() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) >= 1 else { return 0 }
        let cpus = max(1, ProcessInfo.processInfo.activeProcessorCount)
        return loads[0] / Double(cpus)
    }
}

/// Instant downgrade / delayed (60 s) upgrade hysteresis on top of `AmbientResourceGovernor.decide`.
struct AmbientTierHysteresis: Sendable {
    var upgradeDelaySeconds: TimeInterval = 60
    private(set) var current: AmbientResourceTier
    private var upgradeCandidateSince: Date?

    init(initial: AmbientResourceTier = .balanced, upgradeDelaySeconds: TimeInterval = 60) {
        self.current = initial
        self.upgradeDelaySeconds = upgradeDelaySeconds
    }

    /// Feeds one raw decision; returns the tier to use now.
    @discardableResult
    mutating func update(decided: AmbientResourceTier, now: Date = Date()) -> AmbientResourceTier {
        if decided < current {
            current = decided
            upgradeCandidateSince = nil
        } else if decided > current {
            if let since = upgradeCandidateSince {
                if now.timeIntervalSince(since) >= upgradeDelaySeconds {
                    // Step straight to the decided tier once it has held for the full delay.
                    current = decided
                    upgradeCandidateSince = nil
                }
            } else {
                upgradeCandidateSince = now
            }
        } else {
            upgradeCandidateSince = nil
        }
        return current
    }
}

/// Cached power-source snapshot refreshed by IOKit's power-source notification (never polled on
/// the 256 ms drain path). Thermal state and Low Power Mode are cheap `ProcessInfo` reads.
final class AmbientPowerMonitor: @unchecked Sendable {
    static let shared = AmbientPowerMonitor()

    private let lock = NSLock()
    private var cachedOnAC = true
    private var cachedBattery: Int?
    private var runLoopSource: CFRunLoopSource?
    private var started = false

    var onACPower: Bool {
        startIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return cachedOnAC
    }

    var batteryPercent: Int? {
        startIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return cachedBattery
    }

    private func startIfNeeded() {
        lock.lock()
        let shouldStart = !started
        started = true
        lock.unlock()
        guard shouldStart else { return }
        refresh()
        let install = { [weak self] in
            guard let self else { return }
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
                guard let ctx else { return }
                Unmanaged<AmbientPowerMonitor>.fromOpaque(ctx).takeUnretainedValue().refresh()
            }, ctx)?.takeRetainedValue() else { return }
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            self.runLoopSource = src
        }
        if Thread.isMainThread { install() } else { DispatchQueue.main.async(execute: install) }
    }

    func refresh() {
        var onAC = true
        var pct: Int?
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            if let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? {
                onAC = type == kIOPMACPowerKey
            }
            if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
                for ps in list {
                    guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                          (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                          let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                          let maxCap = desc[kIOPSMaxCapacityKey] as? Int, maxCap > 0
                    else { continue }
                    pct = Int((Double(cur) / Double(maxCap) * 100).rounded())
                }
            }
        }
        lock.lock()
        cachedOnAC = onAC
        cachedBattery = pct
        lock.unlock()
    }
}
