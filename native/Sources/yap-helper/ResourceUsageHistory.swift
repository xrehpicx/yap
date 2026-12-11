import Darwin
import Foundation

// MARK: - Activity Tag

/// Identifies why Yap (and its direct child worker processes) was consuming resources at a sample point.
enum ResourceActivityTag: String, Codable, CaseIterable, Sendable, Hashable {
    case idle
    case dictation
    case ambient
    case meeting
    case mlxLLM
    case imageGen
    case readAloud

    var displayName: String {
        switch self {
        case .idle: return "Idle"
        case .dictation: return "Dictation"
        case .ambient: return "Ambient"
        case .meeting: return "Meeting Finalize"
        case .mlxLLM: return "MLX Polish"
        case .imageGen: return "FLUX Cover"
        case .readAloud: return "Read Aloud"
        }
    }

    var shortLabel: String {
        switch self {
        case .idle: return "Idle"
        case .dictation: return "Dictation"
        case .ambient: return "Ambient"
        case .meeting: return "Meeting"
        case .mlxLLM: return "MLX"
        case .imageGen: return "FLUX"
        case .readAloud: return "Read Aloud"
        }
    }

    /// Higher priority wins when multiple activities overlap (e.g., FLUX generation during Ambient).
    var priority: Int {
        switch self {
        case .idle: return 0
        case .ambient: return 1
        case .readAloud: return 2
        case .dictation: return 3
        case .mlxLLM: return 4
        case .meeting: return 5
        case .imageGen: return 6
        }
    }
}

// MARK: - Sample & Summary

/// A single compact resource measurement across Yap (`getpid()`) and its active direct child workers.
struct ResourceSample: Codable, Equatable, Sendable, Identifiable {
    let timestamp: Date
    let memoryMB: Double
    let cpuPercent: Double
    let activity: ResourceActivityTag

    var id: TimeInterval { timestamp.timeIntervalSince1970 }

    /// Whether this sample represents active compute (either an explicit non-idle tag or elevated CPU).
    var isActiveCompute: Bool {
        activity != .idle || cpuPercent >= ResourceUsageSummary.activeCPUThresholdPercent
    }

    private enum CodingKeys: String, CodingKey {
        case t, m, c, a
    }

    init(timestamp: Date, memoryMB: Double, cpuPercent: Double, activity: ResourceActivityTag) {
        self.timestamp = timestamp
        self.memoryMB = max(0, memoryMB.isFinite ? memoryMB : 0)
        self.cpuPercent = max(0, cpuPercent.isFinite ? cpuPercent : 0)
        self.activity = activity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let epoch = try container.decode(Double.self, forKey: .t)
        let mem = try container.decode(Double.self, forKey: .m)
        let cpu = try container.decode(Double.self, forKey: .c)
        let act = try container.decodeIfPresent(ResourceActivityTag.self, forKey: .a) ?? .idle
        self.init(
            timestamp: Date(timeIntervalSince1970: epoch),
            memoryMB: mem,
            cpuPercent: cpu,
            activity: act
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode((timestamp.timeIntervalSince1970 * 10).rounded() / 10, forKey: .t)
        try container.encode((memoryMB * 10).rounded() / 10, forKey: .m)
        try container.encode((cpuPercent * 10).rounded() / 10, forKey: .c)
        try container.encode(activity, forKey: .a)
    }
}

/// Aggregated statistics for the day (`12:00 AM` local time → `Now`).
struct ResourceUsageSummary: Equatable, Sendable {
    /// CPU % threshold above which an `.idle`-tagged sample still counts toward active compute.
    static let activeCPUThresholdPercent: Double = 12.0
    /// Maximum gap between adjacent samples attributed to active/monitored time (prevents Mac sleep inflation).
    static let maxAttributedGapSeconds: TimeInterval = 60.0

    let sampleCount: Int
    let currentMemoryMB: Double
    let currentCPUPercent: Double
    let currentActivity: ResourceActivityTag
    let peakMemoryMB: Double
    let peakMemoryTimestamp: Date?
    let peakMemoryActivity: ResourceActivityTag?
    let peakCPUPercent: Double
    let idleAverageMemoryMB: Double?
    let activeComputeSeconds: TimeInterval
    let monitoredSeconds: TimeInterval
    let activeComputePercent: Double

