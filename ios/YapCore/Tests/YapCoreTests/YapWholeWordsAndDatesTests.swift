import XCTest
@testable import YapCore

// MARK: - Whole Words: The First One

final class YapAudioPreRollRingBufferTests: XCTestCase {
    /// Times in these tests are sums of powers of two, so they are exact.
    private let rate = YapAudioPreRollRingBuffer.sampleRate

    private func armed(capacity: Int = YapAudioPreRollRingBuffer.maximumSampleCount) -> YapAudioPreRollRingBuffer {
        let ring = YapAudioPreRollRingBuffer(capacity: capacity)
        ring.arm()
        return ring
    }

    private func ramp(_ range: Range<Int>) -> [Float] {
        range.map(Float.init)
    }

    func testItHoldsAtMostEightyFiveHundredthsOfASecond() {
        XCTAssertEqual(YapAudioPreRollRingBuffer.maximumSampleCount, 13_600)
        XCTAssertEqual(Double(YapAudioPreRollRingBuffer.maximumSampleCount) / rate, 0.85, accuracy: 1e-9)
        XCTAssertEqual(YapAudioPreRollRingBuffer(capacity: 1_000_000).capacity, 13_600, "nobody can ask for more")
        XCTAssertEqual(YapAudioPreRollRingBuffer(capacity: -4).capacity, 1)

        let ring = armed()
        for index in 0..<100 {
            ring.append([Float](repeating: 1, count: 1_024), startUptime: 100 + Double(index) * 0.064, ticket: ring.ticket)
            XCTAssertLessThanOrEqual(ring.sampleCount, 13_600)
        }
        XCTAssertEqual(ring.sampleCount, 13_600)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1).count, 13_600)
    }

    func testItWrapsAroundAndKeepsTheNewestInOrder() {
        let ring = armed(capacity: 10)
        for start in stride(from: 1, to: 28, by: 3) {
            XCTAssertTrue(ring.append(ramp(start..<(start + 3)), startUptime: 64 + Double(start) / rate, ticket: ring.ticket))
        }
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), ramp(18..<28))
    }

    func testABufferLargerThanTheRingLeavesItsNewestPartWithTheRightTime() {
        let ring = armed(capacity: 8)
        ring.append(ramp(0..<24), startUptime: 64, ticket: ring.ticket)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), ramp(16..<24))
        XCTAssertEqual(ring.extractSamples(sinceUptime: 64 + 20 / rate), ramp(20..<24))
    }

    func testNothingFromBeforeTheTouchIsEverReturned() {
        let ring = armed()
        // Two buffers of an eighth of a second, 2,000 samples each.
        ring.append(ramp(0..<2_000), startUptime: 512, ticket: ring.ticket)
        ring.append(ramp(2_000..<4_000), startUptime: 512.125, ticket: ring.ticket)

        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.0625), ramp(1_000..<4_000))
        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.125), ramp(2_000..<4_000), "on the border between two")
        XCTAssertEqual(ring.extractSamples(sinceUptime: 511), ramp(0..<4_000))
        // Halfway through sample 1,000: that one began before the touch.
        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.0625 + 0.5 / rate).first, 1_001)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.25), [], "touched after all of it")
        XCTAssertEqual(ring.extractSamples(sinceUptime: 900), [])
    }

    func testTheTouchIsRespectedForEveryTimeWhateverHasWrapped() {
        let ring = armed(capacity: 1_000)
        for index in 0..<40 {
            let first = index * 77
            ring.append(ramp(first..<(first + 77)), startUptime: 4_096 + Double(first) / rate, ticket: ring.ticket)
        }
        let end = 40 * 77
        for touched in stride(from: 0, to: end + 50, by: 13) {
            let samples = ring.extractSamples(sinceUptime: 4_096 + Double(touched) / rate)
            XCTAssertTrue(samples.allSatisfy { Int($0) >= touched }, "touched at \(touched)")
            // Most of these times have no exact binary form. Rounding may cost the one sample
            // on the border; it must never give one too many.
            let expected = max(0, min(1_000, end - touched))
            XCTAssertTrue((max(0, expected - 1)...expected).contains(samples.count), "\(samples.count) of \(expected)")
        }
    }

    func testClearingAndDisarmingOverwriteTheAudioWithZeros() {
        for wipe in [{ $0.clear() }, { $0.disarm() }] as [(YapAudioPreRollRingBuffer) -> Void] {
            let ring = armed()
            ring.append([Float](repeating: 0.5, count: 20_000), startUptime: 64, ticket: ring.ticket)
            XCTAssertFalse(ring.isStorageZeroed)
            wipe(ring)
            XCTAssertTrue(ring.isStorageZeroed)
            XCTAssertEqual(ring.sampleCount, 0)
            XCTAssertEqual(ring.extractSamples(sinceUptime: 1), [])
        }
    }

    func testNothingIsTakenInUnlessItIsArmed() {
        let ring = YapAudioPreRollRingBuffer()
        XCTAssertFalse(ring.isArmed)
        XCTAssertNil(ring.ticket)
        XCTAssertFalse(ring.append([1, 2], startUptime: 64, ticket: ring.ticket))
        XCTAssertFalse(ring.append([1, 2], startUptime: 64, ticket: 0))
        XCTAssertTrue(ring.isStorageZeroed)
    }

    func testAudioFromBeforeAWipeCannotBeAddedAfterIt() {
        let ring = armed()
        let ticket = ring.ticket
        // Privacy Lock on and off again while a buffer was being converted.
        ring.disarm()
        ring.arm()
        XCTAssertFalse(ring.append([1, 2], startUptime: 64, ticket: ticket))
        XCTAssertTrue(ring.isStorageZeroed)
        XCTAssertTrue(ring.append([1, 2], startUptime: 64, ticket: ring.ticket))
    }

    func testTimesThatMakeNoSenseGiveNothing() {
        let ring = armed()
        for uptime in [Double.nan, .infinity, -.infinity, -1] {
            XCTAssertFalse(ring.append([1, 2], startUptime: uptime, ticket: ring.ticket), "\(uptime)")
        }
        XCTAssertFalse(ring.append([], startUptime: 64, ticket: ring.ticket))
        ring.append([1, 2], startUptime: 64, ticket: ring.ticket)
        for uptime in [Double.nan, .infinity, -.infinity, -1, 0, .greatestFiniteMagnitude] {
            XCTAssertEqual(ring.extractSamples(sinceUptime: uptime), [], "\(uptime)")
        }
        XCTAssertEqual(YapAudioPreRollRingBuffer.clip([1, 2], startUptime: .nan, sinceUptime: 64), [])
    }

    func testAudioAfterAGapReplacesWhatWasThere() {
        let ring = armed()
        ring.append([1, 2], startUptime: 64, ticket: ring.ticket)
        ring.append([3, 4], startUptime: 65, ticket: ring.ticket)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), [3, 4])
        ring.append([5, 6], startUptime: 32, ticket: ring.ticket)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), [5, 6], "the clock went back")
    }

    func testWhatIsKeptAboutBuffersIsBoundedToo() {
        let ring = armed()
        for index in 0..<2_000 {
            ring.append([Float(index)], startUptime: 64 + Double(index) / rate, ticket: ring.ticket)
        }
        XCTAssertEqual(ring.sampleCount, YapAudioPreRollRingBuffer.maximumChunkCount)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1).last, 1_999)
    }

    func testItCanBeWipedWhileTheAudioThreadIsWriting() {
        let ring = armed()
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            switch index % 4 {
            case 0: ring.clear()
            case 1: _ = ring.extractSamples(sinceUptime: 64)
            default: ring.append([Float](repeating: 1, count: 700), startUptime: 64 + Double(index) / 64, ticket: ring.ticket)
            }
        }
        XCTAssertLessThanOrEqual(ring.sampleCount, 13_600)
        ring.disarm()
        XCTAssertTrue(ring.isStorageZeroed)
    }

    func testItIsArmedOnlyWithAWarmMicrophoneOnScreenAndUnlocked() {
        func isArmed(_ warm: Bool, _ running: Bool, _ locked: Bool, _ onScreen: Bool) -> Bool {
            YapPreRollPolicy.isArmed(
                keepsEngineWarm: warm, isEngineRunning: running, isPrivacyLocked: locked, isInForeground: onScreen
            )
        }
        XCTAssertTrue(isArmed(true, true, false, true))
        XCTAssertFalse(isArmed(false, true, false, true))
        XCTAssertFalse(isArmed(true, false, false, true))
        XCTAssertFalse(isArmed(true, true, true, true))
        XCTAssertFalse(isArmed(true, true, false, false))
    }

    func testATouchInTheFutureOrAtNoTimeIsNoTouch() {
        XCTAssertEqual(YapPreRollPolicy.touchDown(99.5, now: 100), 99.5)
        for touch in [nil, 100.5, 0, -1, Double.nan, .infinity] {
            XCTAssertNil(YapPreRollPolicy.touchDown(touch, now: 100))
        }
    }

    func testTheStartHapticStaysMaskedBehindRecoveredAudio() {
        var plain = YapSpeechActivityTracker()
        plain.ingest(vadProbability: 1, frameEnd: 0.3)
        XCTAssertTrue(plain.heardSpeech)

        var recovered = YapSpeechActivityTracker(recovered: 0.5)
        recovered.ingest(vadProbability: 1, frameEnd: 0.7)
        XCTAssertFalse(recovered.heardSpeech, "the haptic comes at half a second in this one")
        recovered.ingest(vadProbability: 1, frameEnd: 0.8)
        XCTAssertTrue(recovered.heardSpeech)
    }

    func testTheKeyboardCommandCarriesTheTouchAndReadsOlderOnes() throws {
        let command = YapKeyboardCommand(action: .startDictation, touchDownUptime: 1_234.5)
        let copy = try JSONDecoder().decode(YapKeyboardCommand.self, from: JSONEncoder().encode(command))
        XCTAssertEqual(copy.touchDownUptime, 1_234.5)

        XCTAssertNil(YapKeyboardCommand(action: .startDictation).touchDownUptime)
        let older = #"{"id":"6F1C2C0E-4D5B-4E0B-9B0B-0F2E3C4D5E6F","action":"startDictation","timestamp":0}"#
        XCTAssertNil(try JSONDecoder().decode(YapKeyboardCommand.self, from: Data(older.utf8)).touchDownUptime)
    }
}

