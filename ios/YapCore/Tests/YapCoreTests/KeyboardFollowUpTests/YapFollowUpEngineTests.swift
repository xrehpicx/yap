import XCTest
@testable import YapCore

/// What is learned of which message follows which, what is offered of it, and what is kept.
final class YapFollowUpEngineTests: XCTestCase {
    /// Privacy Lock as it is saved, and the time.
    private final class World: @unchecked Sendable {
        var isUnlocked = true
        var date = Date(timeIntervalSince1970: 1_798_100_000)
    }

    private var world = World()
    private var folder: URL!
    private var file: URL { YapFollowUpStore.storageURL(inContainer: folder) }

    override func setUpWithError() throws {
        world = World()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("followups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func makeStore(saved: Bool = false) -> YapFollowUpStore {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return YapFollowUpStore(storageURL: saved ? file : nil, calendar: calendar, now: { [world] in world.date }) { [world] in
            world.isUnlocked
        }
    }

    private func message(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> YapFollowUpMessage {
        try XCTUnwrap(YapFollowUpMessage(text), text, file: file, line: line)
    }

    private func texts(_ store: YapFollowUpStore, after text: String, recent: Set<UInt64> = []) throws -> [String] {
        store.followUps(to: try message(text), recent: recent).map(\.text)
    }

    // MARK: What a message is about

    func testPlainMessagesAreTold() {
        let expected: [(String, YapMessageKind)] = [
            ("On my way", .onMyWay), ("omw!", .onMyWay), ("Leaving now, be there soon", .onMyWay),
            ("Running late, sorry", .runningLate), ("I’ll be late", .runningLate), ("Stuck in traffic", .runningLate),
            ("I’m here", .arrived), ("Just got here", .arrived), ("Thanks so much!", .thanks), ("thank you", .thanks),
            ("Can you send me the file?", .request), ("Could you call me", .request), ("Want to get lunch?", .invitation),
            ("Are you free tomorrow?", .invitation), ("Did it ship?", .question), ("See you at 7", .plan),
            ("My bad", .apology), ("Good night", .goodNight), ("Happy birthday, Sam!", .birthday),
            ("Congrats on the job!", .congratulations)
        ]
        for (text, kind) in expected { XCTAssertEqual(YapFollowUpStarters.kind(of: text), kind, text) }
    }

    func testWhatIsNotPlainIsLeftAlone() {
        for text in [
            "", "ok", "👍", "Not on my way yet", "I'm not running late", "No thanks", "Thanks to the rain we lost",
            "I'm here for you", "Sorry for your loss", "The plan is on hold", "Estoy en camino", "मैं आ रहा हूँ",
            "She said thanks", "How are you?", "Really?", "Are you ok?", "Can you believe it?", "They’re running late",
            "She is on her way", "See you soon!", "I never got the thanks I was promised",
            "So the thing about the trip is that we are on my way of thinking too many people for one single car"
        ] {
            XCTAssertNil(YapFollowUpStarters.kind(of: text), text)
        }
    }

    func testTheStartersAreShortHarmlessAndDistinct() throws {
        for kind in YapMessageKind.allCases {
            let texts = YapFollowUpStarters.texts(for: kind)
            XCTAssertGreaterThanOrEqual(texts.count, 3)
            XCTAssertEqual(Set(try texts.map { try message($0).id }).count, texts.count, "\(kind)")
            for text in texts {
                XCTAssertLessThanOrEqual(text.count, 32, text)
                XCTAssertTrue(try message(text).canBeOffered)
            }
        }
    }

    // MARK: Offered

    func testStartersOnlyFollowAPlainMessage() throws {
        let store = makeStore()
        XCTAssertEqual(try texts(store, after: "On my way"), ["See you soon!", "Need anything?", "Text me if anything changes"])
        XCTAssertEqual(try texts(store, after: "The blue one"), [])
        XCTAssertTrue(store.followUps(to: try message("On my way")).allSatisfy { !$0.source.isPersonal })
    }

    func testAPairIsOfferedOnceItHappenedTwice() throws {
        let store = makeStore()
        let first = try message("The blue one"), next = try message("In a medium!")
        XCTAssertTrue(store.record(next, after: first))
        XCTAssertEqual(try texts(store, after: "The blue one"), [], "once may be an app's clear button")
        XCTAssertTrue(store.record(next, after: first))
        XCTAssertEqual(try texts(store, after: "the BLUE one."), ["In a medium!"])
        XCTAssertEqual(store.followUps(to: first).first?.source, .personal)
    }

    func testFromTheCertainToTheLikely() throws {
        let store = makeStore()
        let exact = try message("Bring the dog"), alike = try message("Put the kettle on")
        for _ in 0..<2 { store.record(exact, after: try message("On my way")) }
        for _ in 0..<2 { store.record(alike, after: try message("omw")) }
        XCTAssertEqual(try texts(store, after: "On my way"), ["Bring the dog", "Put the kettle on", "See you soon!"])
        // A message about the same thing that was never sent before has both, of the same kind.
        XCTAssertEqual(Set(try texts(store, after: "Heading over").prefix(2)), ["Bring the dog", "Put the kettle on"])
    }

    func testWhatHappensOnceInAWhileIsNotOffered() throws {
        let store = makeStore()
        let first = try message("ok")
        for _ in 0..<2 { store.record(try message("Wash the car"), after: first) }
        for number in ["one", "two", "three", "four", "five", "six", "seven", "eight"] {
            store.record(try message("Then \(number)"), after: first)
        }
        XCTAssertEqual(try texts(store, after: "ok"), [], "two of ten")
    }

    func testAHabitOfTheTimeOfDay() throws {
        let store = makeStore()
        let habit = try message("Love you")
        for first in ["Lights are off", "Doors are locked"] {
            for _ in 0..<2 { store.record(habit, after: try message(first)) }
        }
        XCTAssertEqual(store.followUps(to: try message("The cat is in")).map(\.source), [.habit])
        world.date += 12 * 3_600
        XCTAssertEqual(try texts(store, after: "The cat is in"), [], "another part of the day")
    }

    func testWhatWasJustSentIsNotOfferedAgain() throws {
        let store = makeStore()
        XCTAssertFalse(try texts(store, after: "On my way", recent: [try message("see you soon").id]).contains("See you soon!"))
        XCTAssertFalse(store.record(try message("On my way!"), after: try message("on my way")), "the same again")
    }

    func testWhatWasTakenBackOutIsNotOfferedAgain() throws {
        let store = makeStore()
        store.reject(try message("See you soon!"), after: try message("On my way"))
        XCTAssertEqual(try texts(store, after: "On my way").first, "Need anything?")
        let first = try message("The blue one"), next = try message("In a medium")
        for _ in 0..<2 { store.record(next, after: first) }
        store.reject(next, after: first)
        XCTAssertEqual(try texts(store, after: "The blue one"), [])
        for _ in 0..<2 { store.record(next, after: first) }
        XCTAssertEqual(try texts(store, after: "The blue one"), ["In a medium"])
    }

    /// An old habit counts for next to nothing by now, and one that was just taken back out for a lot:
    /// together they come to less than nothing, though it was sent far more often than not.
    func testAnOldHabitThatWasJustTakenBackOutKeepsItsPlace() throws {
        let now = 800_000_000.0
        let sent = try message("On my way"), next = try message("Bring the dog"), certain = try message("Need a lift?")
        func pair(_ first: String, _ next: YapFollowUpMessage, uses: Int, rejects: Int = 0, daysAgo: Double) throws -> YapFollowUpPair {
            YapFollowUpPair(
                key: .init(first: try message(first).id, next: next.id), kind: .onMyWay, text: next.text,
                uses: [uses, 0, 0, 0], rejects: rejects, lastUsed: now - daysAgo * 86_400
            )
        }
        // Weights of about -1, exactly -4 (nothing at all is left of the old one), -5 and -40.
        for (rejects, uses) in [(1, 20), (2, 20), (3, 20), (20, 100)] {
            for daysAgo in [300.0, 1e7] {
                let found = YapFollowUpEngine.followUps(
                    to: sent, pairs: [
                        try pair("omw", next, uses: uses, daysAgo: daysAgo),
                        try pair("Heading over", next, uses: 0, rejects: rejects, daysAgo: 0),
                        try pair("On my way", certain, uses: uses, daysAgo: 0)
                    ], hour: 12, now: now
                )
                let what = "\(rejects) taken back, \(daysAgo) days"
                XCTAssertEqual(found.prefix(2).map(\.text), ["Need a lift?", "Bring the dog"], what)
                let score = try XCTUnwrap(found.first { $0.text == next.text }?.score, what)
                XCTAssertTrue((2..<2.9).contains(score), "\(what): \(score)")
                XCTAssertTrue(found.allSatisfy { $0.score.isFinite }, what)
            }
        }
    }

    func testNothingThatMayBeASecretIsKeptOrAnswered() throws {
        for text in ["my password is hunter2", "The code is 482913", "write to sam@example.com", "https://example.com/a?b=c", "4242 4242 4242 4242"] {
            XCTAssertNil(YapFollowUpMessage(text), text)
        }
        let store = makeStore()
        XCTAssertFalse(store.record(try message("one two three four five six seven eight nine ten eleven twelve thirteen"),
                                    after: try message("ok")), "too long to be offered whole")
        XCTAssertFalse(store.record(try message("two\nlines"), after: try message("ok")))
        XCTAssertEqual(store.learnedCount, 0)
    }

    // MARK: Privacy

    func testLearningOffLeavesOnlyYapsOwn() throws {
        let store = makeStore()
        let first = try message("On my way"), next = try message("Bring the dog")
        for _ in 0..<2 { store.record(next, after: first) }
        store.isLearningEnabled = false
        XCTAssertFalse(store.record(next, after: first))
        XCTAssertTrue(store.followUps(to: first).allSatisfy { $0.source == .starter })
        XCTAssertFalse(store.followUps(to: first).isEmpty)
        store.isLearningEnabled = true
        XCTAssertEqual(try texts(store, after: "On my way").first, "Bring the dog")
    }

    func testPrivacyLockWipesMemoryAndLeavesTheDisk() throws {
        let store = makeStore(saved: true)
        let first = try message("On my way"), next = try message("Bring the dog")
        for _ in 0..<2 { store.record(next, after: first) }
        XCTAssertTrue(try store.flush())
        let saved = try Data(contentsOf: file)
        store.isPrivacyLocked = true
        XCTAssertEqual(store.learnedCount, 0)
        XCTAssertFalse(store.record(next, after: first))
        XCTAssertTrue(store.followUps(to: first).isEmpty, "not even Yap's own")
        store.refresh()
        XCTAssertEqual(store.learnedCount, 0, "not read either")
        XCTAssertFalse(try store.flush())
        XCTAssertEqual(try Data(contentsOf: file), saved)
        store.isPrivacyLocked = false
        store.refresh()
        XCTAssertEqual(try texts(store, after: "On my way").first, "Bring the dog")
    }

    /// Yap turned the lock on, or what is saved cannot be read, and nobody told the keyboard.
    func testALockThatOnlyTheDiskKnowsOf() throws {
        let store = makeStore(saved: true)
        let first = try message("On my way"), next = try message("Bring the dog")
        for _ in 0..<2 { store.record(next, after: first) }
        world.isUnlocked = false
        XCTAssertFalse(try store.flush())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(store.learnedCount, 0)
        XCTAssertFalse(store.record(next, after: first))
        XCTAssertTrue(store.followUps(to: first).isEmpty)
    }

    func testTheSharedStoreHasToSayThatTheLockIsOff() throws {
        let suite = "followups-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let store = shared.makeFollowUpStore()
        XCTAssertFalse(store.confirmsUnlocked(), "nothing was saved: as without Full Access")
        XCTAssertTrue(shared.saveSettings(YapSettings(privacyLockEnabled: false)))
        XCTAssertTrue(store.confirmsUnlocked())
        XCTAssertTrue(shared.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertFalse(store.confirmsUnlocked())
        XCTAssertTrue(shared.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertTrue(store.confirmsUnlocked())
        try Data("damaged".utf8).write(to: folder.appendingPathComponent(YapDrawerSharedFiles.settingsName))
        XCTAssertFalse(store.confirmsUnlocked())
    }

    // MARK: Kept

    func testItIsKeptAndPutTogetherWithAnotherProcess() throws {
        let store = makeStore(saved: true), other = makeStore(saved: true)
        let first = try message("The blue one")
        for _ in 0..<2 { store.record(try message("In a medium"), after: first) }
        for _ in 0..<2 { other.record(try message("With a bow"), after: first) }
        XCTAssertTrue(try store.flush())
        XCTAssertTrue(try other.flush())
        XCTAssertFalse(try other.flush(), "nothing new")
        let next = makeStore(saved: true)
        next.refresh()
        XCTAssertEqual(Set(try texts(next, after: "The blue one")), ["In a medium", "With a bow"])
        let text = try XCTUnwrap(String(data: Data(contentsOf: file), encoding: .utf8))
        XCTAssertFalse(text.contains("The blue one"), "the first is only a number")
    }

    func testAResetReachesAnotherProcess() throws {
        let store = makeStore(saved: true), other = makeStore(saved: true)
        let first = try message("The blue one"), next = try message("In a medium")
        for _ in 0..<2 { store.record(next, after: first) }
        try store.flush()
        other.refresh()
        XCTAssertEqual(other.learnedCount, 1)
        XCTAssertTrue(makeStore(saved: true).resetAllLearnedData())
        other.record(next, after: try message("Another"))
        _ = try other.flush()
        XCTAssertEqual(other.learnedCount, 0, "and it does not write it back")
        store.refresh()
        XCTAssertEqual(store.learnedCount, 0)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("medium"))
    }

    func testAResetWorksUnderPrivacyLock() throws {
        let store = makeStore(saved: true)
        for _ in 0..<2 { store.record(try message("In a medium"), after: try message("ok")) }
        try store.flush()
        store.isPrivacyLocked = true
        XCTAssertTrue(store.resetAllLearnedData())
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("medium"))
    }

    /// "Reset Keyboard Dictionary" while the file could not be written, and Privacy Lock on by the time
    /// it can: what is on the disk goes all the same.
    func testAResetThatCouldNotBeWrittenIsMadeUpForByTheNextFlush() throws {
        for isLocked in [false, true] {
            world.isUnlocked = true
            let store = makeStore(saved: true)
            store.fileLockTimeout = 0.05
            // The file is from the reset of the last time round.
            store.refresh()
            for _ in 0..<2 { store.record(try message("In a medium"), after: try message("ok")) }
            XCTAssertTrue(try store.flush())

            try YapLearningFileLock.withLock(for: file, and: [], timeout: 2, setUpFolder: { _ in }) {
                XCTAssertFalse(store.resetAllLearnedData(), "another process has the file")
                XCTAssertThrowsError(try store.flush(), "and has it still")
            }
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("medium"))
            if isLocked {
                world.isUnlocked = false
                store.isPrivacyLocked = true
            }
            XCTAssertTrue(try store.flush(), "with nothing else to save, locked: \(isLocked)")
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("medium"), "locked: \(isLocked)")
            XCTAssertFalse(try store.flush(), "once")
        }
    }

    /// What was learned after the reset is not lost with it.
    func testWhatIsLearnedAfterAResetThatWaitsIsKept() throws {
        let store = makeStore(saved: true)
        store.fileLockTimeout = 0.05
        for _ in 0..<2 { store.record(try message("In a medium"), after: try message("ok")) }
        try store.flush()
        try YapLearningFileLock.withLock(for: file, and: [], timeout: 2, setUpFolder: { _ in }) {
            XCTAssertFalse(store.resetAllLearnedData())
        }
        for _ in 0..<2 { store.record(try message("With a bow"), after: try message("ok")) }
        XCTAssertTrue(try store.flush())
        let saved = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(saved.contains("With a bow"))
        XCTAssertFalse(saved.contains("medium"))
    }

    func testADamagedOrLaterFile() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("no".utf8).write(to: file)
        let store = makeStore(saved: true)
        store.refresh()
        store.record(try message("In a medium"), after: try message("ok"))
        XCTAssertTrue(try store.flush(), "a damaged one is written over")
        try Data(#"{"version":9,"pairs":[]}"#.utf8).write(to: file)
        store.record(try message("In a medium"), after: try message("ok"))
        XCTAssertThrowsError(try store.flush(), "a later build's is left alone")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), #"{"version":9,"pairs":[]}"#)
    }

    private func word(_ number: Int) -> String {
        String(String(number).map { Character(UnicodeScalar(UInt8(97 + ($0.wholeNumberValue ?? 0)))) })
    }

    func testItStaysSmall() throws {
        let store = makeStore(saved: true)
        for number in 0..<1_000 {
            world.date += 60
            let text = "This is a message of the longest kind that is kept \(word(number))"
            store.record(try message(text), after: try message("Message \(word(number))"))
        }
        XCTAssertLessThanOrEqual(store.learnedCount, YapFollowUpStore.maximumPairs)
        XCTAssertGreaterThan(store.learnedCount, YapFollowUpStore.maximumPairs * 9 / 10)
        try store.flush()
        XCTAssertLessThan(try Data(contentsOf: file).count, 200_000)
    }

    /// Everything from the text that was sent to the chips, with as many pairs as there can be.
    func testAnAnswerTakesLessThanFiveMilliseconds() throws {
        let store = makeStore()
        for number in 0..<YapFollowUpStore.maximumPairs {
            store.record(try message("Then \(word(number))"), after: try message(number % 3 == 0 ? "On my way" : "Message \(word(number))"))
        }
        XCTAssertEqual(store.learnedCount, YapFollowUpStore.maximumPairs)
        let raw = "On my way, leaving now and be there soon"
        _ = store.followUps(to: try message(raw))
        var wall: [Double] = [], spent: [Double] = []
        for _ in 0..<400 {
            let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), startOfWork = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let found = store.followUps(to: YapFollowUpMessage(raw)!)
            spent.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startOfWork) / 1e6)
            wall.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6)
            XCTAssertFalse(found.isEmpty)
        }
        wall.sort()
        spent.sort()
        print(String(
            format: "FOLLOWUP_LATENCY wall p50 %.3f p95 %.3f ms, processor p50 %.3f p95 %.3f ms", wall[200], wall[380], spent[200], spent[380]
        ))
        // The processor's time: what else a busy Mac is doing says nothing of this.
        XCTAssertLessThan(spent[380], 5)
    }
}