    static let empty = ResourceUsageSummary(
        sampleCount: 0,
        currentMemoryMB: 0,
        currentCPUPercent: 0,
        currentActivity: .idle,
        peakMemoryMB: 0,
        peakMemoryTimestamp: nil,
        peakMemoryActivity: nil,
        peakCPUPercent: 0,
        idleAverageMemoryMB: nil,
        activeComputeSeconds: 0,
        monitoredSeconds: 0,
        activeComputePercent: 0
    )

    static func compute(from samples: [ResourceSample]) -> ResourceUsageSummary {
        guard !samples.isEmpty else { return .empty }
        let ordered = samples.sorted { $0.timestamp < $1.timestamp }
        let latest = ordered[ordered.count - 1]

        var peakMem = ordered[0].memoryMB
        var peakMemTime: Date = ordered[0].timestamp
        var peakMemAct: ResourceActivityTag = ordered[0].activity
        var peakCPU = ordered[0].cpuPercent

        var idleMemSum = 0.0
        var idleCount = 0
        var activeSampleCount = 0

        for s in ordered {
            if s.memoryMB > peakMem {
                peakMem = s.memoryMB
                peakMemTime = s.timestamp
                peakMemAct = s.activity
            }
            if s.cpuPercent > peakCPU {
                peakCPU = s.cpuPercent
            }
            if s.activity == .idle && s.cpuPercent < activeCPUThresholdPercent {
                idleMemSum += s.memoryMB
                idleCount += 1
            }
            if s.isActiveCompute {
                activeSampleCount += 1
            }
        }

        var activeSeconds: TimeInterval = 0
        var monitoredSeconds: TimeInterval = 0
        if ordered.count >= 2 {
            for i in 1..<ordered.count {
                let rawDelta = ordered[i].timestamp.timeIntervalSince(ordered[i - 1].timestamp)
                guard rawDelta > 0 else { continue }
                let attributed = min(rawDelta, maxAttributedGapSeconds)
                monitoredSeconds += attributed
                if ordered[i].isActiveCompute {
                    activeSeconds += attributed
                }
            }
        }

        let activePct: Double
        if monitoredSeconds > 0 {
            activePct = min(100, max(0, (activeSeconds / monitoredSeconds) * 100.0))
        } else {
            activePct = min(100, max(0, (Double(activeSampleCount) / Double(ordered.count)) * 100.0))
        }

        let idleAvg: Double? = idleCount > 0 ? (idleMemSum / Double(idleCount)) : nil

        return ResourceUsageSummary(
            sampleCount: ordered.count,
            currentMemoryMB: latest.memoryMB,
            currentCPUPercent: latest.cpuPercent,
            currentActivity: latest.activity,
            peakMemoryMB: peakMem,
            peakMemoryTimestamp: peakMemTime,
            peakMemoryActivity: peakMemAct,
            peakCPUPercent: peakCPU,
            idleAverageMemoryMB: idleAvg,
            activeComputeSeconds: activeSeconds,
            monitoredSeconds: monitoredSeconds,
            activeComputePercent: activePct
        )
    }
}

// MARK: - Formatting Helpers

enum ResourceUsageFormatting {
    static func memory(_ mb: Double) -> String {
        let clamped = max(0, mb.isFinite ? mb : 0)
        if clamped >= 1024 {
            let gb = clamped / 1024.0
            if gb >= 10 {
                return String(format: "%.1f GB", gb)
            }
            return String(format: "%.2f GB", gb)
        }
        return "\(Int(clamped.rounded())) MB"
    }

    static func cpu(_ percent: Double) -> String {
        let clamped = max(0, percent.isFinite ? percent : 0)
        if clamped >= 100 {
            return "\(Int(clamped.rounded()))%"
        }
        if clamped < 0.05 {
            return "0%"
        }
        if clamped < 10 {
            return String(format: "%.1f%%", clamped)
        }
        return "\(Int(clamped.rounded()))%"
    }

    static func activeDuration(_ seconds: TimeInterval) -> String {
        let s = max(0, seconds.isFinite ? seconds : 0)
        if s < 1 { return "0m" }
        if s < 60 { return "\(Int(s.rounded()))s" }
        let totalMinutes = Int((s / 60.0).rounded())
        if totalMinutes < 60 {
            return "\(totalMinutes)m"
        }
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        return mins == 0 ? "\(hours)h" : "\(hours)h \(mins)m"
    }
}

// MARK: - Low-Level Process-Tree Sampler

/// Snapshot of physical memory footprint and cumulative CPU nanoseconds per PID in Yap's process tree.
struct ProcessTreeSnapshot: Equatable, Sendable {
    let timestamp: Date
    let totalMemoryMB: Double
    let cpuNanosByPID: [Int32: UInt64]
    let childPIDs: [Int32]
}

enum ProcessTreeSampler {
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t(numer: 1, denom: 1)
        mach_timebase_info(&tb)
        if tb.denom == 0 { tb = mach_timebase_info_data_t(numer: 1, denom: 1) }
        return tb
    }()

