import XCTest

@testable import yap_helper

final class ClausePolisherTests: XCTestCase {
    /// Answers each clause when told to, and remembers what it was asked.
    private actor Engine {
        private(set) var asked: [String] = []
        private var waiting: [(match: String, continuation: CheckedContinuation<Void, Never>)] = []
        private var held: Set<String> = []

        func hold(_ text: String) { held.insert(text) }
        func release(_ text: String) {
            held.remove(text)
            for entry in waiting where entry.match == text { entry.continuation.resume() }
            waiting.removeAll { $0.match == text }
        }
        func answer(_ text: String) async -> String {
            asked.append(text)
            if held.contains(text) { await withCheckedContinuation { waiting.append((text, $0)) } }
            return text.replacingOccurrences(of: "teh", with: "the")
        }
        func count(_ text: String) -> Int { asked.filter { $0 == text }.count }
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out")
    }

    // MARK: - Splitting

    func testSplitGivesBackEveryCharacter() {
        for text in [
            "Ship it. Then test it, please.", "One.\n\nTwo three.\nFour", "Do this:\n1. First thing.\n2. Second thing.\n\nDone.",
            "Open Transcriber.swift. Use v0.1.7, e.g. the old one. OK?", "  spaced  out. Twice ", "", "\n",
            "If the build fails on the first machine, then restart the runner and try it once more.",
        ] {
            XCTAssertEqual(ClauseSplitter.split(text).map { $0.text + $0.separator }.joined(), text)
        }
    }

    func testSplitKeepsFileNamesAbbreviationsAndListsWhole() {
        XCTAssertEqual(
            ClauseSplitter.split("Open Transcriber.swift. Use e.g. The old one.").map(\.text),
            ["Open Transcriber.swift.", "Use e.g. The old one."])
        XCTAssertEqual(ClauseSplitter.split("1. First thing.\n2. Second thing.").map(\.polishable), [false, false])
    }

    func testAPolishedClauseFitsBackIntoItsSentence() {
        XCTAssertEqual(ClauseSplitter.restoringEdges(of: "then restart it", in: "Then restart it."), "then restart it")
        XCTAssertEqual(ClauseSplitter.restoringEdges(of: "If it fails,", in: "If it fails."), "If it fails,")
        XCTAssertEqual(ClauseSplitter.restoringEdges(of: "Is it done.", in: "Is it done?"), "Is it done?")
    }

    // MARK: - Locking

    func testALockedClauseIsNeverWrittenTwice() {
        var ledger = ClauseLedger()
        let key = ClauseLedger.key(for: "Ship the build.", scope: 1)
        XCTAssertTrue(ledger.lock("Ship the build.", for: key, takeID: 1))
        XCTAssertFalse(ledger.lock("SHIP IT!", for: key, takeID: 1))
        XCTAssertEqual(ledger.text(for: key, takeID: 1), "Ship the build.")
        XCTAssertNil(ledger.text(for: key, takeID: 2), "another take starts clean")
        XCTAssertFalse(ledger.lock("late", for: ClauseLedger.key(for: "late", scope: 1), takeID: 0))
    }

    func testNewSpeechNeverRepolishesOrChangesASettledClause() async {
        let (engine, polisher) = (Engine(), ClausePolisher())
        await polisher.beginTake(1)
        let first = await polisher.polish("Fix teh parser.", takeID: 1, scope: 0, priority: nil) { await engine.answer($0.text) }
        XCTAssertEqual(first, "Fix the parser.")
        // An engine that has changed its style must not be able to touch what is settled.
        let second = await polisher.polish("Fix teh parser. Then run teh tests.", takeID: 1, scope: 0, priority: nil) { request in
            _ = await engine.answer(request.text)
            return request.text.uppercased()
        }
        XCTAssertEqual(second, "Fix the parser. THEN RUN TEH TESTS.")
        let asked = await engine.asked
        XCTAssertEqual(asked, ["Fix teh parser.", "Then run teh tests."])
    }

    func testAFinishedClauseGoesOnWhileTheSpeakerDoes() async {
        let (engine, polisher) = (Engine(), ClausePolisher())
        await polisher.beginTake(1)
        await engine.hold("Fix teh parser.")
        let stale = Task { await polisher.polish("Fix teh parser.", takeID: 1, scope: 0, priority: nil) { await engine.answer($0.text) } }
        await waitUntil { await engine.count("Fix teh parser.") == 1 }
        stale.cancel()
        await polisher.releaseUnfinished()
        await engine.release("Fix teh parser.")
        await waitUntil { await polisher.lockedCount == 1 }
        let text = await polisher.polish("Fix teh parser. Ship teh app.", takeID: 1, scope: 0, priority: nil) { await engine.answer($0.text) }
        XCTAssertEqual(text, "Fix the parser. Ship the app.")
        let count = await engine.count("Fix teh parser.")
        XCTAssertEqual(count, 1, "the thought was held, not done again")
    }

    func testHalfASentenceIsLetGoWhenSpeechResumes() async {
        let (engine, polisher) = (Engine(), ClausePolisher())
        await polisher.beginTake(1)
        await engine.hold("Fix teh")
        let stale = Task { await polisher.polish("Fix teh", takeID: 1, scope: 0, priority: nil) { await engine.answer($0.text) } }
        await waitUntil { await engine.count("Fix teh") == 1 }
        await polisher.releaseUnfinished()
        await engine.release("Fix teh")
        _ = await stale.value
        let locked = await polisher.lockedCount
        XCTAssertEqual(locked, 0)
    }

