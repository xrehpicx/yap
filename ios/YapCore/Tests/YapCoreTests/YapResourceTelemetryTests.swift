import XCTest
@testable import YapCore
@testable import YapTelemetry

/// Resource telemetry on the iPhone: what a sample is, what a day adds up to, what is kept
/// and what each paired Mac is sent.
///
///   Sample     one short JSON object, the Mac's `t`/`m`/`c`/`a` plus what only an iPhone
///              has; what is not known is left out, and what a later build adds is not a
///              reason to lose the numbers
///   Activity   the one that outranks the others names the sample
///   Summary    peak memory and what was going on, the idle average, how much of the time
///              was work, the warmest the phone got, and what the battery lost on battery
///   Files      a file a day, a week of them, and a line that is not a sample is skipped
///   Macs       each Mac is sent what it has not had, a batch at a time, and only a `200`
///              moves it on: nothing is sent for ever and nothing is lost to a kill
///   Unpairing  a Mac unpaired while an upload to it is on its way gets no watermark back
///              and no further request
///   Upload     the same token and the same addresses, in the same order, as the log
///   Private    a sample has no room for anything that was said, and what the iPhone is
///              called is neither sent nor kept
///   App        only Yap itself samples and only Yap links any of this: not the keyboard,
///              the Live Activity or the camera
final class YapResourceTelemetryTests: XCTestCase {
    private var directory: URL!
    private var utc: Calendar!
    /// 2026-12-21 12:00:00 UTC.
    private let noon = Date(timeIntervalSince1970: 1_797_854_400)
    private let mac = UUID(uuidString: "5F1C0A7E-3B2D-4C4E-9A6F-0D1E2B3C4A5F")!
    private let otherMac = UUID(uuidString: "9E8D7C6B-5A4F-4E3D-8C2B-1A0F9E8D7C6B")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-resource-telemetry-tests-\(UUID().uuidString)", isDirectory: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        utc = calendar
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeStore() -> YapResourceTelemetryStore {
        YapResourceTelemetryStore(directory: directory, calendar: utc)
    }

    private func sample(
        _ seconds: TimeInterval,
        memory: Double = 150,
        cpu: Double = 2,
        activity: YapResourceActivityTag = .idle,
        thermal: YapResourceThermalState? = .nominal,
        level: Int? = 80,
        battery: YapResourceBatteryState? = .unplugged
    ) -> YapResourceSample {
        YapResourceSample(
            timestamp: noon.addingTimeInterval(seconds),
            memoryMB: memory,
            cpuPercent: cpu,
            activity: activity,
            thermalState: thermal,
            batteryLevel: level,
            batteryState: battery,
            lowPowerMode: false,
            isBackgrounded: false
        )
    }

