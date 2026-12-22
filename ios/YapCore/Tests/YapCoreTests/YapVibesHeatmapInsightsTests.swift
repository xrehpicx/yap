import XCTest
@testable import YapCore

/// The rhythm and speed cards of the Vibes tab: what they are worked out from, and that
/// Privacy Lock leaves nothing of it.
final class YapVibesHeatmapInsightsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_057_540) // Friday 2027-01-15 23:59:00 UTC

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func time(daysAgo: Int, hour: Int, minute: Int = 0) -> Date {
        calendar.startOfDay(for: now).addingTimeInterval(Double(hour * 3_600 + minute * 60 - daysAgo * 86_400))
    }

    private func dictation(_ date: Date, words: Int = 30, seconds: Double = 12, source: YapDictationSource = .keyboard) -> YapDictationItem {
        let text = Array(repeating: "word", count: words).joined(separator: " ")
        return YapDictationItem(rawText: text, formattedText: text, createdAt: date, durationSeconds: seconds, source: source)
    }

    private func typing(_ date: Date, pace: Double) -> YapCadenceSample {
        YapCadenceSample(timestamp: date, source: .keyboard, deviceOrigin: .iphone, wordsPerMinute: pace)
    }

    private func send(_ date: Date, total: Double) throws -> YapDictationSendSample {
        try XCTUnwrap(YapDictationSendSample(
            recordedAt: date, startedAt: 10, deliveredAt: 10 + total - 2, sentAt: 10 + total,
            wordCount: 5, editedBeforeSend: false, sendSignal: .returnKey
        ))
    }

    private func make(
        dictations: [YapDictationItem] = [], typing: [YapCadenceSample] = [], sends: [YapDictationSendSample] = [], locked: Bool = false
    ) -> YapVibesInsights {
        YapVibesInsights.make(
            dictations: dictations, bookmarks: [], typing: typing, sends: sends, isPrivacyLocked: locked, now: now, calendar: calendar
        )
    }

    func testPaceIsTheMiddleOfEachWindow() {
        // 30 words in 12 seconds is 150 a minute.
        let recent = (1...3).map { dictation(time(daysAgo: $0, hour: 10)) } + [dictation(time(daysAgo: 2, hour: 11), words: 60)]
        let older = (10...14).map { dictation(time(daysAgo: $0, hour: 10), seconds: 18) }
        let insights = make(
            dictations: recent + older + [dictation(time(daysAgo: 1, hour: 9), seconds: 0), dictation(time(daysAgo: 1, hour: 9), words: 2)],
            typing: [38, 44, 60].map { typing(time(daysAgo: 1, hour: 10), pace: $0) }
        )
        XCTAssertEqual(insights.last7Days.speaking?.wordsPerMinute, 150)
        XCTAssertEqual(insights.last7Days.speaking?.sampleCount, 4, "one without a length, or with two words, has no pace")
        XCTAssertEqual(insights.last30Days.speaking?.wordsPerMinute, 100)
        XCTAssertEqual(insights.last7Days.typing?.wordsPerMinute, 44)
        XCTAssertNil(make(typing: [typing(now, pace: 40)]).last7Days.typing, "one stretch is not a pace")
        XCTAssertTrue(make().last7Days.isEmpty)
    }

    func testStartToSendIsSplitByWindow() throws {
        let insights = make(sends: [
            try send(time(daysAgo: 0, hour: 10), total: 8), try send(time(daysAgo: 3, hour: 10), total: 12), try send(time(daysAgo: 20, hour: 10), total: 30)
        ])
        XCTAssertEqual(insights.startToSend.today.sampleCount, 1)
        XCTAssertEqual(try XCTUnwrap(insights.last7Days.startToSend.medianStartToSendSeconds), 10, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(insights.last30Days.startToSend.medianStartToSendSeconds), 12, accuracy: 0.001)
    }

    func testTheHeatmapComesFromWhatYapHasInHand() throws {
        XCTAssertEqual(make().rhythm, .calibrating(daysCollected: 0, daysRequired: 5))
        let habit = (0..<20).flatMap { day in [0, 20].map { dictation(time(daysAgo: day, hour: 10, minute: $0)) } }
        let heatmap = try XCTUnwrap(make(dictations: habit).rhythm.heatmap)
        let grid = YapVibesHeatmapGrid(heatmap, calendar: calendar)
        XCTAssertEqual(grid.rows.map(\.name).first, "Sunday")
        XCTAssertEqual(grid.rows.count, 7)
        XCTAssertTrue(grid.rows.allSatisfy { $0.hours.count == 24 && $0.peakHour == 10 })
        var monday = calendar
        monday.firstWeekday = 2
        let shifted = YapVibesHeatmapGrid(heatmap, calendar: monday)
        XCTAssertEqual(shifted.rows.map(\.weekday), [1, 2, 3, 4, 5, 6, 0])
        XCTAssertEqual(shifted.rows.first?.hours, heatmap.weekdayHours[1])
    }

    func testLevelsRunFromNothingToTheStrongest() {
        XCTAssertEqual([0, 0.01, 0.1, 0.3, 0.6, 0.8, 1].map(YapVibesHeatmapGrid.level), [0, 0, 1, 2, 3, 4, 4])
        XCTAssertEqual(YapVibesHeatmapGrid.level(.nan), 0)
        XCTAssertEqual(
            YapVibesHeatmapGrid.hourLabel(18, calendar: calendar, locale: Locale(identifier: "en_US")).filter { !$0.isWhitespace }, "6PM"
        )
    }

    func testPrivacyLockLeavesNothing() throws {
        let habit = (0..<20).flatMap { day in [0, 20].map { dictation(time(daysAgo: day, hour: 10, minute: $0)) } }
        let insights = make(dictations: habit, sends: [try send(now, total: 8)], locked: true)
        XCTAssertEqual(insights, .locked)
        XCTAssertEqual(insights.rhythm, .locked)
        XCTAssertTrue(insights.last7Days.isEmpty && insights.last30Days.isEmpty)
        XCTAssertEqual(insights.startToSend.sampleCount, 0)
    }

    func testLoadingAsksTheSavedSettingsFirst() throws {
        let suite = "yap-k3-vibes-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), enableDarwinNotifications: false
        )
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        func load() -> YapVibesInsights {
            YapVibesInsights.load(from: store, dictations: [], bookmarks: [], now: now, calendar: calendar)
        }
        let samples = [40.0, 50, 60].map { typing(now.addingTimeInterval(-600), pace: $0) }
        XCTAssertFalse(YapCircadianSampleStore.recordTyping(samples[0], in: store, now: now), "no settings: the lock may be on")
        var settings = YapSettings()
        settings.privacyLockEnabled = false
        store.saveSettings(settings)
        for sample in samples { XCTAssertTrue(YapCircadianSampleStore.recordTyping(sample, in: store, now: now)) }
        XCTAssertEqual(load().last7Days.typing?.wordsPerMinute, 50)
        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        XCTAssertEqual(load(), .locked)
        XCTAssertFalse(YapCircadianSampleStore.recordTyping(typing(now, pace: 70), in: store, now: now))
    }

    // MARK: - Timing The Keys

    /// Types `count` keys `gap` seconds apart from `start`, and returns when the last was.
    private func type(_ count: Int, gap: Double, from start: Double, on tracker: inout YapTypingCadenceTracker) -> Double {
        for index in 0..<count { XCTAssertNil(tracker.typed(1, at: start + Double(index) * gap)) }
        return start + Double(count - 1) * gap
    }

    func testAStretchOfTypingHasAPace() throws {
        var tracker = YapTypingCadenceTracker(wallClock: { [now] in now })
        tracker.isBlocked = false
        let last = type(61, gap: 0.2, from: 100, on: &tracker)
        // 60 characters after the first, 12 words, in 12 seconds.
        let sample = try XCTUnwrap(tracker.typed(1, at: last + 5), "a pause ends it")
        XCTAssertEqual(try XCTUnwrap(sample.wordsPerMinute), 60, accuracy: 0.001)
        XCTAssertEqual(sample.source, .keyboard)
        XCTAssertEqual(sample.timestamp, now)
        XCTAssertNil(tracker.finish(), "one key is not a stretch")
        _ = type(20, gap: 0.2, from: 200, on: &tracker)
        XCTAssertNil(tracker.finish(), "too short")
    }

    func testDeletedCharactersAreNotTyped() throws {
        var tracker = YapTypingCadenceTracker()
        tracker.isBlocked = false
        _ = type(71, gap: 0.2, from: 0, on: &tracker)
        for _ in 0..<14 { tracker.deleted() }
        XCTAssertEqual(try XCTUnwrap(tracker.finish()?.wordsPerMinute), 48, accuracy: 0.001)
    }

    func testNothingIsTimedWhereItMayNotBe() {
        var tracker = YapTypingCadenceTracker()
        _ = type(80, gap: 0.2, from: 0, on: &tracker)
        XCTAssertNil(tracker.finish(), "blocked until somebody says that it may be")
        tracker.isBlocked = false
        _ = type(80, gap: 0.2, from: 0, on: &tracker)
        tracker.isBlocked = true
        tracker.isBlocked = false
        XCTAssertNil(tracker.finish(), "the lock forgets the stretch it interrupts")
    }
}