    /// Converts Mach absolute time ticks (from `rusage_info_v4`) to nanoseconds without 64-bit overflow.
    static func machTicksToNanos(_ ticks: UInt64, numer: UInt32, denom: UInt32) -> UInt64 {
        guard denom > 0 else { return ticks }
        let n = UInt64(numer)
        let d = UInt64(denom)
        // Split quotient and remainder to avoid overflow for long-lived processes.
        let q = ticks / d
        let r = ticks % d
        return q &* n &+ (r &* n) / d
    }

    /// Lists direct child PIDs of `parentPID` via `proc_listchildpids`.
    static func directChildPIDs(of parentPID: pid_t) -> [pid_t] {
        let bytesNeeded = proc_listchildpids(parentPID, nil, 0)
        guard bytesNeeded > 0 else { return [] }
        let stride = MemoryLayout<pid_t>.stride
        let capacity = max(16, Int(bytesNeeded) / stride + 8)
        var buffer = [pid_t](repeating: 0, count: capacity)
        let actualBytes = buffer.withUnsafeMutableBytes { rawBuf -> Int32 in
            guard let base = rawBuf.baseAddress else { return 0 }
            return proc_listchildpids(parentPID, base, Int32(rawBuf.count))
        }
        guard actualBytes > 0 else { return [] }
        let count = min(capacity, Int(actualBytes) / stride)
        var seen = Set<pid_t>()
        var result: [pid_t] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let pid = buffer[i]
            if pid > 0 && pid != parentPID && seen.insert(pid).inserted {
                result.append(pid)
            }
        }
        return result
    }

    /// Reads `rusage_info_v4` (`ri_phys_footprint`, `ri_user_time + ri_system_time`) for `pid`.
    static func readProcessUsage(pid: pid_t) -> (memoryBytes: UInt64, cpuNanos: UInt64)? {
        var info = rusage_info_v4()
        let rc: Int32 = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePtr)
            }
        }
        guard rc == 0 else { return nil }
        let ticks = info.ri_user_time &+ info.ri_system_time
        let nanos = machTicksToNanos(ticks, numer: timebase.numer, denom: timebase.denom)
        return (info.ri_phys_footprint, nanos)
    }

    /// Samples Yap (`getpid()`) and all active direct child worker processes.
    static func captureSnapshot(now: Date = Date(), rootPID: pid_t = getpid()) -> ProcessTreeSnapshot {
        let children = directChildPIDs(of: rootPID)
        var totalBytes: UInt64 = 0
        var cpuMap: [Int32: UInt64] = [:]
        cpuMap.reserveCapacity(children.count + 1)

        if let selfUsage = readProcessUsage(pid: rootPID) {
            totalBytes &+= selfUsage.memoryBytes
            cpuMap[rootPID] = selfUsage.cpuNanos
        }
        for child in children {
            if let childUsage = readProcessUsage(pid: child) {
                totalBytes &+= childUsage.memoryBytes
                cpuMap[child] = childUsage.cpuNanos
            }
        }

        let mb = Double(totalBytes) / (1024.0 * 1024.0)
        return ProcessTreeSnapshot(
            timestamp: now,
            totalMemoryMB: mb,
            cpuNanosByPID: cpuMap,
            childPIDs: children
        )
    }

    /// Pure deterministic CPU % calculation across `Yap` + child PIDs.
    /// Clamps negative deltas (counter resets or PID reuse) safely to `0` and bounds to `0 ... maxPercent`.
    static func computeCPUPercent(
        previousCPUNanosByPID: [Int32: UInt64],
        currentCPUNanosByPID: [Int32: UInt64],
        elapsedSeconds: TimeInterval,
        selfPID: Int32,
        includeNewChildCPU: Bool = true,
        maxPercent: Double = Double(max(1, ProcessInfo.processInfo.activeProcessorCount)) * 100.0
    ) -> Double {
        guard !previousCPUNanosByPID.isEmpty,
              elapsedSeconds.isFinite,
              elapsedSeconds > 0.001
        else { return 0 }

        var deltaNanos: UInt64 = 0
        for (pid, currentNanos) in currentCPUNanosByPID {
            if let previousNanos = previousCPUNanosByPID[pid] {
                if currentNanos >= previousNanos {
                    deltaNanos &+= (currentNanos - previousNanos)
                }
                // Counter reset or PID reuse: safely contribute 0.
            } else if includeNewChildCPU && pid != selfPID {
                // Newly spawned short-lived worker (e.g., yap-mlx, meeting-finalize) since last sample.
                deltaNanos &+= currentNanos
            }
        }

        let cpuSeconds = Double(deltaNanos) / 1_000_000_000.0
        let raw = (cpuSeconds / elapsedSeconds) * 100.0
        guard raw.isFinite, raw >= 0 else { return 0 }
        let cap = max(100.0, maxPercent.isFinite ? maxPercent : 100.0)
        return min(cap, raw)
    }
}

