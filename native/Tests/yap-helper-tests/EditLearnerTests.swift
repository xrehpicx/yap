import XCTest

@testable import yap_helper

final class EditLearnerTests: XCTestCase {
    // MARK: - Corrections

    func testExtractsPhoneticNameAndProductCorrections() {
        let c1 = EditDiff.extractCorrections(
            original: "Tell Ania to check the deploy.",
            edited: "Tell Anya to check the deploy.")
        XCTAssertEqual(c1.count, 1)
        XCTAssertEqual(c1[0].wrong, "Ania")
        XCTAssertEqual(c1[0].right, "Anya")
        XCTAssertEqual(c1[0].kind, .term)
        XCTAssertTrue(c1[0].isUnusualTerm)
        XCTAssertEqual(c1[0].before, ["tell"])
        XCTAssertEqual(c1[0].after, ["check", "deploy"])

        let c2 = EditDiff.extractCorrections(
            original: "I told you your IMEI should approve it.",
            edited: "I told you your IMAI should approve it.")
        XCTAssertEqual(c2.count, 1)
        XCTAssertEqual(c2[0].wrong, "IMEI")
        XCTAssertEqual(c2[0].right, "IMAI")
        XCTAssertTrue(c2[0].isUnusualTerm)

        let c3 = EditDiff.extractCorrections(
            original: "Push the super base migration.",
            edited: "Push the Supabase migration.")
        XCTAssertEqual(c3.count, 1)
        XCTAssertEqual(c3[0].wrong, "super base")
        XCTAssertEqual(c3[0].right, "Supabase")
        XCTAssertEqual(c3[0].kind, .spelling)
    }

    func testRejectsMeaningChangesAndStopWords() {
        // User changed their mind ("five" -> "six"): not a phonetic/spelling mishearing.
        XCTAssertTrue(
            EditDiff.extractCorrections(original: "Let's meet at five tomorrow.", edited: "Let's meet at six tomorrow.")
                .isEmpty)
        // Stop-words must never be hijacked.
        XCTAssertTrue(
            EditDiff.extractCorrections(original: "Send the report to Sam.", edited: "Send a report to Sam.").isEmpty)
        // Whole-sentence rewrite is ignored.
        XCTAssertTrue(
            EditDiff.extractCorrections(original: "Deploy the app now.", edited: "Actually wait until Monday morning.")
                .isEmpty)
        // Meaning-reversing antonyms must never be learned.
        XCTAssertTrue(
            EditDiff.extractCorrections(original: "Enable password resets.", edited: "Disable password resets.")
                .isEmpty)
        // An everyday word replaced by a name is context-only, never a one-sighting global rule.
        let cloudToClaude = EditDiff.extractCorrections(original: "Ask cloud about it.", edited: "Ask Claude about it.")
        XCTAssertEqual(cloudToClaude.map(\.kind), [.termFromWord])
        XCTAssertTrue(cloudToClaude.allSatisfy { !$0.isUnusualTerm })
    }

    func testClassificationTable() {
        func kind(_ original: String, _ edited: String) -> LearnedKind? {
            let corrections = EditDiff.extractCorrections(original: original, edited: edited)
            XCTAssertLessThanOrEqual(corrections.count, 1, "\(original) → \(edited)")
            return corrections.first?.kind
        }
        XCTAssertEqual(kind("Tell Ania the plan.", "Tell Anya the plan."), .term)
        XCTAssertEqual(kind("Move it to super base today.", "Move it to Supabase today."), .spelling)
        XCTAssertEqual(kind("Open the github repo.", "Open the GitHub repo."), .spelling)
        XCTAssertEqual(kind("Ask clawd to review it.", "Ask Claude to review it."), .term)
        XCTAssertEqual(kind("Ask cloud to review it.", "Ask Claude to review it."), .termFromWord)
        XCTAssertEqual(kind("Deploy it to broad tonight.", "Deploy it to prod tonight."), .confusion)
        XCTAssertEqual(kind("Please except the invite.", "Please accept the invite."), .confusion)

        // Sentence-start capitalisation of an everyday word is grammar.
        XCTAssertNil(kind("deploy the app now.", "Deploy the app now."))
        XCTAssertNil(kind("We should deploy now.", "We should Deploy now."))
        // Inflections and plurals are grammar.
        XCTAssertNil(kind("They go home early.", "They went home early."))
        XCTAssertNil(kind("Check the file again.", "Check the files again."))
        XCTAssertNil(kind("It is ready now.", "It was ready now."))
        // Antonyms are meaning changes.
        XCTAssertNil(kind("Enable password resets.", "Disable password resets."))
    }

