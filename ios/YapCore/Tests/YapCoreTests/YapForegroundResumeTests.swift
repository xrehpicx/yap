import XCTest
@testable import YapCore

/// Coming back to Yap: "if I leave the app and come back it seems to be frozen and does not
/// respond to anything".
///
/// What ran on the main thread as Yap came forward, and every time anything was saved, is
/// held in place here: nothing is taken over that Yap already has, a burst of store
/// notices is one reload, a microphone started off the main thread is only called running
/// when it still is and is taken down when it is not, and a polling wait ends when its
/// task is cancelled.
final class YapForegroundResumeTests: XCTestCase {
    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapForegroundResumeTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.resume.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: tempDir,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: tempDir)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private func turn(_ text: String, at offset: TimeInterval) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: "You",
            text: text,
            // With a fraction of a second, as `Date()` has and the stored JSON has not.
            timestamp: now.addingTimeInterval(offset + 0.4321),
            source: .ambient
        )
    }

    /// What the app model does with its timeline: holds it, and counts every time it is
    /// published. Each publication rebuilds Vibes, the library and the Ambient days.
    private struct Timeline {
        var turns: [YapTranscriptTurn] = []
        var history: [YapDictationItem] = []
        var bookmarks: [YapMomentBookmark] = []
        var publications = 0

        /// `YapAppModel.adoptStoredTimeline`.
        mutating func adopt(from store: YapSharedStore) {
            var published = 0
            YapStoredValue.adopt(store.loadTurns(), over: turns) { turns = $0; published += 1 }
            YapStoredValue.adopt(store.loadHistory(), over: history) { history = $0; published += 1 }
            YapStoredValue.adopt(store.loadBookmarks(), over: bookmarks) { bookmarks = $0; published += 1 }
            publications += published
        }
    }

    /// ios/YapCore/Tests/YapCoreTests/<this file> → ios
    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// An app source file without its comments. The app is compiled where no test target
    /// reaches, so what it does when Yap comes forward is read from the source.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(in code: String, from opening: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[start.lowerBound...index]) }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    private func count(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// What `YapAudioEngineHost` keeps on the audio queue, without the audio: an engine
    /// that is running or not, its tap, and the audio session. Only touched on the lane.
    private final class Engine: @unchecked Sendable {
        var isRunning = false
        var tapInstalled = false
        var sessionIsActive = false
        /// Starts that built the engine and started it.
        var broughtUp = 0
        /// Starts that found an engine running and took it at its word.
        var foundRunning = 0
        var log: [String] = []

        /// The next start stops half-way, with the audio session up and the engine not
        /// yet, says so on `reached`, and goes on when `held` is signalled.
        var holdsNextStart = false
        let reached = DispatchSemaphore(value: 0)
        let held = DispatchSemaphore(value: 0)

        /// `YapAudioEngineHost.startOnQueue`.
        func start() -> Bool {
            if isRunning, tapInstalled {
                foundRunning += 1
                log.append("found running")
                return true
            }
            sessionIsActive = true
            if holdsNextStart {
                holdsNextStart = false
                reached.signal()
                held.wait()
            }
            tapInstalled = true
            isRunning = true
            broughtUp += 1
            log.append("start")
            return true
        }

        /// `YapAudioEngineHost.takeDownOnQueue`.
        func takeDown(alwaysReleasesSession: Bool) {
            tapInstalled = false
            let wasRunning = isRunning
            isRunning = false
            if wasRunning || alwaysReleasesSession {
                sessionIsActive = false
            }
            log.append("take down")
        }
    }

    /// The part of `YapSpeechService` that asks for the engine, on the main actor.
    @MainActor
    private final class Microphone {
        enum Attempt: Equatable { case running, stopped, overtaken }

        struct State: Equatable {
            var isRunning: Bool
            var tapInstalled: Bool
            var sessionIsActive: Bool
            var broughtUp: Int
            var foundRunning: Int
            var log: [String]
        }

        let lane = YapEngineLane(label: "com.yap.tests.audio-engine")
        let engine = Engine()
        var ledger = YapEngineStartLedger()
        var lastStart: UInt64 = 0
        var isHot = false
        /// Starts that are on the lane.
        var asked = 0

        /// `YapSpeechService.startEngineOnce`.
        func startOnce() async -> Attempt {
            let ticket = ledger.begin()
            let lane = self.lane
            let engine = self.engine
            let result = await withCheckedContinuation { continuation in
                lane.start({ engine.start() }) { continuation.resume(returning: $0) }
                asked += 1
            }
            switch ledger.verdict(for: ticket) {
            case .stopped:
                return .stopped
            case .lost:
                lane.enqueue(unlessStartedAfter: result.order) {
                    engine.takeDown(alwaysReleasesSession: false)
                }
                return .overtaken
            case .stands:
                break
            }
            guard result.order > lastStart else { return .overtaken }
            lastStart = result.order
            isHot = result.outcome
            return .running
        }

        /// `YapSpeechService.engineWasLost`: an interruption began, media services were reset.
        func lost() {
            let engine = self.engine
            ledger.engineLost()
            lane.enqueue { engine.takeDown(alwaysReleasesSession: false) }
            isHot = false
        }

        /// `YapSpeechService.stopEngine`.
        func stop() {
            let engine = self.engine
            ledger.engineStopped()
            isHot = false
            lane.enqueue { engine.takeDown(alwaysReleasesSession: true) }
        }

        /// What the lane holds once everything asked of it so far has been done.
        func state() async -> State {
            let engine = self.engine
            return await lane.value {
                State(
                    isRunning: engine.isRunning,
                    tapInstalled: engine.tapInstalled,
                    sessionIsActive: engine.sessionIsActive,
                    broughtUp: engine.broughtUp,
                    foundRunning: engine.foundRunning,
                    log: engine.log
                )
            }
        }

        /// Returns once `count` starts are on the lane.
        func waitUntilAsked(_ count: Int) async {
            while asked < count {
                await Task.yield()
            }
        }
    }

    /// Waits for `semaphore` without holding the thread that is waiting.
    private func wait(for semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }

    // MARK: - Nothing Is Taken Over That Yap Already Has

    func testAdoptingWhatIsAlreadyHeldDoesNothing() {
        var adopted: [[Int]] = []
        XCTAssertFalse(YapStoredValue.adopt([1, 2, 3], over: [1, 2, 3]) { adopted.append($0) })
        XCTAssertTrue(adopted.isEmpty)

        XCTAssertTrue(YapStoredValue.adopt([1, 2, 3, 4], over: [1, 2, 3]) { adopted.append($0) })
        XCTAssertEqual(adopted, [[1, 2, 3, 4]])

        // Empty over empty is the launch of someone who has not used Yap yet.
        XCTAssertFalse(YapStoredValue.adopt([Int](), over: []) { adopted.append($0) })
        XCTAssertEqual(adopted.count, 1)
    }

    /// Yap comes forward ten times with nothing new in the shared container: not one
    /// publication, where there used to be thirty.
    func testComingForwardWithNothingNewPublishesNothing() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        store.saveTurns((0..<40).map { turn("Turn \($0)", at: TimeInterval($0) * 30) })
        store.saveHistory((0..<12).map {
            YapDictationItem(rawText: "raw \($0)", formattedText: "Formatted \($0).", createdAt: now)
        })
        store.appendBookmark(YapMomentBookmark(timestamp: now, source: .ambient))

        var timeline = Timeline()
        timeline.adopt(from: store)
        XCTAssertEqual(timeline.publications, 3, "the first read takes all three over")
        XCTAssertEqual(timeline.turns.count, 40)

        for _ in 0..<10 {
            timeline.adopt(from: store)
        }
        XCTAssertEqual(timeline.publications, 3, "what is stored is what Yap has: nothing is published again")
    }

    /// Only the part that changed is published. A dictation synced from the Mac does not
    /// rebuild what is made from the turns and the marks.
    func testOnlyWhatChangedIsPublished() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        store.saveTurns([turn("One", at: 0), turn("Two", at: 30)])
        var timeline = Timeline()
        timeline.adopt(from: store)
        XCTAssertEqual(timeline.publications, 1, "there were no dictations and no marks to take over")

        store.appendDictation(YapDictationItem(rawText: "from the mac", formattedText: "From the Mac."))
        let turnsBefore = timeline.turns
        timeline.adopt(from: store)
        XCTAssertEqual(timeline.publications, 2)
        XCTAssertEqual(timeline.history.count, 1)
        XCTAssertEqual(timeline.turns, turnsBefore)
    }

    /// A turn Yap records itself is saved and read back, and the notice of that save comes
    /// back to Yap a moment later. What Yap holds by then is what is stored, so the notice
    /// costs a read and publishes nothing: the stored turn has lost its fraction of a
    /// second, and Yap holds the stored one.
    func testTheEchoOfYapsOwnSavePublishesNothing() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        var timeline = Timeline()

        let said = turn("Said just now", at: 0)
        // `YapAppModel.recordTurn`.
        store.appendTurn(said)
        timeline.turns = store.loadTurns()
        timeline.publications += 1
        XCTAssertNotEqual(timeline.turns.first?.timestamp, said.timestamp, "stored to the second")

        // `storeUpdated`, delivered back to the app that posted it.
        timeline.adopt(from: store)
        XCTAssertEqual(timeline.publications, 1)
    }

    // MARK: - A Burst Of Notices Is One Reload

    func testABurstOfNoticesSchedulesOneReload() {
        let burst = YapBurstCoalescer()
        var scheduled = 0
        for _ in 0..<10 where burst.note() {
            scheduled += 1
        }
        XCTAssertEqual(scheduled, 1, "ten notices before the reload began are one reload")

        // The reload begins: it reads the store from here on.
        burst.begin()
        XCTAssertTrue(burst.note(), "a notice after the reload began may be about something it read past")
        XCTAssertFalse(burst.note())
        burst.begin()
        XCTAssertTrue(burst.note())
    }

    /// The whole of it, as the app model does it: ten saves post ten notices, the main
    /// actor gets to them afterwards, and the store is read once. A save made after that
    /// is read as well.
    @MainActor
    func testTenNoticesAtOnceAreReadOnceAndNothingIsLeftUnread() async {
        let burst = YapBurstCoalescer()
        var reloads = 0
        var stored = 0
        var seen = 0
        var pending: [Task<Void, Never>] = []

        func notice() {
            guard burst.note() else { return }
            pending.append(Task { @MainActor in
                burst.begin()
                reloads += 1
                seen = stored
            })
        }

        for _ in 0..<10 {
            stored += 1
            notice()
        }
        for task in pending { await task.value }
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(seen, 10, "the one reload saw the last save")

        stored += 1
        notice()
        for task in pending { await task.value }
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(seen, 11)
    }

    func testNoticesFromManyThreadsNeverScheduleTwoReloadsAtOnce() {
        let burst = YapBurstCoalescer()
        let lock = NSLock()
        var scheduled = 0
        DispatchQueue.concurrentPerform(iterations: 400) { _ in
            if burst.note() {
                lock.withLock { scheduled += 1 }
            }
        }
        XCTAssertEqual(scheduled, 1)
    }

    // MARK: - A Microphone Started Off The Main Thread

    func testAStartNothingHappenedToStands() {
        let ledger = YapEngineStartLedger()
        let ticket = ledger.begin()
        XCTAssertEqual(ledger.verdict(for: ticket), .stands)
    }

    /// The dictation was cancelled, or the bridge switched off, while the audio session
    /// was coming up. The stop is queued behind the start: nobody is told the engine runs.
    func testAStartTheEngineWasLetGoOfDuringIsStopped() {
        var ledger = YapEngineStartLedger()
        let ticket = ledger.begin()
        ledger.engineStopped()
        XCTAssertEqual(ledger.verdict(for: ticket), .stopped)

        // The start asked for after the stop is a new one, and stands.
        let next = ledger.begin()
        XCTAssertEqual(ledger.verdict(for: next), .stands)
        XCTAssertEqual(ledger.verdict(for: ticket), .stopped, "the earlier one stays stopped")
    }

    /// A call began while the engine was starting. The start may have gone through; the
    /// engine is not called running until it has been looked at again.
    func testAStartTheMicrophoneWasTakenDuringIsLost() {
        var ledger = YapEngineStartLedger()
        let ticket = ledger.begin()
        ledger.engineLost()
        XCTAssertEqual(ledger.verdict(for: ticket), .lost)
        XCTAssertEqual(ledger.verdict(for: ledger.begin()), .stands)
    }

    func testBeingLetGoOfCountsBeforeBeingTakenAway() {
        var ledger = YapEngineStartLedger()
        let ticket = ledger.begin()
        ledger.engineLost()
        ledger.engineStopped()
        XCTAssertEqual(ledger.verdict(for: ticket), .stopped, "an engine nobody wants is not looked at again")
    }

    /// Yap comes forward while a start is already on its way (the keyboard's link and the
    /// scene becoming active arrive together): both starts stand, and neither undoes the
    /// other.
    func testTwoStartsAtOnceBothStand() {
        let ledger = YapEngineStartLedger()
        let first = ledger.begin()
        let second = ledger.begin()
        XCTAssertEqual(ledger.verdict(for: first), .stands)
        XCTAssertEqual(ledger.verdict(for: second), .stands)
    }

    // MARK: - A Microphone Taken While It Was Starting

    /// A call begins while the engine is starting: the audio session is up and the engine
    /// is on its way. The start goes through and says "running". Nobody takes that at its
    /// word, so nobody would ever stop that engine either: it is taken down behind the
    /// start, tap and audio session with it, and the next start builds a new one instead
    /// of finding one running that nobody answered for.
    @MainActor
    func testAMicrophoneTakenMidStartIsTakenDownBehindTheStart() async {
        let mic = Microphone()
        mic.engine.holdsNextStart = true
        let start = Task { @MainActor in await mic.startOnce() }
        await wait(for: mic.engine.reached)

        // The interruption arrives now, with the start half done on the audio queue.
        mic.lost()
        mic.engine.held.signal()

        let attempt = await start.value
        XCTAssertEqual(attempt, .overtaken, "the start went through, and is not taken at its word")
        XCTAssertFalse(mic.isHot)
        var state = await mic.state()
        XCTAssertEqual(Array(state.log.prefix(2)), ["start", "take down"], "the teardown was queued behind the start")
        XCTAssertFalse(state.isRunning, "an engine nobody answers for is left running")
        XCTAssertFalse(state.tapInstalled)
        XCTAssertFalse(state.sessionIsActive)

        // The next start: a new engine, not the one that was left.
        let next = await mic.startOnce()
        XCTAssertEqual(next, .running)
        XCTAssertTrue(mic.isHot)
        state = await mic.state()
        XCTAssertEqual(state.foundRunning, 0, "a stale engine was taken at its word")
        XCTAssertEqual(state.broughtUp, 2)
        XCTAssertTrue(state.isRunning)
        XCTAssertTrue(state.tapInstalled)
    }

    /// The same, a moment earlier: the start has been asked for and has not begun, because
    /// the audio queue is busy. The teardown is behind it all the same. (It was not when
    /// the start reached the queue from a task of its own: the teardown could get there
    /// first, and the engine came up after it.)
    @MainActor
    func testAMicrophoneTakenBeforeTheStartBeganIsTakenDownBehindItToo() async {
        let mic = Microphone()
        let busy = DispatchSemaphore(value: 0)
        mic.lane.enqueue { busy.wait() }

        let start = Task { @MainActor in await mic.startOnce() }
        await mic.waitUntilAsked(1)
        mic.lost()
        busy.signal()

        let attempt = await start.value
        XCTAssertEqual(attempt, .overtaken)
        let state = await mic.state()
        XCTAssertEqual(Array(state.log.prefix(2)), ["start", "take down"])
        XCTAssertFalse(state.isRunning)
        XCTAssertFalse(state.tapInstalled)
        XCTAssertFalse(state.sessionIsActive)
        XCTAssertFalse(mic.isHot)
    }

    /// The call is over before the first start has answered, and the engine is asked for
    /// again. The first start cleans up after itself when it comes back, and that leaves
    /// the second one's engine alone.
    @MainActor
    func testAStartThatWasOvertakenDoesNotTakeDownTheOneAfterIt() async {
        let mic = Microphone()
        mic.engine.holdsNextStart = true
        let first = Task { @MainActor in await mic.startOnce() }
        await wait(for: mic.engine.reached)
        mic.lost()
        let second = Task { @MainActor in await mic.startOnce() }
        await mic.waitUntilAsked(2)
        mic.engine.held.signal()

        let firstAttempt = await first.value
        let secondAttempt = await second.value
        XCTAssertEqual(firstAttempt, .overtaken)
        XCTAssertEqual(secondAttempt, .running)
        XCTAssertTrue(mic.isHot)

        let state = await mic.state()
        XCTAssertEqual(state.log, ["start", "take down", "start"], "the first start's engine went, the second's stayed")
        XCTAssertEqual(state.foundRunning, 0)
        XCTAssertTrue(state.isRunning)
        XCTAssertTrue(state.tapInstalled)
        XCTAssertTrue(state.sessionIsActive)
    }

    /// The bridge is switched off while the engine is starting: the stop is behind the
    /// start, and takes down what it brought up.
    @MainActor
    func testAnEngineLetGoOfMidStartIsTakenDownBehindTheStart() async {
        let mic = Microphone()
        mic.engine.holdsNextStart = true
        let start = Task { @MainActor in await mic.startOnce() }
        await wait(for: mic.engine.reached)
        mic.stop()
        mic.engine.held.signal()

        let attempt = await start.value
        XCTAssertEqual(attempt, .stopped)
        let state = await mic.state()
        XCTAssertEqual(state.log, ["start", "take down"])
        XCTAssertFalse(state.isRunning)
        XCTAssertFalse(state.sessionIsActive)
        XCTAssertFalse(mic.isHot)
    }

    /// Cleaning up after a start is for that start only: it is skipped once a later start
    /// has been made.
    func testCleaningUpAfterAStartIsSkippedOnceALaterStartWasMade() async {
        final class Notes: @unchecked Sendable {
            var lines: [String] = []
        }
        let lane = YapEngineLane(label: "com.yap.tests.audio-engine.order")
        let notes = Notes()
        func start(_ name: String) async -> YapEngineLane.Start<String> {
            await withCheckedContinuation { continuation in
                lane.start({ name }) { continuation.resume(returning: $0) }
            }
        }

        let first = await start("first")
        XCTAssertEqual(first.order, 1)
        XCTAssertEqual(first.outcome, "first")
        lane.enqueue(unlessStartedAfter: first.order) { notes.lines.append("after the first") }

        let second = await start("second")
        XCTAssertEqual(second.order, 2)
        lane.enqueue(unlessStartedAfter: first.order) { notes.lines.append("after the first, too late") }
        lane.enqueue(unlessStartedAfter: second.order) { notes.lines.append("after the second") }

        let lines = await lane.value { notes.lines }
        XCTAssertEqual(lines, ["after the first", "after the second"])
    }

    /// What is asked of the engine in one stretch is done in that order, however busy the
    /// queue is when it is asked.
    func testWhatIsAskedOfTheEngineIsDoneInTheOrderItWasAskedIn() async {
        final class Notes: @unchecked Sendable {
            var lines: [String] = []
        }
        let lane = YapEngineLane(label: "com.yap.tests.audio-engine.busy")
        let notes = Notes()
        let busy = DispatchSemaphore(value: 0)
        lane.enqueue { busy.wait() }
        for round in 0..<20 {
            lane.start({ notes.lines.append("start \(round)") }, answer: { _ in })
            lane.enqueue { notes.lines.append("take down \(round)") }
        }
        busy.signal()
        let lines = await lane.value { notes.lines }
        XCTAssertEqual(lines, (0..<20).flatMap { ["start \($0)", "take down \($0)"] })
    }

    // MARK: - A Polling Wait Ends When Its Task Is Cancelled

    func testAPauseLastsAsLongAsItSays() async {
        let began = Date()
        let passed = await YapPolling.pause(0.05)
        XCTAssertTrue(passed)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), 0.045)
    }

    /// Cancelled before it waits, as an intent's task is when iOS gives up on it: the
    /// pause says so, and does not wait.
    func testAPauseInACancelledTaskSaysSoAtOnce() async {
        let task = Task { () -> (Bool, TimeInterval) in
            withUnsafeCurrentTask { $0?.cancel() }
            let began = Date()
            let passed = await YapPolling.pause(30)
            return (passed, Date().timeIntervalSince(began))
        }
        let (passed, waited) = await task.value
        XCTAssertFalse(passed)
        XCTAssertLessThan(waited, 10, "waited \(waited) s of 30")
    }

    /// Cancelled while it waits: it ends there, not 30 seconds later.
    func testAPauseCancelledWhileItWaitsEndsThen() async {
        let task = Task { () -> (Bool, TimeInterval) in
            let began = Date()
            let passed = await YapPolling.pause(30)
            return (passed, Date().timeIntervalSince(began))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let (passed, waited) = await task.value
        XCTAssertFalse(passed)
        XCTAssertLessThan(waited, 10, "waited \(waited) s of 30")
    }

    /// A loop as the app writes them, in a task that has been cancelled: one turn, and it
    /// is over. With `try? await Task.sleep` it went round tens of thousands of times a
    /// second until its deadline, five seconds away here.
    func testACancelledPollingLoopEndsOnItsFirstTurn() async {
        let task = Task { () -> (Int, TimeInterval) in
            withUnsafeCurrentTask { $0?.cancel() }
            let began = Date()
            let deadline = began.addingTimeInterval(5)
            var turns = 0
            while Date() < deadline {
                turns += 1
                guard await YapPolling.pause(0.02) else { break }
            }
            return (turns, Date().timeIntervalSince(began))
        }
        let (turns, waited) = await task.value
        XCTAssertEqual(turns, 1, "no turn after the one that found the task cancelled")
        XCTAssertLessThan(waited, 2, "did not wait for its deadline: \(waited) s of 5")
    }

    /// A loop with no deadline, as a pull-to-refresh waits for the Vibes request that is
    /// under way: it keeps its pace while it runs, and is over when its task is
    /// cancelled. It used to go on for as long as the request did, without a pause.
    func testAPollingLoopWithNoDeadlineEndsWhenItsTaskIsCancelled() async {
        let task = Task { () -> (Int, TimeInterval) in
            let began = Date()
            var turns = 0
            while true {
                turns += 1
                guard await YapPolling.pause(0.01) else { break }
            }
            return (turns, Date().timeIntervalSince(began))
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()
        let (turns, ran) = await task.value
        XCTAssertGreaterThanOrEqual(turns, 1)
        // Every turn but the last waited its 10 ms out. (One over, for the clocks.)
        XCTAssertLessThanOrEqual(turns - 1, Int(ran / 0.01) + 1, "\(turns) turns in \(ran) s")
    }

    /// The wait an App Intent does for a dictation to be delivered, in a task that has
    /// been cancelled: it asks once, and is back. It used to ask `isPending` thousands of
    /// times on the main actor, until `cap` was over.
    @MainActor
    func testTheDeliveryWaitEndsAtOnceWhenItsTaskIsCancelled() async {
        var polls = 0
        let began = Date()
        let task = Task { @MainActor () -> YapIslandDeliveryWait.Outcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await YapIslandDeliveryWait.run(cap: 5, poll: 0.02) {
                polls += 1
                return true
            }
        }
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled, "still pending: neither delivered nor timed out")
        XCTAssertEqual(polls, 1, "asked again after its task was cancelled")
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "did not wait for its cap of 5 s")
    }

    /// A delivery that is already done is done, whatever became of the task that asks.
    @MainActor
    func testADeliveryThatIsDoneIsDeliveredInACancelledTaskToo() async {
        let task = Task { @MainActor () -> YapIslandDeliveryWait.Outcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await YapIslandDeliveryWait.run(cap: 5, poll: 0.01) { false }
        }
        let outcome = await task.value
        XCTAssertEqual(outcome, .delivered)
    }

    /// As `awaitIslandDelivery` does it: the intent's wait is cancelled and returns, and a
    /// task of Yap's own waits the rest out. The dictation is delivered, or given up on
    /// when the time is over; it is not dropped with the intent.
    @MainActor
    func testACancelledWaitIsSeenThroughByATaskOfItsOwn() async {
        var left = 4
        let intent = Task { @MainActor () -> YapIslandDeliveryWait.Outcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await YapIslandDeliveryWait.run(cap: 5, poll: 0.01) { left > 0 }
        }
        let cancelled = await intent.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertEqual(left, 4)

        let watch = Task { @MainActor () -> YapIslandDeliveryWait.Outcome in
            await YapIslandDeliveryWait.run(cap: 5, poll: 0.01) {
                left -= 1
                return left > 0
            }
        }
        let delivered = await watch.value
        XCTAssertEqual(delivered, .delivered)

        // One that never comes in is given up on when what was left of the time is over.
        let stalled = Task { @MainActor () -> YapIslandDeliveryWait.Outcome in
            await YapIslandDeliveryWait.run(cap: 0.1, poll: 0.01) { true }
        }
        let timedOut = await stalled.value
        XCTAssertEqual(timedOut, .timedOut)
    }

    // MARK: - The App, As It Is Written

    /// Coming forward reads the store and asks for the microphone back, and waits for
    /// neither the audio session nor the engine.
    func testComingForwardDoesNotWaitForTheMicrophone() throws {
        let model = try code("Yap/Services/YapDictationBridge.swift")
        let active = block(in: model, from: "func sceneDidBecomeActive() {")
        XCTAssertTrue(active.contains("reloadFromStore()"))
        XCTAssertTrue(active.contains("reviveMicrophoneIfLost()"))
        XCTAssertFalse(active.contains("speechService.reviveEngineIfNeeded()"), "the engine is not started in the scene's turn")
        XCTAssertFalse(active.contains("speechService.interruptionEnded("))

        let revive = block(in: model, from: "private func reviveMicrophoneIfLost() {")
        XCTAssertTrue(revive.contains("guard !isRevivingMicrophone else { return }"), "one at a time")
        XCTAssertTrue(revive.contains("await self.speechService.interruptionEnded(systemAllowsResume: true)"))
        XCTAssertTrue(revive.contains("await self.speechService.reviveEngineIfNeeded()"))

        let speech = try code("Yap/Services/YapSpeechService.swift")
        XCTAssertTrue(speech.contains("func reviveEngineIfNeeded() async -> Bool {"))
        XCTAssertTrue(speech.contains("func interruptionEnded(systemAllowsResume: Bool) async -> Bool {"))
    }

    /// Everything that waits on the audio hardware is asked for on the audio queue: the
    /// session is activated and let go of, and the engine made, started and stopped, in
    /// `YapAudioEngineHost` and nowhere else.
    func testTheAudioSessionAndTheEngineAreOnlyTouchedOnTheAudioQueue() throws {
        let speech = try code("Yap/Services/YapSpeechService.swift")
        let host = block(in: speech, from: "private final class YapAudioEngineHost: @unchecked Sendable {")
        let service = speech.replacingOccurrences(of: host, with: "")
        XCTAssertNotEqual(service, speech)

        for call in ["setActive(", "setCategory(", "AVAudioEngine()", ".inputNode", "AVAudioSinkNode(", "engine.detach("] {
            XCTAssertGreaterThanOrEqual(count(of: call, in: host), 1, call)
            XCTAssertEqual(count(of: call, in: service), 0, "\(call) outside the audio queue")
        }
        XCTAssertEqual(count(of: "engine.start()", in: host), 1)
        XCTAssertEqual(count(of: "engine.stop()", in: host), 2, "let go of, and replaced")

        // The engine is started in one place, and every way to it goes through the queue.
        let start = block(in: host, from: "func start(box: YapCaptureBox, ambient: YapAmbientCaptureBox, answer: @escaping (StartResult) -> Void) {")
        XCTAssertTrue(start.contains("lane.start({ self.startOnQueue(box: box, ambient: ambient) }, answer: answer)"))
        XCTAssertEqual(count(of: "self.startOnQueue(", in: host), 1)
        let stop = block(in: host, from: "func stop() {")
        XCTAssertTrue(stop.contains("lane.enqueue {"))
        XCTAssertTrue(stop.contains("self.takeDownOnQueue(releasesSession: .always)"))

        // A start reports back to the main actor, where its ticket says what it is worth.
        let once = block(in: service, from: "private func startEngineOnce() async -> EngineAttempt {")
        XCTAssertTrue(once.contains("let ticket = engineStarts.begin()"))
        XCTAssertTrue(once.contains("switch engineStarts.verdict(for: ticket) {"))
        XCTAssertTrue(block(in: service, from: "private func stopEngine() {").contains("engineStarts.engineStopped()"))
        XCTAssertTrue(block(in: service, from: "private func engineWasLost() {").contains("engineStarts.engineLost()"))
    }

    /// What `Microphone` and `Engine` above stand in for, as the app has it. A microphone
    /// that iOS takes is not only written off (`engineLost`): what is there of the engine,
    /// and what a start that is under way brings up, is taken down, on the audio queue
    /// and behind that start.
    func testALostMicrophoneIsTakenDownOnTheAudioQueueBehindEveryStart() throws {
        let speech = try code("Yap/Services/YapSpeechService.swift")
        let host = block(in: speech, from: "private final class YapAudioEngineHost: @unchecked Sendable {")
        let service = speech.replacingOccurrences(of: host, with: "")

        let lost = block(in: service, from: "private func engineWasLost() {")
        XCTAssertTrue(lost.contains("engineStarts.engineLost()"))
        XCTAssertTrue(lost.contains("engineHost.takeDownAfterLoss()"), "the engine is written off and left as it is")
        let stopped = block(in: service, from: "private func stopEngine() {")
        XCTAssertTrue(stopped.contains("engineHost.stop()"))

        // A start is on the audio queue before the main actor's turn is over. As an
        // `async` call it left the main actor first, and a teardown asked for in the
        // meantime could be ahead of it on the queue.
        let once = block(in: service, from: "private func startEngineOnce() async -> EngineAttempt {")
        XCTAssertTrue(once.contains("await withCheckedContinuation { continuation in"))
        XCTAssertTrue(once.contains("engineHost.start(box: box, ambient: ambientBox) { result in"))
        XCTAssertFalse(once.contains("await engineHost.start("))
        // And a start that finds the microphone was taken cleans up after itself.
        XCTAssertTrue(once.contains("engineHost.takeDownAfterLoss(duringStart: result.order)"))
        XCTAssertEqual(count(of: "engineHost.takeDownAfterLoss(", in: service), 2)

        // Nothing that changes the engine is `async` in the host: only the one question.
        XCTAssertEqual(count(of: ") async ", in: host), 1)
        XCTAssertTrue(host.contains("func hasStopped(after source: ObjectIdentifier?) async -> Bool {"))
        XCTAssertFalse(host.contains("DispatchQueue("), "a queue of its own, beside the lane")
        XCTAssertFalse(host.contains("queue.async"))

        let afterLoss = block(in: host, from: "func takeDownAfterLoss() {")
        XCTAssertTrue(afterLoss.contains("lane.enqueue {"))
        XCTAssertTrue(afterLoss.contains("self.takeDownOnQueue(releasesSession: .ifEngineWasRunning)"))
        let afterStart = block(in: host, from: "func takeDownAfterLoss(duringStart order: UInt64) {")
        XCTAssertTrue(afterStart.contains("lane.enqueue(unlessStartedAfter: order) {"))

        // Taken down means the engine, the sink and the audio session.
        let takeDown = block(in: host, from: "private func takeDownOnQueue(releasesSession: SessionRelease) {")
        XCTAssertTrue(takeDown.contains("removeSink()"))
        let removal = block(in: host, from: "private func removeSink() {")
        XCTAssertTrue(removal.contains("engine.detach(sink)"))
        XCTAssertTrue(removal.contains("self.sink = nil"))
        XCTAssertTrue(takeDown.contains("engine.stop()"))
        XCTAssertTrue(takeDown.contains("guard wasRunning || releasesSession == .always else { return }"))
        XCTAssertTrue(takeDown.contains("setActive(false, options: .notifyOthersOnDeactivation)"))
    }

    /// A background task is handed back before its expiration handler returns, and every
    /// one of them has such a handler: one that is still open when the time is up gets
    /// Yap ended, and what the user comes back to is a Yap that starts from nothing.
    func testEveryBackgroundTaskIsHandedBackWhenItsTimeIsUp() throws {
        let services = ["YapDictationBridge", "YapSyncManager", "YapVisualMediaSync", "YapBackgroundTaskManager"]
        var begun = 0
        for name in services {
            let source = try code("Yap/Services/\(name).swift")
            var rest = Substring(source)
            while let call = rest.range(of: "beginBackgroundTask(withName: ") {
                begun += 1
                let after = rest[call.upperBound...]
                let line = after.prefix { $0 != "\n" }
                XCTAssertTrue(line.hasSuffix("{") || line.hasSuffix("in"), "\(name): no expiration handler: \(line)")
                let handler = block(in: String(after), from: "{")
                XCTAssertFalse(handler.contains("Task {"), "\(name): ended in a task of its own, after the handler returned")
                XCTAssertTrue(handler.contains("end()") || handler.contains("releaseIslandBackgroundTime()"), name)
                rest = after
            }
        }
        XCTAssertEqual(begun, 3, "the dictation's result, a job's grace period, and `YapBackgroundHold`")

        // A sync, a photo upload and a photo take-back hold their background time through the one that does.
        XCTAssertTrue(try code("Yap/Services/YapSyncManager.swift").contains("YapBackgroundHold(name: \"YapSync\")"))
        XCTAssertTrue(try code("Yap/Services/YapVisualMediaSync.swift").contains("YapBackgroundHold(name: \"YapMediaSync\")"))
        XCTAssertTrue(try code("Yap/Services/YapVisualMediaSync.swift").contains("YapBackgroundHold(name: \"YapMediaDelete\")"))
    }

    /// Every wait that polls ends when its task is cancelled: none of them drops what the
    /// pause says, and none sleeps in a way that a cancelled task does not.
    func testEveryPollingWaitEndsWhenItsTaskIsCancelled() throws {
        let model = try code("Yap/Services/YapDictationBridge.swift")
        let islandStart = block(in: model, from: "func startIslandDictation(autoStops: Bool = true) async -> YapIslandStartGate.StartResult {")
        XCTAssertTrue(islandStart.contains("guard await YapPolling.pause(0.04) else { break }"))
        let insert = block(in: model, from: "private func insertThroughKeyboard(_ item: YapDictationItem, documentID: String) async -> Bool {")
        XCTAssertTrue(insert.contains("guard await YapPolling.pause(0.03) else { break }"))
        XCTAssertFalse(insert.contains("try? await Task.sleep"))

        // A pull-to-refresh that waits for the Vibes request already under way. It has
        // no deadline: cancelled, it must not go on to make a request of its own.
        let sync = try code("Yap/Services/YapSyncManager.swift")
        let vibes = block(in: sync, from: "while isFetchingVibes {")
        XCTAssertTrue(vibes.contains("guard await YapPolling.pause(0.12) else { return }"))

        let intents = try code("Shared/YapLiveActivityAttributes.swift")
        XCTAssertEqual(count(of: "guard await YapPolling.pause(0.025) else { break }", in: intents), 2)
        XCTAssertFalse(intents.contains("try? await Task.sleep"))

        let safety = try code("YapCore/Sources/YapCore/YapControlSafety.swift")
        let wait = block(in: safety, from: "public enum YapIslandDeliveryWait {")
        XCTAssertTrue(wait.contains("guard await YapPolling.pause(max(0.001, poll)) else {"))
        XCTAssertTrue(wait.contains("return .cancelled"))
        XCTAssertFalse(wait.contains("Task.sleep"))

        // Seven of them, and what the pause says is looked at every time.
        var pauses = 0
        for source in [model, sync, intents, safety] {
            XCTAssertEqual(
                count(of: "YapPolling.pause(", in: source),
                count(of: "guard await YapPolling.pause(", in: source)
            )
            pauses += count(of: "guard await YapPolling.pause(", in: source)
        }
        XCTAssertEqual(pauses, 7)

        // The pause itself: no task of its own to sleep in when the caller's is cancelled.
        let polling = block(in: try code("YapCore/Sources/YapCore/YapForegroundResume.swift"), from: "public enum YapPolling {")
        XCTAssertTrue(polling.contains("public static func pause(_ seconds: TimeInterval) async -> Bool {"))
        XCTAssertTrue(polling.contains("guard !Task.isCancelled else { return false }"))
        XCTAssertFalse(polling.contains("Task.detached"))
        XCTAssertFalse(polling.contains("Task {"))

        // A cancelled intent leaves the delivery to a task of Yap's own.
        let awaited = block(in: model, from: "func awaitIslandDelivery() async {")
        XCTAssertTrue(awaited.contains("case .cancelled:"))
        XCTAssertTrue(awaited.contains("watchIslandDeliveryToItsEnd(since: startedAt)"))
        let watch = block(in: model, from: "private func watchIslandDeliveryToItsEnd(since startedAt: Date) {")
        XCTAssertTrue(watch.contains("Task { @MainActor [weak self] in"))
        XCTAssertTrue(watch.contains("self.abandonStalledIslandDelivery()"))
    }
}