// MARK: - Append-Only Daily JSONL Persistence

/// Manages append-only daily JSONL telemetry files (`YYYY-MM-DD.jsonl`) with 7-day retention.
final class ResourceUsageStore: @unchecked Sendable {
    static let defaultRetentionDays = 7

    let directory: URL
    let calendar: Calendar
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(directory: URL = Paths.telemetry, calendar: Calendar = .current) {
        self.directory = directory
        self.calendar = calendar
    }

    /// Returns `YYYY-MM-DD` for `date` in `calendar`'s timezone.
    func dayKey(for date: Date) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Parses a `YYYY-MM-DD` stem back into local start-of-day `Date`.
    func date(fromDayKey key: String) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d)
        else { return nil }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = y
        comps.month = m
        comps.day = d
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let date = calendar.date(from: comps) else { return nil }
        // Verify round-trip so invalid dates like 2026-02-31 are rejected.
        return dayKey(for: date) == key ? date : nil
    }

    func fileURL(for date: Date) -> URL {
        directory.appendingPathComponent("\(dayKey(for: date)).jsonl")
    }

    /// Appends a single sample line to its day's JSONL file.
    func append(_ sample: ResourceSample) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(for: sample.timestamp)
        guard var data = try? encoder.encode(sample) else { return }
        data.append(0x0A) // '\n'

        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    /// Loads today's samples (`12:00 AM` local time through `now`), sorted ascending by timestamp.
    func loadTodaySamples(now: Date = Date()) -> [ResourceSample] {
        let url = fileURL(for: now)
        guard let raw = try? Data(contentsOf: url), !raw.isEmpty else { return [] }
        let startOfDay = calendar.startOfDay(for: now)
        return decodeSamples(from: raw, minTimestamp: startOfDay, maxTimestamp: now)
    }

    /// Decodes JSONL lines, filtering strictly to `[minTimestamp, maxTimestamp]` and skipping corrupt lines.
    func decodeSamples(from data: Data, minTimestamp: Date, maxTimestamp: Date) -> [ResourceSample] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var result: [ResourceSample] = []
        text.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let sample = try? self.decoder.decode(ResourceSample.self, from: lineData)
            else { return }
            if sample.timestamp >= minTimestamp && sample.timestamp <= maxTimestamp {
                result.append(sample)
            }
        }
        return result.sorted { $0.timestamp < $1.timestamp }
    }

    /// Deletes daily JSONL files strictly older than `retentionDays` days before today's local midnight.
    @discardableResult
    func pruneOldFiles(retentionDays: Int = ResourceUsageStore.defaultRetentionDays, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return 0
        }
        let todayStart = calendar.startOfDay(for: now)
        let clampedRetention = max(1, retentionDays)
        guard let cutoff = calendar.date(byAdding: .day, value: -clampedRetention, to: todayStart) else {
            return 0
        }
        var removed = 0
        for url in items where url.pathExtension == "jsonl" {
            let stem = url.deletingPathExtension().lastPathComponent
            guard let fileDay = date(fromDayKey: stem) else { continue }
            if fileDay < cutoff {
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    /// Removes all stored JSONL telemetry files in `directory`.
    func clearAll() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for url in items where url.pathExtension == "jsonl" {
            try? fm.removeItem(at: url)
        }
    }
}

// MARK: - Live Background Monitor & Observable Model

/// Lightweight `.utility` telemetry monitor sampling Yap's process tree every 30s and on major bursts.
final class ResourceUsageMonitor: ObservableObject, @unchecked Sendable {
    static let shared = ResourceUsageMonitor()