    func testNoAnswerIsNotLocked() async {
        let polisher = ClausePolisher()
        await polisher.beginTake(1)
        let first = await polisher.polish("Fix teh parser.", takeID: 1, scope: 0, priority: nil) { _ in nil }
        XCTAssertEqual(first, "Fix teh parser.")
        let second = await polisher.polish("Fix teh parser.", takeID: 1, scope: 0, priority: nil) { _ in "Fix the parser." }
        XCTAssertEqual(second, "Fix the parser.")
    }

    // MARK: - Key-up

    private func context(_ commands: [VoiceCommandRule] = []) -> TakePolishContext {
        TakePolishContext(
            take: 1, format: true, localPolish: true, enableITN: false, bundleIdentifier: "com.t3tools.t3code",
            inlineCode: false, learned: .empty, voiceCommands: commands)
    }

    func testKeyUpShipsSettledClausesAndOnlyTheEndUnpolished() async {
        let engine = Engine()
        let polisher = SpeculativePolisher(
            finalizer: { Dictation.Output(text: $0.raw) }, clauseFinalizer: { _, _, request in await engine.answer(request.text) })
        await polisher.beginTake(5)
        let ctx = context()
        let paused = PolishRequestKey(takeID: 5, raw: "Fix teh parser.", context: ctx, screenVersion: 0)
        _ = await polisher.resolveFinal(key: paused, context: ctx, screen: nil)
        await polisher.speechResumed()

        await engine.hold("Ship teh app.")
        let final = PolishRequestKey(takeID: 5, raw: "Fix teh parser. Ship teh app.", context: ctx, screenVersion: 0)
        let resolution = await polisher.resolveFinalWithDeadline(key: final, context: ctx, screen: nil)
        await engine.release("Ship teh app.")
        guard case .deadlineFallback(let entry) = resolution else { return XCTFail("expected a miss") }
        XCTAssertEqual(entry.output.text, "Fix the parser. Ship teh app.")
        XCTAssertEqual(entry.output.trace.rawBeforePolish, "Fix teh parser. Ship teh app.")
        XCTAssertTrue(entry.output.trace.polishChanged)
    }

    func testOnlyTheTrailingClauseIsLeftForKeyUp() async {
        let engine = Engine()
        let polisher = SpeculativePolisher(
            finalizer: { Dictation.Output(text: $0.raw) }, clauseFinalizer: { _, _, request in await engine.answer(request.text) })
        await polisher.beginTake(6)
        let ctx = context()
        _ = await polisher.resolveFinal(
            key: PolishRequestKey(takeID: 6, raw: "Fix teh parser.", context: ctx, screenVersion: 0), context: ctx, screen: nil)
        // The deadline is generous because this checks what is asked for, not how fast this Mac is today.
        let resolution = await polisher.resolveFinalWithDeadline(
            key: PolishRequestKey(takeID: 6, raw: "Fix teh parser. Ship teh app.", context: ctx, screenVersion: 0),
            context: ctx, screen: nil, deadlineMs: 20_000)
        guard case .ready(let entry) = resolution else { return XCTFail("expected ready") }
        XCTAssertEqual(entry.output.text, "Fix the parser. Ship the app.")
        let asked = await engine.asked
        XCTAssertEqual(asked, ["Fix teh parser.", "Ship teh app."])
    }

    func testATrailingVoiceCommandNeverReachesTheModel() {
        let rules = [VoiceCommandRule(phrase: "send message", action: .pressReturn)]
        let parts = SpeculativePolisher.separatingCommand("Ship it. send message", rules: rules)
        XCTAssertEqual(parts.body, "Ship it.")
        XCTAssertEqual(parts.command, " send message")
        XCTAssertEqual(SpeculativePolisher.separatingCommand("Ship it.", rules: rules).body, "Ship it.")
    }

    // MARK: - On screen

    func testSettledTextOnScreenKeepsItsStyle() {
        let typed = "Fix the parser, it is slow. Then run"
        XCTAssertEqual(
            SettledPrefix.reconcile(typed: typed, lockedCount: 27, final: "Fix the parser. It is slow. Then run the tests."),
            "Fix the parser, it is slow. Then run the tests.")
        XCTAssertEqual(
            SettledPrefix.reconcile(typed: "fix the parser ", lockedCount: 15, final: "Fix the parser."), "fix the parser.")
    }

    func testAChangedWordStillReachesTheScreen() {
        XCTAssertNil(SettledPrefix.reconcile(typed: "Deploy to broad. ", lockedCount: 17, final: "Deploy to prod. Now."))
        XCTAssertNil(SettledPrefix.reconcile(typed: "Do not ship it. ", lockedCount: 16, final: "Do ship it. Now."))
        XCTAssertNil(SettledPrefix.reconcile(typed: "Push to main prod. ", lockedCount: 19, final: "Push to prod. Now."))
        XCTAssertNil(SettledPrefix.reconcile(typed: "abc", lockedCount: 0, final: "abc"))
    }
}