// MARK: - Whole Words: The Last One

final class YapReleaseTailTests: XCTestCase {
    private func tone(_ seconds: Double, amplitude: Float = 0.2) -> [Float] {
        (0..<Int(seconds * 16_000)).map { amplitude * sin(Float($0) * 0.15) }
    }

    private func quiet(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    /// Runs the wait as the speech service does, with `rest` still to come from the
    /// microphone. Returns how long the dictation stayed open.
    private func hold(after spoken: [Float], rest: [Float]) -> TimeInterval {
        var meter = YapReleaseSilenceMeter()
        meter.ingest(spoken)
        var held = 0.0
        var cursor = 0
        while YapReleaseTailPolicy.remainingHold(silenceSeconds: meter.silenceSeconds, heldSeconds: held) > 0 {
            held += 0.02
            let next = min(rest.count, cursor + 320)
            meter.ingest(Array(rest[cursor..<next]))
            cursor = next
        }
        return held
    }

    func testAfterAPauseItEndsAtOnce() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0.12, heldSeconds: 0), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 5, heldSeconds: 0), 0)
        XCTAssertEqual(hold(after: tone(1) + quiet(0.4), rest: quiet(1)), 0)
    }

    func testWithNothingSaidThereIsNothingToWaitFor() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: nil, heldSeconds: 0), 0)
        XCTAssertEqual(hold(after: quiet(1), rest: tone(1)), 0)
    }

    func testMidWordItWaitsForAHundredAndTwentyMillisecondsOfQuiet() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: 0), 0.12, accuracy: 1e-9)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0.05, heldSeconds: 0.1), 0.07, accuracy: 1e-9)
        XCTAssertEqual(hold(after: tone(1), rest: quiet(1)), 0.12, accuracy: 0.021)
        XCTAssertEqual(hold(after: tone(1), rest: tone(0.1) + quiet(1)), 0.22, accuracy: 0.021)
    }

    func testItNeverWaitsLongerThanThreeHundredMilliseconds() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: 0.3), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: 0.25), 0.05, accuracy: 1e-9)
        XCTAssertEqual(hold(after: tone(1), rest: tone(3)), 0.3, accuracy: 0.021)
        // The microphone has gone: no more audio, and it still ends.
        XCTAssertEqual(hold(after: tone(1), rest: []), 0.3, accuracy: 0.021)
    }

    func testNumbersThatMakeNoSenseEndItAtOnceOrStayWithinTheCap() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: .nan, heldSeconds: 0), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: .infinity, heldSeconds: 0), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: .nan), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: -3, heldSeconds: -3), 0.12, accuracy: 1e-9)
    }

    func testTheMeterReadsTheSameHoweverTheAudioArrives() throws {
        let audio = tone(0.5) + quiet(0.1)
        var whole = YapReleaseSilenceMeter()
        whole.ingest(audio)
        var pieces = YapReleaseSilenceMeter()
        for start in stride(from: 0, to: audio.count, by: 341) {
            pieces.ingest(Array(audio[start..<min(audio.count, start + 341)]))
        }
        XCTAssertEqual(whole, pieces)
        XCTAssertEqual(try XCTUnwrap(whole.silenceSeconds), 0.1, accuracy: 0.02)

        // One click is not a voice.
        var click = YapReleaseSilenceMeter()
        click.ingest(quiet(0.3) + tone(0.02, amplitude: 0.9) + quiet(0.02))
        XCTAssertNil(click.silenceSeconds)
    }
}