    static let defaultIntervalSeconds: TimeInterval = 30.0
    static let minBurstCaptureGapSeconds: TimeInterval = 2.0

    @Published private(set) var samples: [ResourceSample] = []
    @Published private(set) var summary: ResourceUsageSummary = .empty
    @Published private(set) var lastUpdated: Date?

    private let store: ResourceUsageStore
    private let queue = DispatchQueue(label: "yap.resource.telemetry", qos: .utility)
    private let activityLock = NSLock()

    // Protected by `activityLock`.
    private var activeActivities: [UUID: ResourceActivityTag] = [:]

    // Accessed only on `queue`.
    private var timer: DispatchSourceTimer?
    private var isStarted = false
    private var previousSnapshot: ProcessTreeSnapshot?
    private var lastSampledAt: Date?
    private var lastDayKey: String = ""
    private var cachedTodaySamples: [ResourceSample] = []
    private var isPreviewMode = false
    /// Number of visible `ResourceTimelineSection` views actively observing live `@Published` updates.
    /// When `0`, background telemetry still writes JSONL on `queue` with zero main-thread SwiftUI redraws.
    private var uiObserverCount: Int = 0

    /// Marks Settings → Resources as visible on screen and publishes the latest samples immediately.
    func beginUIObserving() {
        queue.async { [weak self] in
            guard let self, !self.isPreviewMode else { return }
            self.uiObserverCount += 1
            if self.uiObserverCount == 1 {
                self.publishOnMain(samples: self.cachedTodaySamples, now: Date(), force: true)
            }
        }
    }

    /// Marks Settings → Resources as hidden/occluded so background 30 s sampling causes zero UI redraws.
    func endUIObserving() {
        queue.async { [weak self] in
            guard let self, !self.isPreviewMode else { return }
            self.uiObserverCount = max(0, self.uiObserverCount - 1)
        }
    }

    init(store: ResourceUsageStore = ResourceUsageStore()) {
        self.store = store
    }

    /// Starts periodic 30s background sampling, loads today's persisted JSONL, and prunes files >7 days old.
    func start(intervalSeconds: TimeInterval = ResourceUsageMonitor.defaultIntervalSeconds) {
        queue.async { [weak self] in
            guard let self, !self.isStarted, !self.isPreviewMode else { return }
            self.isStarted = true
            let now = Date()
            self.store.pruneOldFiles(now: now)
            self.lastDayKey = self.store.dayKey(for: now)
            let loaded = self.store.loadTodaySamples(now: now)
            self.cachedTodaySamples = loaded
            self.publishOnMain(samples: loaded, now: now)

            // Capture an immediate baseline sample so Settings has live data immediately on launch.
            self.captureOnQueue(now: now, activityOverride: nil, persist: true)

            let interval = max(5.0, intervalSeconds)
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(
                deadline: .now() + interval,
                repeating: interval,
                leeway: .seconds(2)
            )
            t.setEventHandler { [weak self] in
                self?.captureOnQueue(now: Date(), activityOverride: nil, persist: true)
            }
            self.timer = t
            t.resume()
        }
    }

