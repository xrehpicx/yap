import Foundation
import XCTest
@testable import YapCore

/// What happens to a translation when something changes while it waits: for its pack to be looked
/// up, for its turn, for a session or for its words.
@MainActor
final class YapOfflineTranslationRaceTests: XCTestCase {
    /// Holds whoever comes until it is opened. Takes no notice of being cancelled, as the system's
    /// translation service does not.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var held: [CheckedContinuation<Void, Never>] = []
        private var arrivals = 0
        var arrived: Int { lock.withLock { arrivals } }

        func pass() async {
            await withCheckedContinuation { continuation in
                let goesOn = lock.withLock {
                    arrivals += 1
                    if !isOpen { held.append(continuation) }
                    return isOpen
                }
                if goesOn { continuation.resume() }
            }
        }

        func open() {
            let all = lock.withLock {
                isOpen = true
                defer { held = [] }
                return held
            }
            all.forEach { $0.resume() }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var isSet: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private final class Translator: YapOfflineTranslating, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        let gate: Gate?
        var requests: [String] { lock.withLock { asked } }

        init(gate: Gate? = nil) { self.gate = gate }

        func translate(_ request: YapTranslationRequest, while isWanted: @escaping @Sendable () -> Bool) async throws -> String {
            lock.withLock { asked.append(request.text) }
            await gate?.pass()
            return "[\(request.target.tag)] \(request.text)"
        }
    }

    private let hindi = YapTranslationLanguage("hi")!
    private let spanish = YapTranslationLanguage("es")!
    private let hello = "नमस्ते, आज आप कैसे हैं?"