// MARK: - Whole Words: As The App Has It

final class YapWholeWordsWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func slice(_ text: String, from start: String, to end: String) throws -> Substring {
        let first = try XCTUnwrap(text.range(of: start), start)
        let last = try XCTUnwrap(text.range(of: end, range: first.upperBound..<text.endIndex), end)
        return text[first.lowerBound..<last.lowerBound]
    }

    func testTheBufferIsWipedWithTheMicrophoneTheLockAndTheScreen() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        XCTAssertTrue(speech.contains("private(set) var keepsEngineWarm = false {\n        didSet { updatePreRoll() }"))
        XCTAssertTrue(try slice(speech, from: "var isEngineHot: Bool = false {", to: "noteAmbientCapturePause()").contains("updatePreRoll()"))
        // Locked, and off screen, until told otherwise.
        XCTAssertTrue(speech.contains("private var isPrivacyLocked = true"))
        XCTAssertTrue(speech.contains("private var isInForeground = false"))
        // In the same turn, not in a task of its own.
        let background = try slice(speech, from: "func handleDidEnterBackground()", to: "private func observeAudioSystem()")
        XCTAssertTrue(background.contains("MainActor.assumeIsolated"))
        XCTAssertFalse(background.contains("Task"))

        let model = try source("Yap/Services/YapDictationBridge.swift")
        let lock = try slice(model, from: "private func applyPrivacyLockEffects(", to: "if effects.stopsReadAloud")
        XCTAssertTrue(lock.contains("speechService.setPrivacyLocked(settings.privacyLockEnabled)"))
        XCTAssertTrue(model.contains("touchDownUptime: command.touchDownUptime"))
    }

    func testADictationOpenedPausedOrWithoutATouchRecoversNothing() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let begin = try slice(speech, from: "    func begin(\n", to: "func setPreRollArmed(")
        XCTAssertTrue(begin.contains("if let touchDown, !paused {"))
        XCTAssertTrue(begin.contains("preRoll.clear()"))
    }

    func testOnlyTheUserEndingADictationHoldsItOpen() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let stop = try slice(speech, from: "func stopDictation(reason:", to: "private func finishOnDevice(")
        XCTAssertTrue(stop.contains("let hold = reason == .user\n"))
        // Cancelled while it is held open: nothing is read.
        XCTAssertTrue(stop.contains("guard self.active?.id == id else { return }"))
        // The stop sound comes after the microphone has closed, so it is never recorded.
        let closed = try XCTUnwrap(stop.range(of: "let samples = box.end()"))
        XCTAssertNotNil(stop.range(of: "dictation.onCaptureStopped?()", range: closed.upperBound..<stop.endIndex))
    }

    func testNothingOfItIsWrittenOrLoggedAndYapCoreStaysOnFoundation() throws {
        for file in ["YapAudioPreRollRingBuffer", "YapRelativeDateResolver"] {
            let text = try source("YapCore/Sources/YapCore/\(file).swift")
            let imports = text.components(separatedBy: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], file)
            for call in ["yapLog(", "print(", "write(", "FileManager", "UserDefaults", "NSDataDetector("] {
                XCTAssertFalse(text.contains(call), "\(file): \(call)")
            }
        }
    }
}

