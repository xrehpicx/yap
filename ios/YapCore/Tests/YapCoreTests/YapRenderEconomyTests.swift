import ImageIO
import XCTest
@testable import YapCore

/// Drawing only what changed, at 120 Hz: what is published, what is worked out again, what
/// goes on moving with nobody looking, and how long the timelines take to rebuild.
final class YapRenderEconomyTests: XCTestCase {
    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Amsterdam")!
        return calendar
    }

    /// Always the same numbers.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    private func turn(
        _ text: String, at offset: TimeInterval, speaker: String = "You",
        source: YapTurnSource = .ambient, session: UUID? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: now.addingTimeInterval(offset), source: source, sessionId: session
        )
    }

    /// A full timeline: the store keeps 500 turns.
    private func fullTimeline() -> (turns: [YapTranscriptTurn], sessions: [YapMeetingSession]) {
        let words = """
        we need to ship the keyboard first and then follow up with the design review about the launch plan for \
        Friday because the budget was approved
        """.split(separator: " ").map(String.init)
        func text(_ seed: Int) -> String {
            (0..<(8 + seed % 30)).map { words[($0 * 7 + seed) % words.count] }.joined(separator: " ")
                + (seed % 9 == 0 ? "?" : ".")
        }
        var turns: [YapTranscriptTurn] = []
        var sessions: [YapMeetingSession] = []
        for meeting in 0..<10 {
            let start = now.addingTimeInterval(-Double(meeting) * 40_000 - 5_000)
            let session = YapMeetingSession(
                title: "Meeting \(meeting)", startedAt: start, endedAt: start.addingTimeInterval(2_000), isActive: false,
                participants: ["You"]
            )
            sessions.append(session)
            for index in 0..<25 {
                turns.append(turn(
                    text(index + meeting), at: start.timeIntervalSince(now) + Double(index) * 60,
                    speaker: ["You", "Maya", "Speaker 2"][index % 3], source: .meeting, session: session.id
                ))
            }
        }
        for index in 0..<250 {
            turns.append(turn(text(index), at: -Double(index) * 700 - 9_000, speaker: ["You", "Maya"][index % 2]))
        }
        return (turns.sorted { $0.timestamp < $1.timestamp }, sessions)
    }

    /// ios/YapCore/Tests/YapCoreTests/<this file> → ios
    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// An app source file without its comments. The app is compiled where no test target
    /// reaches, so how its views are wired is read from the source.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    // MARK: - Levels

    func testALevelThatWouldDrawTheSameIsNotPublished() {
        var gate = YapLevelGate()
        XCTAssertFalse(gate.take(0), "silence on silence")
        XCTAssertTrue(gate.take(0.5))
        for _ in 0..<600 {
            XCTAssertFalse(gate.take(0.5), "a minute of the same reading")
        }
        XCTAssertFalse(gate.take(0.5 + 0.3 / YapLevelGate.steps), "less than a step")
        XCTAssertTrue(gate.take(0.5 + 1 / YapLevelGate.steps))
        XCTAssertTrue(gate.take(0), "back to silence")
        XCTAssertEqual(gate.level, 0)
    }

    func testALevelStaysInsideItsRange() {
        var gate = YapLevelGate()
        XCTAssertTrue(gate.take(7))
        XCTAssertEqual(gate.level, 1)
        XCTAssertFalse(gate.take(.greatestFiniteMagnitude))
        XCTAssertTrue(gate.take(.nan), "not a number is silence")
        XCTAssertEqual(gate.level, 0)
        XCTAssertFalse(gate.take(-3))
        XCTAssertFalse(gate.take(.infinity))
    }

    // MARK: - Worked Out Once

    func testUnchangedDataIsWorkedOutOnce() {
        let (turns, sessions) = fullTimeline()
        let days = YapAmbientTimeline.days(turns: turns, sessions: sessions, calendar: calendar)
        let memo = YapMemo<[YapAmbientDay], Int>()
        for _ in 0..<1_000 {
            XCTAssertEqual(memo.value(for: days) { days.reduce(0) { $0 + $1.items.count } }, days.reduce(0) { $0 + $1.items.count })
        }
        XCTAssertEqual(memo.computations, 1, "a thousand redraws of the page, one search")

        _ = memo.value(for: Array(days.dropLast())) { 0 }
        XCTAssertEqual(memo.computations, 2)
        memo.clear()
        _ = memo.value(for: Array(days.dropLast())) { 0 }
        XCTAssertEqual(memo.computations, 3, "nothing is kept once it was let go of")
    }

    // MARK: - Motion

    func testNothingMovesWithNobodyLooking() {
        XCTAssertTrue(YapMotionPolicy.animates(isActive: true, reduceMotion: false, isSuspended: false))
        XCTAssertFalse(YapMotionPolicy.animates(isActive: false, reduceMotion: false, isSuspended: false), "idle")
        XCTAssertFalse(YapMotionPolicy.animates(isActive: true, reduceMotion: true, isSuspended: false), "Reduce Motion")
        XCTAssertFalse(YapMotionPolicy.animates(isActive: true, reduceMotion: false, isSuspended: true), "off screen")

        XCTAssertTrue(YapMotionPolicy.ticks(isRunning: true, isSuspended: false))
        XCTAssertFalse(YapMotionPolicy.ticks(isRunning: true, isSuspended: true))
        XCTAssertFalse(YapMotionPolicy.ticks(isRunning: false, isSuspended: false))
    }

    func testAClockTicksWhereItsSecondsTurnOver() {
        let started = now
        let drawn = now.addingTimeInterval(12.25)
        let ticks = Array(YapClockTicks(from: drawn, anchor: started, interval: 1, isRunning: true).prefix(4))
        XCTAssertEqual(ticks.map { $0.timeIntervalSince(started) }, [12.25, 13, 14, 15])
    }

    func testAStoppedClockIsDrawnOnceAndNeverAgain() {
        XCTAssertEqual(Array(YapClockTicks(from: now, anchor: now, interval: 1, isRunning: false)), [now])
    }

    func testAClockAlwaysMovesOn() {
        // Anchors and intervals that do not come out even, and a time before the anchor.
        for (offset, interval) in [(0.1, 0.1), (1e6 + 1.0 / 3, 1.0 / 3), (-5.5, 1), (0, 3600), (12, 0)] {
            var last: Date?
            for tick in YapClockTicks(
                from: now.addingTimeInterval(offset), anchor: now, interval: interval, isRunning: true
            ).prefix(500) {
                if let last { XCTAssertGreaterThan(tick, last) }
                last = tick
            }
        }
    }

    // MARK: - Pictures

    private final class Picture: Sendable {}

    /// Lets the decodes of a test go on when it says so, and counts how many are under way.
    private final class Studio: @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var running = 0
        private(set) var most = 0

        func decode(waits: Bool = true) -> Picture {
            lock.lock()
            running += 1
            most = max(most, running)
            lock.unlock()
            if waits { gate.wait() }
            lock.lock()
            running -= 1
            lock.unlock()
            return Picture()
        }

        func open(_ count: Int) {
            for _ in 0..<count { gate.signal() }
        }

        var isBusy: Bool {
            lock.lock()
            defer { lock.unlock() }
            return running > 0
        }

        var under: Int {
            lock.lock()
            defer { lock.unlock() }
            return running
        }
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2_000 where !condition() {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "it never came to that", file: file, line: line)
    }

    func testPicturesAreKeptWithinBounds() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 4, cost: 100, decodes: 2))
        for index in 0..<50 {
            _ = await cache.image("photo-\(index)", size: 320) { (Picture(), 20) }
            XCTAssertLessThanOrEqual(cache.count, 4)
            XCTAssertLessThanOrEqual(cache.cost, 100)
        }
        XCTAssertNotNil(cache.ready("photo-49", size: 320))
        XCTAssertNil(cache.ready("photo-0", size: 320))

        // By bytes as well: three of forty are a hundred and twenty.
        let heavy = YapDecodedImageCache<Picture>(limits: .init(count: 40, cost: 100, decodes: 2))
        for index in 0..<3 { _ = await heavy.image("\(index)", size: 1) { (Picture(), 40) } }
        XCTAssertEqual(heavy.count, 2)
        XCTAssertEqual(heavy.cost, 80)
        let huge = await heavy.image("huge", size: 1) { (Picture(), 1_000) }
        XCTAssertNotNil(huge, "shown")
        XCTAssertNil(heavy.ready("huge", size: 1), "and not kept")
        XCTAssertEqual(heavy.count, 2, "nor does it push the others out")
    }

    func testThePictureUsedLongestAgoGoesFirst() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 2, cost: 100, decodes: 1))
        _ = await cache.image("a", size: 1) { (Picture(), 1) }
        _ = await cache.image("b", size: 1) { (Picture(), 1) }
        XCTAssertNotNil(cache.ready("a", size: 1), "looked at again")
        _ = await cache.image("c", size: 1) { (Picture(), 1) }
        XCTAssertNotNil(cache.ready("a", size: 1))
        XCTAssertNil(cache.ready("b", size: 1))
    }

    func testMemoryPressureLetsGo() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 10, cost: 100, decodes: 1))
        for index in 0..<10 { _ = await cache.image("\(index)", size: 1) { (Picture(), 10) } }
        cache.trim(toFraction: 0.5)
        XCTAssertEqual(cache.cost, 50)
        XCTAssertNotNil(cache.ready("9", size: 1), "the newest stay")
        cache.trim(toFraction: 0)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.cost, 0)
    }

    func testOnePictureAskedForByManyRowsIsDecodedOnce() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 10, cost: 100, decodes: 3))
        let studio = Studio()
        let rows = (0..<20).map { _ in
            Task { await cache.image("photo", size: 320) { (studio.decode(), 1) } }
        }
        await until { studio.isBusy }
        studio.open(20)
        var pictures: [Picture?] = []
        for row in rows { pictures.append(await row.value) }
        XCTAssertEqual(cache.decodes, 1)
        XCTAssertTrue(pictures.allSatisfy { $0 != nil && $0 === pictures[0] })
    }

    func testOnlyAFewAreDecodedAtOnce() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 100, cost: 1_000, decodes: 3))
        let studio = Studio()
        let rows = (0..<30).map { index in
            Task { await cache.image("\(index)", size: 1) { (studio.decode(), 1) } }
        }
        await until { studio.under == 3 }
        studio.open(30)
        for row in rows { _ = await row.value }
        XCTAssertEqual(studio.most, 3)
        XCTAssertEqual(cache.decodes, 30)
    }

    func testARowScrolledPastIsNotDecoded() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 100, cost: 1_000, decodes: 1))
        let studio = Studio()
        let first = Task { await cache.image("first", size: 1) { (studio.decode(), 1) } }
        await until { studio.isBusy }
        // Twenty rows flicked past while the first is still being decoded.
        let passed = (0..<20).map { index in
            Task { await cache.image("passed-\(index)", size: 1) { (studio.decode(waits: false), 1) } }
        }
        for row in passed { row.cancel() }
        for row in passed {
            let picture = await row.value
            XCTAssertNil(picture, "answered at once, with the queue still busy")
        }
        studio.open(1)
        let picture = await first.value
        XCTAssertNotNil(picture)
        // Whatever is asked for next is behind all of them in the queue.
        _ = await cache.image("last", size: 1) { (studio.decode(waits: false), 1) }
        XCTAssertEqual(cache.decodes, 2, "the first and the last")
        // Scrolled back to, one of them is decoded after all.
        let back = await cache.image("passed-3", size: 1) { (studio.decode(waits: false), 1) }
        XCTAssertNotNil(back)
    }

    func testAPhotoDeletedWhileItIsDecodedIsNotKept() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 10, cost: 100, decodes: 2))
        let studio = Studio()
        let row = Task { await cache.image("photo", size: 320) { (studio.decode(), 1) } }
        await until { studio.isBusy }
        cache.forget("photo")
        studio.open(1)
        let shown = await row.value
        XCTAssertNotNil(shown, "shown this once")
        XCTAssertNil(cache.ready("photo", size: 320))
        XCTAssertEqual(cache.count, 0)

        _ = await cache.image("photo", size: 320) { (Picture(), 1) }
        _ = await cache.image("photo", size: 1_600) { (Picture(), 1) }
        cache.forget("photo")
        XCTAssertEqual(cache.count, 0, "every size of it")
        XCTAssertEqual(cache.cost, 0)
    }

    func testAPictureThatCannotBeReadIsAskedForAgain() async {
        let cache = YapDecodedImageCache<Picture>(limits: .init(count: 10, cost: 100, decodes: 1))
        let missing = await cache.image("photo", size: 1) { nil }
        XCTAssertNil(missing)
        let there = await cache.image("photo", size: 1) { (Picture(), 1) }
        XCTAssertNotNil(there)
    }

    /// What the app hands the cache: a stored photo, scaled down as it is read.
    func testAThumbnailIsDecodedAtTheSizeItIsDrawnAt() throws {
        let width = 1_600, height = 1_200
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.8, green: 0.4, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let photo = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(photo, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let thumbnail = try XCTUnwrap(YapVisualImageProcessor.decode(photo as Data, maxPixel: 320))
        XCTAssertEqual(max(thumbnail.width, thumbnail.height), 320)
        XCTAssertLessThan(thumbnail.width * thumbnail.height * 4, 320 * 320 * 4 + 1)
    }

    // MARK: - The Fast Paths Say The Same

    /// Texts with what trips a reader of bytes: other scripts, combining accents, emoji,
    /// odd spaces, line breaks, and phrases cut in half.
    private func texts(_ count: Int) -> [String] {
        let pieces = [
            "we need to ", "we need", " to ", "I’ll ", "i'll ", "todo", "todo\u{301}", "TODO", "agreed", "Agree", "d",
            "let’s lock", "let's loc", "k", "by friday", "by frid", "ay", "follow up", "follow  up", "follow\nup",
            "naïve", "cafe\u{301}", "決定", "👩‍👩‍👧", "\u{00A0}", "\u{2003}", "\r\n", "\t", "  ", " ", ".", "?", "i will ",
            "Action item: ", "decision:", "Next step:", "approved", "approved\u{0308}", "é", "x", "\u{0B}",
        ]
        var dice = Dice(state: 42)
        return ["", " ", "\n", "a", "todo", "todo\u{301}"] + (0..<count).map { _ in
            (0..<Int.random(in: 1...9, using: &dice)).map { _ in pieces.randomElement(using: &dice)! }.joined()
        }
    }

    func testPhrasesAreFoundWhereTheyWereFoundBefore() {
        let phrases = ["i’ll ", "i'll ", "we need to ", "todo", "agreed", "let’s lock", "by friday", "follow up", "approved"]
        let matcher = YapPhraseMatcher(phrases)
        for text in texts(4_000) {
            let lower = " " + text.lowercased()
            XCTAssertEqual(matcher.matches(lower), phrases.contains(where: lower.contains), "“\(lower)”")
        }
        XCTAssertFalse(YapPhraseMatcher([]).matches("anything"))
        XCTAssertFalse(YapPhraseMatcher([""]).matches("anything"))
    }

    func testWordsAreCountedAsBefore() {
        for text in texts(4_000) {
            XCTAssertEqual(
                YapLocalVibesBuilder.wordCount(text),
                text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count, "“\(text)”"
            )
        }
    }

    func testLinesAreShortenedAsBefore() {
        func before(_ text: String, limit: Int) -> String {
            let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
        }
        func noteBefore(_ text: String, limit: Int) -> String {
            var flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            for prefix in ["Next step:", "Action item:", "Action:", "Decision:", "Todo:", "To-do:"]
            where flat.lowercased().hasPrefix(prefix.lowercased()) {
                flat = String(flat.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            if let first = flat.first, first.isLowercase { flat = first.uppercased() + flat.dropFirst() }
            return flat.count > limit
                ? String(flat.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : flat
        }
        for text in texts(3_000) {
            for limit in [4, 12, 30, 120] {
                XCTAssertEqual(YapLocalVibesBuilder.line(text, limit: limit), before(text, limit: limit), "“\(text)”")
                XCTAssertEqual(YapTurnIntentReader.line(text, limit: limit), noteBefore(text, limit: limit), "“\(text)”")
            }
        }
    }

    func testTimesAreReadAsTheFormatterReadsThem() throws {
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // From 1951 on: before 1935 St. John's was so many hours, minutes and seconds from
        // GMT, and an offset with seconds is left to the formatter.
        var dice = Dice(state: 7)
        for _ in 0..<2_000 {
            let date = Date(timeIntervalSince1970: Double(Int.random(in: -600_000_000...7_000_000_000, using: &dice)))
            for zone in ["GMT", "Asia/Kolkata", "America/St_Johns"] {
                whole.timeZone = TimeZone(identifier: zone)
                XCTAssertEqual(YapISODate.date(from: whole.string(from: date)), date)
            }
            let text = fractional.string(from: date.addingTimeInterval(0.25))
            let read = try XCTUnwrap(YapISODate.date(from: text))
            XCTAssertEqual(read.timeIntervalSince1970, date.timeIntervalSince1970 + 0.25, accuracy: 0.0001)
        }
        XCTAssertNotNil(YapISODate.date(from: "2024-02-29T00:00:00Z"))
        for wrong in [
            "", "2026", "2026-12-21", "2026-12-21 09:30:00Z", "2026-12-21T09:30:00", "2026-13-01T00:00:00Z",
            "2025-02-29T00:00:00Z", "2026-12-21T24:00:00Z", "2026-12-21T09:30:00.12Z", "2026-12-21T09:30:00Zx",
            "2026-12-21T09:30:00+0530", "２026-12-21T09:30:00Z",
        ] {
            XCTAssertNil(YapISODate.date(from: wrong), wrong)
        }
    }

    func testDaysAreNamedInTheirOwnTimeZone() throws {
        let date = try XCTUnwrap(YapVibesDates.date(fromISO: "2026-12-21T23:30:00Z"))
        XCTAssertEqual(YapVibesDates.dayTitle(for: date, calendar: calendar), "Tuesday, Dec 22")
        var newYork = calendar
        newYork.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        XCTAssertEqual(YapVibesDates.dayTitle(for: date, calendar: newYork), "Monday, Dec 21")
        XCTAssertEqual(YapVibesDates.dayTitle(for: date, calendar: calendar), "Tuesday, Dec 22", "and back")
    }

    // MARK: - Transcript & Days

    func testATranscriptPageFindsFiltersAndMarks() {
        let session = UUID()
        let turns = [
            turn("Budget first", at: 0, speaker: "You", source: .meeting, session: session),
            turn("The café is closed", at: 10, speaker: "Maya", source: .meeting, session: session),
            turn("Then the budget again", at: 20, speaker: "maya ", source: .meeting, session: session),
        ]
        let mark = YapMomentBookmark(
            timestamp: now.addingTimeInterval(12), source: .meeting, sessionId: session, offsetSeconds: 12
        )
        let elsewhere = YapMomentBookmark(
            timestamp: now.addingTimeInterval(1), source: .meeting, sessionId: UUID(), offsetSeconds: 1
        )
        func page(_ speaker: String?, _ query: String) -> YapTranscriptPage {
            YapTranscriptPage(.init(
                turns: turns, bookmarks: [mark, elsewhere], sessionID: session, speaker: speaker, query: query
            ))
        }
        let all = page(nil, "")
        XCTAssertEqual(all.turns, turns)
        XCTAssertEqual(all.found, [])
        XCTAssertEqual(all.marked, [turns[1].id])

        let budget = page(nil, " BUDGET ")
        XCTAssertEqual(budget.found, [turns[0].id, turns[2].id])
        XCTAssertTrue(budget.isMatch(turns[2].id))
        XCTAssertFalse(budget.isMatch(turns[1].id))
        XCTAssertEqual(page(nil, "cafe").found, [turns[1].id])
        XCTAssertEqual(page("maya", "budget").found, [turns[2].id])
        XCTAssertEqual(page("maya", "").turns.count, 2)
    }

    func testDayStepsAreTheNearestDaysWithSomethingInThem() {
        let days = ["2026-12-20", "2026-12-18", "2026-12-11"].map { YapAmbientDay(key: $0, items: []) }
        func steps(_ shown: String) -> YapAmbientDaySteps {
            YapAmbientDaySteps(shown: shown, today: "2026-12-21", days: days)
        }
        XCTAssertEqual(steps("2026-12-21").earlier, "2026-12-20")
        XCTAssertNil(steps("2026-12-21").later)
        XCTAssertEqual(steps("2026-12-20").later, "2026-12-21", "today, with nothing in it yet")
        XCTAssertEqual(steps("2026-12-18").earlier, "2026-12-11")
        XCTAssertEqual(steps("2026-12-18").later, "2026-12-20")
        XCTAssertNil(steps("2026-12-11").earlier)
        XCTAssertEqual(steps("2026-12-15").later, "2026-12-18", "a day that has been emptied")
    }

    // MARK: - Benchmarks

    /// The best of a few goes: what the work costs, not what else the machine is doing. The
    /// ceilings are far above what a debug build takes, to catch a rebuild that is slow in
    /// kind and not a machine that is busy.
    private func best(of goes: Int = 5, _ name: String, _ work: () -> Void) -> Double {
        var best = Double.infinity
        for _ in 0..<goes {
            let start = DispatchTime.now().uptimeNanoseconds
            work()
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        print("[render-economy] \(name): \(String(format: "%.2f", best)) ms")
        return best
    }

    func testAFullTimelineRebuildsQuickly() {
        let (turns, sessions) = fullTimeline()
        XCTAssertEqual(turns.count, 500)
        let vibes = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: turns, dictations: [], sessions: sessions, privacyLockEnabled: false, now: now, calendar: calendar
        )
        let entries = YapMeetingLibrary.entries(sessions: sessions, vibes: vibes.meetings, turns: turns, now: now)
        let days = YapAmbientTimeline.days(turns: turns, sessions: sessions, calendar: calendar)
        XCTAssertEqual(entries.filter { !$0.isAmbient }.count, 10)
        XCTAssertFalse(days.isEmpty)

        XCTAssertLessThan(best("vibes snapshot, 500 turns") {
            _ = YapLocalVibesBuilder.snapshot(
                mac: nil, turns: turns, dictations: [], sessions: sessions, privacyLockEnabled: false, now: now,
                calendar: calendar
            )
        }, 1_000)
        XCTAssertLessThan(best("library entries, 500 turns") {
            _ = YapMeetingLibrary.entries(sessions: sessions, vibes: vibes.meetings, turns: turns, now: now)
        }, 1_000)
        XCTAssertLessThan(best("ambient days, 500 turns") {
            _ = YapAmbientTimeline.days(turns: turns, sessions: sessions, calendar: calendar)
        }, 1_000)
        XCTAssertLessThan(best("library filter + days") {
            _ = YapMeetingLibrary.days(YapMeetingLibrary.filtered(entries), now: now, calendar: calendar)
        }, 200)
        XCTAssertLessThan(best("transcript page, 500 turns, search") {
            _ = YapTranscriptPage(.init(turns: turns, bookmarks: [], sessionID: nil, speaker: nil, query: "budget"))
        }, 500)

        // What a redraw costs when nothing changed: comparing the whole timeline to itself.
        let memo = YapMemo<[YapAmbientDay], Int>()
        _ = memo.value(for: days) { 1 }
        XCTAssertLessThan(best("unchanged redraw × 1000") {
            for _ in 0..<1_000 { _ = memo.value(for: days) { 2 } }
        }, 200)
        XCTAssertEqual(memo.computations, 1)
    }

    // MARK: - How The App Is Wired

    func testWhatChangesTenTimesASecondIsNotPublishedOnTheSharedModels() throws {
        let model = try code("Yap/Services/YapDictationBridge.swift")
        for name in ["audioLevel", "livePartialText", "keyboardSession"] {
            XCTAssertNil(
                model.range(of: "@Published[^\\n]* var \(name)\\b", options: .regularExpression),
                "\(name) would draw every tab again"
            )
        }
        XCTAssertFalse(model.contains("speechService.objectWillChange"), "a download reports many times a second")
        let photos = try code("Yap/Services/YapVisualCaptureService.swift")
        XCTAssertFalse(photos.contains("var captionLevel"))
        XCTAssertFalse(photos.contains("var captionPartial"))
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertNil(camera.range(of: "@Published[^\\n]* var currentRawZoom", options: .regularExpression))
    }

    func testNoPageReadsALiveValueOutsideAnObservingView() throws {
        let views = ios.appendingPathComponent("Yap/Views")
        for name in try FileManager.default.contentsOfDirectory(atPath: views.path) where name.hasSuffix(".swift") {
            let source = try code("Yap/Views/\(name)")
            for value in ["model.audioLevel", "model.livePartialText"] {
                XCTAssertFalse(source.contains(value), "\(name) would not be told when \(value) changes")
            }
            // Every clock and every pulse goes through the two that know when to stop.
            if name != "YapLiveSurface.swift" {
                XCTAssertFalse(source.contains("TimelineView("), "\(name): a clock of its own")
            }
            // SwiftUI draws one of these on the main thread for every frame, for ever.
            XCTAssertFalse(source.contains("repeatForever"), "\(name): a loop for the main thread")
            XCTAssertFalse(source.contains("UIImage(contentsOfFile:"), "\(name): decoded on the main thread")
        }
    }

    func testEveryTabStandsStillWhileItIsHidden() throws {
        let root = try code("Yap/Views/YapRootView.swift")
        for tab in ["ambient", "meetings", "vibes", "settings"] {
            XCTAssertTrue(root.contains(".yapSuspendsMotion(isHidden(.\(tab)))"), tab)
        }
        XCTAssertTrue(root.contains("scenePhase == .background"))
        // The pulse and the caret are the render server's, and go with their window.
        let surface = try code("Yap/Views/YapLiveSurface.swift")
        XCTAssertTrue(surface.contains("CABasicAnimation(keyPath: \"opacity\")"))
        XCTAssertTrue(surface.contains("guard let breath, window != nil else {"))
        // Yap Keyboard never says it is hidden, so its waveform is left alone.
        XCTAssertTrue(try code("Shared/YapTheme.swift").contains("static let defaultValue = false"))
        XCTAssertFalse(try code("YapKeyboard/KeyboardViewController.swift").contains("yapMotionSuspended"))
    }

    func testTheExtensionsAreGivenNothingNewToCarry() throws {
        for name in ["YapRenderEconomy", "YapDecodedImageCache"] {
            let imports = try code("YapCore/Sources/YapCore/\(name).swift")
                .components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], name)
        }
    }
}
