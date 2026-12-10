import Foundation
import XCTest
@testable import yap_helper

final class ResourceUsageHistoryTests: XCTestCase {
    private var tempDir: URL!
    private var utcCalendar: Calendar!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-resource-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        utcCalendar = cal
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date {
        var comps = DateComponents()
        comps.calendar = utcCalendar
        comps.timeZone = utcCalendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return utcCalendar.date(from: comps)!
    }

    // MARK: - Persistence & Reload

    func testJSONLRoundTripPersistenceAcrossReload() throws {
        let store1 = ResourceUsageStore(directory: tempDir, calendar: utcCalendar)
        let now = utcDate(2026, 12, 10, 14, 30, 0)

        let input: [ResourceSample] = [
            ResourceSample(timestamp: utcDate(2026, 12, 10, 9, 0, 0), memoryMB: 284.6, cpuPercent: 1.4, activity: .idle),
            ResourceSample(timestamp: utcDate(2026, 12, 10, 10, 15, 30), memoryMB: 612.3, cpuPercent: 48.2, activity: .dictation),
            ResourceSample(timestamp: utcDate(2026, 12, 10, 11, 40, 0), memoryMB: 1840.5, cpuPercent: 142.7, activity: .meeting),
            ResourceSample(timestamp: utcDate(2026, 12, 10, 13, 5, 0), memoryMB: 4912.8, cpuPercent: 215.0, activity: .imageGen),
            ResourceSample(timestamp: utcDate(2026, 12, 10, 14, 20, 0), memoryMB: 310.2, cpuPercent: 2.1, activity: .idle),
        ]

        for sample in input {
            store1.append(sample)
        }

        // Inject a blank line and a corrupt line to verify resilient decoding.
        let fileURL = store1.fileURL(for: now)
        let corrupt = Data("\n{not valid json\n".utf8)
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: corrupt)

        // Reload using a brand new store instance (simulates app restart).
        let store2 = ResourceUsageStore(directory: tempDir, calendar: utcCalendar)
        let reloaded = store2.loadTodaySamples(now: now)