    /// Stops periodic sampling cleanly (e.g. on app termination).
    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            self.isStarted = false
        }
    }

    /// Marks the start of a compute burst (e.g. FLUX Cover, Meeting Finalize, MLX Polish) and returns a token
    /// to pass to `endActivity(_:)`. Also schedules a lightweight burst capture.
    @discardableResult
    func beginActivity(_ tag: ResourceActivityTag, capturePeak: Bool = true) -> UUID {
        let token = UUID()
        activityLock.lock()
        activeActivities[token] = tag
        activityLock.unlock()

        if capturePeak && tag != .idle {
            captureBurstIfReady(tag: tag)
        }
        return token
    }

    /// Ends a previously started compute burst, capturing a final peak sample before clearing the tag.
    func endActivity(_ token: UUID, capturePeak: Bool = false) {
        activityLock.lock()
        let tag = activeActivities.removeValue(forKey: token)
        activityLock.unlock()

        if capturePeak, let tag, tag != .idle {
            captureBurstIfReady(tag: tag)
        }
    }

    /// Captures an immediate peak sample for a major burst (throttled to at most once every 2s).
    func recordBurst(_ tag: ResourceActivityTag) {
        captureBurstIfReady(tag: tag)
    }

    /// Triggers an on-demand sample (e.g., while Settings → Resources is visible to keep `Current` fresh).
    func sampleNow(persist: Bool = false) {
        queue.async { [weak self] in
            guard let self, !self.isPreviewMode else { return }
            self.captureOnQueue(now: Date(), activityOverride: nil, persist: persist)
        }
    }

    /// Clears stored telemetry files and resets today's timeline cleanly.
    func clearHistory() {
        queue.async { [weak self] in
            guard let self else { return }
            self.store.clearAll()
            self.cachedTodaySamples = []
            self.previousSnapshot = nil
            self.lastSampledAt = nil
            self.publishOnMain(samples: [], now: Date(), force: true)
        }
    }

    /// Highest-priority currently active tag (falls back to `.idle`).
    var currentActivityTag: ResourceActivityTag {
        activityLock.lock()
        defer { activityLock.unlock() }
        return activeActivities.values.max(by: { $0.priority < $1.priority }) ?? .idle
    }

    /// Test/preview helper: injects deterministic samples without touching disk or spawning timers.
    @MainActor
    func setPreviewSamples(_ previewSamples: [ResourceSample], now: Date = Date()) {
        isPreviewMode = true
        let ordered = previewSamples.sorted { $0.timestamp < $1.timestamp }
        self.samples = ordered
        self.summary = ResourceUsageSummary.compute(from: ordered)
        self.lastUpdated = now
    }

    /// Builds a standalone preview instance populated with deterministic samples.
    @MainActor
    static func preview(samples: [ResourceSample], now: Date = Date()) -> ResourceUsageMonitor {
        let monitor = ResourceUsageMonitor()
        monitor.setPreviewSamples(samples, now: now)
        return monitor
    }

    // MARK: - Private Sampling Loop

    private func captureBurstIfReady(tag: ResourceActivityTag) {
        queue.async { [weak self] in
            guard let self, self.isStarted, !self.isPreviewMode else { return }
            let now = Date()
            if let last = self.lastSampledAt,
               now.timeIntervalSince(last) < Self.minBurstCaptureGapSeconds
            {
                return
            }
            self.captureOnQueue(now: now, activityOverride: tag, persist: true)
        }
    }

    private func captureOnQueue(now: Date, activityOverride: ResourceActivityTag?, persist: Bool) {
        let todayKey = store.dayKey(for: now)
        if !lastDayKey.isEmpty && todayKey != lastDayKey {
            // Crossed local midnight: prune old files and start a fresh day timeline.
            store.pruneOldFiles(now: now)
            cachedTodaySamples = store.loadTodaySamples(now: now)
            lastDayKey = todayKey
        } else if lastDayKey.isEmpty {
            lastDayKey = todayKey
        }

        let rootPID = getpid()
        let snapshot = ProcessTreeSampler.captureSnapshot(now: now, rootPID: rootPID)
        let cpuPct: Double
        if let prev = previousSnapshot {
            let elapsed = now.timeIntervalSince(prev.timestamp)
            cpuPct = ProcessTreeSampler.computeCPUPercent(
                previousCPUNanosByPID: prev.cpuNanosByPID,
                currentCPUNanosByPID: snapshot.cpuNanosByPID,
                elapsedSeconds: elapsed,
                selfPID: rootPID
            )
        } else {
            cpuPct = 0
        }
        previousSnapshot = snapshot

        let activeTag = activityOverride ?? currentActivityTag
        let sample = ResourceSample(
            timestamp: now,
            memoryMB: snapshot.totalMemoryMB,
            cpuPercent: cpuPct,
            activity: activeTag
        )

        if persist {
            lastSampledAt = now
            store.append(sample)
            cachedTodaySamples.append(sample)
            publishOnMain(samples: cachedTodaySamples, now: now)
        } else {
            // Live refresh while Settings is open: update the UI with the fresh live point without
            // bloating disk JSONL between 30s ticks; replace trailing live-only sample if needed.
            var viewSamples = cachedTodaySamples
            viewSamples.append(sample)
            publishOnMain(samples: viewSamples, now: now)
        }
    }

    private func publishOnMain(samples: [ResourceSample], now: Date, force: Bool = false) {
        guard force || uiObserverCount > 0 else { return }
        let summary = ResourceUsageSummary.compute(from: samples)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isPreviewMode else { return }
            self.samples = samples
            self.summary = summary
            self.lastUpdated = now
        }
    }
}