    private func json(_ sample: YapResourceSample) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any])
    }

    private func decode(_ text: String) throws -> YapResourceSample {
        try JSONDecoder().decode(YapResourceSample.self, from: Data(text.utf8))
    }

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// A Mac that answers `/v1/telemetry` as told, and remembers what it was sent.
    private final class TelemetryMac: YapSyncTransport, @unchecked Sendable {
        struct Sent {
            var host: String
            var request: YapHTTPRequest
            var timeout: TimeInterval
            var upload: YapResourceTelemetryUploadRequest?
        }

        private let lock = NSLock()
        private var sent: [Sent] = []
        private let responder: @Sendable (String, Int) throws -> YapHTTPResponse

        /// - Parameter responder: the host asked and how many requests came before this one.
        init(responder: @escaping @Sendable (String, Int) throws -> YapHTTPResponse) {
            self.responder = responder
        }

        var requests: [Sent] {
            lock.lock()
            defer { lock.unlock() }
            return sent
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            let index: Int = {
                lock.lock()
                defer { lock.unlock() }
                sent.append(Sent(
                    host: endpoint.name, request: request, timeout: timeout,
                    upload: try? JSONDecoder().decode(YapResourceTelemetryUploadRequest.self, from: request.body)))
                return sent.count - 1
            }()
            return try responder(endpoint.name, index)
        }

        static func accepted(_ count: Int) -> YapHTTPResponse {
            YapHTTPResponse(status: 200, body: Data(#"{"ok":true,"accepted":\#(count)}"#.utf8))
        }
    }

    /// A Mac that keeps every request waiting until the test answers it, so the test can
    /// do something while an upload is on its way: unpair the Mac, say.
    private final class HeldMac: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<YapHTTPResponse, Error>] = []
        private var hosts: [String] = []
        private let arrivals: AsyncStream<Void>.Continuation
        private var arrived: AsyncStream<Void>.Iterator

        init() {
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
            arrivals = continuation
            arrived = stream.makeAsyncIterator()
        }

        /// The hosts asked so far, in order.
        var asked: [String] {
            lock.lock()
            defer { lock.unlock() }
            return hosts
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                hosts.append(endpoint.name)
                waiting.append(continuation)
                lock.unlock()
                arrivals.yield()
            }
        }

        /// Returns once the next request is with the Mac and waiting for its answer.
        func nextRequest() async {
            _ = await arrived.next()
        }

        /// Answers the request that has waited longest.
        func answer(_ result: Result<YapHTTPResponse, Error>) {
            lock.lock()
            let continuation = waiting.isEmpty ? nil : waiting.removeFirst()
            lock.unlock()
            continuation?.resume(with: result)
        }
    }

    private let identity = YapResourceTelemetryIdentity(
        deviceId: "0F2A6C1E-7B3D-4C5E-9A6F-1D2E3B4C5A6F", appVersion: "0.1.87 (10)", osVersion: "iOS 27.3")
    private let lan = YapSyncEndpoint(host: "192.168.1.20", port: 48391)
    private let tailscale = YapSyncEndpoint(host: "100.101.102.103", port: 48391)

    // MARK: - Sample

    func testASampleIsOneShortJSONObjectAndRoundTrips() throws {
        let full = YapResourceSample(
            timestamp: Date(timeIntervalSince1970: 1_797_854_400.04),
            memoryMB: 412.66,
            cpuPercent: 87.04,
            activity: .meeting,
            thermalState: .fair,
            batteryLevel: 79,
            batteryState: .unplugged,
            lowPowerMode: true,
            isBackgrounded: false
        )
        let object = try json(full)
        XCTAssertEqual(Set(object.keys), ["t", "m", "c", "a", "th", "bl", "bs", "lp", "bg"])
        // Rounded to a tenth: of a second, of a megabyte, of a percent.
        XCTAssertEqual(object["t"] as? Double, 1_797_854_400.0)
        XCTAssertEqual(object["m"] as? Double, 412.7)
        XCTAssertEqual(object["c"] as? Double, 87.0)
        XCTAssertEqual(object["a"] as? String, "meeting")
        XCTAssertEqual(object["th"] as? Int, 1)
        XCTAssertEqual(object["bl"] as? Int, 79)
        XCTAssertEqual(object["bs"] as? String, "unplugged")
        XCTAssertEqual(object["lp"] as? Bool, true)
        XCTAssertEqual(object["bg"] as? Bool, false)

        // `JSONEncoder` promises no order for the keys unless asked for one. Lines are
        // compared as text only where the order was asked for.
        let sorted = JSONEncoder()
        sorted.outputFormatting = [.sortedKeys]
        let line = String(decoding: try sorted.encode(full), as: UTF8.self)
        XCTAssertEqual(
            line, #"{"a":"meeting","bg":false,"bl":79,"bs":"unplugged","c":87,"lp":true,"m":412.7,"t":1797854400,"th":1}"#)
        XCTAssertFalse(line.contains("\n"))
        XCTAssertLessThan(line.utf8.count, 120)
        let back = try decode(line)
        XCTAssertEqual(back.timestamp.timeIntervalSince1970, 1_797_854_400.0)
        XCTAssertEqual(back.memoryMB, 412.7)
        XCTAssertEqual(back.cpuPercent, 87.0)
        XCTAssertEqual(back.activity, .meeting)
        XCTAssertEqual(back.thermalState, .fair)
        XCTAssertEqual(back.batteryLevel, 79)
        XCTAssertEqual(back.batteryState, .unplugged)
        XCTAssertEqual(back.lowPowerMode, true)
        XCTAssertEqual(back.isBackgrounded, false)
        // Written once more, it is the same sample, and with the keys in order the same
        // line: a file read and rewritten does not drift.
        XCTAssertEqual(try decode(String(decoding: try JSONEncoder().encode(back), as: UTF8.self)), back)
        XCTAssertEqual(try json(back) as NSDictionary, object as NSDictionary)
        XCTAssertEqual(String(decoding: try sorted.encode(back), as: UTF8.self), line)

        // What is not known is left out, not written as null.
        let bare = YapResourceSample(timestamp: noon, memoryMB: 150, cpuPercent: 0, activity: .idle)
        XCTAssertEqual(Set(try json(bare).keys), ["t", "m", "c", "a"])
        XCTAssertEqual(try decode(#"{"t":1797854400,"m":150,"c":0,"a":"idle"}"#), bare)

        // The Mac's own lines are samples too: the four keys mean the same there.
        let macLine = try decode(#"{"a":"dictation","c":48.2,"m":612.3,"t":1797854400.5}"#)
        XCTAssertEqual(macLine.activity, .dictation)
        XCTAssertEqual(macLine.memoryMB, 612.3)
        XCTAssertNil(macLine.thermalState)
        XCTAssertNil(macLine.batteryLevel)

        // Every state, by the number or the word it goes by on the wire.
        XCTAssertEqual(YapResourceThermalState.allCases.map(\.rawValue), [0, 1, 2, 3])
        XCTAssertEqual(
            [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical].map(YapResourceThermalState.init(_:)),
            [.nominal, .fair, .serious, .critical])
        XCTAssertTrue(YapResourceThermalState.nominal < .fair)
        XCTAssertTrue(YapResourceThermalState.serious < .critical)
        XCTAssertEqual([YapResourceThermalState.critical, .nominal, .serious].max(), .critical)
        XCTAssertEqual(YapResourceBatteryState.allCases.map(\.rawValue), ["unknown", "unplugged", "charging", "full"])
        XCTAssertEqual(
            YapResourceActivityTag.allCases.map(\.rawValue),
            ["idle", "dictation", "ambient", "meeting", "diarization", "ocr", "camera", "sync", "playback"])
    }

    func testASampleIsNeverMadeOfNumbersThatAreNotNumbers() throws {
        // Made in the app: clamped, so a bad reading is a zero and never a NaN on disk.
        let bad = YapResourceSample(
            timestamp: noon, memoryMB: .nan, cpuPercent: -.infinity, activity: .idle, batteryLevel: 250)
        XCTAssertEqual(bad.memoryMB, 0)
        XCTAssertEqual(bad.cpuPercent, 0)
        XCTAssertEqual(bad.batteryLevel, 100)
        XCTAssertEqual(YapResourceSample(timestamp: noon, memoryMB: -4, cpuPercent: -1, activity: .idle, batteryLevel: -3).batteryLevel, 0)
        XCTAssertNoThrow(try JSONEncoder().encode(bad))

        // Read from a file: a line without its numbers is not a sample.
        for line in [
            #"{"m":150,"c":0,"a":"idle"}"#, #"{"t":1797854400,"c":0}"#, #"{"t":1797854400,"m":150}"#,
            #"{"t":"noon","m":150,"c":0}"#, #"{"t":0,"m":150,"c":0}"#, #"{"t":-5,"m":150,"c":0}"#,
            "[]", "null", "12", #""text""#, "{", "",
        ] {
            XCTAssertThrowsError(try decode(line), line)
        }

        // What a later build might write is not a reason to lose the numbers.
        let future = try decode(
            #"{"t":1797854400,"m":150,"c":3,"a":"holograms","th":7,"bl":250,"bs":"wireless","lp":"yes","bg":2,"gpu":40}"#)
        XCTAssertEqual(future.memoryMB, 150)
        XCTAssertEqual(future.cpuPercent, 3)
        XCTAssertEqual(future.activity, .idle)
        XCTAssertNil(future.thermalState)
        XCTAssertNil(future.batteryLevel)
        XCTAssertNil(future.batteryState)
        XCTAssertNil(future.lowPowerMode)
        XCTAssertNil(future.isBackgrounded)
        // And no activity at all is idle, as on the Mac.
        XCTAssertEqual(try decode(#"{"t":1797854400,"m":150,"c":3}"#).activity, .idle)
    }

    // MARK: - Activity

    func testTheHighestPriorityActivityNamesTheSample() {
        XCTAssertEqual(YapResourceActivityState().tag, .idle)
        XCTAssertEqual(YapResourceActivityTag.highestPriority(of: []), .idle)
        XCTAssertEqual(YapResourceActivityState(isAmbientListening: true).tag, .ambient)
        // A meeting recorded on top of Ambient Listening is a meeting.
        XCTAssertEqual(YapResourceActivityState(isAmbientListening: true, isRecordingMeeting: true).tag, .meeting)
        // A dictation pauses the meeting it interrupts: what is running is the dictation.
        XCTAssertEqual(
            YapResourceActivityState(isDictating: true, isAmbientListening: true, isRecordingMeeting: true).tag, .dictation)
        // Telling a stopped meeting's speakers apart is the heaviest thing Yap does.
        XCTAssertEqual(
            YapResourceActivityState(isDictating: true, isIdentifyingSpeakers: true, isCameraOpen: true).tag, .diarization)
        XCTAssertEqual(YapResourceActivityState(isReadingText: true, isCameraOpen: true).tag, .ocr)
        XCTAssertEqual(YapResourceActivityState(isCameraOpen: true, isSyncing: true, isReadingAloud: true).tag, .camera)
        XCTAssertEqual(YapResourceActivityState(isSyncing: true, isReadingAloud: true).tag, .playback)
        XCTAssertEqual(YapResourceActivityState(isSyncing: true).tag, .sync)

        // No two share a rank, so which one wins never depends on the order they were found in.
        XCTAssertEqual(Set(YapResourceActivityTag.allCases.map(\.priority)).count, YapResourceActivityTag.allCases.count)
        XCTAssertEqual(YapResourceActivityTag.idle.priority, 0)
        for tag in YapResourceActivityTag.allCases {
            XCTAssertFalse(tag.displayName.isEmpty)
            XCTAssertFalse(tag.shortLabel.isEmpty)
            XCTAssertLessThanOrEqual(tag.shortLabel.count, tag.displayName.count)
        }

        // Sampled every 10 seconds, and still in the background: the six kinds of real work.
        XCTAssertEqual(
            Set(YapResourceActivityTag.allCases.filter(\.isActiveWorkload)),
            [.dictation, .ambient, .meeting, .diarization, .ocr, .camera])
        // Sent to the Mac when it ends: a recording or a dictation.
        XCTAssertEqual(
            Set(YapResourceActivityTag.allCases.filter(\.isRecording)), [.dictation, .ambient, .meeting, .diarization])
    }

    // MARK: - Summary

    func testSummaryOfADay() throws {
        XCTAssertEqual(YapResourceUsageSummary.compute(from: []), .empty)
        XCTAssertEqual(YapResourceUsageSummary.empty.sampleCount, 0)
        XCTAssertNil(YapResourceUsageSummary.empty.peakThermalState)
        XCTAssertNil(YapResourceUsageSummary.empty.batteryDrainPerHour)

        var samples: [YapResourceSample] = []
        // 11:40 to 11:50 idle, a sample every 30 seconds.
        for step in 0...20 {
            samples.append(sample(-1200 + Double(step) * 30, memory: 180, cpu: 2))
        }
        // 11:50 to 11:55 a meeting, every 10 seconds, warmer, 520 MB at its peak.
        for step in 1...30 {
            samples.append(sample(
                -600 + Double(step) * 10, memory: step == 12 ? 520.5 : 400, cpu: step == 20 ? 164 : 80,
                activity: .meeting, thermal: step > 15 ? .serious : .fair))
        }
        // Then idle again, but one sample with the CPU busy all the same.
        samples.append(sample(-270, memory: 210, cpu: 30, thermal: .fair))
        samples.append(sample(-240, memory: 205, cpu: 3, thermal: .fair))
        // Handed over in no particular order.
        let summary = YapResourceUsageSummary.compute(from: samples.shuffled())

        XCTAssertEqual(summary.sampleCount, 53)
        XCTAssertEqual(summary.currentMemoryMB, 205)
        XCTAssertEqual(summary.currentCPUPercent, 3)
        XCTAssertEqual(summary.currentActivity, .idle)
        XCTAssertEqual(summary.latestTimestamp, noon.addingTimeInterval(-240))
        XCTAssertEqual(summary.peakMemoryMB, 520.5)
        XCTAssertEqual(summary.peakMemoryTimestamp, noon.addingTimeInterval(-480))
        XCTAssertEqual(summary.peakMemoryActivity, .meeting)
        XCTAssertEqual(summary.peakCPUPercent, 164)
        // The idle average leaves out the idle sample that was busy.
        XCTAssertEqual(try XCTUnwrap(summary.idleAverageMemoryMB), (21 * 180 + 205) / 22.0, accuracy: 0.001)
        // 960 seconds watched: the meeting's 300, and the 30 before the busy idle sample.
        XCTAssertEqual(summary.monitoredSeconds, 960, accuracy: 0.001)
        XCTAssertEqual(summary.activeComputeSeconds, 330, accuracy: 0.001)
        XCTAssertEqual(summary.activeComputePercent, 330.0 / 960.0 * 100, accuracy: 0.001)
        XCTAssertEqual(summary.peakThermalState, .serious)
        XCTAssertEqual(summary.currentThermalState, .fair)

        // Yap suspended for two hours took no samples, and that is not two hours of work.
        let afterSleep = samples + [sample(7200, memory: 190, cpu: 1), sample(7230, memory: 190, cpu: 1)]
        let later = YapResourceUsageSummary.compute(from: afterSleep)
        XCTAssertEqual(later.monitoredSeconds, 960 + 60 + 30, accuracy: 0.001)
        XCTAssertEqual(later.activeComputeSeconds, 330, accuracy: 0.001)

        // One sample is still a summary: all of it is the one sample.
        let single = YapResourceUsageSummary.compute(from: [sample(0, memory: 300, cpu: 55, activity: .dictation)])
        XCTAssertEqual(single.sampleCount, 1)
        XCTAssertEqual(single.peakMemoryMB, 300)
        XCTAssertEqual(single.monitoredSeconds, 0)
        XCTAssertEqual(single.activeComputePercent, 100)
        XCTAssertNil(single.idleAverageMemoryMB)

        // Samples that say nothing of heat or battery (the Mac's own lines) leave those out.
        let plain = YapResourceUsageSummary.compute(from: [
            sample(0, thermal: nil, level: nil, battery: nil), sample(30, thermal: nil, level: nil, battery: nil),
        ])
        XCTAssertNil(plain.peakThermalState)
        XCTAssertNil(plain.currentThermalState)
        XCTAssertNil(plain.currentBatteryLevel)
        XCTAssertNil(plain.batteryDrainPerHour)
    }

    func testBatteryDrainCountsOnlyTimeOnBatteryWhileSampled() throws {
        func drain(_ samples: [YapResourceSample]) -> Double? {
            YapResourceUsageSummary.compute(from: samples).batteryDrainPerHour
        }
        // Too little time on battery to say anything: under five minutes.
        XCTAssertNil(drain([sample(0, level: 90), sample(120, level: 89)]))
        XCTAssertNil(drain([sample(0, level: 90)]))

        // Ten minutes on battery for 2%: 12% an hour.
        var steady: [YapResourceSample] = []
        for step in 0...20 {
            steady.append(sample(Double(step) * 30, level: step < 10 ? 80 : (step < 20 ? 79 : 78)))
        }
        let steadySummary = YapResourceUsageSummary.compute(from: steady)
        XCTAssertEqual(try XCTUnwrap(steadySummary.batteryDrainPerHour), 12, accuracy: 0.001)
        XCTAssertEqual(steadySummary.batteryObservedSeconds, 600, accuracy: 0.001)
        XCTAssertEqual(steadySummary.currentBatteryLevel, 78)
        XCTAssertEqual(steadySummary.currentBatteryState, .unplugged)

        // A night asleep took 40%. Yap was not running: it is not counted, as drain or as time.
        var overnight: [YapResourceSample] = []
        for step in 0...5 { overnight.append(sample(Double(step) * 120, level: step < 3 ? 90 : 89)) }
        for step in 0...5 { overnight.append(sample(18_600 + Double(step) * 60, level: step < 3 ? 49 : 48)) }
        let night = YapResourceUsageSummary.compute(from: overnight)
        // 1% in the first 600 seconds, 1% in the last 300: 2% in 900 seconds.
        XCTAssertEqual(try XCTUnwrap(night.batteryDrainPerHour), 8, accuracy: 0.001)
        XCTAssertEqual(night.batteryObservedSeconds, 900, accuracy: 0.001)
        // A gap of exactly two minutes still counts; a second more does not.
        XCTAssertEqual(YapResourceUsageSummary.maxBatteryGapSeconds, 120)
        XCTAssertNil(drain((0...5).map { sample(Double($0) * 121, level: 90 - $0) }))

        // On the charger the level climbs: that is not drain, and not negative drain either.
        var charging: [YapResourceSample] = []
        for step in 0...20 { charging.append(sample(Double(step) * 30, level: 50 + step, battery: .charging)) }
        let onCharger = YapResourceUsageSummary.compute(from: charging)
        XCTAssertNil(onCharger.batteryDrainPerHour)
        XCTAssertEqual(onCharger.batteryObservedSeconds, 0)
        XCTAssertEqual(onCharger.currentBatteryState, .charging)
        XCTAssertNil(drain((0...20).map { sample(Double($0) * 30, level: 100, battery: .full) }))

        // Unplugged, charged, unplugged again: only the stretches between two readings on
        // battery count, never the step across plugging in or out.
        var mixed: [YapResourceSample] = []
        for step in 0...5 { mixed.append(sample(Double(step) * 60, level: 80)) }
        mixed.append(sample(360, level: 80, battery: .charging))
        mixed.append(sample(420, level: 95, battery: .charging))
        mixed.append(sample(480, level: 95))
        for step in 1...5 { mixed.append(sample(480 + Double(step) * 60, level: 94)) }
        // 600 seconds on battery, 1%: 6% an hour. The 15% gained is nowhere in it.
        XCTAssertEqual(try XCTUnwrap(drain(mixed)), 6, accuracy: 0.001)

        // A level that ticks up on battery (iOS rounding) never makes the rate negative.
        let flicker = (0...10).map { sample(Double($0) * 60, level: $0 == 10 ? 81 : 80) }
        XCTAssertEqual(drain(flicker), 0)
        // And readings with no level, or no state, are not readings of the battery.
        XCTAssertNil(drain((0...20).map { sample(Double($0) * 30, level: nil) }))
        XCTAssertNil(drain((0...20).map { sample(Double($0) * 30, level: 80 - $0, battery: .unknown) }))
    }

    // MARK: - Files

    func testSamplesAreKeptInAFileADayAndSurviveARelaunch() throws {
        let store = makeStore()
        XCTAssertEqual(store.loadTodaySamples(now: noon), [])
        XCTAssertEqual(store.loadAllSamples(), [])

        let today = [sample(-3600, memory: 140), sample(-60, memory: 310, activity: .dictation), sample(0, memory: 150)]
        let yesterday = [sample(-86_400 - 30, memory: 120), sample(-86_400, memory: 125, activity: .ambient)]
        for one in today + yesterday {
            XCTAssertTrue(store.append(one))
        }
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["resources-2026-12-20.jsonl", "resources-2026-12-21.jsonl"])
        XCTAssertEqual(store.fileURL(for: noon).lastPathComponent, "resources-2026-12-21.jsonl")
        XCTAssertEqual(store.dayKey(for: noon.addingTimeInterval(-86_400)), "2026-12-20")
        // The default is the app's own Application Support, not the shared container.
        XCTAssertEqual(YapResourceTelemetryStore.defaultDirectory.lastPathComponent, "telemetry")
        XCTAssertTrue(YapResourceTelemetryStore.defaultDirectory.path.contains("Application Support"))

        // A line a sample, newline-terminated, its keys in the one order the store writes.
        let text = try String(contentsOf: store.fileURL(for: noon), encoding: .utf8)
        XCTAssertTrue(text.hasSuffix("\n"))
        XCTAssertEqual(text.split(separator: "\n").count, 3)
        XCTAssertEqual(
            text.split(separator: "\n").first.map(String.init),
            #"{"a":"idle","bg":false,"bl":80,"bs":"unplugged","c":2,"lp":false,"m":140,"t":1797850800,"th":0}"#)

        // A store made afresh, as after Yap was killed, reads the same day back.
        let relaunched = makeStore()
        XCTAssertEqual(relaunched.loadTodaySamples(now: noon), today)
        XCTAssertEqual(relaunched.loadAllSamples(), yesterday + today)
        // "Today" is from midnight to now: nothing from before, nothing from after.
        XCTAssertEqual(relaunched.loadTodaySamples(now: noon.addingTimeInterval(-61)), [today[0]])
        XCTAssertEqual(relaunched.loadTodaySamples(now: noon.addingTimeInterval(-86_400)), yesterday)

        // The same tenth of a second is written once.
        XCTAssertFalse(relaunched.append(sample(0.04, memory: 999)) && relaunched.append(sample(0.04, memory: 998)))
        XCTAssertEqual(relaunched.loadTodaySamples(now: noon.addingTimeInterval(1)).count, 4)

        // Day names that name no day are no day.
        XCTAssertNil(store.date(fromDayKey: "2026-02-31"))
        XCTAssertNil(store.date(fromDayKey: "2026-13-01"))
        XCTAssertNil(store.date(fromDayKey: "26-12-21"))
        XCTAssertNil(store.date(fromDayKey: "../../etc"))
        XCTAssertEqual(store.date(fromDayKey: "2026-12-21"), noon.addingTimeInterval(-12 * 3600))
    }

    func testCorruptLinesAreSkipped() throws {
        let store = makeStore()
        store.append(sample(-120, memory: 140))
        store.append(sample(-60, memory: 150))

        // Yap was killed halfway through a line, and other things have got into the file.
        let url = store.fileURL(for: noon)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("""
        not json at all

        {"t":"yesterday","m":1,"c":1}
        {"m":150,"c":2,"a":"idle"}
        [1,2,3]
        \u{0}\u{1}\u{FFFD}
        {"t":1797854390,"m":160,"c":2,"a":"idle"}
        {"t":17978543
        """.utf8))
        try handle.close()

        let relaunched = makeStore()
        // The good line among the bad ones is read; the torn last line is not.
        XCTAssertEqual(relaunched.loadTodaySamples(now: noon).map(\.memoryMB), [140, 150, 160])
        XCTAssertEqual(relaunched.pendingSamples(forMacID: mac, limit: 10).map(\.memoryMB), [140, 150, 160])
        XCTAssertEqual(YapResourceUsageSummary.compute(from: relaunched.loadTodaySamples(now: noon)).sampleCount, 3)

        // A file that is not text at all is an empty day, not a crash.
        try Data([0xFF, 0xFE, 0x00, 0x0A, 0xC3, 0x28]).write(to: url)
        XCTAssertEqual(makeStore().loadTodaySamples(now: noon), [])
        // And files that are not a day's are not read as one.
        try Data(#"{"t":1797854400,"m":1,"c":1}"#.utf8).write(to: directory.appendingPathComponent("notes.jsonl"))
        try Data(#"{"t":1797854400,"m":1,"c":1}"#.utf8).write(to: directory.appendingPathComponent("resources-2026-99-99.jsonl"))
        try Data(#"{"t":1797854400,"m":1,"c":1}"#.utf8).write(to: directory.appendingPathComponent("resources-2026-12-21.txt"))
        XCTAssertEqual(makeStore().loadAllSamples(), [])
    }

    func testFilesOlderThanSevenDaysArePruned() throws {
        let store = makeStore()
        XCTAssertEqual(YapResourceTelemetryStore.defaultRetentionDays, 7)
        for daysAgo in 0...9 {
            store.append(sample(-Double(daysAgo) * 86_400, memory: 100 + Double(daysAgo)))
        }
        func dayFiles() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".jsonl") }.sorted()
        }
        XCTAssertEqual(try dayFiles().count, 10)

        // The 12th and 13th are more than seven days before the 21st. The 14th is exactly
        // seven days back, and is kept.
        XCTAssertEqual(store.pruneOldFiles(now: noon), 2)
        XCTAssertEqual(try dayFiles(), (14...21).map { "resources-2026-12-\($0).jsonl" })
        XCTAssertEqual(store.pruneOldFiles(now: noon), 0)
        XCTAssertEqual(store.loadAllSamples().map(\.memoryMB), (0...7).reversed().map { 100 + Double($0) })

        // What a Mac is still owed from a day that has gone is gone with it: a week is a week.
        XCTAssertEqual(store.pendingSamples(forMacID: mac).count, 8)

        // Other files in the folder are never this store's to delete: the watermarks, and
        // anything that only looks like a day.
        store.markSynced(upTo: noon.addingTimeInterval(-3 * 86_400), forMacID: mac, at: noon)
        try Data("x".utf8).write(to: directory.appendingPathComponent("resources-2020-13-45.jsonl"))
        try Data("x".utf8).write(to: directory.appendingPathComponent("2020-01-01.jsonl"))
        XCTAssertEqual(store.pruneOldFiles(now: noon.addingTimeInterval(3 * 86_400)), 3)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["2020-01-01.jsonl", "resources-2020-13-45.jsonl"]
                + (17...21).map { "resources-2026-12-\($0).jsonl" } + ["sync-watermarks.json"])

        // A shorter week can be asked for. Less than a day cannot: it is taken as one.
        XCTAssertEqual(store.pruneOldFiles(retentionDays: 2, now: noon), 2)
        XCTAssertEqual(store.pruneOldFiles(retentionDays: 0, now: noon), 1)
        XCTAssertEqual(store.loadAllSamples().map(\.memoryMB), [101, 100])

        // Clearing the samples keeps what each Mac has had, so nothing older is ever sent.
        store.clearSamples()
        XCTAssertEqual(store.loadAllSamples(), [])
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: mac), noon.addingTimeInterval(-3 * 86_400))
    }

    // MARK: - Macs

    func testEachMacIsSentWhatItHasNotHadABatchAtATime() throws {
        let store = makeStore()
        XCTAssertEqual(YapResourceTelemetryStore.maxBatchSamples, 400)
        XCTAssertEqual(store.pendingSamples(forMacID: mac), [])
        XCTAssertNil(store.lastSyncedTimestamp(forMacID: mac))
        XCTAssertNil(store.lastSyncedAt(forMacID: mac))

        // Two days of samples: 30 yesterday, 70 today.
        var all: [YapResourceSample] = []
        for index in 0..<30 { all.append(sample(-86_400 - 3000 + Double(index) * 100, memory: Double(index))) }
        for index in 0..<70 { all.append(sample(-7000 + Double(index) * 100, memory: 30 + Double(index))) }
        for one in all.shuffled() { store.append(one) }

        // Oldest first, across the two files, a page at a time.
        var received: [YapResourceSample] = []
        var pages = 0
        while true {
            let page = store.pendingSamples(forMacID: mac, limit: 40)
            guard let newest = page.last else { break }
            XCTAssertLessThanOrEqual(page.count, 40)
            XCTAssertEqual(page, page.sorted { $0.timestamp < $1.timestamp })
            // Asked again before the Mac answered, it is the same page: nothing moved.
            XCTAssertEqual(store.pendingSamples(forMacID: mac, limit: 40), page)
            received.append(contentsOf: page)
            store.markSynced(upTo: newest.timestamp, forMacID: mac, at: noon)
            pages += 1
            XCTAssertLessThan(pages, 10, "the same samples are being sent for ever")
        }
        XCTAssertEqual(pages, 3)
        // Every sample exactly once, in order.
        XCTAssertEqual(received.map(\.memoryMB), (0..<100).map(Double.init))
        XCTAssertEqual(store.pendingSamples(forMacID: mac), [])
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: mac), all.last?.timestamp)
        XCTAssertEqual(store.lastSyncedAt(forMacID: mac), noon)

        // A second Mac has had none of it: its own watermark, its own backlog.
        XCTAssertEqual(store.pendingSamples(forMacID: otherMac, limit: 1000).count, 100)
        XCTAssertEqual(store.pendingSamples(forMacID: otherMac, limit: 0), [])
        store.markSynced(upTo: all[49].timestamp, forMacID: otherMac, at: noon)
        XCTAssertEqual(store.pendingSamples(forMacID: otherMac, limit: 1000).map(\.memoryMB), (50..<100).map(Double.init))
        XCTAssertEqual(store.pendingSamples(forMacID: mac), [])

        // New samples are owed to both.
        store.append(sample(60, memory: 500))
        XCTAssertEqual(store.pendingSamples(forMacID: mac).map(\.memoryMB), [500])
        XCTAssertEqual(store.pendingSamples(forMacID: otherMac, limit: 1000).count, 51)

        // A watermark never moves back: an older answer arriving late sends nothing again.
        store.markSynced(upTo: all[10].timestamp, forMacID: mac, at: noon.addingTimeInterval(90))
        XCTAssertEqual(store.pendingSamples(forMacID: mac).map(\.memoryMB), [500])
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: mac), all.last?.timestamp)
        // But the Mac did answer, and that is when it was last heard from.
        XCTAssertEqual(store.lastSyncedAt(forMacID: mac), noon.addingTimeInterval(90))

        // A Mac that is unpaired is owed nothing and forgotten; the others are not.
        store.retainWatermarks(forMacIDs: [mac])
        XCTAssertNil(store.lastSyncedTimestamp(forMacID: otherMac))
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: mac), all.last?.timestamp)
        // Paired again, it is a Mac that has had nothing.
        XCTAssertEqual(store.pendingSamples(forMacID: otherMac, limit: 1000).count, 101)
    }

    func testWatermarksSurviveAKillAndNothingIsLostOrResentForEver() throws {
        let store = makeStore()
        for index in 0..<25 { store.append(sample(Double(index) * 10 - 600, memory: Double(index))) }

        // The first page went and was marked. Then Yap is killed.
        let first = store.pendingSamples(forMacID: mac, limit: 10)
        store.markSynced(upTo: try XCTUnwrap(first.last).timestamp, forMacID: mac, at: noon)
        // The second page was sent, but Yap was killed before the answer came: not marked.
        let second = store.pendingSamples(forMacID: mac, limit: 10)
        XCTAssertEqual(second.map(\.memoryMB), (10..<20).map(Double.init))

        // On disk, written whole: a file of one small object.
        let watermarkURL = directory.appendingPathComponent("sync-watermarks.json")
        let onDisk = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: watermarkURL)) as? [String: [String: Double]])
        XCTAssertEqual(Array(onDisk.keys), [mac.uuidString])
        XCTAssertEqual(onDisk[mac.uuidString]?["lastSyncedTimestamp"], first.last?.timestamp.timeIntervalSince1970)
        XCTAssertEqual(onDisk[mac.uuidString]?["syncedAt"], noon.timeIntervalSince1970)

        // Relaunched: the page that was never answered for is the next one again. The Mac
        // may get it twice and keeps one copy; the iPhone never skips it.
        let relaunched = makeStore()
        XCTAssertEqual(relaunched.lastSyncedTimestamp(forMacID: mac), first.last?.timestamp)
        XCTAssertEqual(relaunched.pendingSamples(forMacID: mac, limit: 10), second)
        // Samples taken since are behind it, in order.
        relaunched.append(sample(0, memory: 99))
        var sent: [Double] = []
        var rounds = 0
        while let newest = relaunched.pendingSamples(forMacID: mac, limit: 10).last {
            sent.append(contentsOf: relaunched.pendingSamples(forMacID: mac, limit: 10).map(\.memoryMB))
            relaunched.markSynced(upTo: newest.timestamp, forMacID: mac, at: noon)
            rounds += 1
            XCTAssertLessThan(rounds, 10, "the same samples are being sent for ever")
        }
        XCTAssertEqual(sent, (10..<25).map(Double.init) + [99])
        XCTAssertEqual(makeStore().pendingSamples(forMacID: mac), [])

        // A watermark file that got damaged means a Mac is sent everything again, which it
        // already has: never a crash, and never samples held back.
        try Data("{ not json".utf8).write(to: watermarkURL)
        XCTAssertEqual(makeStore().pendingSamples(forMacID: mac, limit: 1000).count, 26)
        XCTAssertNil(makeStore().lastSyncedTimestamp(forMacID: mac))

        // A sample at the very tenth of a second the watermark stands on is not sent twice,
        // and the next tenth is not skipped.
        let edge = makeStore()
        edge.clearSamples()
        edge.append(sample(1000.0, memory: 1))
        edge.markSynced(upTo: noon.addingTimeInterval(1000.04), forMacID: mac, at: noon)
        XCTAssertEqual(edge.pendingSamples(forMacID: mac), [])
        edge.append(sample(1000.1, memory: 2))
        XCTAssertEqual(edge.pendingSamples(forMacID: mac).map(\.memoryMB), [2])
    }

    func testABacklogAcrossMidnightAndTimeZonesIsStillSentInOrder() throws {
        // Samples filed under days named in one time zone, read back in another: a flight.
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let abroad = YapResourceTelemetryStore(directory: directory, calendar: tokyo)
        // 14:00 to 16:50 UTC on the 21st: in Tokyo that runs past midnight into the 22nd.
        for index in 0..<18 { abroad.append(sample(7200 + Double(index) * 600, memory: Double(index))) }
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["resources-2026-12-21.jsonl", "resources-2026-12-22.jsonl"])

        let home = makeStore()
        home.markSynced(upTo: noon.addingTimeInterval(7200 + 4 * 600), forMacID: mac, at: noon)
        // The watermark's day in UTC is the 21st; Tokyo's file for the 22nd holds samples
        // from that same UTC day. None are skipped and none come twice.
        var sent: [Double] = []
        var rounds = 0
        while let newest = home.pendingSamples(forMacID: mac, limit: 5).last {
            sent.append(contentsOf: home.pendingSamples(forMacID: mac, limit: 5).map(\.memoryMB))
            home.markSynced(upTo: newest.timestamp, forMacID: mac, at: noon)
            rounds += 1
            XCTAssertLessThan(rounds, 10)
        }
        XCTAssertEqual(sent, (5..<18).map(Double.init))
    }

    // MARK: - Upload

    func testTheUploadIsTheWireFormatTheMacReads() throws {
        let upload = YapResourceTelemetryUploadRequest(
            deviceId: identity.deviceId, appVersion: identity.appVersion,
            osVersion: identity.osVersion, samples: [sample(-30, memory: 150), sample(0, memory: 300, activity: .ocr)])
        let request = try YapResourceTelemetryClient.httpRequest(token: "0123abcd", upload: upload)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/telemetry")
        XCTAssertEqual(YapResourceTelemetryUploadRequest.path, "/v1/telemetry")
        // The same bearer token, sent the same way, as `POST /v1/logs`.
        let logs = try YapPeerSyncClient.logsHTTPRequest(
            token: "0123abcd", upload: YapDiagnosticLogUpload(deviceId: "x", deviceName: "y", lines: []))
        XCTAssertEqual(request.headers, logs.headers)
        XCTAssertEqual(request.headers, ["Authorization": "Bearer 0123abcd"])

        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        // Which iPhone, which Yap, which iOS. Not what the iPhone is called.
        XCTAssertEqual(Set(body.keys), ["deviceId", "appVersion", "osVersion", "samples"])
        XCTAssertEqual(body["deviceId"] as? String, identity.deviceId)
        XCTAssertEqual(body["appVersion"] as? String, "0.1.87 (10)")
        XCTAssertEqual(body["osVersion"] as? String, "iOS 27.3")
        let samples = try XCTUnwrap(body["samples"] as? [[String: Any]])
        XCTAssertEqual(samples.map { $0["a"] as? String }, ["idle", "ocr"])
        XCTAssertEqual(samples.map { $0["m"] as? Double }, [150, 300])
        XCTAssertEqual(try JSONDecoder().decode(YapResourceTelemetryUploadRequest.self, from: request.body), upload)

        // A full batch is a small request: well inside what the Mac takes for it (512 KB).
        var full: [YapResourceSample] = []
        for index in 0..<YapResourceTelemetryStore.maxBatchSamples {
            full.append(sample(
                Double(index) * 10.1, memory: 1234.5 + Double(index), cpu: 123.4, activity: .diarization,
                thermal: .critical, level: 100, battery: .unplugged))
        }
        var large = upload
        large.samples = full
        XCTAssertLessThan(try YapResourceTelemetryClient.httpRequest(token: "t", upload: large).body.count, 64 * 1024)

        // The Mac's answer, and an answer from something that is not quite it.
        let answer = try JSONDecoder().decode(
            YapResourceTelemetryUploadResponse.self, from: Data(#"{"ok":true,"accepted":2}"#.utf8))
        XCTAssertEqual(answer, YapResourceTelemetryUploadResponse(ok: true, accepted: 2))
        let empty = try JSONDecoder().decode(YapResourceTelemetryUploadResponse.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, YapResourceTelemetryUploadResponse(ok: false, accepted: 0))
    }

    func testAFlushSendsEveryBatchAndMarksEachOnlyOnA200() async throws {
        let store = makeStore()
        for index in 0..<25 { store.append(sample(Double(index) * 10 - 600, memory: Double(index))) }
        let transport = TelemetryMac { _, _ in TelemetryMac.accepted(10) }
        let uploader = YapResourceTelemetryUploader(store: store, client: YapResourceTelemetryClient(transport: transport))

        let result = await uploader.flush(
            macID: mac, token: "0123abcd", candidates: [lan, tailscale], identity: identity, batchLimit: 10)
        XCTAssertEqual(result, YapResourceTelemetryFlushResult(sentSamples: 25, batches: 3, reached: lan))
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(result.hasMore)
        XCTAssertEqual(store.pendingSamples(forMacID: mac), [])

        // Three requests, all to the address that answered, each with the Mac's token.
        let requests = transport.requests
        XCTAssertEqual(requests.map(\.host), ["192.168.1.20", "192.168.1.20", "192.168.1.20"])
        XCTAssertEqual(requests.map(\.request.path), ["/v1/telemetry", "/v1/telemetry", "/v1/telemetry"])
        XCTAssertEqual(Set(requests.map { $0.request.headers["Authorization"] }), ["Bearer 0123abcd"])
        XCTAssertEqual(requests.map { $0.upload?.samples.count }, [10, 10, 5])
        // Every sample once, in order, under the identifier this iPhone paired with.
        XCTAssertEqual(requests.flatMap { $0.upload?.samples.map(\.memoryMB) ?? [] }, (0..<25).map(Double.init))
        XCTAssertEqual(Set(requests.map { $0.upload?.deviceId }), [identity.deviceId])
        for sent in requests {
            XCTAssertNil(String(decoding: sent.request.body, as: UTF8.self).range(of: "name", options: .caseInsensitive))
        }

        // Nothing waiting: no request at all.
        let idle = await uploader.flush(macID: mac, token: "0123abcd", candidates: [lan], identity: identity)
        XCTAssertEqual(idle, YapResourceTelemetryFlushResult())
        XCTAssertEqual(transport.requests.count, 3)

        // No address to try is not a request either.
        store.append(sample(0, memory: 77))
        let nowhere = await uploader.flush(macID: mac, token: "0123abcd", candidates: [], identity: identity)
        XCTAssertEqual(nowhere.failure, .invalidEndpoint)
        XCTAssertEqual(store.pendingSamples(forMacID: mac).count, 1)

        // A backlog is sent a few batches at a time: the rest waits for the next go.
        for index in 1..<40 { store.append(sample(Double(index), memory: 100 + Double(index))) }
        let capped = await uploader.flush(
            macID: mac, token: "0123abcd", candidates: [lan], identity: identity, maxBatches: 2, batchLimit: 10)
        XCTAssertEqual(capped.sentSamples, 20)
        XCTAssertEqual(capped.batches, 2)
        XCTAssertTrue(capped.hasMore)
        XCTAssertTrue(capped.succeeded)
        XCTAssertEqual(store.pendingSamples(forMacID: mac, limit: 100).count, 20)

        // In the background there is little time: the request is given less of it.
        let hurried = await uploader.flush(
            macID: mac, token: "0123abcd", candidates: [lan], identity: identity, maxBatches: 1, batchLimit: 10, timeout: 4)
        XCTAssertEqual(hurried.batches, 1)
        XCTAssertEqual(transport.requests.last?.timeout, 4)
        XCTAssertEqual(transport.requests.first?.timeout, 8)
    }

    func testOnlyAConnectionFailureMovesOnToTheNextAddress() async throws {
        let store = makeStore()
        for index in 0..<12 { store.append(sample(Double(index) * 10 - 600, memory: Double(index))) }

        // Away from home: the LAN address is unreachable, the Tailscale one answers.
        let away = TelemetryMac { host, _ in
            if host == "192.168.1.20" { throw YapPeerSyncError.unreachable("no route") }
            return TelemetryMac.accepted(10)
        }
        let result = await YapResourceTelemetryUploader(store: store, client: YapResourceTelemetryClient(transport: away)).flush(
            macID: mac, token: "t", candidates: [lan, tailscale], identity: identity, batchLimit: 10)
        XCTAssertEqual(result.sentSamples, 12)
        XCTAssertEqual(result.reached, tailscale)
        // The dead address is tried once, not again for every batch.
        XCTAssertEqual(away.requests.map(\.host), ["192.168.1.20", "100.101.102.103", "100.101.102.103"])
        XCTAssertEqual(store.pendingSamples(forMacID: mac), [])

        // A Mac that answers with a refusal has answered: no other address is asked, the
        // samples are not marked, and the same ones are there for next time.
        for (status, expected) in [
            (401, YapPeerSyncError.unauthorized), (404, .server(status: 404, message: "Not found")),
            (413, .server(status: 413, message: "Request body is larger than 512 KB")),
            (500, .server(status: 500, message: "Could not store telemetry")),
        ] {
            store.append(sample(Double(status), memory: Double(status)))
            let before = store.pendingSamples(forMacID: mac, limit: 100)
            let message: String
            if case .server(_, let text) = expected { message = text ?? "" } else { message = "Unauthorized" }
            let refusing = TelemetryMac { _, _ in
                YapHTTPResponse(status: status, body: Data(#"{"error":"\#(message)"}"#.utf8))
            }
            let refused = await YapResourceTelemetryUploader(
                store: store, client: YapResourceTelemetryClient(transport: refusing)
            ).flush(macID: mac, token: "t", candidates: [lan, tailscale], identity: identity)
            XCTAssertEqual(refused.failure, expected, "\(status)")
            XCTAssertEqual(refused.sentSamples, 0)
            XCTAssertTrue(refused.hasMore)
            XCTAssertFalse(refused.succeeded)
            XCTAssertEqual(refusing.requests.map(\.host), ["192.168.1.20"], "\(status)")
            XCTAssertEqual(store.pendingSamples(forMacID: mac, limit: 100), before, "\(status)")
        }

        // A `200` that is not the Mac's answer (something else on that port) is not a yes.
        for body in ["", "<html>captive portal</html>", #"{"ok":false,"accepted":0}"#, #"{"written":3}"#] {
            let before = store.pendingSamples(forMacID: mac, limit: 100)
            let impostor = TelemetryMac { _, _ in YapHTTPResponse(status: 200, body: Data(body.utf8)) }
            let answer = await YapResourceTelemetryUploader(
                store: store, client: YapResourceTelemetryClient(transport: impostor)
            ).flush(macID: mac, token: "t", candidates: [lan], identity: identity)
            XCTAssertNotNil(answer.failure, body)
            XCTAssertEqual(store.pendingSamples(forMacID: mac, limit: 100), before, body)
        }

        // The network goes away after the first batch: that batch is marked, the rest wait,
        // and the next flush carries on from there without sending the first again.
        let fresh = YapResourceTelemetryStore(directory: directory.appendingPathComponent("flaky"), calendar: utc)
        for index in 0..<25 { fresh.append(sample(Double(index) * 10 - 600, memory: Double(index))) }
        let flaky = TelemetryMac { _, index in
            if index >= 1 { throw YapPeerSyncError.timedOut }
            return TelemetryMac.accepted(10)
        }
        let cut = await YapResourceTelemetryUploader(store: fresh, client: YapResourceTelemetryClient(transport: flaky)).flush(
            macID: mac, token: "t", candidates: [lan, tailscale], identity: identity, batchLimit: 10)
        XCTAssertEqual(cut.sentSamples, 10)
        XCTAssertEqual(cut.failure, .timedOut)
        XCTAssertTrue(cut.hasMore)
        let steady = TelemetryMac { _, _ in TelemetryMac.accepted(10) }
        let rest = await YapResourceTelemetryUploader(store: fresh, client: YapResourceTelemetryClient(transport: steady)).flush(
            macID: mac, token: "t", candidates: [lan], identity: identity, batchLimit: 10)
        XCTAssertEqual(rest.sentSamples, 15)
        XCTAssertEqual(
            steady.requests.flatMap { $0.upload?.samples.map(\.memoryMB) ?? [] }, (10..<25).map(Double.init))

        // Everything unreachable: nothing marked, nothing lost.
        let offline = TelemetryMac { _, _ in throw YapPeerSyncError.unreachable("offline") }
        fresh.append(sample(0, memory: 77))
        let none = await YapResourceTelemetryUploader(store: fresh, client: YapResourceTelemetryClient(transport: offline)).flush(
            macID: mac, token: "t", candidates: [lan, tailscale], identity: identity)
        XCTAssertEqual(none.failure, .unreachable("offline"))
        XCTAssertNil(none.reached)
        XCTAssertEqual(offline.requests.map(\.host), ["192.168.1.20", "100.101.102.103"])
        XCTAssertEqual(fresh.pendingSamples(forMacID: mac).map(\.memoryMB), [77])
    }

    // MARK: - Unpairing

    func testAMacUnpairedWhileAnUploadIsOnItsWayGetsNoWatermarkBackAndNoMoreRequests() async throws {
        let store = makeStore()
        // Three batches' worth, so there is always another request it could make.
        for index in 0..<25 { store.append(sample(Double(index) * 10 - 600, memory: Double(index))) }
        let held = HeldMac()
        let uploader = YapResourceTelemetryUploader(store: store, client: YapResourceTelemetryClient(transport: held))
        let watermarkURL = directory.appendingPathComponent("sync-watermarks.json")
        func watermarksOnDisk() throws -> [String] {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: watermarkURL)) as? [String: Any]
            return (object ?? [:]).keys.sorted()
        }

        // The ticket is taken while the Mac is paired, as the app takes it, before the
        // upload starts. Another Mac is paired too and has had everything.
        store.markSynced(upTo: noon, forMacID: otherMac, at: noon)
        let ticket = store.beginSync(forMacID: mac)
        let otherTicket = store.beginSync(forMacID: otherMac)
        XCTAssertTrue(store.isCurrent(ticket))
        let (lan, tailscale, identity) = (lan, tailscale, identity)
        let upload = Task {
            await uploader.flush(
                ticket: ticket, token: "0123abcd", candidates: [lan, tailscale], identity: identity, batchLimit: 10)
        }

        // The first batch goes and is answered: that much the Mac has, and it says so here.
        await held.nextRequest()
        held.answer(.success(TelemetryMac.accepted(10)))
        // The second is with the Mac, unanswered.
        await held.nextRequest()
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: mac), noon.addingTimeInterval(-510))
        XCTAssertEqual(try watermarksOnDisk(), [mac.uuidString, otherMac.uuidString].sorted())

        // Now the user unpairs that Mac. This is all `YapSyncManager.commit` tells the store.
        store.retainWatermarks(forMacIDs: [otherMac])
        XCTAssertNil(store.lastSyncedTimestamp(forMacID: mac))
        XCTAssertFalse(store.isCurrent(ticket))
        XCTAssertEqual(try watermarksOnDisk(), [otherMac.uuidString])

        // And only then does the Mac answer `200` for the batch it was sent before.
        held.answer(.success(TelemetryMac.accepted(10)))
        let result = await upload.value

        // The answer moved nothing: no watermark for that Mac, in memory or on disk.
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(result.succeeded)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.sentSamples, 10)
        XCTAssertEqual(result.batches, 1)
        XCTAssertNil(store.lastSyncedTimestamp(forMacID: mac))
        XCTAssertNil(store.lastSyncedAt(forMacID: mac))
        XCTAssertEqual(try watermarksOnDisk(), [otherMac.uuidString])
        XCTAssertNil(makeStore().lastSyncedTimestamp(forMacID: mac))
        // And the third batch was never sent: two requests, both from before the unpairing.
        XCTAssertEqual(held.asked, ["192.168.1.20", "192.168.1.20"])

        // The ticket is spent for good. Nothing it is used for later writes anything.
        XCTAssertFalse(store.markSynced(upTo: noon, ticket: ticket, at: noon))
        XCTAssertNil(store.lastSyncedTimestamp(forMacID: mac))
        let late = await uploader.flush(ticket: ticket, token: "0123abcd", candidates: [lan], identity: identity)
        XCTAssertTrue(late.wasCancelled)
        XCTAssertEqual(late.sentSamples, 0)
        XCTAssertEqual(held.asked.count, 2)

        // The Mac that stayed paired is untouched: its watermark, and its leave to move it.
        XCTAssertTrue(store.isCurrent(otherTicket))
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: otherMac), noon)
        XCTAssertTrue(store.markSynced(upTo: noon.addingTimeInterval(1), ticket: otherTicket, at: noon))

        // Paired again, it is a Mac that has had nothing, with a ticket of its own.
        let again = store.beginSync(forMacID: mac)
        XCTAssertNotEqual(again, ticket)
        XCTAssertTrue(store.isCurrent(again))
        XCTAssertEqual(store.pendingSamples(forMacID: mac, limit: 100).count, 25)
        let steady = TelemetryMac { _, _ in TelemetryMac.accepted(10) }
        let resent = await YapResourceTelemetryUploader(
            store: store, client: YapResourceTelemetryClient(transport: steady)
        ).flush(ticket: again, token: "t", candidates: [lan], identity: identity)
        XCTAssertEqual(resent, YapResourceTelemetryFlushResult(sentSamples: 25, batches: 1, reached: lan))
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: mac), noon.addingTimeInterval(-360))
    }

    func testAMacUnpairedBeforeItsFirstAnswerIsLeftWithNothing() async throws {
        let (lan, tailscale, identity) = (lan, tailscale, identity)

        // A Mac that never had a watermark: unpairing it has no file entry to delete, and
        // the answer that comes afterwards must not make one.
        let store = makeStore()
        for index in 0..<5 { store.append(sample(Double(index) * 10 - 600, memory: Double(index))) }
        let held = HeldMac()
        let uploader = YapResourceTelemetryUploader(store: store, client: YapResourceTelemetryClient(transport: held))
        let ticket = store.beginSync(forMacID: mac)
        let upload = Task {
            await uploader.flush(ticket: ticket, token: "t", candidates: [lan, tailscale], identity: identity)
        }
        await held.nextRequest()
        // The last Mac goes: none is paired any more.
        store.retainWatermarks(forMacIDs: [])
        held.answer(.success(TelemetryMac.accepted(5)))
        let result = await upload.value
        XCTAssertTrue(result.wasCancelled)
        XCTAssertEqual(result.sentSamples, 0)
        XCTAssertNil(store.lastSyncedTimestamp(forMacID: mac))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("sync-watermarks.json").path))
        XCTAssertNil(makeStore().lastSyncedTimestamp(forMacID: mac))
        XCTAssertEqual(held.asked, ["192.168.1.20"])

        // Unpaired while its first address was not answering: the second is never asked,
        // and it is the unpairing that ended it, not the address.
        let slow = HeldMac()
        let slowTicket = store.beginSync(forMacID: mac)
        let slowUploader = YapResourceTelemetryUploader(store: store, client: YapResourceTelemetryClient(transport: slow))
        let slowUpload = Task {
            await slowUploader.flush(ticket: slowTicket, token: "t", candidates: [lan, tailscale], identity: identity)
        }
        await slow.nextRequest()
        store.retainWatermarks(forMacIDs: [otherMac])
        slow.answer(.failure(YapPeerSyncError.unreachable("no route")))
        let ended = await slowUpload.value
        XCTAssertTrue(ended.wasCancelled)
        XCTAssertNil(ended.failure)
        XCTAssertNil(ended.reached)
        XCTAssertEqual(slow.asked, ["192.168.1.20"])
        XCTAssertNil(store.lastSyncedTimestamp(forMacID: mac))

        // A ticket taken after the unpairing is for a new pairing. One from before is not
        // made good by it.
        let fresh = store.beginSync(forMacID: mac)
        XCTAssertTrue(store.isCurrent(fresh))
        XCTAssertFalse(store.isCurrent(ticket))
        XCTAssertFalse(store.isCurrent(slowTicket))
        // Unpairing a Mac twice, or one no upload ever went to, is nothing special.
        store.retainWatermarks(forMacIDs: [])
        store.retainWatermarks(forMacIDs: [])
        XCTAssertFalse(store.isCurrent(fresh))
        XCTAssertTrue(store.isCurrent(store.beginSync(forMacID: mac)))
    }

    func testAnUploadCalledOffAsksNothingMore() async throws {
        let (lan, identity) = (lan, identity)

        // Another Mac was made the primary: the upload to the old one is cancelled. That
        // Mac is still paired, so what it has already answered for is its to keep, but no
        // further batch goes to it.
        let store = makeStore()
        for index in 0..<25 { store.append(sample(Double(index) * 10 - 600, memory: Double(index))) }
        let held = HeldMac()
        let uploader = YapResourceTelemetryUploader(store: store, client: YapResourceTelemetryClient(transport: held))
        let ticket = store.beginSync(forMacID: mac)
        let upload = Task {
            await uploader.flush(ticket: ticket, token: "t", candidates: [lan], identity: identity, batchLimit: 10)
        }
        await held.nextRequest()
        upload.cancel()
        held.answer(.success(TelemetryMac.accepted(10)))
        let result = await upload.value
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.hasMore)
        XCTAssertEqual(result.batches, 1)
        XCTAssertEqual(held.asked.count, 1)
        XCTAssertEqual(store.lastSyncedTimestamp(forMacID: mac), noon.addingTimeInterval(-510))
        XCTAssertEqual(store.pendingSamples(forMacID: mac, limit: 100).count, 15)

        // Cancelled, and the transport gave up on the request because of it: nothing went,
        // nothing is marked, and it is not reported as the Mac having failed.
        let dropped = HeldMac()
        let droppedUploader = YapResourceTelemetryUploader(
            store: store, client: YapResourceTelemetryClient(transport: dropped))
        let second = Task {
            await droppedUploader.flush(ticket: ticket, token: "t", candidates: [lan], identity: identity, batchLimit: 10)
        }
        await dropped.nextRequest()
        second.cancel()
        dropped.answer(.failure(CancellationError()))
        let stopped = await second.value
        XCTAssertTrue(stopped.wasCancelled)
        XCTAssertNil(stopped.failure)
        XCTAssertEqual(stopped.sentSamples, 0)
        XCTAssertEqual(store.pendingSamples(forMacID: mac, limit: 100).count, 15)

        // Cancelled before it began: not one request.
        let untouched = HeldMac()
        let never = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await YapResourceTelemetryUploader(
                store: store, client: YapResourceTelemetryClient(transport: untouched)
            ).flush(ticket: ticket, token: "t", candidates: [lan], identity: identity, batchLimit: 10)
        }
        let nothing = await never.value
        XCTAssertTrue(nothing.wasCancelled)
        XCTAssertEqual(nothing.sentSamples, 0)
        XCTAssertEqual(untouched.asked, [])
    }

    func testTheAppCallsAnUploadOffWhenItsMacIsUnpairedOrReplaced() throws {
        let manager = try source("Yap/Services/YapSyncManager.swift")
        // Every way of losing a Mac ends in `commit`: Unpair, and a Mac that no longer
        // takes this iPhone's token.
        let commitStart = try XCTUnwrap(manager.range(of: "private func commit(_ next: YapSyncState) {"))
        let commitEnd = try XCTUnwrap(
            manager.range(of: "private func noteSavedAwayHost(", range: commitStart.upperBound..<manager.endIndex))
        let commit = String(manager[commitStart.lowerBound..<commitEnd.lowerBound])
        // It voids the tickets of the Macs that are gone, and calls off an upload to a Mac
        // that is gone or is no longer the primary.
        XCTAssertTrue(commit.contains("telemetryStore.retainWatermarks(forMacIDs: pairedMacs)"))
        XCTAssertTrue(commit.contains("!pairedMacs.contains(upload.macID) || next.primaryMac?.id != upload.macID"))
        XCTAssertTrue(commit.contains("cancelTelemetryUpload()"))
        for removal in ["func unpair(macID: UUID) {", "private func markNeedsPairing(_ message: String) {"] {
            let start = try XCTUnwrap(manager.range(of: removal), removal)
            let end = try XCTUnwrap(manager.range(of: "\n    }\n", range: start.upperBound..<manager.endIndex))
            let body = String(manager[start.lowerBound..<end.upperBound])
            XCTAssertTrue(body.contains("removePairedMac(id:"), removal)
            XCTAssertTrue(body.contains("commit(next)"), removal)
        }
        let cancelStart = try XCTUnwrap(manager.range(of: "private func cancelTelemetryUpload() {"))
        let cancelEnd = try XCTUnwrap(manager.range(of: "\n    }\n", range: cancelStart.upperBound..<manager.endIndex))
        let cancel = String(manager[cancelStart.lowerBound..<cancelEnd.upperBound])
        XCTAssertTrue(cancel.contains("upload.task.cancel()"))
        XCTAssertTrue(cancel.contains("telemetryUploadEpoch += 1"))

        // The flush takes its ticket before the upload starts, and reports nothing for an
        // upload that was called off while it was out.
        let start = try XCTUnwrap(manager.range(of: "func flushResourceTelemetry("))
        let end = try XCTUnwrap(manager.range(of: "private func refreshTelemetrySyncStatus()"))
        let flush = String(manager[start.lowerBound..<end.lowerBound])
        let ticket = try XCTUnwrap(flush.range(of: "let ticket = telemetryStore.beginSync(forMacID: mac.id)"))
        let task = try XCTUnwrap(flush.range(of: "let upload = Task {"))
        let wait = try XCTUnwrap(flush.range(of: "let result = await upload.value"))
        let check = try XCTUnwrap(flush.range(of: "guard epoch == telemetryUploadEpoch else { return false }"))
        let firstLog = try XCTUnwrap(flush.range(of: "yapLog("))
        let status = try XCTUnwrap(flush.range(of: "telemetrySync.lastSyncedAt ="))
        XCTAssertLessThan(ticket.lowerBound, task.lowerBound)
        XCTAssertLessThan(task.lowerBound, wait.lowerBound)
        XCTAssertLessThan(wait.lowerBound, check.lowerBound)
        XCTAssertLessThan(check.lowerBound, firstLog.lowerBound)
        XCTAssertLessThan(check.lowerBound, status.lowerBound)
        XCTAssertTrue(flush.contains("uploader.flush(\n                ticket: ticket,"))
        // The only way the app can move a watermark is with a ticket.
        XCTAssertFalse(manager.contains("telemetryStore.markSynced("))
        let telemetry = try source("YapCore/Sources/YapTelemetry/YapResourceTelemetry.swift")
        XCTAssertTrue(telemetry.contains("public func markSynced(upTo timestamp: Date, ticket: YapResourceSyncTicket"))
        XCTAssertFalse(telemetry.contains("public func markSynced(upTo timestamp: Date, forMacID"))
    }

    // MARK: - Private

    func testASampleHasNoRoomForAnythingThatWasSaid() throws {
        // Everything a sample can hold is a number, a yes or no, or one of a fixed set of
        // words. There is nowhere in it for a transcript, a file name or a token to go.
        let busiest = YapResourceSample(
            timestamp: noon, memoryMB: 1234.5, cpuPercent: 345.6, activity: .diarization, thermalState: .critical,
            batteryLevel: 100, batteryState: .charging, lowPowerMode: true, isBackgrounded: true)
        let allowedWords = Set(
            YapResourceActivityTag.allCases.map(\.rawValue) + YapResourceBatteryState.allCases.map(\.rawValue))
        for activity in YapResourceActivityTag.allCases {
            for battery in YapResourceBatteryState.allCases {
                var one = busiest
                one.activity = activity
                one.batteryState = battery
                for (key, value) in try json(one) {
                    XCTAssertEqual(key.count <= 2, true, key)
                    if let text = value as? String {
                        XCTAssertTrue(allowedWords.contains(text), "\(key)=\(text)")
                    } else {
                        XCTAssertTrue(value is NSNumber, "\(key) is \(type(of: value))")
                    }
                }
            }
        }

        // The upload adds which iPhone it is from and which Yap, and nothing else. What the
        // iPhone is called ("Raj’s iPhone") is its owner's name: it is not sent, and there
        // is nowhere in the upload or in who it is from to put it.
        let upload = YapResourceTelemetryUploadRequest(
            deviceId: identity.deviceId, appVersion: identity.appVersion,
            osVersion: identity.osVersion, samples: [busiest])
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(upload)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["deviceId", "appVersion", "osVersion", "samples"])
        XCTAssertEqual(
            Mirror(reflecting: identity).children.compactMap(\.label), ["deviceId", "appVersion", "osVersion"])
        // An upload from an earlier build, name and all, still reads: the name is dropped.
        let earlier = try JSONDecoder().decode(
            YapResourceTelemetryUploadRequest.self,
            from: Data(#"{"deviceId":"x","deviceName":"Raj’s iPhone","appVersion":"1","osVersion":"2","samples":[]}"#.utf8))
        XCTAssertNil(String(decoding: try JSONEncoder().encode(earlier), as: UTF8.self).range(of: "Raj"))

        // The files hold samples and watermarks: identifiers and numbers.
        let store = makeStore()
        store.append(busiest)
        store.markSynced(upTo: noon, forMacID: mac, at: noon)
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            XCTAssertNil(text.range(of: "Bearer", options: .caseInsensitive), name)
            XCTAssertNil(text.range(of: "token", options: .caseInsensitive), name)
            XCTAssertNil(text.range(of: "transcript", options: .caseInsensitive), name)
        }

        // What the app logs about an upload is counts and codes: the lines that do it pass
        // nothing else, and none of them a name, a host or the token.
        let manager = try source("Yap/Services/YapSyncManager.swift")
        let start = try XCTUnwrap(manager.range(of: "func flushResourceTelemetry("))
        let end = try XCTUnwrap(manager.range(of: "private func refreshTelemetrySyncStatus()"))
        let flush = String(manager[start.lowerBound..<end.lowerBound])
        let logged = flush.components(separatedBy: "yapLog(").dropFirst().map { $0.components(separatedBy: "])").first ?? "" }
        XCTAssertEqual(logged.count, 2)
        for call in logged {
            for forbidden in ["token", "deviceName", "deviceId", "macName", "host", "identity", "candidates"] {
                XCTAssertFalse(call.contains(forbidden), "\(forbidden) is logged")
            }
        }
        // And the iPhone's name is not what the flush says it is from.
        XCTAssertFalse(flush.contains("deviceName"))
        // It goes under the diagnostic log's own switch, and with the Primary Sync Mac's token.
        XCTAssertTrue(flush.contains("guard sendsDiagnosticLogs else { return false }"))
        XCTAssertTrue(flush.contains("let token = primaryToken"))
        XCTAssertTrue(flush.contains("state.endpointCandidates(extra: YapSyncEndpoint.parse(extraHost()))"))
    }

    // MARK: - App

    func testOnlyTheAppSamplesAndTheExtensionsAreUntouched() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        // The sources each target compiles, by the name of the target.
        func sources(ofTarget name: String) throws -> String {
            let target = try XCTUnwrap(project.range(of: "/* \(name) */ = {\n\t\t\tisa = PBXNativeTarget;"), name)
            let phases = try XCTUnwrap(project.range(of: "buildPhases = (", range: target.upperBound..<project.endIndex))
            let closing = try XCTUnwrap(project.range(of: ");", range: phases.upperBound..<project.endIndex))
            let list = project[phases.upperBound..<closing.lowerBound]
            let line = try XCTUnwrap(list.components(separatedBy: "\n").first { $0.contains("/* Sources */") }, name)
            let id = line.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")[0]
            let phase = try XCTUnwrap(project.range(of: "\(id) /* Sources */ = {"), name)
            let end = try XCTUnwrap(project.range(of: "};", range: phase.upperBound..<project.endIndex))
            return String(project[phase.upperBound..<end.lowerBound])
        }
        let app = try sources(ofTarget: "Yap")
        XCTAssertTrue(app.contains("YapResourceMonitor.swift in Sources"))
        XCTAssertTrue(app.contains("ResourceUsageSection.swift in Sources"))
        for target in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
            let compiled = try sources(ofTarget: target)
            XCTAssertFalse(compiled.contains("YapResourceMonitor"), target)
            XCTAssertFalse(compiled.contains("ResourceUsageSection"), target)
            XCTAssertFalse(compiled.contains("YapSyncManager"), target)
        }
        // Each file is compiled once, by one target.
        XCTAssertEqual(project.components(separatedBy: "YapResourceMonitor.swift in Sources */ = {isa = PBXBuildFile").count, 2)
        XCTAssertEqual(project.components(separatedBy: "ResourceUsageSection.swift in Sources */ = {isa = PBXBuildFile").count, 2)

        // And no source of theirs mentions it: nothing in an extension samples or uploads.
        for folder in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture", "Shared"] {
            let root = ios.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                XCTAssertFalse(text.contains("YapResourceMonitor"), url.lastPathComponent)
                XCTAssertFalse(text.contains("YapResourceTelemetryStore"), url.lastPathComponent)
                XCTAssertFalse(text.contains("YapProcessResourceSampler"), url.lastPathComponent)
            }
        }

        // YapCore, which the extensions do link, gained nothing: the samples, the store and
        // the upload are a product of their own, as text recognition is.
        let coreRoot = ios.appendingPathComponent("YapCore/Sources/YapCore")
        let coreFiles = try XCTUnwrap(FileManager.default.enumerator(at: coreRoot, includingPropertiesForKeys: nil))
        var coreFileCount = 0
        for case let url as URL in coreFiles where url.pathExtension == "swift" {
            coreFileCount += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("YapResource"), url.lastPathComponent)
            XCTAssertFalse(text.contains("/v1/telemetry"), url.lastPathComponent)
        }
        XCTAssertGreaterThan(coreFileCount, 20)
        let telemetry = try source("YapCore/Sources/YapTelemetry/YapResourceTelemetry.swift")
        let imports = telemetry.components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
        XCTAssertEqual(imports, ["import Foundation", "import YapCore"])
        let package = try source("YapCore/Package.swift")
        XCTAssertTrue(package.contains(#"name: "YapTelemetry","#))
        XCTAssertTrue(package.contains(#"targets: ["YapTelemetry"]"#))
        XCTAssertTrue(package.contains(#"targets: ["YapCore"]"#))

        // The product is linked by the app and by these tests, and by no extension.
        func products(ofTarget name: String) throws -> String {
            let target = try XCTUnwrap(project.range(of: "/* \(name) */ = {\n\t\t\tisa = PBXNativeTarget;"), name)
            let list = try XCTUnwrap(
                project.range(of: "packageProductDependencies = (", range: target.upperBound..<project.endIndex), name)
            let closing = try XCTUnwrap(project.range(of: ");", range: list.upperBound..<project.endIndex))
            return String(project[list.upperBound..<closing.lowerBound])
        }
        XCTAssertTrue(try products(ofTarget: "Yap").contains("/* YapTelemetry */"))
        XCTAssertTrue(try products(ofTarget: "YapCoreTests").contains("/* YapTelemetry */"))
        for target in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
            let linked = try products(ofTarget: target)
            XCTAssertTrue(linked.contains("/* YapCore */"), target)
            XCTAssertFalse(linked.contains("YapTelemetry"), target)
        }
        XCTAssertEqual(project.components(separatedBy: "/* YapTelemetry in Frameworks */ = {isa = PBXBuildFile").count, 3)
        XCTAssertEqual(project.components(separatedBy: "productName = YapTelemetry;").count, 3)
        for folder in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture", "Shared"] {
            let root = ios.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("import YapTelemetry"), url.lastPathComponent)
            }
        }

        // The monitor gives back what the kernel hands it, every time it asks.
        let monitor = try source("Yap/Services/YapResourceMonitor.swift")
        XCTAssertTrue(monitor.contains("task_threads(mach_task_self_"))
        XCTAssertTrue(monitor.contains("vm_deallocate("))
        XCTAssertTrue(monitor.contains("mach_port_deallocate(mach_task_self_"))
        let threads = try XCTUnwrap(monitor.range(of: "task_threads(mach_task_self_"))
        let release = try XCTUnwrap(monitor.range(of: "defer {", range: threads.upperBound..<monitor.endIndex))
        let firstUse = try XCTUnwrap(monitor.range(of: "thread_info(", range: threads.upperBound..<monitor.endIndex))
        // The release is set up before the list is ever read, so no early exit skips it.
        XCTAssertLessThan(release.lowerBound, firstUse.lowerBound)
        XCTAssertTrue(monitor.contains("info.phys_footprint"))
        XCTAssertTrue(monitor.contains("TH_FLAGS_IDLE"))
        XCTAssertEqual(monitor.components(separatedBy: "static let activeIntervalSeconds: TimeInterval = 10").count, 2)
        XCTAssertEqual(monitor.components(separatedBy: "static let idleIntervalSeconds: TimeInterval = 30").count, 2)
    }
}