    private func until(_ what: String, _ isTrue: () -> Bool) async {
        let end = Date().addingTimeInterval(20)
        while !isTrue() {
            guard Date() < end else { return XCTFail("Never happened: \(what)") }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func turn(_ text: String? = nil) -> YapTranscriptTurn { YapTranscriptTurn(speaker: "Priya", text: text ?? hello) }

    private func board(_ translator: Translator, limit: TimeInterval = 10) -> YapSubtitleBoard {
        let engine = YapOfflineTranslationEngine(translator: translator, privacyLockEnabled: false)
        engine.setInstalledPacks(tags: ["en", "hi", "es"])
        let board = YapSubtitleBoard(engine: engine, settings: .init(isEnabled: true, target: .english), limit: limit)
        board.status = { _, _ in .installed }
        return board
    }

    /// Everything that takes back the leave to make a line, and what puts it back as it was: on
    /// again, or unlocked, before the wait is over.
    private var endings: [(String, @MainActor (YapSubtitleBoard, YapTranscriptTurn) -> Void)] {
        [
            ("deleted", { $0.forget(turns: [$1.id]) }),
            ("cleared", { board, _ in board.clear() }),
            ("off", { board, _ in board.settings.isEnabled = false }),
            ("off and on", { board, _ in board.settings.isEnabled = false; board.settings.isEnabled = true }),
            ("another language", { [spanish] board, _ in board.settings.target = spanish }),
            ("locked", { board, _ in board.setPrivacyLocked(true) }),
            ("locked and unlocked", { board, _ in board.setPrivacyLocked(true); board.setPrivacyLocked(false) })
        ]
    }

    // MARK: - Subtitles

    func testSubtitleTranslationIsNotStartedWhenItEndedDuringThePackCheck() async {
        for (name, end) in endings {
            for answer in [YapTranslationPackStatus.installed, .downloadable] {
                let translator = Translator(), gate = Gate(), said = turn()
                let board = board(translator)
                board.status = { _, _ in await gate.pass(); return answer }
                let making = Task { await board.makeLine(for: said) }
                await until("the pack is asked about") { gate.arrived == 1 }
                end(board, said)
                gate.open()
                await making.value
                XCTAssertEqual(translator.requests, [], "\(name): a new request")
                XCTAssertNil(board.line(for: said), name)
                XCTAssertNil(board.engine.subtitle(for: said), name)
                XCTAssertEqual(board.engine.cachedCount, 0, name)
            }
        }
    }

    func testSubtitleTranslationIsNotKeptWhenItEndedWhileBeingMade() async {
        for (name, end) in endings {
            let gate = Gate(), said = turn()
            let translator = Translator(gate: gate)
            let board = board(translator)
            let making = Task { await board.makeLine(for: said) }
            await until("the translation is under way") { gate.arrived == 1 }
            end(board, said)
            gate.open()
            await making.value
            XCTAssertNil(board.line(for: said), name)
            XCTAssertNil(board.engine.subtitle(for: said), name)
            XCTAssertEqual(board.engine.cachedCount, 0, name)
        }
    }

    func testSubtitleTranslationThatWaitsBehindAnotherEndsWithItsTurn() async {
        for (name, end) in endings {
            let gate = Gate(), first = turn("Mañana por la mañana tenemos una reunión."), said = turn()
            let translator = Translator(gate: gate)
            let board = board(translator)
            let making = Task { await board.makeLine(for: first) }
            await until("the first is under way") { gate.arrived == 1 }
            let behind = Task { await board.makeLine(for: said) }
            // It runs up to its place in the line before this goes on.
            for _ in 0..<20 { await Task.yield() }
            end(board, said)
            gate.open()
            await making.value
            await behind.value
            XCTAssertEqual(translator.requests, [first.text], name)
            XCTAssertNil(board.line(for: said), name)
        }
    }

    func testADeletedTurnStillOnScreenGetsNoSubtitleTranslation() async {
        let translator = Translator(), said = turn(), other = turn()
        let board = board(translator)
        await board.makeLine(for: said)
        board.forget(turns: [said.id])
        await board.makeLine(for: said)
        XCTAssertNil(board.line(for: said))
        XCTAssertEqual(translator.requests.count, 1)
        await board.makeLine(for: other)
        XCTAssertNotNil(board.line(for: other), "Only that turn")
    }

    func testTheEngineTakesNoStaleSubtitlePass() async throws {
        let translator = Translator(), said = turn()
        let engine = board(translator).engine
        let endings: [(YapOfflineTranslationEngine) -> Void] = [
            { $0.clear() }, { $0.removeSubtitle(turnID: said.id) }, { $0.setSubtitlesEnabled(false) },
            { $0.setPrivacyLock(true) }
        ]
        for end in endings {
            let pass = try XCTUnwrap(engine.beginSubtitle(for: said, from: hindi, to: .english))
            XCTAssertTrue(engine.isCurrent(pass))
            XCTAssertEqual(engine.attachingCount, 1)
            end(engine)
            XCTAssertEqual(engine.attachingCount, 0, "Global wipes and turn removal clear attaching plaintext")
            engine.setPrivacyLock(false)
            engine.setSubtitlesEnabled(true)
            XCTAssertFalse(engine.isCurrent(pass))
            guard case .failure(.superseded) = await engine.attachSubtitle(pass) else { return XCTFail("Taken") }
            XCTAssertEqual(engine.cachedCount, 0, "A stale pass never repopulates the translation cache")
        }
        XCTAssertEqual(translator.requests, [])
        engine.setSubtitlesEnabled(false)
        XCTAssertNil(engine.beginSubtitle(for: said, from: hindi, to: .english))
    }

    func testASubtitleTranslationThatNeverComesHoldsUpNoOther() async {
        let gate = Gate(), stuck = turn(), next = turn()
        let board = board(Translator(gate: gate), limit: 0.05)
        await board.makeLine(for: stuck)
        XCTAssertNil(board.line(for: stuck))
        gate.open()
        await board.makeLine(for: next)
        XCTAssertNotNil(board.line(for: next))
        XCTAssertNil(board.line(for: stuck), "Its answer came after its time")
    }

    // MARK: - The Session Queue

    /// Gives the queue sessions the way iOS 18 does: a while after one was asked for, from a view.
    @MainActor
    private final class Host {
        let queue: YapTranslationJobQueue
        var asked: [YapTranslationJobQueue.Pair] = []

        init(limit: TimeInterval = 30, status: @escaping @Sendable (YapTranslationRequest) async -> YapTranslationPackStatus = { _ in .installed }) {
            queue = YapTranslationJobQueue(limit: limit, status: status)
            queue.onSessionNeeded = { [weak self] in self?.asked.append($0) }
        }

        func session(_ translate: @escaping @MainActor (String) async throws -> String) -> Task<Void, Never> {
            let pair = asked.last
            return Task { await queue.run(from: pair?.source, to: pair?.target, translate: translate) }
        }
    }

    private func ask(_ host: Host, _ text: String, from source: YapTranslationLanguage? = nil, while isWanted: @escaping @Sendable () -> Bool = { true }) -> Task<String, any Error> {
        let request = YapTranslationRequest(text: text, source: source ?? hindi, target: .english)
        return Task { try await host.queue.translate(request, while: isWanted) }
    }

    private func failure(_ task: Task<String, any Error>) async -> (any Error)? {
        if case .failure(let error) = await task.result { return error } else { return nil }
    }

    func testTranslationSessionThatNeverAnswersIsLeftBehind() async throws {
        let host = Host(limit: 0.3), gate = Gate()
        let stuck = ask(host, "stuck")
        await until("a session is asked for") { host.asked.count == 1 }
        let session = host.session { await gate.pass(); return $0 }
        await until("it is under way") { gate.arrived == 1 }
        XCTAssertTrue(host.queue.isRunning)
        let error = await failure(stuck)
        XCTAssertEqual(error as? YapTranslationFailure, .failed)
        XCTAssertFalse(host.queue.isRunning)
        XCTAssertEqual(host.queue.count, 0)

        // The next gets a session of its own, though the pair is the same and the old one is stuck.
        let next = ask(host, "next")
        await until("another session is asked for") { host.asked.count == 2 }
        await host.session { "[\($0)]" }.value
        let text = try await next.value
        XCTAssertEqual(text, "[next]")

        // Its answer comes after all: it is nobody's, and nothing is answered twice.
        gate.open()
        await session.value
        XCTAssertFalse(host.queue.isRunning)
    }

    func testTranslationGivenUpByItsCallerLetsTheNextOnesThrough() async throws {
        let host = Host(), gate = Gate()
        let first = ask(host, "first")
        await until("a session is asked for") { host.asked.count == 1 }
        let session = host.session { await gate.pass(); return $0 }
        await until("it is under way") { gate.arrived == 1 }
        let second = ask(host, "second"), third = ask(host, "third", from: spanish)
        await until("all are there") { host.queue.count == 3 }
        XCTAssertEqual(host.asked.count, 1, "None is asked for while one is at work")

        first.cancel()
        let error = await failure(first)
        XCTAssertTrue(error is CancellationError)
        await until("another session is asked for") { host.asked.count == 2 }
        await host.session { "[\($0)]" }.value
        let text = try await second.value
        XCTAssertEqual(text, "[second]")
        XCTAssertEqual(host.asked.last, .init(source: spanish, target: .english), "And then for the other pair")
        await host.session { "[\($0)]" }.value
        let other = try await third.value
        XCTAssertEqual(other, "[third]")
        gate.open()
        await session.value
        XCTAssertEqual(host.queue.count, 0)
    }

    func testTranslationIsAnsweredWhenItsViewGoesAway() async throws {
        for byCancelling in [true, false] {
            let host = Host(), gate = Gate()
            let first = ask(host, "first")
            await until("a session is asked for") { host.asked.count == 1 }
            let session = host.session { await gate.pass(); return $0 }
            await until("it is under way") { gate.arrived == 1 }
            let second = ask(host, "second")
            await until("both are there") { host.queue.count == 2 }
            // `translationTask` cancels its work when the view goes.
            if byCancelling { session.cancel() } else { host.queue.hostDisappeared() }
            let error = await failure(first)
            XCTAssertNotNil(error)
            await until("another session is asked for") { host.asked.count == 2 }
            await host.session { "[\($0)]" }.value
            let text = try await second.value
            XCTAssertEqual(text, "[second]")
            gate.open()
            await session.value
            XCTAssertEqual(host.queue.count, 0)
        }
    }

    func testTranslationWithoutAViewEndsWhenItsTimeIsUp() async {
        let host = Host(limit: 0.05)
        let error = await failure(ask(host, "nobody comes"))
        XCTAssertEqual(error as? YapTranslationFailure, .failed)
        XCTAssertEqual(host.queue.count, 0)
        _ = await failure(ask(host, "nobody comes"))
        XCTAssertEqual(host.asked.count, 2, "Asked for again, not thought to be on its way")
    }

    func testTranslationGoesToANewSessionThatTakesOver() async throws {
        let host = Host(), gate = Gate()
        let task = ask(host, "words")
        await until("a session is asked for") { host.asked.count == 1 }
        let old = host.session { _ in await gate.pass(); return "old" }
        await until("it is under way") { gate.arrived == 1 }
        await host.session { _ in "new" }.value
        let text = try await task.value
        XCTAssertEqual(text, "new")
        gate.open()
        await old.value
        XCTAssertEqual(host.queue.count, 0)
    }

    // MARK: - Right Before Each Translation

    func testQueuedTranslationIsNotStartedOnceLockedOrGone() async throws {
        let isLocked = Flag(false), isInstalled = Flag(true), gate = Gate()
        let host = Host { _ in isInstalled.isSet ? .installed : .downloadable }
        var given: [String] = []
        let first = ask(host, "first")
        await until("a session is asked for") { host.asked.count == 1 }
        let session = host.session { given.append($0); await gate.pass(); return $0 }
        await until("it is under way") { gate.arrived == 1 }
        // These wait in the queue, past the check that was made before they were let in.
        let locked = ask(host, "locked", while: { !isLocked.isSet })
        let removed = ask(host, "removed")
        await until("all are there") { host.queue.count == 3 }
        isLocked.isSet = true
        isInstalled.isSet = false
        gate.open()
        await session.value
        _ = try await first.value
        let whyLocked = await failure(locked), whyRemoved = await failure(removed)
        XCTAssertEqual(whyLocked as? YapTranslationFailure, .superseded)
        XCTAssertEqual(whyRemoved as? YapTranslationFailure, .packsMissing([hindi]))
        XCTAssertEqual(given, ["first"], "A session was given words it should not have been")
    }

    func testTranslationIsNotStartedWhenLockedOrCancelledDuringTheLastCheck() async {
        for cancels in [false, true] {
            let isLocked = Flag(false), gate = Gate()
            let host = Host { _ in await gate.pass(); return .installed }
            let task = ask(host, "words", while: { !isLocked.isSet })
            await until("a session is asked for") { host.asked.count == 1 }
            let session = host.session { _ in XCTFail("Given to the session"); return "" }
            await until("the pack is asked about") { gate.arrived == 1 }
            if cancels { task.cancel() } else { isLocked.isSet = true }
            gate.open()
            await session.value
            let error = await failure(task)
            XCTAssertNotNil(error)
            XCTAssertEqual(host.queue.count, 0)
        }
    }

    func testTranslationWhoseTimeRanOutDuringTheLastCheckIsNotStarted() async {
        let gate = Gate()
        let host = Host(limit: 0.2) { _ in await gate.pass(); return .installed }
        let task = ask(host, "words")
        await until("a session is asked for") { host.asked.count == 1 }
        let session = host.session { _ in XCTFail("Its caller has gone on"); return "" }
        await until("the pack is asked about") { gate.arrived == 1 }
        let error = await failure(task)
        XCTAssertEqual(error as? YapTranslationFailure, .failed)
        gate.open()
        await session.value
        XCTAssertEqual(host.queue.count, 0)
    }

    func testTheEngineTellsATranslatorWhenItIsNoLongerWanted() async {
        final class Asks: YapOfflineTranslating, @unchecked Sendable {
            var change: (@Sendable () -> Void)?
            var answers: [Bool] = []
            func translate(_ request: YapTranslationRequest, while isWanted: @escaping @Sendable () -> Bool) async throws -> String {
                answers.append(isWanted())
                change?()
                answers.append(isWanted())
                throw YapTranslationFailure.superseded
            }
        }
        let asks = Asks()
        let engine = YapOfflineTranslationEngine(translator: asks, privacyLockEnabled: false)
        engine.setInstalledPacks(tags: ["en", "hi"])
        asks.change = { engine.setPrivacyLock(true) }
        let result = await engine.translateOnce(hello, from: hindi, to: .english)
        XCTAssertEqual(asks.answers, [true, false])
        XCTAssertEqual(result, .failure(.privacyLocked))
    }
}