        XCTAssertEqual(reloaded.count, input.count)
        for (got, expected) in zip(reloaded, input) {
            XCTAssertEqual(got.timestamp.timeIntervalSince1970, expected.timestamp.timeIntervalSince1970, accuracy: 0.1)
            XCTAssertEqual(got.memoryMB, expected.memoryMB, accuracy: 0.1)
            XCTAssertEqual(got.cpuPercent, expected.cpuPercent, accuracy: 0.1)
            XCTAssertEqual(got.activity, expected.activity)
        }
    }

    // MARK: - Midnight Filtering (12 AM -> Now)

    func testMidnightDayFilteringExcludesYesterdayAndFuture() throws {
        let store = ResourceUsageStore(directory: tempDir, calendar: utcCalendar)
        let now = utcDate(2026, 12, 10, 12, 0, 0)

        let yesterdayLate = ResourceSample(timestamp: utcDate(2026, 12, 9, 23, 59, 59), memoryMB: 999, cpuPercent: 50, activity: .meeting)
        let midnightExact = ResourceSample(timestamp: utcDate(2026, 12, 10, 0, 0, 0), memoryMB: 250, cpuPercent: 1, activity: .idle)
        let midMorning = ResourceSample(timestamp: utcDate(2026, 12, 10, 8, 30, 0), memoryMB: 410, cpuPercent: 25, activity: .mlxLLM)
        let rightNow = ResourceSample(timestamp: now, memoryMB: 300, cpuPercent: 2, activity: .idle)
        let futureSample = ResourceSample(timestamp: utcDate(2026, 12, 10, 12, 5, 0), memoryMB: 5000, cpuPercent: 99, activity: .imageGen)

        // Write all of them directly into today's file (out of order) to exercise strict timestamp filtering.
        let url = store.fileURL(for: now)
        let encoder = JSONEncoder()
        let lines = [futureSample, midMorning, yesterdayLate, rightNow, midnightExact]
            .compactMap { try? encoder.encode($0) }
            .compactMap { String(data: $0, encoding: .utf8) }
            .joined(separator: "\n") + "\n"
        try lines.write(to: url, atomically: true, encoding: .utf8)

        let loaded = store.loadTodaySamples(now: now)
        XCTAssertEqual(loaded.count, 3)
        XCTAssertEqual(loaded.map(\.activity), [.idle, .mlxLLM, .idle])
        XCTAssertEqual(loaded.first?.timestamp, midnightExact.timestamp)
        XCTAssertEqual(loaded.last?.timestamp, rightNow.timestamp)
    }

    // MARK: - 7-Day Pruning

    func testPruneOldFilesRemovesFilesOlderThanSevenDays() throws {
        let store = ResourceUsageStore(directory: tempDir, calendar: utcCalendar)
        let now = utcDate(2026, 12, 10, 18, 0, 0)

        let filesToCreate = [
            "2026-12-10.jsonl", // today (keep)
            "2026-12-07.jsonl", // 3 days ago (keep)
            "2026-12-03.jsonl", // exactly 7 days ago (keep)
            "2026-12-02.jsonl", // 8 days ago (prune)
            "2026-11-26.jsonl", // 14 days ago (prune)
            "notes.jsonl",      // non-date file (ignore/keep)
        ]

        for name in filesToCreate {
            let url = tempDir.appendingPathComponent(name)
            try Data("{}".utf8).write(to: url)
        }

        let removed = store.pruneOldFiles(retentionDays: 7, now: now)
        XCTAssertEqual(removed, 2)

        let remaining = Set(
            (try FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        )
        XCTAssertTrue(remaining.contains("2026-12-10.jsonl"))
        XCTAssertTrue(remaining.contains("2026-12-07.jsonl"))
        XCTAssertTrue(remaining.contains("2026-12-03.jsonl"))
        XCTAssertTrue(remaining.contains("notes.jsonl"))
        XCTAssertFalse(remaining.contains("2026-12-02.jsonl"))
        XCTAssertFalse(remaining.contains("2026-11-26.jsonl"))
    }

    // MARK: - Summary Statistics

    func testSummaryComputesPeakIdleAverageAndActiveTimeWithSleepClamping() {
        let t0 = utcDate(2026, 12, 10, 9, 0, 0)
        let samples: [ResourceSample] = [
            // Baseline idle
            ResourceSample(timestamp: t0, memoryMB: 280, cpuPercent: 1.0, activity: .idle),
            // +30s idle (30s idle attributed)
            ResourceSample(timestamp: t0.addingTimeInterval(30), memoryMB: 300, cpuPercent: 2.0, activity: .idle),
            // +30s dictation (30s active attributed)
            ResourceSample(timestamp: t0.addingTimeInterval(60), memoryMB: 520, cpuPercent: 45.0, activity: .dictation),
            // +30s FLUX cover peak (30s active attributed)
            ResourceSample(timestamp: t0.addingTimeInterval(90), memoryMB: 4800, cpuPercent: 195.0, activity: .imageGen),
            // +30s untagged CPU spike >= 12% (counts as active, excluded from idle average)
            ResourceSample(timestamp: t0.addingTimeInterval(120), memoryMB: 900, cpuPercent: 28.0, activity: .idle),
            // +2 hour sleep gap -> clamped to 60s monitored, idle end -> 60s idle attributed (NOT 2 hours!)
            ResourceSample(timestamp: t0.addingTimeInterval(120 + 7200), memoryMB: 320, cpuPercent: 1.5, activity: .idle),
        ]

        let summary = ResourceUsageSummary.compute(from: samples)

        XCTAssertEqual(summary.sampleCount, 6)
        XCTAssertEqual(summary.currentMemoryMB, 320, accuracy: 0.01)
        XCTAssertEqual(summary.currentCPUPercent, 1.5, accuracy: 0.01)
        XCTAssertEqual(summary.currentActivity, .idle)

        XCTAssertEqual(summary.peakMemoryMB, 4800, accuracy: 0.01)
        XCTAssertEqual(summary.peakMemoryTimestamp, t0.addingTimeInterval(90))
        XCTAssertEqual(summary.peakMemoryActivity, .imageGen)
        XCTAssertEqual(summary.peakCPUPercent, 195.0, accuracy: 0.01)

        // Idle average uses only the 3 true idle samples: (280 + 300 + 320) / 3 = 300 MB.
        XCTAssertNotNil(summary.idleAverageMemoryMB)
        XCTAssertEqual(summary.idleAverageMemoryMB ?? 0, 300.0, accuracy: 0.01)

        // Monitored = 30 + 30 + 30 + 30 + 60 (clamped) = 180s; active = 30 + 30 + 30 = 90s => 50%.
        XCTAssertEqual(summary.monitoredSeconds, 180.0, accuracy: 0.01)
        XCTAssertEqual(summary.activeComputeSeconds, 90.0, accuracy: 0.01)
        XCTAssertEqual(summary.activeComputePercent, 50.0, accuracy: 0.01)
    }

    func testEmptyAndSingleSampleSummary() {
        XCTAssertEqual(ResourceUsageSummary.compute(from: []), .empty)

        let single = ResourceSample(
            timestamp: utcDate(2026, 12, 10, 10, 0, 0),
            memoryMB: 410,
            cpuPercent: 35,
            activity: .mlxLLM
        )
        let s = ResourceUsageSummary.compute(from: [single])
        XCTAssertEqual(s.sampleCount, 1)
        XCTAssertEqual(s.currentMemoryMB, 410, accuracy: 0.01)
        XCTAssertNil(s.idleAverageMemoryMB)
        XCTAssertEqual(s.activeComputePercent, 100.0, accuracy: 0.01)
    }

    // MARK: - CPU % Delta Computation

    func testCPUPercentDeltaAcrossParentAndChildWorkers() {
        let selfPID: Int32 = 1000
        let childPID: Int32 = 1042

        // First sample (empty previous) must return 0.
        XCTAssertEqual(
            ProcessTreeSampler.computeCPUPercent(
                previousCPUNanosByPID: [:],
                currentCPUNanosByPID: [selfPID: 5_000_000_000],
                elapsedSeconds: 30,
                selfPID: selfPID
            ),
            0.0,
            accuracy: 0.001
        )

        // Normal delta across Yap (+3s CPU) and yap-mlx (+12s CPU) over 30s elapsed = 50% total CPU.
        let pct = ProcessTreeSampler.computeCPUPercent(
            previousCPUNanosByPID: [selfPID: 10_000_000_000, childPID: 2_000_000_000],
            currentCPUNanosByPID: [selfPID: 13_000_000_000, childPID: 14_000_000_000],
            elapsedSeconds: 30.0,
            selfPID: selfPID,
            maxPercent: 800.0
        )
        XCTAssertEqual(pct, 50.0, accuracy: 0.01)

        // Newly spawned short-lived child contributes its CPU since spawn (+6s over 10s = 60%).
        let withNewChild = ProcessTreeSampler.computeCPUPercent(
            previousCPUNanosByPID: [selfPID: 10_000_000_000],
            currentCPUNanosByPID: [selfPID: 10_000_000_000, 2001: 6_000_000_000],
            elapsedSeconds: 10.0,
            selfPID: selfPID,
            maxPercent: 800.0
        )
        XCTAssertEqual(withNewChild, 60.0, accuracy: 0.01)
    }

    func testCPUPercentHandlesCounterResetAndInvalidElapsedSafely() {
        let selfPID: Int32 = 1000
        let childPID: Int32 = 1042

        // Counter reset / PID reuse: current < previous must never underflow or return negative.
        let resetPct = ProcessTreeSampler.computeCPUPercent(
            previousCPUNanosByPID: [selfPID: 50_000_000_000, childPID: 20_000_000_000],
            currentCPUNanosByPID: [selfPID: 10_000_000_000, childPID: 5_000_000_000],
            elapsedSeconds: 30.0,
            selfPID: selfPID,
            maxPercent: 800.0
        )
        XCTAssertEqual(resetPct, 0.0, accuracy: 0.001)

        // Zero / negative / NaN elapsed returns 0.
        for badElapsed in [0.0, -5.0, Double.nan, Double.infinity] {
            let v = ProcessTreeSampler.computeCPUPercent(
                previousCPUNanosByPID: [selfPID: 1_000_000_000],
                currentCPUNanosByPID: [selfPID: 2_000_000_000],
                elapsedSeconds: badElapsed,
                selfPID: selfPID
            )
            XCTAssertEqual(v, 0.0, accuracy: 0.001)
        }

        // Clamped to maxPercent when burst exceeds ceiling.
        let clamped = ProcessTreeSampler.computeCPUPercent(
            previousCPUNanosByPID: [selfPID: 0],
            currentCPUNanosByPID: [selfPID: 100_000_000_000],
            elapsedSeconds: 1.0,
            selfPID: selfPID,
            maxPercent: 800.0
        )
        XCTAssertEqual(clamped, 800.0, accuracy: 0.001)
    }

    func testMachTicksToNanosConversion() {
        // Apple Silicon 24 MHz timebase: 125 / 3 ns per tick.
        XCTAssertEqual(ProcessTreeSampler.machTicksToNanos(24_000_000, numer: 125, denom: 3), 1_000_000_000)
        // Intel 1 GHz timebase: 1 / 1.
        XCTAssertEqual(ProcessTreeSampler.machTicksToNanos(500_000_000, numer: 1, denom: 1), 500_000_000)
    }

    func testLiveProcessTreeSnapshotReadsCurrentProcessFootprint() {
        let snap = ProcessTreeSampler.captureSnapshot()
        XCTAssertGreaterThan(snap.totalMemoryMB, 0.0)
        XCTAssertNotNil(snap.cpuNanosByPID[getpid()])
    }

    // MARK: - Activity Priority & Formatting

    func testActivityTokenPriorityResolution() {
        let monitor = ResourceUsageMonitor(store: ResourceUsageStore(directory: tempDir, calendar: utcCalendar))
        XCTAssertEqual(monitor.currentActivityTag, .idle)

        let ambientToken = monitor.beginActivity(.ambient, capturePeak: false)
        XCTAssertEqual(monitor.currentActivityTag, .ambient)

        let fluxToken = monitor.beginActivity(.imageGen, capturePeak: false)
        XCTAssertEqual(monitor.currentActivityTag, .imageGen)

        monitor.endActivity(fluxToken, capturePeak: false)
        XCTAssertEqual(monitor.currentActivityTag, .ambient)

        monitor.endActivity(ambientToken, capturePeak: false)
        XCTAssertEqual(monitor.currentActivityTag, .idle)
    }

    func testFormattingHelpers() {
        XCTAssertEqual(ResourceUsageFormatting.memory(312.4), "312 MB")
        XCTAssertEqual(ResourceUsageFormatting.memory(1536), "1.50 GB")
        XCTAssertEqual(ResourceUsageFormatting.memory(11264), "11.0 GB")

        XCTAssertEqual(ResourceUsageFormatting.cpu(0.01), "0%")
        XCTAssertEqual(ResourceUsageFormatting.cpu(2.4), "2.4%")
        XCTAssertEqual(ResourceUsageFormatting.cpu(42.6), "43%")
        XCTAssertEqual(ResourceUsageFormatting.cpu(184.2), "184%")

        XCTAssertEqual(ResourceUsageFormatting.activeDuration(0), "0m")
        XCTAssertEqual(ResourceUsageFormatting.activeDuration(45), "45s")
        XCTAssertEqual(ResourceUsageFormatting.activeDuration(14 * 60), "14m")
        XCTAssertEqual(ResourceUsageFormatting.activeDuration(95 * 60), "1h 35m")
    }
}