    func testInflectionHelpers() {
        XCTAssertTrue(EditDiff.isInflectionOnly("go", "went"))
        XCTAssertTrue(EditDiff.isInflectionOnly("is", "was"))
        XCTAssertTrue(EditDiff.isInflectionOnly("file", "files"))
        XCTAssertTrue(EditDiff.isInflectionOnly("running", "run"))
        XCTAssertFalse(EditDiff.isInflectionOnly("broad", "prod"))
        XCTAssertFalse(EditDiff.isInflectionOnly("Ania", "Anya"))
    }

    func testExtractsCorrectionEvenWhenUserAppendsMoreTextAfterFixing() {
        let corrections = EditDiff.extractCorrections(
            original: "Tell Ania to check the deploy",
            edited: "Tell Anya to check the deploy before five pm today")
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "Ania")
        XCTAssertEqual(corrections[0].right, "Anya")
    }

    func testSingleWordCorrectionWorks() {
        let corrections = EditDiff.extractCorrections(original: "super base", edited: "Supabase")
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "super base")
        XCTAssertEqual(corrections[0].right, "Supabase")
    }

    func testStopWordFixLearnsContextOnlyTermBetweenItsNeighbours() {
        let corrections = EditDiff.extractCorrections(
            original: "Finish #12549 round or picker.",
            edited: "Finish #12549 round org picker.")
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "or")
        XCTAssertEqual(corrections[0].right, "org")
        XCTAssertEqual(corrections[0].kind, .termFromWord)
        XCTAssertEqual(corrections[0].before.first, "round")
        XCTAssertEqual(corrections[0].after, ["picker"])
    }

    func testBoundedDiffHandlesLargeDocumentWithoutQuadraticBlowup() {
        let head = String(repeating: "alpha beta gamma delta epsilon ", count: 150)
        let tail = String(repeating: "zeta eta theta iota kappa ", count: 150)
        let corrections = EditDiff.extractCorrections(
            original: head + "Check Ania logs " + tail,
            edited: head + "Check Anya logs " + tail)
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "Ania")
        XCTAssertEqual(corrections[0].right, "Anya")
    }

    func testPrePolishGuardSkipsWordsOnlyPolishIntroduced() {
        // The local model wrote "Anja"; the user fixed it. That was never an ASR mishearing.
        let outcome = EditDiff.analyze(
            original: "Tell Anja the plan.", edited: "Tell Anya the plan.",
            rawBeforePolish: "tell Ania the plan")
        XCTAssertTrue(outcome.corrections.isEmpty)
        XCTAssertEqual(outcome.skippedPolish, 1)

        let kept = EditDiff.analyze(
            original: "Tell Ania the plan.", edited: "Tell Anya the plan.", rawBeforePolish: "tell Ania the plan")
        XCTAssertEqual(kept.corrections.map(\.right), ["Anya"])
    }

    func testRevertsAndKeepsAreReportedSeparately() {
        let applied = [AppliedLearnedRule(id: "cloud→Claude", heard: "cloud", intended: "Claude")]
        let reverted = EditDiff.analyze(
            original: "Upload it to the Claude bucket.", edited: "Upload it to the cloud bucket.", applied: applied)
        XCTAssertEqual(reverted.reverts, ["cloud→Claude"])
        XCTAssertTrue(reverted.corrections.isEmpty)

        let watched = [ObservedLearnedWord(id: "broad→prod", heard: "broad")]
        let kept = EditDiff.analyze(
            original: "A broad range of options.", edited: "A broad range of options!", watched: watched)
        XCTAssertEqual(kept.keeps, ["broad→prod"])

        let fixed = EditDiff.analyze(
            original: "Deploy it to broad tonight.", edited: "Deploy it to prod tonight.", watched: watched)
        XCTAssertTrue(fixed.keeps.isEmpty)
        XCTAssertEqual(fixed.corrections.map(\.right), ["prod"])
    }

    // MARK: - Span extraction & normalisation

    func testExtractsEditedSpanWithPrefixAndSuffixAnchors() {
        let span = EditDiff.extractEditedSpan(
            pasted: "Check Ania logs",
            prefix: "Hey team, ",
            suffix: " when you get a chance.",
            from: "Hey team, Check Anya logs when you get a chance.")
        XCTAssertEqual(span, "Check Anya logs")
    }

    func testTrailingSpaceSuffixIsAnEmptyAnchor() {
        // Yap's own trailing space used to become a one-character anchor that editors trim away.
        XCTAssertEqual(
            EditDiff.extractEditedSpan(
                pasted: "Check Ania logs", prefix: "Hey team, ", suffix: " ", from: "Hey team, Check Anya logs"),
            "Check Anya logs")
        let baseline = EditDiff.baseline(pasted: "Check Ania logs", in: "Hey team, Check Ania logs ")
        XCTAssertEqual(baseline?.anchors.suffixHead, [])
        XCTAssertEqual(baseline?.anchors.prefixTail, ["hey", "team"])
        XCTAssertEqual(
            EditDiff.extractEditedSpan(
                pasted: baseline!.span, anchors: baseline!.anchors, from: "Hey team, Check Anya logs "),
            "Check Anya logs")
    }

    func testExtractEditedSpanNormalizesChromiumNonBreakingSpaces() {
        let span = EditDiff.extractEditedSpan(
            pasted: "Check Ania logs", prefix: "Hey team, ", suffix: "",
            from: "Hey\u{00A0}team,\u{00A0}Check\u{00A0}Anya\u{00A0}logs")
        XCTAssertEqual(span, "Check Anya logs")
    }

    func testNormalisesCurlyQuotesAttachmentsAndParagraphJoins() {
        XCTAssertEqual(EditDiff.normalizeForMatching("Don’t “quote” me"), "Don't \"quote\" me")
        XCTAssertEqual(EditDiff.normalizeForMatching("a\r\n\r\nb\n\n\nc"), "a\nb\nc")

        let curly = EditDiff.baseline(pasted: "Don't ask Ania", in: "Note: Don’t ask Ania ")
        XCTAssertEqual(curly?.span, "Don't ask Ania")
        XCTAssertEqual(
            EditDiff.extractEditedSpan(pasted: curly!.span, anchors: curly!.anchors, from: "Note: Don’t ask Anya"),
            "Don't ask Anya")

        let chip = EditDiff.baseline(pasted: "Check Ania logs", in: "Ping \u{FFFC} Check Ania logs")
        XCTAssertNotNil(chip)
        XCTAssertEqual(
            EditDiff.extractEditedSpan(pasted: chip!.span, anchors: chip!.anchors, from: "Ping \u{FFFC} Check Anya logs"),
            "Check Anya logs")

        let paragraphs = EditDiff.baseline(pasted: "Check Ania logs", in: "First line\n\nCheck Ania logs\n\nlast bit")
        XCTAssertEqual(
            EditDiff.extractEditedSpan(
                pasted: paragraphs!.span, anchors: paragraphs!.anchors, from: "First line\nCheck Anya logs\nlast bit"),
            "Check Anya logs")
    }

    func testMultipleOccurrencesPreferTheCaret() {
        let field = "Tell Ania hi. Tell Ania hi. "
        let nearEnd = EditDiff.baseline(pasted: "Tell Ania hi.", in: field, caret: 28)
        XCTAssertEqual(nearEnd?.anchors.prefixTail, ["tell", "ania", "hi"])
        XCTAssertEqual(nearEnd?.anchors.startOffset, 14)
        XCTAssertEqual(
            EditDiff.extractEditedSpan(
                pasted: nearEnd!.span, anchors: nearEnd!.anchors, from: "Tell Ania hi. Tell Anya hi. "),
            "Tell Anya hi.")

        let nearStart = EditDiff.baseline(pasted: "Tell Ania hi.", in: field, caret: 13)
        XCTAssertEqual(nearStart?.anchors.prefixTail, [])
        XCTAssertEqual(nearStart?.anchors.suffixHead, ["tell", "ania", "hi"])
    }

    func testFallsBackToTokenOverlapWhenAnchorsVanish() {
        let anchors = EditDiff.Anchors(prefixTail: ["hey", "team"], suffixHead: [], startOffset: 10)
        XCTAssertEqual(
            EditDiff.extractEditedSpan(pasted: "Check Ania logs", anchors: anchors, from: "Check Anya logs today"),
            "Check Anya logs")
        // Too little of the paste left (< 65%): give up rather than guess.
        XCTAssertNil(
            EditDiff.extractEditedSpan(pasted: "Check Ania logs", anchors: anchors, from: "Something else entirely"))
    }

    // MARK: - Observer (injected reader)

    private func makeObserver(_ session: FakeFieldSession) -> EditObserver {
        var timing = EditObserver.Timing()
        timing.baselineDelays = [0, 0.02, 0.05]
        timing.poll = 30
        timing.debounce = 0.03
        timing.settle = 30
        return EditObserver(timing: timing, callbackQueue: DispatchQueue(label: "test.edit-results")) { _ in session }
    }

    private func request(_ pasted: String, watched: [ObservedLearnedWord] = []) -> EditWatchRequest {
        EditWatchRequest(
            pastedText: pasted, rawBeforePolish: nil, applied: [], watched: watched, pid: 1, bundleID: "com.test.app",
            element: nil)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { usleep(2_000) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    func testObserverFlushesOnNextTake() {
        let session = FakeFieldSession(text: "Hey team, Check Ania logs ")
        let observer = makeObserver(session)
        let done = expectation(description: "result")
        var result: EditWatchResult?
        observer.beginWatching(request("Check Ania logs")) { result = $0; done.fulfill() }
        waitUntil { session.isObserving }
        session.text = "Hey team, Check Anya logs "
        observer.flush(reason: .nextTake)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(result?.reason, .nextTake)
        XCTAssertEqual(result?.outcome.corrections.map(\.right), ["Anya"])
        XCTAssertFalse(observer.isWatching)
        XCTAssertTrue(session.stopped)
    }

    func testObserverCatchesFastEditThenSend() {
        let session = FakeFieldSession(text: "Check Ania logs ")
        let observer = makeObserver(session)
        let done = expectation(description: "result")
        var result: EditWatchResult?
        observer.beginWatching(request("Check Ania logs")) { result = $0; done.fulfill() }
        waitUntil { session.isObserving }
        let started = Date()
        session.text = "Check Anya logs "
        session.fire(.valueChanged)
        usleep(10_000)
        session.text = ""
        session.fire(.valueChanged)
        wait(for: [done], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertEqual(result?.reason, .cleared)
        XCTAssertEqual(result?.outcome.corrections.map(\.wrong), ["Ania"])
    }

    func testObserverEmptyReadWithoutEditsLearnsNothing() {
        let session = FakeFieldSession(text: "Check Ania logs")
        let observer = makeObserver(session)
        var called = false
        observer.beginWatching(request("Check Ania logs")) { _ in called = true }
        waitUntil { session.isObserving }
        session.text = ""
        session.fire(.valueChanged)
        waitUntil { !observer.isWatching }
        usleep(50_000)
        XCTAssertFalse(called)
    }

    func testObserverFreezesBeforePostSendPlaceholder() {
        let session = FakeFieldSession(text: "Check Ania logs")
        let observer = makeObserver(session)
        let done = expectation(description: "result")
        var result: EditWatchResult?
        observer.beginWatching(request("Check Ania logs")) { result = $0; done.fulfill() }
        waitUntil { session.isObserving }
        session.text = "Check Anya logs"
        session.fire(.valueChanged)
        usleep(80_000)
        // The composer now shows its placeholder: never diff against that.
        session.text = "Message #general"
        session.fire(.valueChanged)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(result?.reason, .sent)
        XCTAssertEqual(result?.outcome.corrections.map(\.right), ["Anya"])
    }

    func testObserverNeverReadsSecureFields() {
        let session = FakeFieldSession(text: "hunter2 Ania")
        session.secure = true
        let observer = makeObserver(session)
        observer.beginWatching(request("hunter2 Ania")) { _ in XCTFail("secure field observed") }
        observer.waitUntilIdle()
        usleep(100_000)
        observer.waitUntilIdle()
        XCTAssertEqual(session.readCount, 0)
        XCTAssertFalse(session.isObserving)
        XCTAssertFalse(observer.isWatching)
    }

    func testObserverReportsKeptClassBWords() {
        let session = FakeFieldSession(text: "Please upload to the cloud tonight ")
        let observer = makeObserver(session)
        let done = expectation(description: "result")
        var result: EditWatchResult?
        let watched = [ObservedLearnedWord(id: "cloud→Claude", heard: "cloud")]
        observer.beginWatching(request("Please upload to the cloud tonight", watched: watched)) {
            result = $0
            done.fulfill()
        }
        waitUntil { session.isObserving }
        observer.flush(reason: .appSwitch)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(result?.outcome.keeps, ["cloud→Claude"])
        XCTAssertTrue(result?.outcome.corrections.isEmpty ?? false)
    }

    func testObserverRetriesBaselineUntilTextAppears() {
        let session = FakeFieldSession(text: nil)
        let observer = makeObserver(session)
        observer.beginWatching(request("Check Ania logs")) { _ in }
        usleep(30_000)
        session.text = "Check Ania logs"
        waitUntil { session.isObserving }
        observer.cancel()
        waitUntil { !observer.isWatching }
    }

    func testObserverCapturesSingleWordAndSplitWordEditsWithoutTreatingAsPlaceholder() {
        let session = FakeFieldSession(text: "super base ")
        let observer = makeObserver(session)
        let done = expectation(description: "finalized")
        var result: EditWatchResult?
        observer.beginWatching(request("super base")) { got in
            result = got
            done.fulfill()
        }
        waitUntil { session.isObserving }
        session.text = "Supabase "
        session.fire(.valueChanged)
        usleep(25_000)
        // Composer clears to an unrelated placeholder on send: must preserve "Supabase".
        session.text = "Message #general"
        session.fire(.valueChanged)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(result?.outcome.corrections.first?.wrong, "super base")
        XCTAssertEqual(result?.outcome.corrections.first?.right, "Supabase")
        XCTAssertEqual(result?.outcome.corrections.first?.kind, .spelling)
    }

    func testObserverCapturesOneWordFlushEdit() {
        let session = FakeFieldSession(text: "Ania ")
        let observer = makeObserver(session)
        let done = expectation(description: "finalized")
        var result: EditWatchResult?
        observer.beginWatching(request("Ania")) { got in
            result = got
            done.fulfill()
        }
        waitUntil { session.isObserving }
        session.text = "Anya "
        observer.flush(reason: .nextTake)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(result?.outcome.corrections.first?.wrong, "Ania")
        XCTAssertEqual(result?.outcome.corrections.first?.right, "Anya")
    }
}

/// A scripted text field.
final class FakeFieldSession: EditFieldSession, @unchecked Sendable {
    private let lock = NSLock()
    private var _text: String?
    private var _handler: (@Sendable (EditFieldEvent) -> Void)?
    private var _reads = 0
    private var _stopped = false
    var secure = false
    var frontmost = true

    init(text: String?) {
        _text = text
    }

    var text: String? {
        get { lock.withLock { _text } }
        set { lock.withLock { _text = newValue } }
    }
    var isObserving: Bool { lock.withLock { _handler != nil } }
    var readCount: Int { lock.withLock { _reads } }
    var stopped: Bool { lock.withLock { _stopped } }

    var isSecure: Bool { secure }

    func read() -> EditFieldSnapshot? {
        lock.withLock {
            _reads += 1
            return _text.map { EditFieldSnapshot(text: $0, caret: nil) }
        }
    }

    func isTargetFrontmost() -> Bool { frontmost }

    func startObserving(_ handler: @escaping @Sendable (EditFieldEvent) -> Void) -> Bool {
        lock.withLock { _handler = handler }
        return true
    }

    func fire(_ event: EditFieldEvent) {
        let handler = lock.withLock { _handler }
        handler?(event)
    }

    func stop() {
        lock.withLock {
            _handler = nil
            _stopped = true
        }
    }
}