// MARK: - Tomorrow, Resolved

final class YapRelativeDateResolverTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func calendar(_ zone: String = "America/Los_Angeles") throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        return calendar
    }

    private func date(_ text: String, _ calendar: Calendar) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return try XCTUnwrap(formatter.date(from: text), text)
    }

    /// Said on Monday, December 14, 2026 and used on Thursday the 17th, unless told otherwise.
    private func resolve(
        _ text: String,
        said: String = "2026-12-14 10:00",
        now: String = "2026-12-17 09:00",
        zone: String = "America/Los_Angeles",
        locale: Locale? = nil
    ) throws -> String {
        let calendar = try calendar(zone)
        return YapRelativeDateResolver.resolve(
            text: text,
            recordedAt: try date(said, calendar),
            now: try date(now, calendar),
            calendar: calendar,
            locale: locale ?? english
        )
    }

    private func assertUntouched(_ texts: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        for text in texts {
            XCTAssertEqual(try resolve(text), text, file: file, line: line)
        }
    }

    func testMondaysTomorrowIsTuesdayOnThursday() throws {
        XCTAssertEqual(try resolve("I'll send it tomorrow"), "I'll send it Tuesday")
        XCTAssertEqual(try resolve("I sent it yesterday."), "I sent it Sunday.")
        XCTAssertEqual(try resolve("Shipping today!"), "Shipping Monday!")
        XCTAssertEqual(try resolve("See you tonight"), "See you Monday night")
        XCTAssertEqual(try resolve("We met this morning, briefly"), "We met Monday morning, briefly")
        XCTAssertEqual(try resolve("Free this evening?"), "Free Monday evening?")
        XCTAssertEqual(try resolve("Call me tomorrow morning at 9"), "Call me Tuesday morning at 9")
        XCTAssertEqual(try resolve("the day after tomorrow works"), "Wednesday works")
        XCTAssertEqual(try resolve("It broke the day before yesterday"), "It broke Saturday")
    }

    func testOnTheDayItWasSaidNothingChanges() throws {
        let text = "Tomorrow, not today. Maybe tonight."
        XCTAssertEqual(try resolve(text, now: "2026-12-14 23:59"), text)
        XCTAssertEqual(try resolve(text, now: "2026-12-14 10:00"), text)
        XCTAssertEqual(try resolve(text, now: "2026-12-10 10:00"), text, "said later than now")
    }

    func testADayThatIsTodayOrTomorrowByNowIsCalledThat() throws {
        XCTAssertEqual(try resolve("I'll send it tomorrow", now: "2026-12-15 08:00"), "I'll send it today")
        XCTAssertEqual(try resolve("Tomorrow morning is best", now: "2026-12-15 08:00"), "This morning is best")
        XCTAssertEqual(try resolve("Dinner tomorrow night", now: "2026-12-15 08:00"), "Dinner tonight")
        XCTAssertEqual(try resolve("the day after tomorrow", now: "2026-12-15 08:00"), "tomorrow")
    }

    func testCaseAndPunctuationAreKept() throws {
        XCTAssertEqual(try resolve("Tomorrow, I'll call. Yesterday I didn't."), "Tuesday, I'll call. Sunday I didn't.")
        XCTAssertEqual(try resolve("SEND IT TOMORROW!"), "SEND IT TUESDAY!")
        XCTAssertEqual(try resolve("(tomorrow)—“today”…"), "(Tuesday)—“Monday”…")
        XCTAssertEqual(try resolve("tomorrow's build, today’s notes"), "Tuesday's build, Monday’s notes")
        XCTAssertEqual(try resolve("Plan:\n- Tomorrow: ship 🚀\n- today or tomorrow"), "Plan:\n- Tuesday: ship 🚀\n- Monday or Tuesday")
        XCTAssertEqual(try resolve("  tomorrow  "), "  Tuesday  ")
    }

    func testWhatCouldMeanAnotherDayIsLeftAlone() throws {
        try assertUntouched([
            "", "Nothing about days here.",
            "Let's do next Friday", "this Friday", "last night was fun", "in two days", "next week", "this weekend",
            "a tomorrow-ish plan", "todays", "https://yap.app/today", "mail today@yap.app", "today.com",
            "I read it in USA Today", "USA TODAY", "Watch The Day After Tomorrow", "The Today Show",
            "like there's no tomorrow", "here today, gone tomorrow",
            "tomorrow, Tuesday, at noon", "tomorrow morning, Tuesday", "tomorrow week"
        ])
        // Only the part that is certain.
        XCTAssertEqual(try resolve("Not next Friday but tomorrow"), "Not next Friday but Tuesday")
        XCTAssertEqual(try resolve("I'm gone tomorrow"), "I'm gone Tuesday")
    }

    func testAfterMidnightTomorrowIsAnyonesGuess() throws {
        XCTAssertEqual(try resolve("I'll do it tomorrow", said: "2026-12-14 01:30"), "I'll do it tomorrow")
        XCTAssertEqual(try resolve("I'll do it tomorrow", said: "2026-12-14 04:00"), "I'll do it Tuesday")
    }

    func testAcrossAWeekendItIsADayAndAfterAWeekADate() throws {
        // Friday's tomorrow, on Tuesday.
        XCTAssertEqual(try resolve("tomorrow", said: "2026-12-11 10:00", now: "2026-12-15 10:00"), "Saturday")
        XCTAssertEqual(try resolve("today", now: "2026-12-20 10:00"), "Monday", "six days ago")
        XCTAssertEqual(try resolve("today", now: "2026-12-21 10:00"), "December 14", "a week ago it would read as today's name")
        XCTAssertEqual(try resolve("Dinner tonight.", now: "2026-12-28 10:00"), "Dinner the night of December 14.")
        XCTAssertEqual(
            try resolve("today", now: "2026-12-28 10:00", locale: Locale(identifier: "en_GB")), "14 December"
        )
    }

    func testAcrossTheNewYear() throws {
        // Thursday, December 31.
        XCTAssertEqual(try resolve("tomorrow", said: "2026-12-31 10:00", now: "2027-01-03 10:00"), "Friday")
        XCTAssertEqual(try resolve("tomorrow", said: "2026-12-31 10:00", now: "2027-01-20 10:00"), "January 1")
        XCTAssertEqual(try resolve("today", said: "2026-12-31 10:00", now: "2027-01-20 10:00"), "December 31, 2026")
        XCTAssertEqual(try resolve("yesterday", said: "2028-03-01 10:00", now: "2028-03-20 10:00"), "February 29")
    }

    func testDaysAreCountedByTheCalendarWhenTheClocksChange() throws {
        // Los Angeles: March 14, 2027 has 23 hours and November 1, 2026 has 25.
        XCTAssertEqual(try resolve("tomorrow", said: "2027-03-13 23:30", now: "2027-03-15 00:15"), "Sunday")
        XCTAssertEqual(try resolve("tomorrow", said: "2027-03-13 23:30", now: "2027-03-14 23:30"), "today")
        XCTAssertEqual(try resolve("tomorrow", said: "2026-10-31 23:30", now: "2026-11-02 00:15"), "Sunday")
        // Santiago puts its clocks forward at midnight: September 6, 2026 begins at one.
        XCTAssertEqual(
            try resolve("tomorrow", said: "2026-09-05 12:00", now: "2026-09-08 12:00", zone: "America/Santiago"), "Sunday"
        )
    }

    func testTheCalendarsTimeZoneSaysWhichDayItIs() throws {
        let pacific = try calendar()
        let tokyo = try calendar("Asia/Tokyo")
        let said = try date("2026-12-14 20:00", pacific)
        let now = try date("2026-12-17 20:00", pacific)
        func resolved(_ calendar: Calendar) -> String {
            YapRelativeDateResolver.resolve(text: "tomorrow", recordedAt: said, now: now, calendar: calendar, locale: english)
        }
        XCTAssertEqual(resolved(pacific), "Tuesday")
        XCTAssertEqual(resolved(tokyo), "Wednesday", "it was Tuesday afternoon there")
    }

    func testOnlyEnglishIsRewrittenAndBrokenDatesAreHarmless() throws {
        XCTAssertEqual(try resolve("tomorrow", locale: Locale(identifier: "de_DE")), "tomorrow")
        let calendar = try calendar()
        for broken in [Date(timeIntervalSinceReferenceDate: .nan), .distantPast.addingTimeInterval(-1e15),
                       Date(timeIntervalSinceReferenceDate: .infinity)] {
            XCTAssertEqual(YapRelativeDateResolver.resolve(
                text: "tomorrow", recordedAt: broken, now: Date(), calendar: calendar, locale: english
            ), "tomorrow")
        }
    }
}
