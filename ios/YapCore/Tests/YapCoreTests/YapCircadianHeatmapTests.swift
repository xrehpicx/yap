import XCTest
@testable import YapCore

/// "When Are You Sharpest?": the samples it is worked out from, the file they are kept in,
/// and the rhythm that comes out.
final class YapCircadianHeatmapTests: XCTestCase {
    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_057_540) // Friday 2027-01-15 23:59:00 UTC

    private func calendar(_ zone: String = "UTC") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func engine(
        _ configuration: YapCircadianHeatmapConfiguration = .default, zone: String = "UTC"
    ) -> YapCircadianHeatmapEngine {
        YapCircadianHeatmapEngine(configuration: configuration, calendar: calendar(zone))
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, zone: String = "UTC") -> Date {
        calendar(zone).date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    /// `minute` after midnight UTC, `daysAgo` days before `now`'s day.
    private func time(daysAgo: Int, minute: Int) -> Date {
        calendar().startOfDay(for: now).addingTimeInterval(Double(minute * 60 - daysAgo * 86_400))
    }

    /// The same sample at each of `minutes` on each of `days`.
    private func habit(
        days: some Sequence<Int>, minutes: [Int], source: YapCadenceSource = .dictation,
        device: YapCadenceDeviceOrigin = .iphone, energy: Double? = 0.9, pace: Double? = 160, capture: Double = 1
    ) -> [YapCadenceSample] {
        days.flatMap { day in
            minutes.map {
                YapCadenceSample(
                    timestamp: time(daysAgo: day, minute: $0), source: source, deviceOrigin: device,
                    vocalEnergy: energy, wordsPerMinute: pace, captureWeight: capture
                )
            }
        }
    }

    /// Ordinary use through the day: now and then, slower and flatter.
    private func ordinaryUse(days: some Sequence<Int>) -> [YapCadenceSample] {
        days.flatMap { day in
            stride(from: 8 * 60 + (day % 3) * 30, to: 23 * 60, by: 90).flatMap {
                habit(days: [day], minutes: [$0], energy: 0.35, pace: 110, capture: 0)
            }
        }
    }

    private func heatmap(
        _ samples: [YapCadenceSample], _ engine: YapCircadianHeatmapEngine? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> YapCircadianHeatmap {
        let result = (engine ?? self.engine()).analyze(samples: samples, now: now, isPrivacyLocked: false)
        return try XCTUnwrap(result.heatmap, "\(result)", file: file, line: line)
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapCircadianHeatmapTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func sample(daysAgo: Double, id: UUID = UUID(), energy: Double? = 0.5) -> YapCadenceSample {
        YapCadenceSample(
            id: id, timestamp: now.addingTimeInterval(-daysAgo * 86_400), source: .dictation,
            deviceOrigin: .iphone, vocalEnergy: energy
        )
    }

    // MARK: - Samples

    func testNumbersThatAreNotFiniteAreDropped() {
        for value in [Double.nan, .infinity, -.infinity] {
            let sample = YapCadenceSample(
                timestamp: now, source: .markMoment, deviceOrigin: .mac,
                vocalEnergy: value, wordsPerMinute: value, captureWeight: value
            )
            XCTAssertNil(sample.vocalEnergy)
            XCTAssertNil(sample.wordsPerMinute)
            XCTAssertEqual(sample.captureWeight, 0)
            XCTAssertFalse(sample.carriesSignal)
        }
    }

    func testNumbersOutOfRangeAreClamped() {
        func make(_ value: Double) -> YapCadenceSample {
            YapCadenceSample(
                timestamp: now, source: .dictation, deviceOrigin: .mac,
                vocalEnergy: value, wordsPerMinute: value, captureWeight: value
            )
        }
        let low = make(-40)
        XCTAssertEqual([low.vocalEnergy, low.wordsPerMinute, low.captureWeight], [0, 10, 0])
        let high = make(9_000)
        XCTAssertEqual([high.vocalEnergy, high.wordsPerMinute, high.captureWeight], [1, 300, 5])
    }

    func testDecodingClampsToo() throws {
        let json = """
        {"id":"\(UUID().uuidString)","timestamp":0,"source":"keyboard","deviceOrigin":"mac",
        "vocalEnergy":7,"wordsPerMinute":-3,"captureWeight":99}
        """
        let sample = try JSONDecoder().decode(YapCadenceSample.self, from: Data(json.utf8))
        XCTAssertEqual([sample.vocalEnergy, sample.wordsPerMinute, sample.captureWeight], [1, 10, 5])
    }

    func testOnlySavesCountAsCapturesUnlessToldOtherwise() {
        for source in YapCadenceSource.allCases {
            let sample = YapCadenceSample(timestamp: now, source: source, deviceOrigin: .iphone)
            XCTAssertEqual(sample.captureWeight, [.markMoment, .shareCapture].contains(source) ? 1 : 0, "\(source)")
        }
    }

    func testASampleIsWrittenAsItsNumbersAndNothingElse() throws {
        let sample = habit(days: [0], minutes: [600])[0]
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any]
        XCTAssertEqual(Set(try XCTUnwrap(object).keys), [
            "id", "timestamp", "source", "deviceOrigin", "vocalEnergy", "wordsPerMinute", "captureWeight",
        ])
    }

    // MARK: - Calibration

    func testTooFewDaysIsStillCalibrating() {
        XCTAssertEqual(
            engine().analyze(samples: [], now: now, isPrivacyLocked: false),
            .calibrating(daysCollected: 0, daysRequired: 5)
        )
        let samples = habit(days: 0..<4, minutes: Array(stride(from: 540, to: 1_140, by: 30)))
        XCTAssertEqual(samples.count, 80)
        let result = engine().analyze(samples: samples, now: now, isPrivacyLocked: false)
        XCTAssertEqual(result, .calibrating(daysCollected: 4, daysRequired: 5))
        XCTAssertEqual(result.summary, "Still learning your rhythm: 4 of 5 days.")
    }

    func testTooFewSamplesIsStillCalibratingAndOneMoreIsNot() {
        let samples = habit(days: 0..<5, minutes: [540, 570, 600, 630, 660])
        let short = engine().analyze(samples: Array(samples.dropLast()), now: now, isPrivacyLocked: false)
        XCTAssertEqual(short, .calibrating(daysCollected: 5, daysRequired: 5))
        XCTAssertEqual(short.summary, "Still learning your rhythm. A little more use will fill it in.")
        XCTAssertNotNil(engine().analyze(samples: samples, now: now, isPrivacyLocked: false).heatmap)
    }

    func testWhatSaysNothingDoesNotCountTowardsTheFloor() {
        let real = habit(days: 0..<4, minutes: [540, 570, 600, 630, 660, 690, 720])
        let empty = habit(days: 4..<10, minutes: [600], energy: nil, pace: nil, capture: 0)
        let old = habit(days: 31..<40, minutes: [600])
        let future = habit(days: -5..<0, minutes: [600])
        XCTAssertEqual(
            engine().analyze(samples: real + real + empty + old + future, now: now, isPrivacyLocked: false),
            .calibrating(daysCollected: 4, daysRequired: 5)
        )
    }

    // MARK: - Peaks

    func testMorningAndLateNightPeaksAreBothFound() throws {
        // Every morning from 9:30 to 11:00, going on until 11:15 every other day.
        let morning = habit(days: 0..<20, minutes: [575, 590, 605, 620, 635, 650])
            + habit(days: stride(from: 0, to: 20, by: 2), minutes: [665])
        let night = habit(days: 0..<20, minutes: [1_325, 1_340, 1_355, 1_370, 1_385, 1_400], energy: 0.85)
        let result = try heatmap(ordinaryUse(days: 0..<20) + morning + night)
        XCTAssertEqual(result.peakWindows.count, 2)
        XCTAssertEqual(
            result.summary, "Your sharpest ideas happen 9:30–11:15 AM and 10:00–11:30 PM."
        )
    }

    func testAPeakRunsAcrossMidnight() throws {
        let night = habit(days: 0..<20, minutes: [1_385, 1_400, 1_415, 1_430, 5, 20, 35, 50])
        let result = try heatmap(ordinaryUse(days: 0..<20) + night)
        XCTAssertEqual(result.peakWindows.map(\.formatted), ["11:00 PM–1:00 AM"])
        XCTAssertEqual(result.peakWindows.first?.startMinute, 1_380)
        XCTAssertEqual(result.peakWindows.first?.endMinute, 60)
        XCTAssertEqual(result.peakWindows.first?.durationMinutes, 120)
        XCTAssertEqual(result.summary, "Your sharpest ideas happen 11:00 PM–1:00 AM.")
    }

    func testSmoothingTreatsMidnightLikeAnyOtherTime() throws {
        let late = try heatmap(habit(days: 0..<30, minutes: [1_425])).curve
        let noon = try heatmap(habit(days: 0..<30, minutes: [705])).curve
        XCTAssertEqual(late[47], 1)
        XCTAssertGreaterThan(late[0], 0.5)
        for bin in 0..<48 {
            XCTAssertEqual(late[(bin + 24) % 48], noon[bin], accuracy: 1e-12)
        }
    }

    func testSmoothingTooSmallToMeasureIsNoSmoothing() throws {
        let samples = ordinaryUse(days: 0..<20) + habit(days: 0..<20, minutes: [575, 605, 635, 1_425])
        let expected = try heatmap(samples, engine(.init(smoothingSigma: 0)))
        XCTAssertEqual(expected.curve.max(), 1)
        // The square of the first three is zero. 1e-4 is the least that is smoothed at all.
        for sigma in [1e-308, .leastNonzeroMagnitude, 1e-200, 1e-160, 1e-5, 1e-4] {
            let result = try heatmap(samples, engine(.init(smoothingSigma: sigma)))
            XCTAssertTrue(result.curve.allSatisfy(\.isFinite), "\(sigma)")
            XCTAssertTrue(result.weekdayHours.joined().allSatisfy(\.isFinite), "\(sigma)")
            XCTAssertTrue(result.peakWindows.allSatisfy(\.intensity.isFinite), "\(sigma)")
            XCTAssertEqual(result, expected, "\(sigma)")
        }
    }

    func testTwoPeaksAtMostTheSharperFirst() throws {
        let samples = habit(days: 0..<20, minutes: [425, 440], energy: 0.7)
            + habit(days: 0..<20, minutes: [785, 800], energy: 1)
            + habit(days: 0..<20, minutes: [1_205, 1_220], energy: 0.85)
        let windows = try heatmap(samples).peakWindows
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows.first?.intensity, 1)
        XCTAssertTrue((780...810).contains(windows[0].startMinute + windows[0].durationMinutes / 2))
        XCTAssertTrue((1_200...1_230).contains(windows[1].startMinute + windows[1].durationMinutes / 2))
        XCTAssertLessThan(windows[1].intensity, windows[0].intensity)
    }

    func testTheSameAllDayHasNoPeak() throws {
        let result = try heatmap(habit(days: 0..<10, minutes: Array(stride(from: 5, to: 1_440, by: 30))))
        XCTAssertEqual(result.peakWindows, [])
        XCTAssertEqual(result.summary, "Your energy is steady, with no one time of day standing out.")
    }

    func testOneLongEveningIsNotAHabit() throws {
        let mornings = habit(days: 0..<10, minutes: [605, 620, 635])
        let evening = habit(days: [1], minutes: Array(1_200..<1_290), energy: 1, pace: 200, capture: 5)
        let windows = try heatmap(mornings + evening).peakWindows
        XCTAssertEqual(windows.count, 1)
        XCTAssertLessThan(try XCTUnwrap(windows.first).startMinute, 720)
    }

    func testEnergyPaceAndCapturesEachMakeATimeSharper() throws {
        func scores(_ better: [YapCadenceSample]) throws -> (usual: Double, better: Double) {
            let usual = habit(days: 0..<10, minutes: [545, 555, 565], energy: 0.5, pace: 120, capture: 0)
            let curve = try heatmap(usual + better).curve
            return (curve[18], curve[36])
        }
        let livelier = try scores(habit(days: 0..<10, minutes: [1_085], energy: 0.9, pace: 120, capture: 0))
        XCTAssertGreaterThan(livelier.better, livelier.usual)
        let faster = try scores(habit(days: 0..<10, minutes: [1_085], energy: 0.5, pace: 180, capture: 0))
        XCTAssertGreaterThan(faster.better, faster.usual)
        let saving = try scores(habit(days: 0..<10, minutes: [1_085], energy: 0.5, pace: 120, capture: 1))
        XCTAssertGreaterThan(saving.better, saving.usual)
    }

    func testTypingIsNotMarkedDownForBeingSlowerThanSpeech() throws {
        let typed = habit(days: 0..<10, minutes: [545], source: .keyboard, energy: nil, pace: 40, capture: 0)
        let spoken = habit(days: 0..<10, minutes: [1_085, 1_090], energy: 0.6, pace: 160, capture: 0)
        let curve = try heatmap(typed + spoken).curve
        XCTAssertEqual(curve[18], curve[36], accuracy: 1e-9)
    }

    // MARK: - Recency

    func testANewScheduleTakesOver() throws {
        // Seventeen mornings, then twelve afternoons.
        let samples = habit(days: 12..<29, minutes: [545, 575, 605, 635])
            + habit(days: 0..<12, minutes: [905, 935, 965, 995])
        let recent = try heatmap(samples)
        XCTAssertEqual(recent.peakWindows.first?.formatted, "3:00–5:00 PM")

        let unweighted = try heatmap(samples, engine(.init(halfLifeDays: 10_000)))
        XCTAssertEqual(unweighted.peakWindows.first?.formatted, "9:00–11:00 AM")
    }

    // MARK: - Local Time

    func testDaylightSavingDoesNotMoveAHabit() throws {
        let zone = "America/New_York"
        // The clocks went forward on Sunday 2027-03-14.
        let samples = (8...20).flatMap { day in
            [35, 50].map {
                YapCadenceSample(
                    timestamp: date(2027, 3, day, 9, $0, zone: zone), source: .dictation,
                    deviceOrigin: .iphone, vocalEnergy: 0.9, wordsPerMinute: 150
                )
            }
        }
        let result = engine(.init(smoothingSigma: 0), zone: zone)
            .analyze(samples: samples, now: date(2027, 3, 20, 22, 0, zone: zone), isPrivacyLocked: false)
        let heatmap = try XCTUnwrap(result.heatmap)
        XCTAssertEqual(heatmap.dayCount, 13)
        XCTAssertEqual(heatmap.curve.indices.filter { heatmap.curve[$0] > 0 }, [19])
    }

    func testAnHourThatHappensTwiceIsStillOneDay() throws {
        let zone = "America/New_York"
        // 1:10 AM came twice on Sunday 2027-11-07.
        let first = date(2027, 11, 7, 0, 10, zone: zone).addingTimeInterval(3_600)
        let samples = [first, first.addingTimeInterval(3_600)].map {
            YapCadenceSample(timestamp: $0, source: .dictation, deviceOrigin: .iphone, vocalEnergy: 0.9)
        }
        let result = engine(.init(smoothingSigma: 0, minDistinctDays: 1, minSamples: 2), zone: zone)
            .analyze(samples: samples, now: date(2027, 11, 7, 12, 0, zone: zone), isPrivacyLocked: false)
        let heatmap = try XCTUnwrap(result.heatmap)
        XCTAssertEqual(heatmap.dayCount, 1)
        XCTAssertEqual(heatmap.curve.indices.filter { heatmap.curve[$0] > 0 }, [2])
    }

    func testALeapMonthHasDaysOfItsOwn() throws {
        var chinese = Calendar(identifier: .chinese)
        chinese.timeZone = TimeZone(identifier: "UTC")!
        // The sixth month of 2025 began on June 25, and a second, leap sixth month on July 25.
        let days = [(6, 25), (6, 26), (6, 27), (7, 25), (7, 26), (7, 27)]
        let numbers = days.map { month, day -> [Int?] in
            let parts = chinese.dateComponents([.year, .month, .day], from: date(2025, month, day, 9, 0))
            return [parts.year, parts.month, parts.day]
        }
        XCTAssertEqual(Array(numbers.prefix(3)), Array(numbers.suffix(3)))

        let samples = days.enumerated().flatMap { index, day in
            (0..<5).map {
                YapCadenceSample(
                    timestamp: date(2025, day.0, day.1, 9 + index, $0 * 10), source: .dictation,
                    deviceOrigin: .iphone, vocalEnergy: 0.5 + Double(index) / 20, wordsPerMinute: 150
                )
            }
        }
        func result(_ calendar: Calendar) throws -> YapCircadianHeatmap {
            let engine = YapCircadianHeatmapEngine(configuration: .init(windowDays: 60), calendar: calendar)
            let result = engine.analyze(samples: samples, now: date(2025, 7, 28, 0, 0), isPrivacyLocked: false)
            return try XCTUnwrap(result.heatmap, "\(calendar.identifier): \(result)")
        }
        let expected = try result(calendar())
        XCTAssertEqual(expected.dayCount, 6)
        // What a calendar calls a day changes nothing about when it was.
        for identifier in [Calendar.Identifier.chinese, .hebrew, .japanese, .buddhist, .islamicUmmAlQura] {
            var other = Calendar(identifier: identifier)
            other.timeZone = TimeZone(identifier: "UTC")!
            XCTAssertEqual(try result(other), expected, "\(identifier)")
        }
    }

    func testAMidnightThatHappensTwiceIsStillOneDay() throws {
        let zone = "America/Havana"
        // The clocks went back from 1:00 to 0:00 on Sunday 2025-11-02.
        let first = date(2025, 11, 1, 23, 50, zone: zone).addingTimeInterval(1_200)
        let samples = [first, first.addingTimeInterval(3_600), first.addingTimeInterval(7_200)].map {
            YapCadenceSample(timestamp: $0, source: .dictation, deviceOrigin: .iphone, vocalEnergy: 0.9)
        }
        XCTAssertEqual(samples.map { calendar(zone).component(.hour, from: $0.timestamp) }, [0, 0, 1])
        let result = engine(.init(minDistinctDays: 1, minSamples: 3), zone: zone)
            .analyze(samples: samples, now: date(2025, 11, 2, 12, 0, zone: zone), isPrivacyLocked: false)
        XCTAssertEqual(result.heatmap?.dayCount, 1)
    }

    func testTheTimeZoneGivenIsTheOneUsed() throws {
        let samples = habit(days: 0..<13, minutes: [605, 620])
        let kolkata = YapCircadianHeatmapEngine(
            configuration: .init(smoothingSigma: 0), calendar: calendar(),
            timeZone: TimeZone(identifier: "Asia/Kolkata")
        )
        // 10:05 and 10:20 UTC are 15:35 and 15:50 there.
        XCTAssertEqual(try heatmap(samples, kolkata).curve.firstIndex(of: 1), 31)
        XCTAssertEqual(try heatmap(samples, engine(.init(smoothingSigma: 0))).curve.firstIndex(of: 1), 20)
    }

    // MARK: - Shape

    func testEveryNumberStaysInBounds() throws {
        var samples = ordinaryUse(days: 0..<30)
        for value in [Double.nan, .infinity, -.infinity, -1e300, 1e300, 0] {
            samples += habit(days: 0..<30, minutes: [0, 719, 1_439], energy: value, pace: value, capture: value)
        }
        let result = try heatmap(samples)
        XCTAssertEqual(result.curve.count, 48)
        XCTAssertEqual(result.weekdayHours.count, 7)
        XCTAssertTrue(result.weekdayHours.allSatisfy { $0.count == 24 })
        XCTAssertTrue((result.curve + result.weekdayHours.joined()).allSatisfy { (0...1).contains($0) })
        XCTAssertEqual(result.weekdayHours.joined().max(), 1)
    }

    func testTheGridStartsOnSundayWhateverTheCalendarDoes() throws {
        var mondayFirst = calendar()
        mondayFirst.firstWeekday = 2
        // `now` is a Friday, so these are five Fridays at 2 PM.
        let samples = habit(days: [0, 7, 14, 21, 28], minutes: [840, 845, 850, 855, 860])
        let grid = try heatmap(samples, YapCircadianHeatmapEngine(calendar: mondayFirst)).weekdayHours
        for weekday in 0..<7 {
            for hour in 0..<24 {
                XCTAssertEqual(grid[weekday][hour], weekday == 5 && hour == 14 ? 1 : 0, "\(weekday) \(hour)")
            }
        }
    }

    func testTheOrderOfTheSamplesDoesNotMatter() throws {
        let samples = ordinaryUse(days: 0..<20) + habit(days: 0..<20, minutes: [575, 605, 635])
        let expected = try heatmap(samples)
        XCTAssertEqual(try heatmap(samples.reversed()), expected)
        XCTAssertEqual(try heatmap(samples.shuffled() + samples), expected)

        // Nor when some of them share an `id` and say different things.
        let conflicting = samples + samples.map {
            YapCadenceSample(
                id: $0.id, timestamp: $0.timestamp, source: $0.source, deviceOrigin: $0.deviceOrigin,
                vocalEnergy: 0.6, wordsPerMinute: 130, captureWeight: 0.5
            )
        }
        XCTAssertEqual(try heatmap(conflicting.reversed()), try heatmap(conflicting))
    }

    func testWindowsAreWrittenPlainly() {
        func text(_ start: Int, _ end: Int) -> String {
            YapPeakSharpnessWindow(startMinute: start, endMinute: end, intensity: 1).formatted
        }
        XCTAssertEqual(text(570, 675), "9:30–11:15 AM")
        XCTAssertEqual(text(1_320, 1_410), "10:00–11:30 PM")
        XCTAssertEqual(text(1_380, 60), "11:00 PM–1:00 AM")
        XCTAssertEqual(text(690, 780), "11:30 AM–1:00 PM")
        XCTAssertEqual(text(0, 90), "12:00–1:30 AM")
        XCTAssertEqual(text(1_350, 1_440), "10:30 PM–12:00 AM")
        XCTAssertEqual(text(-30, 45), "11:30 PM–12:45 AM")
    }

    // MARK: - Privacy Lock

    func testPrivacyLockLeavesNothing() {
        let samples = habit(days: 0..<20, minutes: [575, 605, 635])
        XCTAssertNotNil(engine().analyze(samples: samples, now: now, isPrivacyLocked: false).heatmap)
        for some in [samples, []] {
            let result = engine().analyze(samples: some, now: now, isPrivacyLocked: true)
            XCTAssertEqual(result, .locked)
            XCTAssertNil(result.heatmap)
            XCTAssertEqual(result.summary, "Your rhythm is hidden while Privacy Lock is on.")
            XCTAssertNil(result.summary.rangeOfCharacter(from: .decimalDigits))
        }
    }

    // MARK: - Store

    func testSamplesAreStillThereForTheNextStore() {
        let directory = makeDirectory().appendingPathComponent("not/there/yet")
        let samples = [sample(daysAgo: 2), sample(daysAgo: 1.123456789), sample(daysAgo: 0)]
        let store = YapCircadianSampleStore(directory: directory)
        XCTAssertEqual(store.loadSamples(now: now), [])
        for sample in samples.reversed() { XCTAssertTrue(store.append(sample, now: now)) }
        XCTAssertEqual(YapCircadianSampleStore(directory: directory).loadSamples(now: now), samples)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path), ["circadian-samples.json"]
        )
        XCTAssertTrue(store.removeAll())
        XCTAssertEqual(store.loadSamples(now: now), [])
    }

    func testMacAndPhoneSamplesMakeOneRhythm() throws {
        let phone = habit(days: 0..<4, minutes: [575, 590, 605], source: .keyboard, energy: nil, pace: 45)
        let mac = habit(days: 4..<8, minutes: [1_325, 1_340, 1_355, 1_370], source: .meeting, device: .mac)
        for alone in [phone, mac] {
            XCTAssertNil(engine().analyze(samples: alone, now: now, isPrivacyLocked: false).heatmap)
        }

        let store = YapCircadianSampleStore(directory: makeDirectory())
        XCTAssertEqual(store.merge(remoteSamples: phone, now: now), 12)
        XCTAssertEqual(store.merge(remoteSamples: mac + mac, now: now), 16)
        XCTAssertEqual(store.merge(remoteSamples: mac + phone, now: now), 0)

        let result = try heatmap(store.loadSamples(now: now))
        XCTAssertEqual(result.sampleCount, 28)
        XCTAssertEqual(result.dayCount, 8)
        XCTAssertEqual(result.peakWindows.count, 2)
    }

    func testTheLaterOfTwoWithOneIDIsKept() {
        let id = UUID()
        let earlier = sample(daysAgo: 1, id: id, energy: 0.8)
        let later = sample(daysAgo: 0, id: id, energy: 0.2)
        for pair in [[earlier, later], [later, earlier]] {
            let store = YapCircadianSampleStore(directory: makeDirectory())
            XCTAssertTrue(store.append(pair[0], now: now))
            XCTAssertFalse(store.append(pair[1], now: now))
            XCTAssertEqual(store.loadSamples(now: now), [later])
        }
    }

    func testConflictingSamplesMergeTheSameInAnyOrder() {
        let id = UUID()
        func make(
            daysAgo: Double = 1, source: YapCadenceSource = .dictation, device: YapCadenceDeviceOrigin = .iphone,
            energy: Double? = 0.5, pace: Double? = 120, capture: Double = 1
        ) -> YapCadenceSample {
            YapCadenceSample(
                id: id, timestamp: now.addingTimeInterval(-daysAgo * 86_400), source: source,
                deviceOrigin: device, vocalEnergy: energy, wordsPerMinute: pace, captureWeight: capture
            )
        }
        // Each differs from the first in one field, so every field has to settle a tie.
        let versions = [
            make(), make(daysAgo: 2), make(source: .meeting), make(device: .mac), make(energy: nil),
            make(energy: 0), make(energy: 0.9), make(pace: nil), make(pace: 10), make(pace: 200),
            make(capture: 0), make(capture: 3),
        ]
        XCTAssertEqual(Set(versions).count, versions.count)
        let others = [sample(daysAgo: 1.5), sample(daysAgo: 0.5)]

        func merged(_ batches: [[YapCadenceSample]]) -> [YapCadenceSample] {
            // Room for two, so that which one is kept also decides what the limit drops.
            let store = YapCircadianSampleStore(directory: makeDirectory(), maxSamples: 2)
            for batch in batches { store.merge(remoteSamples: batch, now: now) }
            return store.loadSamples(now: now)
        }
        for first in versions {
            for second in versions where second != first {
                let batch = [first] + others + [second]
                let expected = merged([batch])
                XCTAssertEqual(expected.count, 2)
                XCTAssertEqual(merged([batch.reversed()]), expected)
                XCTAssertEqual(merged([[first], others, [second]]), expected)
                XCTAssertEqual(merged([[second], others, [first]]), expected)
            }
        }
        XCTAssertEqual(merged([versions]), merged([versions.reversed()]))
    }

    func testOldSamplesGo() {
        let directory = makeDirectory()
        let store = YapCircadianSampleStore(directory: directory)
        let kept = sample(daysAgo: 89)
        XCTAssertEqual(store.merge(remoteSamples: [sample(daysAgo: 91), kept], now: now), 1)
        XCTAssertEqual(store.loadSamples(now: now), [kept])

        let later = now.addingTimeInterval(2 * 86_400)
        XCTAssertEqual(store.loadSamples(now: later), [])
        XCTAssertEqual(store.prune(now: later), 1)
        XCTAssertEqual(store.prune(now: later), 0)
        XCTAssertEqual(store.loadSamples(now: now), [])
    }

    func testTheOldestGoWhenThereAreTooMany() {
        let store = YapCircadianSampleStore(directory: makeDirectory(), maxSamples: 3)
        let samples = (0..<5).map { sample(daysAgo: Double($0)) }
        XCTAssertEqual(store.merge(remoteSamples: samples, now: now), 3)
        XCTAssertEqual(store.loadSamples(now: now), [samples[2], samples[1], samples[0]])
        XCTAssertFalse(store.append(samples[4], now: now))
        XCTAssertTrue(store.append(sample(daysAgo: 0.5), now: now))
        XCTAssertEqual(store.loadSamples(now: now).count, 3)
        XCTAssertFalse(store.loadSamples(now: now).contains(samples[2]))
    }

    func testTimesThatCannotBeRightAreRefused() {
        let store = YapCircadianSampleStore(directory: makeDirectory())
        let impossible = [Double.nan, .infinity, -.infinity, 4e9].map {
            YapCadenceSample(
                timestamp: Date(timeIntervalSince1970: $0), source: .dictation, deviceOrigin: .mac, vocalEnergy: 0.5
            )
        }
        XCTAssertEqual(store.merge(remoteSamples: impossible, now: now), 0)
        let good = sample(daysAgo: 0)
        XCTAssertEqual(store.merge(remoteSamples: impossible + [good], now: now), 1)
        XCTAssertEqual(store.loadSamples(now: now), [good])
        XCTAssertEqual(
            engine().analyze(samples: impossible, now: now, isPrivacyLocked: false),
            .calibrating(daysCollected: 0, daysRequired: 5)
        )
    }

    func testOneEntryItCannotReadDoesNotTakeTheOthers() throws {
        let store = YapCircadianSampleStore(directory: makeDirectory())
        let samples = [sample(daysAgo: 1), sample(daysAgo: 0)]
        store.merge(remoteSamples: samples, now: now)
        var text = try String(contentsOf: store.fileURL, encoding: .utf8)
        let source = try XCTUnwrap(text.range(of: "\"source\":\"dictation\""))
        text.replaceSubrange(source, with: "\"source\":\"telepathy\"")
        try text.write(to: store.fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.loadSamples(now: now), [samples[1]])
    }

    func testAFileThatIsNotSamplesIsReplaced() throws {
        let store = YapCircadianSampleStore(directory: makeDirectory())
        store.append(sample(daysAgo: 1), now: now)
        try Data("{\"samples\":[{".utf8).write(to: store.fileURL)
        XCTAssertEqual(store.loadSamples(now: now), [])
        let next = sample(daysAgo: 0)
        XCTAssertTrue(store.append(next, now: now))
        XCTAssertEqual(store.loadSamples(now: now), [next])
    }

    func testAFileThatCannotBeOpenedIsLeftAlone() throws {
        let store = YapCircadianSampleStore(directory: makeDirectory())
        store.append(sample(daysAgo: 1), now: now)
        let path = store.fileURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        XCTAssertFalse(store.append(sample(daysAgo: 0), now: now))
        XCTAssertEqual(store.prune(now: now.addingTimeInterval(200 * 86_400)), 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        XCTAssertEqual(store.loadSamples(now: now).count, 1)
    }

    func testAppendingFromManyThreadsLosesNothing() {
        let store = YapCircadianSampleStore(directory: makeDirectory())
        let samples = (0..<40).map { sample(daysAgo: Double($0)) }
        DispatchQueue.concurrentPerform(iterations: samples.count) { index in
            store.append(samples[index], now: now)
        }
        XCTAssertEqual(store.loadSamples(now: now), samples.reversed())
    }

    // MARK: - Source

    /// The keyboard links YapCore, and none of this may be written to a log.
    func testTheSourceImportsOnlyFoundationAndLogsNothing() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/VibesHeatmap")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.count, 3)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let imports = source.split(separator: "\n").filter { $0.hasPrefix("import ") || $0.hasPrefix("@") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
            for call in ["print(", "NSLog(", "Logger(", "os_log(", "YapDiagnosticLog"] {
                XCTAssertFalse(source.contains(call), "\(file.lastPathComponent): \(call)")
            }
        }
    }
}
