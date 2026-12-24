import XCTest
@testable import YapCore

/// Build 6: an Action Button dictation that is stopped by the user and not by a pause,
/// that never loses its audio, that lands in the app on screen through Yap Keyboard, and
/// that reaches the Mac over whichever address answers first.
final class YapBuild6Tests: XCTestCase {
    // MARK: - Helpers

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild6Tests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.build6.\(UUID().uuidString)"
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

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let fieldA = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
    private let fieldB = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!

    /// A message field: default keyboard, a Send key, sentences capitalized.
    private let messageTraits = YapTextTraitsFingerprint(keyboardType: 0, returnKeyType: 4, autocapitalizationType: 2, sensitivity: .ordinary)
    /// A search field: web search keyboard, a Search key, nothing capitalized.
    private let searchTraits = YapTextTraitsFingerprint(keyboardType: 10, returnKeyType: 6, autocapitalizationType: 0, sensitivity: .ordinary)

    private func anchor(
        _ id: UUID?,
        _ context: String?,
        traits: YapTextTraitsFingerprint?
    ) -> YapDocumentAnchor {
        YapDocumentAnchor(documentID: id, contextBeforeInput: context, traits: traits, at: now)
    }

    private func wake(secondsAgo: TimeInterval = 10, appearances: Int = 1) -> YapWakeReturn {
        YapWakeReturn(wokeAt: now.addingTimeInterval(-secondsAgo), appearances: appearances)
    }

    /// Records what was asked of each address and answers from a script.
    private final class RacingTransport: YapSyncTransport, @unchecked Sendable {
        struct Call {
            var path: String
            var endpoint: YapSyncEndpoint
            var at: Date
            var timeout: TimeInterval
        }

        private let lock = NSLock()
        private var recorded: [Call] = []
        private let script: @Sendable (YapSyncEndpoint, String) async throws -> YapHTTPResponse

        init(script: @escaping @Sendable (YapSyncEndpoint, String) async throws -> YapHTTPResponse) {
            self.script = script
        }

        var calls: [Call] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            record(Call(path: request.path, endpoint: endpoint, at: Date(), timeout: timeout))
            return try await script(endpoint, request.path)
        }

        private func record(_ call: Call) {
            lock.lock()
            recorded.append(call)
            lock.unlock()
        }
    }

    private static let pingBody = Data(#"{"app":"yap","version":"1","macName":"Mac Studio","pairingActive":false}"#.utf8)
    private static let pastedBody = Data(#"{"pasted":true,"appName":"Notes","macName":"Mac Studio"}"#.utf8)

    private func pasteRequest() -> YapMacPasteRequest {
        YapMacPasteRequest(
            id: UUID(uuidString: "CCCCCCCC-1111-4111-8111-111111111111")!,
            text: "Ship it at four.",
            rawText: "um ship it at four",
            source: .actionButton,
            deviceName: "iPhone"
        )
    }

    private func sleep(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: - Rank 3: Explicit Stop Is Primary

    func testIslandDictationNoLongerEndsOnAShortPause() {
        // Press to start, press again to stop. The old 2.2 second cut-off is gone.
        XCTAssertEqual(YapIslandDictationTiming.autoStopSilence, 7, accuracy: 0.001)
        XCTAssertEqual(YapIslandDictationTiming.giveUpIfSilent, 18, accuracy: 0.001)
        XCTAssertEqual(YapIslandDictationTiming.countdownWindow, 3, accuracy: 0.001)
        XCTAssertGreaterThan(YapIslandDictationTiming.giveUpIfSilent, YapIslandDictationTiming.autoStopSilence)

        func reason(elapsed: TimeInterval, heard: Bool, silence: TimeInterval) -> YapCaptureStopReason? {
            YapCaptureStopLogic.reason(
                elapsed: elapsed,
                heardSpeech: heard,
                silence: silence,
                autoStopAfterSilence: YapIslandDictationTiming.autoStopSilence,
                giveUpIfSilentFor: YapIslandDictationTiming.giveUpIfSilent,
                maximumDuration: 600
            )
        }
        // Thinking for a few seconds mid-sentence ends nothing.
        XCTAssertNil(reason(elapsed: 12, heard: true, silence: 2.3))
        XCTAssertNil(reason(elapsed: 12, heard: true, silence: 6.9))
        XCTAssertEqual(reason(elapsed: 12, heard: true, silence: 7), .silence)
        // Nobody has spoken: that is a give-up, and it takes much longer.
        XCTAssertNil(reason(elapsed: 17.9, heard: false, silence: 0))
        XCTAssertEqual(reason(elapsed: 18, heard: false, silence: 0), .giveUp)
        // Someone who spoke is never given up on, only timed out by quiet.
        XCTAssertNil(reason(elapsed: 40, heard: true, silence: 1))
        XCTAssertEqual(reason(elapsed: 600, heard: true, silence: 0), .maxDuration)
    }

    func testDictationWithoutASafetyNetOnlyEndsAtTheLongestDuration() {
        // A dictation in Yap, or held from the keyboard: nothing stops it but the user.
        XCTAssertNil(YapCaptureStopLogic.reason(
            elapsed: 300,
            heardSpeech: true,
            silence: 200,
            autoStopAfterSilence: nil,
            giveUpIfSilentFor: nil,
            maximumDuration: 600
        ))
        XCTAssertEqual(
            YapCaptureStopLogic.reason(
                elapsed: 600,
                heardSpeech: false,
                silence: 0,
                autoStopAfterSilence: nil,
                giveUpIfSilentFor: nil,
                maximumDuration: 600
            ),
            .maxDuration
        )
    }

    func testCountdownShowsOnlyInTheLastThreeSeconds() {
        func countdown(_ silence: TimeInterval, heard: Bool = true) -> Int? {
            YapIslandDictationTiming.countdown(heardSpeech: heard, silence: silence)
        }
        XCTAssertNil(countdown(0))
        XCTAssertNil(countdown(3.9))
        XCTAssertEqual(countdown(4.0), 3)
        XCTAssertEqual(countdown(4.1), 3)
        XCTAssertEqual(countdown(5.0), 2)
        XCTAssertEqual(countdown(5.5), 2)
        XCTAssertEqual(countdown(6.2), 1)
        XCTAssertEqual(countdown(6.99), 1)
        // Over: the dictation is finishing, there is nothing left to count.
        XCTAssertNil(countdown(7))
        XCTAssertNil(countdown(9))
        // Nobody has spoken, so there is no pause to count down from.
        XCTAssertNil(countdown(5, heard: false))
        // A dictation with no safety net never counts down.
        XCTAssertNil(YapIslandDictationTiming.countdown(heardSpeech: true, silence: 6, autoStopAfterSilence: nil))

        XCTAssertEqual(YapIslandDictationTiming.countdownText(3), "Finishing in 3…")
        XCTAssertEqual(YapIslandDictationTiming.countdownText(1), "Finishing in 1…")
        XCTAssertEqual(YapIslandDictationTiming.countdownText(0), "Finishing in 1…")
    }

    func testSpeakingAgainCancelsTheCountdown() {
        var tracker = YapSpeechActivityTracker()
        tracker.ingest(vadProbability: 0.9, frameEnd: 1.0)
        XCTAssertTrue(tracker.heardSpeech)
        tracker.ingest(vadProbability: 0.05, frameEnd: 1.3)
        // Five and a half seconds of quiet: counting down.
        XCTAssertEqual(
            YapIslandDictationTiming.countdown(heardSpeech: tracker.heardSpeech, silence: tracker.silence(at: 6.5)),
            2
        )
        // The user starts talking again.
        tracker.ingest(vadProbability: 0.92, frameEnd: 6.75)
        XCTAssertNil(
            YapIslandDictationTiming.countdown(heardSpeech: tracker.heardSpeech, silence: tracker.silence(at: 6.8))
        )
        XCTAssertEqual(tracker.silence(at: 6.8), 0.05, accuracy: 0.001)
    }

    func testCountdownReachesTheLiveActivitySnapshotOnlyWhileListening() {
        let listening = YapLiveSessionSnapshot.dictating(
            startedAt: now,
            partialText: "hello there",
            finishCountdown: 3
        )
        XCTAssertEqual(listening.finishCountdown, 3)
        let stopped = YapLiveSessionSnapshot.dictating(
            startedAt: now,
            partialText: "hello there",
            isListening: false,
            finishCountdown: 3
        )
        XCTAssertNil(stopped.finishCountdown)
        XCTAssertNil(YapLiveSessionSnapshot.dictating(startedAt: now, partialText: "").finishCountdown)
        // Done is still how a dictation is meant to end. Build 7 put Pause in front of it.
        XCTAssertEqual(
            YapLiveActivityAction.buttons(for: .dictating),
            [.pauseDictation, .finishDictation, .cancelDictation]
        )
    }

    func testIntentWaitsAreBounded() {
        XCTAssertEqual(YapIslandDictationTiming.finishSafetyCap, 12, accuracy: 0.001)
        XCTAssertEqual(YapIslandDictationTiming.launchWait, 1.5, accuracy: 0.001)
    }

    // MARK: - Rank 3: Why A Capture Stopped, And What Happens To Its Audio

    func testStopReasonsAreTheOnesTheLogNames() {
        XCTAssertEqual(
            YapCaptureStopReason.allCases.map(\.rawValue),
            ["user", "silence", "giveUp", "route", "maxDuration", "pausedTooLong", "cancel"]
        )
    }

    func testOnlyCancelThrowsCapturedAudioAway() {
        for reason in YapCaptureStopReason.allCases where reason != .cancel {
            XCTAssertTrue(reason.transcribesCapturedAudio, "\(reason.rawValue) must still be transcribed")
        }
        // A give-up in particular: the detector may have been wrong about nobody speaking.
        XCTAssertTrue(YapCaptureStopReason.giveUp.transcribesCapturedAudio)
        XCTAssertTrue(YapCaptureStopReason.silence.transcribesCapturedAudio)
        XCTAssertFalse(YapCaptureStopReason.cancel.transcribesCapturedAudio)
    }

    // MARK: - Rank 3: Speech Detection

    func testStartHapticIsNeverTakenForSpeech() {
        XCTAssertEqual(YapSpeechActivityTracker.startMask, 0.25, accuracy: 0.001)

        // A loud tap in the first quarter second, by the model and by level.
        var byModel = YapSpeechActivityTracker()
        byModel.ingest(vadProbability: 0.99, frameEnd: 0.2)
        XCTAssertFalse(byModel.heardSpeech)

        var byLevel = YapSpeechActivityTracker()
        for step in 1...12 {
            byLevel.ingest(rms: 0.3, duration: 0.02, frameEnd: Double(step) * 0.02)
        }
        XCTAssertFalse(byLevel.heardSpeech)

        // The same sound after the mask is speech.
        byModel.ingest(vadProbability: 0.99, frameEnd: 0.6)
        XCTAssertTrue(byModel.heardSpeech)
    }

    func testVoiceActivityUsesHysteresis() {
        var tracker = YapSpeechActivityTracker()
        tracker.ingest(vadProbability: 0.5, frameEnd: 0.5)
        XCTAssertFalse(tracker.heardSpeech, "below the speech threshold")
        tracker.ingest(vadProbability: 0.7, frameEnd: 0.8)
        XCTAssertTrue(tracker.isSpeaking)
        XCTAssertEqual(tracker.lastVoiceAt, 0.8, accuracy: 0.001)
        // A dip that does not reach the silence threshold is still the same sentence.
        tracker.ingest(vadProbability: 0.45, frameEnd: 1.05)
        XCTAssertTrue(tracker.isSpeaking)
        XCTAssertEqual(tracker.lastVoiceAt, 1.05, accuracy: 0.001)
        tracker.ingest(vadProbability: 0.1, frameEnd: 1.3)
        XCTAssertFalse(tracker.isSpeaking)
        XCTAssertTrue(tracker.heardSpeech)
        XCTAssertEqual(tracker.silence(at: 3.05), 2.0, accuracy: 0.001)
    }

    func testGrowingTranscriptIsProofOfSpeech() {
        var tracker = YapSpeechActivityTracker()
        // Nothing the detectors noticed: a soft voice in a loud room.
        tracker.ingest(vadProbability: 0.2, frameEnd: 2.0)
        XCTAssertFalse(tracker.heardSpeech)
        XCTAssertEqual(tracker.silence(at: 5), 0)

        tracker.notePartialTextGrew(at: 5.0)
        XCTAssertTrue(tracker.heardSpeech)
        XCTAssertEqual(tracker.lastVoiceAt, 5.0, accuracy: 0.001)
        // So this dictation is no longer given up on as silent.
        XCTAssertNil(YapCaptureStopLogic.reason(
            elapsed: 20,
            heardSpeech: tracker.heardSpeech,
            silence: tracker.silence(at: 20) - 14,
            autoStopAfterSilence: 7,
            giveUpIfSilentFor: 18,
            maximumDuration: 600
        ))
    }

    func testNoiseGateFollowsTheRoom() {
        // A quiet room: a soft voice well under the old fixed -36 dBFS threshold counts.
        var quiet = YapAdaptiveNoiseGate(initialNoiseFloor: 0.001)
        var heard = false
        for _ in 0..<10 {
            heard = quiet.ingest(rms: 0.010, duration: 0.02) || heard
        }
        XCTAssertTrue(heard)
        XCTAssertLessThan(0.010, 0.016, "this voice was below the old threshold")

        // A loud room: the fan settles into the noise floor and is not speech.
        var loud = YapAdaptiveNoiseGate()
        var falseAlarms = 0
        for index in 0..<600 {
            let isSpeech = loud.ingest(rms: 0.02, duration: 0.02)
            if index > 400, isSpeech { falseAlarms += 1 }
        }
        XCTAssertEqual(falseAlarms, 0)
        XCTAssertGreaterThan(loud.threshold, 0.02)
        // Someone talking over the fan is still heard.
        var over = false
        for _ in 0..<10 {
            over = loud.ingest(rms: 0.09, duration: 0.02) || over
        }
        XCTAssertTrue(over)
    }

    func testNoiseGateIgnoresASingleClick() {
        var gate = YapAdaptiveNoiseGate(initialNoiseFloor: 0.002)
        // One 20 ms buffer of a click, then quiet again.
        XCTAssertFalse(gate.ingest(rms: 0.4, duration: 0.02))
        XCTAssertFalse(gate.ingest(rms: 0.002, duration: 0.02))
        XCTAssertFalse(gate.ingest(rms: 0.4, duration: 0.02))
        // Held for long enough it is a voice.
        XCTAssertFalse(gate.ingest(rms: 0.4, duration: 0.02))
        XCTAssertTrue(gate.ingest(rms: 0.4, duration: 0.02))
        XCTAssertLessThanOrEqual(gate.threshold, YapAdaptiveNoiseGate.maximumThreshold)
        XCTAssertGreaterThanOrEqual(gate.threshold, YapAdaptiveNoiseGate.minimumThreshold)
        // Nonsense in is never speech out.
        XCTAssertFalse(gate.ingest(rms: .nan, duration: 0.02))
        XCTAssertFalse(gate.ingest(rms: 0.4, duration: 0))
    }

    // MARK: - Rank 1: A Final Transcription That Cannot Hang

    func testTranscriptionPlanInTheForegroundStartsOnTheNeuralEngine() {
        XCTAssertEqual(
            YapTranscriptionPlan.paths(inBackground: false, neuralEngineStallsInBackground: false, cpuAvailable: true),
            [.neuralEngine, .cpu, .system, .liveTranscript]
        )
        // What happened in the background says nothing about the foreground.
        XCTAssertEqual(
            YapTranscriptionPlan.paths(inBackground: false, neuralEngineStallsInBackground: true, cpuAvailable: true).first,
            .neuralEngine
        )
    }

    func testTranscriptionPlanSkipsAStalledNeuralEngineInTheBackground() {
        XCTAssertEqual(
            YapTranscriptionPlan.paths(inBackground: true, neuralEngineStallsInBackground: true, cpuAvailable: true),
            [.cpu, .system, .liveTranscript]
        )
        // Not known to stall yet: it is tried, with the CPU right behind it.
        XCTAssertEqual(
            YapTranscriptionPlan.paths(inBackground: true, neuralEngineStallsInBackground: false, cpuAvailable: true),
            [.neuralEngine, .cpu, .system, .liveTranscript]
        )
    }

    func testTranscriptionPlanAlwaysEndsInSomethingThatCannotStall() {
        for background in [false, true] {
            for stalls in [false, true] {
                for cpu in [false, true] {
                    let paths = YapTranscriptionPlan.paths(
                        inBackground: background,
                        neuralEngineStallsInBackground: stalls,
                        cpuAvailable: cpu
                    )
                    XCTAssertEqual(paths.last, .liveTranscript)
                    XCTAssertTrue(paths.contains(.system))
                    XCTAssertEqual(paths.contains(.cpu), cpu)
                    XCTAssertEqual(Set(paths).count, paths.count)
                }
            }
        }
        // No room for a second copy of Parakeet, and a stalled Neural Engine: Apple's
        // recognizer reads the same audio.
        XCTAssertEqual(
            YapTranscriptionPlan.paths(inBackground: true, neuralEngineStallsInBackground: true, cpuAvailable: false),
            [.system, .liveTranscript]
        )
    }

    func testTranscriptionDeadlinesAreBounded() {
        // In the background the Neural Engine is given four seconds at most.
        XCTAssertEqual(YapTranscriptionPlan.neuralEngineDeadline(audioSeconds: 3, inBackground: true), 2.5, accuracy: 0.001)
        XCTAssertEqual(YapTranscriptionPlan.neuralEngineDeadline(audioSeconds: 20, inBackground: true), 3.6, accuracy: 0.001)
        XCTAssertEqual(YapTranscriptionPlan.neuralEngineDeadline(audioSeconds: 600, inBackground: true), 4.0, accuracy: 0.001)
        // On screen a long dictation gets longer, and still not forever.
        XCTAssertEqual(YapTranscriptionPlan.neuralEngineDeadline(audioSeconds: 3, inBackground: false), 4.0, accuracy: 0.001)
        XCTAssertEqual(YapTranscriptionPlan.neuralEngineDeadline(audioSeconds: 600, inBackground: false), 10.0, accuracy: 0.001)
        XCTAssertEqual(YapTranscriptionPlan.cpuDeadline(audioSeconds: 2), 6.0, accuracy: 0.001)
        XCTAssertEqual(YapTranscriptionPlan.cpuDeadline(audioSeconds: 600), 30.0, accuracy: 0.001)
        XCTAssertEqual(YapTranscriptionPlan.systemDeadline(audioSeconds: 1), 4.0, accuracy: 0.001)
        XCTAssertEqual(YapTranscriptionPlan.systemDeadline(audioSeconds: 600), 20.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(YapTranscriptionPlan.backgroundCanaryDeadline, 4.0)
    }

    func testDeadlineReturnsTheAnswerWhenItComesInTime() async {
        let value = await yapWithDeadline(2.0) { () -> String in "transcribed" }
        XCTAssertEqual(value, "transcribed")
    }

    func testDeadlineGivesUpOnWorkThatStalls() async {
        let started = Date()
        // Stands in for a Neural Engine prediction that iOS has suspended.
        let value = await yapWithDeadline(0.15) { () -> String in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return "too late"
        }
        XCTAssertNil(value)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "the stalled work must not be waited for")
    }

    func testDeadlineKeepsAnEmptyAnswerApartFromNoAnswer() async {
        // A recognizer that answered "nothing was said" has answered.
        let empty: String?? = await yapWithDeadline(1.0) { () -> String? in nil }
        XCTAssertTrue(empty == .some(.none))
        let never: String?? = await yapWithDeadline(0.05) { () -> String? in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return "x"
        }
        XCTAssertTrue(never == .none)
    }

    func testOneAnswerKeepsTheFirst() async {
        let answer = YapOneAnswer<Int>()
        XCTAssertFalse(answer.isAnswered)
        answer.give(1)
        answer.give(2)
        XCTAssertTrue(answer.isAnswered)
        let value = await answer.wait()
        XCTAssertEqual(value, 1)

        let late = YapOneAnswer<String>()
        Task.detached {
            try? await Task.sleep(nanoseconds: 50_000_000)
            late.give("arrived")
        }
        let waited = await late.wait()
        XCTAssertEqual(waited, "arrived")
    }

    // MARK: - Rank 1: The Language Model

    func testRewriteTimeoutGrowsWithTheDictation() {
        XCTAssertEqual(YapRewriteTimeout.seconds(wordCount: 0), 2.8, accuracy: 0.001)
        XCTAssertEqual(YapRewriteTimeout.seconds(wordCount: 10), 2.8, accuracy: 0.001)
        XCTAssertEqual(YapRewriteTimeout.seconds(wordCount: 16), 2.8, accuracy: 0.001)
        XCTAssertEqual(YapRewriteTimeout.seconds(wordCount: 30), 3.5, accuracy: 0.001)
        XCTAssertEqual(YapRewriteTimeout.seconds(wordCount: 60), 5.0, accuracy: 0.001)
        XCTAssertEqual(YapRewriteTimeout.seconds(wordCount: 400), 5.0, accuracy: 0.001)
        XCTAssertEqual(YapRewriteTimeout.seconds(wordCount: -4), 2.8, accuracy: 0.001)
        // Never the old fixed 2.5 seconds, however short the text.
        XCTAssertGreaterThan(YapRewriteTimeout.seconds(for: "ok"), 2.5)
        let paragraph = Array(repeating: "word", count: 40).joined(separator: " ")
        XCTAssertEqual(YapRewriteTimeout.seconds(for: paragraph), 4.0, accuracy: 0.001)
    }

    func testThrottlingIsToldApartFromFailure() {
        // The same error under the two SDKs Yap is built with.
        XCTAssertEqual(
            YapRewriteFailure.classify("FoundationModels.LanguageModelSession.GenerationError.rateLimited(Context)"),
            .throttled
        )
        XCTAssertEqual(
            YapRewriteFailure.classify("FoundationModels.LanguageModelError.rateLimited(RateLimited)"),
            .throttled
        )
        XCTAssertEqual(
            YapRewriteFailure.classify("FoundationModels.LanguageModelSession.Error.concurrentRequests"),
            .throttled
        )
        XCTAssertEqual(
            YapRewriteFailure.classify("LanguageModelSession.GenerationError.exceededContextWindowSize(Context)"),
            .contextLimit
        )
        XCTAssertEqual(YapRewriteFailure.classify("LanguageModelError.contextSizeExceeded(x)"), .contextLimit)
        XCTAssertEqual(YapRewriteFailure.classify("GenerationError.guardrailViolation(Context)"), .other)
        XCTAssertEqual(YapRewriteFailure.classify(""), .other)
    }

    func testThrottledPolishKeepsTheTextAndIsNotLoggedAsAFailure() async {
        var options = YapDictationOptions(settings: YapSettings())
        options.smartRewriteEnabled = true
        let stages = YapDictationStages(rewrite: { _ in .throttled })
        let spoken = "so the build went out this morning and the keyboard is a lot faster than it was last week"
        let result = await YapDictationPipeline.run(spoken, options: options, stages: stages)
        XCTAssertEqual(result.rewrite, .throttled)
        XCTAssertEqual(result.rewrite.logValue, "throttled")
        XCTAssertNotEqual(result.rewrite.logValue, YapRewriteOutcome.failed.logValue)
        XCTAssertFalse(result.text.isEmpty)
        // Exactly what the earlier stages made of it.
        XCTAssertEqual(result.text, YapDictationPipeline.runWithoutRewrite(spoken, options: options, stages: stages).text)
    }

    func testPromptPrefixIsTheStartOfEveryPrompt() throws {
        let text = "so the build went out this morning and the keyboard is a lot faster than it was"
        let request = try XCTUnwrap(YapDictationRewriter.makeRequest(text))
        XCTAssertEqual(YapDictationRewriter.promptPrefix(), "Clean:\n\"\"\"\n")
        XCTAssertTrue(request.prompt.hasPrefix(YapDictationRewriter.promptPrefix()))
        XCTAssertTrue(request.prompt.hasSuffix("\n\"\"\""))
        // Without learned hints the instructions are the ones the warmed session was
        // built from, so that session can be used as it is.
        XCTAssertEqual(request.system, YapDictationRewriter.systemPrompt)
        XCTAssertEqual(request.examples, YapDictationRewriter.fewShotMessages)
    }

    // MARK: - Rank 2: Starting The Microphone

    func testEngineStartLadderHasThreeAttemptsWithShortBackoff() {
        XCTAssertEqual(YapEngineStartLadder.attempts, 3)
        XCTAssertEqual(YapEngineStartLadder.delay(beforeAttempt: 1), 0, accuracy: 0.0001)
        XCTAssertEqual(YapEngineStartLadder.delay(beforeAttempt: 2), 0.12, accuracy: 0.0001)
        XCTAssertEqual(YapEngineStartLadder.delay(beforeAttempt: 3), 0.24, accuracy: 0.0001)
        XCTAssertTrue(YapEngineStartLadder.shouldRetry(afterAttempt: 1))
        XCTAssertTrue(YapEngineStartLadder.shouldRetry(afterAttempt: 2))
        XCTAssertFalse(YapEngineStartLadder.shouldRetry(afterAttempt: 3))
        // All three attempts fit well inside the time an App Intent waits for the microphone.
        let total = (1...YapEngineStartLadder.attempts).map(YapEngineStartLadder.delay(beforeAttempt:)).reduce(0, +)
        XCTAssertLessThan(total, 1.0)
    }

    // MARK: - Rank 5: Live Transcript Of A Long Dictation

    func testShortDictationIsTranscribedWhole() {
        let tenSeconds = [Float](repeating: 0.1, count: 16_000 * 10)
        XCTAssertNil(YapPartialTranscript.cutOffset(tail: tenSeconds))
        XCTAssertNil(YapPartialTranscript.cutOffset(tail: [Float](repeating: 0.1, count: 16_000 * 18)))
        XCTAssertNil(YapPartialTranscript.cutOffset(tail: []))
    }

    func testLongDictationIsCutAtAPause() throws {
        // Twenty seconds of talking with half a second of quiet starting at 11 s.
        var samples = [Float](repeating: 0.2, count: 16_000 * 20)
        let pause = (16_000 * 11)..<(16_000 * 11 + 8_000)
        for index in pause {
            samples[index] = 0.0005
        }
        let cut = try XCTUnwrap(YapPartialTranscript.cutOffset(tail: samples))
        XCTAssertTrue(pause.contains(cut), "cut at \(Double(cut) / 16_000)s, outside the pause")
        // Always inside the window that is searched.
        XCTAssertGreaterThanOrEqual(cut, 16_000 * 8)
        XCTAssertLessThanOrEqual(cut, 16_000 * 14)
    }

    func testLongDictationKeepsEverythingFromTheStart() {
        var transcript = YapPartialTranscript()
        XCTAssertEqual(transcript.text, "")
        transcript.setTail("so the first thing I wanted to say")
        XCTAssertEqual(transcript.text, "so the first thing I wanted to say")

        // The tail got long: its first eleven seconds are committed.
        transcript.commit(text: "So the first thing I wanted to say is this.", upTo: 16_000 * 11)
        XCTAssertEqual(transcript.committedSamples, 16_000 * 11)
        XCTAssertEqual(transcript.tailText, "")
        transcript.setTail("  And the second thing ")
        XCTAssertEqual(transcript.text, "So the first thing I wanted to say is this. And the second thing")

        // And again, well past the thirty seconds the old live transcript stopped at.
        transcript.commit(text: "And the second thing is that.", upTo: 16_000 * 12)
        transcript.commit(text: "Third.", upTo: 16_000 * 13)
        transcript.setTail("Then the last one")
        XCTAssertEqual(transcript.committedSamples, 16_000 * 36)
        XCTAssertEqual(
            transcript.text,
            "So the first thing I wanted to say is this. And the second thing is that. Third. Then the last one"
        )
        XCTAssertTrue(transcript.text.hasPrefix("So the first thing"), "the beginning is never dropped")

        // A commit of nothing changes nothing.
        let before = transcript
        transcript.commit(text: "ignored", upTo: 0)
        XCTAssertEqual(transcript, before)
    }

    func testTailStaysShortHoweverLongTheDictation() {
        // What is transcribed again each second never grows past the tail limit.
        var committed = 0
        var total = 0
        var longestTail = 0
        for _ in 0..<600 {
            total += 16_000
            let tail = [Float](repeating: 0.2, count: total - committed)
            if let cut = YapPartialTranscript.cutOffset(tail: tail) {
                committed += cut
            }
            longestTail = max(longestTail, total - committed)
        }
        XCTAssertLessThanOrEqual(Double(longestTail) / 16_000, YapPartialTranscript.maximumTail + 1)
        XCTAssertGreaterThan(committed, 16_000 * 500)
    }

    // MARK: - Rank 4: Stay Ready For

    func testStayReadyChoicesAndDefault() {
        XCTAssertEqual(YapSettings.keepWarmChoices, [2, 5, 10, 15, 30])
        XCTAssertEqual(YapSettings.defaultKeepWarmMinutes, 5)
        XCTAssertEqual(YapSettings().bridgeKeepWarmMinutes, 5)
        XCTAssertTrue(YapSettings.keepWarmChoices.contains(YapSettings.defaultKeepWarmMinutes))
        XCTAssertEqual(YapSettings.keepWarmLabel(2), "2 minutes")
        XCTAssertEqual(YapSettings.keepWarmLabel(30), "30 minutes")
        XCTAssertEqual(YapSettings.keepWarmLabel(1), "1 minute")
    }

    func testNewInstallGetsFiveMinutesAndAnExistingChoiceIsKept() throws {
        // Nothing saved yet.
        let fresh = try JSONDecoder().decode(YapSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(fresh.bridgeKeepWarmMinutes, 5)

        // Someone who chose fifteen minutes keeps fifteen.
        let fifteen = try JSONDecoder().decode(YapSettings.self, from: Data(#"{"bridgeKeepWarmMinutes":15}"#.utf8))
        XCTAssertEqual(fifteen.bridgeKeepWarmMinutes, 15)

        // An hour is no longer offered: the longest that is.
        let hour = try JSONDecoder().decode(YapSettings.self, from: Data(#"{"bridgeKeepWarmMinutes":60}"#.utf8))
        XCTAssertEqual(hour.bridgeKeepWarmMinutes, 30)
        XCTAssertEqual(YapSettings.normalizedKeepWarmMinutes(60), 30)
        XCTAssertEqual(YapSettings.normalizedKeepWarmMinutes(7), 5)
        XCTAssertEqual(YapSettings.normalizedKeepWarmMinutes(1), 2)
        XCTAssertEqual(YapSettings.normalizedKeepWarmMinutes(0), 2)
        for choice in YapSettings.keepWarmChoices {
            XCTAssertEqual(YapSettings.normalizedKeepWarmMinutes(choice), choice)
        }
    }

    func testStayReadyChoiceSurvivesTheStore() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertEqual(store.loadSettings().bridgeKeepWarmMinutes, 5)
        for choice in YapSettings.keepWarmChoices {
            var settings = store.loadSettings()
            settings.bridgeKeepWarmMinutes = choice
            store.saveSettings(settings)
            XCTAssertEqual(store.loadSettings().bridgeKeepWarmMinutes, choice)
        }
    }

    // MARK: - Rank 4: Cold-Wake Return

    func testAnchorCarriesTheFieldsTraits() throws {
        let anchor = anchor(fieldA, "Hello", traits: messageTraits)
        XCTAssertEqual(anchor.traits, messageTraits)
        let decoded = try JSONDecoder().decode(YapDocumentAnchor.self, from: JSONEncoder().encode(anchor))
        XCTAssertEqual(decoded, anchor)

        // An anchor saved by an earlier build has none, and still decodes.
        let legacy = try JSONDecoder().decode(
            YapDocumentAnchor.self,
            from: Data(#"{"documentID":"X","contextLength":0,"anchoredAt":1800000000}"#.utf8)
        )
        XCTAssertNil(legacy.traits)
        XCTAssertFalse(legacy.hasSameTraits(as: anchor))
        XCTAssertFalse(anchor.hasSameTraits(as: legacy))
        XCTAssertTrue(anchor.hasSameTraits(as: self.anchor(fieldB, "other", traits: messageTraits)))
        XCTAssertFalse(anchor.hasSameTraits(as: self.anchor(fieldA, "Hello", traits: searchTraits)))
    }

    func testEmptyToEmptyCountsAsIdenticalContext() {
        let before = anchor(fieldA, "", traits: messageTraits)
        let after = anchor(fieldB, nil, traits: messageTraits)
        XCTAssertTrue(before.hasIdenticalContext(as: after))
        // On its own that proves nothing, which is why the strict check still says no.
        XCTAssertFalse(before.hasSameContext(as: after))
        XCTAssertFalse(before.hasIdenticalContext(as: anchor(fieldB, "Hi", traits: messageTraits)))
        XCTAssertTrue(
            anchor(fieldA, "Hi", traits: messageTraits).hasIdenticalContext(as: anchor(fieldB, "Hi", traits: messageTraits))
        )
    }

    func testColdWakeReturnToWhatLooksLikeTheSameEmptyFieldIsOffered() {
        // iOS gives the field a new identifier on the way back, and it is empty: the
        // same as an empty field of another app, so it is never typed by itself.
        let asked = anchor(fieldA, "", traits: messageTraits)
        let returned = anchor(fieldB, "", traits: messageTraits)
        let decision = YapPendingDeliveryLogic.decide(
            anchor: asked,
            current: returned,
            completedAt: now.addingTimeInterval(-1),
            wake: wake(secondsAgo: 12, appearances: 1),
            now: now
        )
        XCTAssertEqual(decision, .askFirst(.likelySameField))
        XCTAssertFalse(decision.insertsWithoutAsking)
    }

    func testColdWakeReturnToAFieldWithNoNameAsksFirst() {
        // The same few words in the same kind of field, and iOS does not say which field it is.
        let asked = anchor(fieldA, "Ok ", traits: messageTraits)
        let returned = anchor(nil, "Ok ", traits: messageTraits)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(
                anchor: asked,
                current: returned,
                completedAt: now,
                wake: wake(),
                now: now
            ),
            .askFirst(.unverifiable)
        )
    }

    func testColdWakeReturnToADifferentKindOfFieldAsksFirst() {
        // Both empty, but one is a message field and the other a search field.
        let asked = anchor(fieldA, "", traits: messageTraits)
        let returned = anchor(fieldB, "", traits: searchTraits)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: asked, current: returned, completedAt: now, wake: wake(), now: now),
            .askFirst(.documentChanged)
        )
        // A build that recorded no traits cannot vouch for the field either.
        let untyped = anchor(fieldA, "", traits: nil)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: untyped, current: returned, completedAt: now, wake: wake(), now: now),
            .askFirst(.restrictedField)
        )
    }

    func testColdWakeReturnWithDifferentTextAsksFirst() {
        let asked = anchor(fieldA, "", traits: messageTraits)
        // Same kind of field, but there is a draft in this one: another chat.
        let returned = anchor(fieldB, "On my way", traits: messageTraits)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: asked, current: returned, completedAt: now, wake: wake(), now: now),
            .askFirst(.documentChanged)
        )
    }

    func testColdWakeReturnIsOnlyTrustedOnTheFirstAppearance() {
        let asked = anchor(fieldA, "", traits: messageTraits)
        let returned = anchor(fieldB, "", traits: messageTraits)
        for appearances in [0, 2, 3] {
            XCTAssertEqual(
                YapPendingDeliveryLogic.decide(
                    anchor: asked,
                    current: returned,
                    completedAt: now,
                    wake: wake(appearances: appearances),
                    now: now
                ),
                .askFirst(.documentChanged),
                "appearance \(appearances)"
            )
        }
        XCTAssertTrue(YapWakeReturn(wokeAt: now, appearances: 1).isFirstAppearance)
        XCTAssertFalse(YapWakeReturn(wokeAt: now).isFirstAppearance)
    }

    func testColdWakeReturnIsOnlyTrustedForNinetySeconds() {
        XCTAssertEqual(YapPendingDeliveryLogic.maximumWakeAge, 90)
        let asked = anchor(fieldA, "", traits: messageTraits)
        let returned = anchor(fieldB, "", traits: messageTraits)
        func decide(wokeSecondsAgo: TimeInterval) -> YapPendingDeliveryDecision {
            YapPendingDeliveryLogic.decide(
                anchor: asked,
                current: returned,
                completedAt: now.addingTimeInterval(-2),
                wake: wake(secondsAgo: wokeSecondsAgo),
                now: now
            )
        }
        XCTAssertEqual(decide(wokeSecondsAgo: 89), .askFirst(.likelySameField))
        XCTAssertEqual(decide(wokeSecondsAgo: 90), .askFirst(.likelySameField))
        XCTAssertEqual(decide(wokeSecondsAgo: 91), .askFirst(.documentChanged))
        // A wake stamped in the future is a clock change, not evidence.
        XCTAssertEqual(decide(wokeSecondsAgo: -30), .askFirst(.documentChanged))
    }

    func testStaleTextIsNeverAutoInserted() {
        let asked = anchor(fieldA, "", traits: messageTraits)
        let returned = anchor(fieldB, "", traits: messageTraits)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(
                anchor: asked,
                current: returned,
                completedAt: now.addingTimeInterval(-(YapPendingDeliveryLogic.maximumResultAge + 1)),
                wake: wake(secondsAgo: 70),
                now: now
            ),
            .askFirst(.stale)
        )
    }

    func testWithoutAWakeNothingIsSoftVerified() {
        // A dictation started with the bridge already warm never left the app, so there
        // is no trip to vouch for a field with a new identifier.
        let asked = anchor(fieldA, "", traits: messageTraits)
        let returned = anchor(fieldB, "", traits: messageTraits)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: asked, current: returned, completedAt: now, now: now),
            .askFirst(.documentChanged)
        )
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: nil, current: returned, completedAt: now, wake: wake(), now: now),
            .askFirst(.unverifiable)
        )
    }

    func testCertainMatchesStillInsertPlainly() {
        // The same document. A search field is not the message field it was asked for in, whatever
        // document it says it is, and the same draft in another document is another draft.
        func decide(_ context: String, _ id: UUID, _ traits: YapTextTraitsFingerprint, _ wake: YapWakeReturn) -> YapPendingDeliveryDecision {
            YapPendingDeliveryLogic.decide(
                anchor: anchor(fieldA, context, traits: messageTraits), current: anchor(id, context, traits: traits),
                completedAt: now, wake: wake, now: now
            )
        }
        XCTAssertEqual(decide("", fieldA, messageTraits, wake(appearances: 4)), .insert)
        XCTAssertEqual(decide("", fieldA, searchTraits, wake(appearances: 4)), .askFirst(.documentChanged))
        let long = "Thanks for the update, I will look at it"
        XCTAssertEqual(decide(long, fieldA, messageTraits, wake()), .insert)
        XCTAssertFalse(decide(long, fieldB, messageTraits, wake()).insertsWithoutAsking)
        XCTAssertEqual(decide(long, fieldB, searchTraits, wake()), .askFirst(.documentChanged))
        XCTAssertTrue(YapPendingDeliveryDecision.insert.insertsWithoutAsking)
        XCTAssertFalse(YapPendingDeliveryDecision.askFirst(.stale).insertsWithoutAsking)
    }

    func testWakeTravelsWithTheSavedRequest() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        var request = YapKeyboardPendingRequest(
            trigger: .tap,
            anchor: anchor(fieldA, "", traits: messageTraits),
            wake: YapWakeReturn(wokeAt: now)
        )
        store.savePendingKeyboardRequest(request)
        // The keyboard process is recreated on the way back and counts its appearance.
        var reloaded = try XCTUnwrap(store.loadPendingKeyboardRequest())
        XCTAssertEqual(reloaded.wake?.appearances, 0)
        reloaded.wake?.appearances += 1
        store.savePendingKeyboardRequest(reloaded)
        request = try XCTUnwrap(store.loadPendingKeyboardRequest())
        XCTAssertEqual(request.wake?.isFirstAppearance, true)
        XCTAssertEqual(request.anchor?.traits, messageTraits)

        // A request saved by an earlier build has no wake, and still decodes.
        let legacy = try JSONDecoder().decode(
            YapKeyboardPendingRequest.self,
            from: Data(#"{"id":"AAAAAAAA-0000-4000-8000-000000000001","startedAt":1800000000,"trigger":"tap"}"#.utf8)
        )
        XCTAssertNil(legacy.wake)
        XCTAssertNil(legacy.anchor)
    }

    // MARK: - Rank 4: Action Button Straight Into Yap Keyboard

    func testPresenceIsOnlyUsableWhileFreshVisibleAndAnchored() {
        let here = anchor(fieldA, "Hey", traits: messageTraits)
        let visible = YapActiveKeyboardPresence(isVisible: true, updatedAt: now, anchor: here)
        XCTAssertTrue(visible.canReceive(now: now))
        XCTAssertTrue(visible.canReceive(now: now.addingTimeInterval(3.9)))
        // The keyboard's app was suspended, or the keyboard went away without saying so.
        XCTAssertFalse(visible.canReceive(now: now.addingTimeInterval(4)))
        XCTAssertFalse(visible.canReceive(now: now.addingTimeInterval(60)))
        // A clock change.
        XCTAssertFalse(visible.canReceive(now: now.addingTimeInterval(-5)))

        XCTAssertFalse(YapActiveKeyboardPresence(isVisible: false, updatedAt: now, anchor: here).canReceive(now: now))
        // Nowhere it can name: nothing is aimed at a field that cannot be checked.
        XCTAssertFalse(YapActiveKeyboardPresence(isVisible: true, updatedAt: now).canReceive(now: now))
        XCTAssertFalse(
            YapActiveKeyboardPresence(isVisible: true, updatedAt: now, anchor: anchor(nil, "Hey", traits: messageTraits))
                .canReceive(now: now)
        )
        // The heartbeat is well inside the freshness window, so one missed beat is fine.
        XCTAssertLessThan(YapActiveKeyboardPresence.heartbeatInterval * 2, YapActiveKeyboardPresence.freshness)
    }

    func testActionButtonDictationIsRoutedToAVisibleKeyboard() {
        let here = anchor(fieldA, "", traits: messageTraits)
        let presence = YapActiveKeyboardPresence(isVisible: true, updatedAt: now, anchor: here)
        XCTAssertEqual(
            YapKeyboardDirectInsert.route(presence: presence, now: now.addingTimeInterval(1)),
            .keyboard(documentID: fieldA.uuidString)
        )
        // No keyboard, a hidden one, or a stale one: clipboard, history and the Mac.
        XCTAssertEqual(YapKeyboardDirectInsert.route(presence: nil, now: now), .standard)
        XCTAssertEqual(
            YapKeyboardDirectInsert.route(
                presence: YapActiveKeyboardPresence(isVisible: false, updatedAt: now, anchor: here),
                now: now
            ),
            .standard
        )
        XCTAssertEqual(
            YapKeyboardDirectInsert.route(presence: presence, now: now.addingTimeInterval(30)),
            .standard
        )
    }

    func testKeyboardTypesADeliveryMeantForItsField() {
        let id = UUID()
        let delivery = YapKeyboardDirectDelivery(id: id, text: "Running late.", createdAt: now, documentID: fieldA.uuidString)
        let here = anchor(fieldA, "", traits: messageTraits)
        // Lifted: no keyboard-initiated request is needed for this to be accepted.
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(delivery, current: here, isOnScreen: true, handled: nil, now: now),
            .insert
        )
        XCTAssertEqual(delivery.source, .actionButton)
    }

    func testKeyboardAsksFirstWhenTheCursorMovedToAnotherField() {
        let delivery = YapKeyboardDirectDelivery(id: UUID(), text: "Running late.", createdAt: now, documentID: fieldA.uuidString)
        // Another chat was opened between Yap deciding and the keyboard hearing of it.
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(
                delivery,
                current: anchor(fieldB, "", traits: messageTraits),
                isOnScreen: true,
                handled: nil,
                now: now
            ),
            .askFirst
        )
        // A field with no identifier cannot be matched: ask.
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(
                delivery,
                current: anchor(nil, "", traits: messageTraits),
                isOnScreen: true,
                handled: nil,
                now: now
            ),
            .askFirst
        )
    }

    func testKeyboardIgnoresDeliveriesThatAreNotForItNow() {
        let id = UUID()
        let here = anchor(fieldA, "", traits: messageTraits)
        let delivery = YapKeyboardDirectDelivery(id: id, text: "Running late.", createdAt: now, documentID: fieldA.uuidString)

        // Not on screen: it could not say where the cursor is.
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(delivery, current: here, isOnScreen: false, handled: nil, now: now),
            .ignore
        )
        // Already typed once.
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(delivery, current: here, isOnScreen: true, handled: id, now: now),
            .ignore
        )
        // Left over from a while ago.
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(
                delivery,
                current: here,
                isOnScreen: true,
                handled: nil,
                now: now.addingTimeInterval(YapKeyboardDirectInsert.deliveryLifetime + 0.5)
            ),
            .ignore
        )
        // Nothing to type.
        let blank = YapKeyboardDirectDelivery(id: UUID(), text: "  \n", createdAt: now, documentID: fieldA.uuidString)
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(blank, current: here, isOnScreen: true, handled: nil, now: now),
            .ignore
        )
        // Only an Action Button dictation travels this way.
        let fromKeyboard = YapKeyboardDirectDelivery(
            id: UUID(),
            text: "Running late.",
            createdAt: now,
            documentID: fieldA.uuidString,
            source: .keyboard
        )
        XCTAssertEqual(
            YapKeyboardDirectInsert.accept(fromKeyboard, current: here, isOnScreen: true, handled: nil, now: now),
            .ignore
        )
    }

    func testDeliverySlotIsTypedOnce() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertNil(store.loadKeyboardDelivery())

        let id = UUID()
        store.postKeyboardDelivery(YapKeyboardDirectDelivery(id: id, text: "On my way.", documentID: fieldA.uuidString))
        XCTAssertEqual(store.loadKeyboardDelivery()?.id, id)
        let taken = try XCTUnwrap(store.consumeKeyboardDelivery())
        XCTAssertEqual(taken.text, "On my way.")
        XCTAssertEqual(taken.documentID, fieldA.uuidString)
        XCTAssertNil(store.consumeKeyboardDelivery(), "a second keyboard process finds nothing to type")
        XCTAssertNil(store.loadKeyboardDelivery())
    }

    func testAckDecidesWhetherTheMacIsSkipped() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let id = UUID()
        XCTAssertFalse(YapKeyboardDirectInsert.isHandled(store.loadKeyboardDeliveryAck(), for: id))

        store.saveKeyboardDeliveryAck(YapKeyboardDeliveryAck(id: id, outcome: .inserted))
        let inserted = store.loadKeyboardDeliveryAck()
        XCTAssertTrue(YapKeyboardDirectInsert.isInserted(inserted, for: id))
        XCTAssertTrue(YapKeyboardDirectInsert.isHandled(inserted, for: id), "typed on the iPhone: not sent to the Mac too")
        // An answer for another dictation says nothing about this one.
        XCTAssertFalse(YapKeyboardDirectInsert.isHandled(inserted, for: UUID()))

        // Waiting behind Insert and Discard: the keyboard has it, the Mac is still skipped.
        let pending = YapKeyboardDeliveryAck(id: id, outcome: .pending)
        XCTAssertTrue(YapKeyboardDirectInsert.isHandled(pending, for: id))
        XCTAssertFalse(YapKeyboardDirectInsert.isInserted(pending, for: id))

        // The keyboard could not take it: the usual way, Mac included.
        let ignored = YapKeyboardDeliveryAck(id: id, outcome: .ignored)
        XCTAssertFalse(YapKeyboardDirectInsert.isHandled(ignored, for: id))

        // A new delivery clears the answer to the one before it.
        store.postKeyboardDelivery(YapKeyboardDirectDelivery(id: UUID(), text: "Next.", documentID: fieldA.uuidString))
        XCTAssertNil(store.loadKeyboardDeliveryAck())
    }

    func testWithdrawnDeliveryIsNotTypedLate() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let id = UUID()
        store.postKeyboardDelivery(YapKeyboardDirectDelivery(id: id, text: "On my way.", documentID: fieldA.uuidString))
        // The keyboard never answered, and Yap takes the text back before going to the Mac.
        XCTAssertNotNil(store.consumeKeyboardDelivery())
        XCTAssertNil(store.loadKeyboardDelivery())
        // Had the keyboard taken it first, there would be nothing left to take back, which
        // is how Yap knows the keyboard has it.
        XCTAssertNil(store.consumeKeyboardDelivery())
    }

    func testPresenceSurvivesTheStoreAndIsClearedOnDisappear() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertNil(store.loadActiveKeyboardPresence())
        XCTAssertEqual(YapKeyboardDirectInsert.route(presence: store.loadActiveKeyboardPresence()), .standard)

        // viewDidAppear.
        store.saveActiveKeyboardPresence(YapActiveKeyboardPresence(
            isVisible: true,
            anchor: YapDocumentAnchor(documentID: fieldA, contextBeforeInput: "Hey", traits: messageTraits)
        ))
        let visible = try XCTUnwrap(store.loadActiveKeyboardPresence())
        XCTAssertEqual(visible.anchor?.documentID, fieldA.uuidString)
        XCTAssertEqual(visible.anchor?.traits, messageTraits)
        XCTAssertEqual(YapKeyboardDirectInsert.route(presence: visible), .keyboard(documentID: fieldA.uuidString))

        // viewWillDisappear.
        store.saveActiveKeyboardPresence(YapActiveKeyboardPresence(isVisible: false))
        XCTAssertEqual(YapKeyboardDirectInsert.route(presence: store.loadActiveKeyboardPresence()), .standard)
        store.clearActiveKeyboardPresence()
        XCTAssertNil(store.loadActiveKeyboardPresence())
    }

    func testDirectInsertCanBeUndoneInOneTap() {
        // What the keyboard records when it types a delivery, and what Undo takes back.
        var undo = YapKeyboardUndoStack()
        let typed = "Running late, be there in ten. "
        undo.record(typed)
        XCTAssertTrue(undo.canUndo)
        XCTAssertEqual(undo.popForUndo(contextBeforeInput: "Hey! " + typed), typed.count)
        XCTAssertFalse(undo.canUndo)

        // If the user typed on after it, Undo is withdrawn instead of eating their words.
        var edited = YapKeyboardUndoStack()
        edited.record(typed)
        XCTAssertFalse(edited.validate(contextBeforeInput: "Hey! " + typed + "See you"))
        XCTAssertFalse(edited.canUndo)
    }

    func testInsertedInKeyboardResult() throws {
        let text = "Running late, be there in ten."
        let completion = YapDictationCompletion.insertedInKeyboard(text: text)
        XCTAssertEqual(completion.kind, .insertedInKeyboard)
        XCTAssertEqual(completion.title, "Inserted in Keyboard")
        XCTAssertEqual(completion.detail, "Also copied to clipboard · 6 words")
        XCTAssertEqual(completion.wordCount, 6)
        XCTAssertTrue(completion.isSuccess)
        XCTAssertEqual(completion.symbolName, "keyboard")
        // It is not a paste on the Mac, and must not read like one.
        XCTAssertNotEqual(completion.kind, .pastedOnMac)

        let decoded = try JSONDecoder().decode(YapDictationCompletion.self, from: JSONEncoder().encode(completion))
        XCTAssertEqual(decoded, completion)

        let snapshot = YapLiveSessionSnapshot.completed(startedAt: now, text: text, completion: completion)
        XCTAssertEqual(snapshot.mode, .completed)
        XCTAssertEqual(snapshot.turnCount, 6)
        XCTAssertNil(snapshot.finishCountdown)
    }

    func testDictationStillGoesToHistoryAsActionButton() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let item = YapDictationItem(
            rawText: "um running late",
            formattedText: "Running late.",
            source: .actionButton
        )
        store.appendDictation(item)
        store.postKeyboardDelivery(YapKeyboardDirectDelivery(id: item.id, text: item.formattedText, documentID: fieldA.uuidString))
        // Typed by the keyboard, and still an Action Button dictation in history.
        XCTAssertEqual(store.loadHistory().first?.id, item.id)
        XCTAssertEqual(store.loadHistory().first?.source, .actionButton)
        XCTAssertEqual(store.loadKeyboardDelivery()?.id, item.id)
    }

    // MARK: - Rank 4: Yap Dictate Control State

    func testControlStateFollowsTheDictation() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertFalse(store.isDictationActive(now: now))

        XCTAssertTrue(store.setDictationActive(true, now: now), "changed: the control is redrawn")
        XCTAssertTrue(store.isDictationActive(now: now))
        XCTAssertFalse(store.setDictationActive(true, now: now), "unchanged: no redraw")

        XCTAssertTrue(store.setDictationActive(false, now: now.addingTimeInterval(20)))
        XCTAssertFalse(store.isDictationActive(now: now.addingTimeInterval(20)))
        XCTAssertFalse(store.setDictationActive(false, now: now.addingTimeInterval(21)))
    }

    func testControlStateLeftByACrashExpires() {
        let stuck = YapDictationActivityState(isDictating: true, updatedAt: now)
        XCTAssertTrue(stuck.isActive(now: now.addingTimeInterval(9 * 60)))
        // Longer than any dictation can run: the flag is not believed.
        XCTAssertFalse(stuck.isActive(now: now.addingTimeInterval(YapDictationActivityState.lifetime)))
        XCTAssertFalse(stuck.isActive(now: now.addingTimeInterval(-30)))
        XCTAssertFalse(YapDictationActivityState(isDictating: false, updatedAt: now).isActive(now: now))
    }

    // MARK: - Rank 5: Finding The Mac Ahead Of Time

    func testProbeAsksEveryAddressAtOnceAndReturnsTheFirstToAnswer() async {
        let bonjour = YapSyncEndpoint(bonjourName: "Mac Studio")
        let lan = YapSyncEndpoint(host: "192.168.1.20")
        let tailscale = YapSyncEndpoint(host: "mac.tailnet.ts.net")

        let transport = RacingTransport { endpoint, _ in
            if endpoint == bonjour {
                // Not on this network.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                throw YapPeerSyncError.unreachable("no route")
            }
            if endpoint == lan {
                throw YapPeerSyncError.unreachable("no route")
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            return YapHTTPResponse(status: 200, body: Self.pingBody)
        }
        let started = Date()
        let reached = await YapPeerSyncClient(transport: transport).fastestReachable(candidates: [bonjour, lan, tailscale])
        XCTAssertEqual(reached, tailscale)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "the dead addresses were not waited for")

        let calls = transport.calls
        XCTAssertEqual(Set(calls.map(\.endpoint)), [bonjour, lan, tailscale])
        XCTAssertTrue(calls.allSatisfy { $0.path == "/v1/ping" })
        // In parallel: every address was asked before the winner had answered.
        let spread = calls.map(\.at).max()!.timeIntervalSince(calls.map(\.at).min()!)
        XCTAssertLessThan(spread, 0.07)
    }

    func testProbeFindsNothingAwayFromTheMac() async {
        let transport = RacingTransport { _, _ in throw YapPeerSyncError.unreachable("offline") }
        let client = YapPeerSyncClient(transport: transport)
        let reached = await client.fastestReachable(
            candidates: [YapSyncEndpoint(host: "a.local"), YapSyncEndpoint(host: "b.local")]
        )
        XCTAssertNil(reached)
        XCTAssertEqual(transport.calls.count, 2)
        let none = await client.fastestReachable(candidates: [])
        XCTAssertNil(none)
    }

    func testProbeIgnoresAnAddressThatIsNotYap() async {
        let printer = YapSyncEndpoint(host: "printer.local")
        let mac = YapSyncEndpoint(host: "mac.local")
        let transport = RacingTransport { endpoint, _ in
            if endpoint == printer {
                return YapHTTPResponse(status: 200, body: Data(#"{"app":"ipp","version":"2"}"#.utf8))
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
            return YapHTTPResponse(status: 200, body: Self.pingBody)
        }
        let reached = await YapPeerSyncClient(transport: transport).fastestReachable(candidates: [printer, mac])
        XCTAssertEqual(reached, mac)

        let errors = RacingTransport { _, _ in YapHTTPResponse(status: 500, body: Data()) }
        let failed = await YapPeerSyncClient(transport: errors).fastestReachable(candidates: [mac])
        XCTAssertNil(failed)
    }

    // MARK: - Rank 5: Raced Paste

    func testPasteGoesStraightToTheWarmAddress() async {
        let bonjour = YapSyncEndpoint(bonjourName: "Mac Studio")
        let tailscale = YapSyncEndpoint(host: "mac.tailnet.ts.net")
        let transport = RacingTransport { _, _ in YapHTTPResponse(status: 200, body: Self.pastedBody) }
        let outcome = await YapPeerSyncClient(transport: transport).pasteToMac(
            candidates: [bonjour, tailscale],
            preferred: tailscale,
            token: "t",
            request: pasteRequest()
        )
        XCTAssertEqual(outcome, .pasted(appName: "Notes", macName: "Mac Studio"))
        // It answered inside its head start: nothing else was asked.
        XCTAssertEqual(transport.calls.map(\.endpoint), [tailscale])
        XCTAssertEqual(transport.calls.first?.path, "/v1/paste")
    }

    func testPasteFallsBackToTheOthersWhenTheWarmAddressFails() async {
        let bonjour = YapSyncEndpoint(bonjourName: "Mac Studio")
        let lan = YapSyncEndpoint(host: "192.168.1.20")
        let tailscale = YapSyncEndpoint(host: "mac.tailnet.ts.net")
        // Tailscale answered the probe and has dropped since; the Mac is on the LAN now.
        //
        // The two other addresses each look every 20 ms for the word that they may start.
        // A LAN that answered in no time at all could win before the Bonjour address had
        // looked, and it would then be called off without ever being asked: the last
        // assertion below failed in about one full run in three for that reason alone. A
        // real Mac takes longer than that to paste, so the LAN's answer here comes once
        // the Bonjour address has been asked (or, were it never asked, after 300 ms, and
        // the assertion says so).
        let bonjourAsked = YapOneAnswer<Bool>()
        let transport = RacingTransport { endpoint, _ in
            if endpoint == lan {
                _ = await yapWithDeadline(0.3) { await bonjourAsked.wait() }
                return YapHTTPResponse(status: 200, body: Self.pastedBody)
            }
            if endpoint == bonjour {
                bonjourAsked.give(true)
            }
            throw YapPeerSyncError.unreachable("gone")
        }
        let started = Date()
        let outcome = await YapPeerSyncClient(transport: transport).pasteToMac(
            candidates: [bonjour, lan, tailscale],
            preferred: tailscale,
            token: "t",
            request: pasteRequest()
        )
        XCTAssertEqual(outcome, .pasted(appName: "Notes", macName: "Mac Studio"))
        // It failed at once, so the others did not sit out the head start.
        XCTAssertLessThan(Date().timeIntervalSince(started), YapPeerSyncClient.warmHeadStart)
        XCTAssertEqual(transport.calls.first?.endpoint, tailscale, "the warm address is asked first")
        XCTAssertEqual(Set(transport.calls.map(\.endpoint)), [bonjour, lan, tailscale])
    }

    func testPasteRacesTheOthersWhenTheWarmAddressIsSlow() async {
        let lan = YapSyncEndpoint(host: "192.168.1.20")
        let tailscale = YapSyncEndpoint(host: "mac.tailnet.ts.net")
        let transport = RacingTransport { endpoint, _ in
            if endpoint == tailscale {
                // Cellular Tailscale taking its time.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                throw YapPeerSyncError.timedOut
            }
            return YapHTTPResponse(status: 200, body: Self.pastedBody)
        }
        let started = Date()
        let outcome = await YapPeerSyncClient(transport: transport).pasteToMac(
            candidates: [lan, tailscale],
            preferred: tailscale,
            token: "t",
            request: pasteRequest(),
            budget: 2.2,
            headStart: 0.2
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(outcome, .pasted(appName: "Notes", macName: "Mac Studio"))
        // After the head start, and long before the slow address would have given up.
        XCTAssertGreaterThanOrEqual(elapsed, 0.18)
        XCTAssertLessThan(elapsed, 1.5)
        let calls = transport.calls
        XCTAssertEqual(calls.map(\.endpoint), [tailscale, lan])
        XCTAssertGreaterThanOrEqual(calls[1].at.timeIntervalSince(calls[0].at), 0.18)
        // What is left of the budget, not a fresh one.
        XCTAssertLessThanOrEqual(calls[1].timeout, 2.2 - 0.18)
    }

    func testPasteWithoutAWarmAddressAsksEveryAddressAtOnce() async {
        let endpoints = [
            YapSyncEndpoint(bonjourName: "Mac Studio"),
            YapSyncEndpoint(host: "192.168.1.20"),
            YapSyncEndpoint(host: "mac.tailnet.ts.net")
        ]
        let winner = endpoints[2]
        let transport = RacingTransport { endpoint, _ in
            if endpoint == winner {
                try? await Task.sleep(nanoseconds: 100_000_000)
                return YapHTTPResponse(status: 200, body: Self.pastedBody)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            throw YapPeerSyncError.unreachable("no route")
        }
        let started = Date()
        let outcome = await YapPeerSyncClient(transport: transport).pasteToMac(
            candidates: endpoints,
            token: "t",
            request: pasteRequest()
        )
        XCTAssertEqual(outcome, .pasted(appName: "Notes", macName: "Mac Studio"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.2, "the last address did not wait for the first two")
        let calls = transport.calls
        XCTAssertEqual(Set(calls.map(\.endpoint)), Set(endpoints))
        XCTAssertLessThan(calls.map(\.at).max()!.timeIntervalSince(calls.map(\.at).min()!), 0.07)
    }

    func testPasteNeverAsksAnAddressTwice() async {
        let lan = YapSyncEndpoint(host: "192.168.1.20")
        let transport = RacingTransport { _, _ in throw YapPeerSyncError.unreachable("offline") }
        // The warm address is also among the candidates, as it always is.
        let outcome = await YapPeerSyncClient(transport: transport).pasteToMac(
            candidates: [lan, lan, YapSyncEndpoint(host: "b.local")],
            preferred: lan,
            token: "t",
            request: pasteRequest()
        )
        XCTAssertEqual(outcome, .unreachable)
        XCTAssertEqual(transport.calls.count, 2)
        XCTAssertEqual(transport.calls.filter { $0.endpoint == lan }.count, 1)
    }

    func testPasteBudgetCoversColdCellularTailscale() async {
        XCTAssertEqual(YapPeerSyncClient.pasteBudget, 2.2)
        XCTAssertLessThan(YapPeerSyncClient.warmHeadStart, YapPeerSyncClient.pasteBudget)
        XCTAssertGreaterThanOrEqual(YapPeerSyncClient.probeBudget, YapPeerSyncClient.pasteBudget)

        // An address that takes 1.6 seconds to answer, which the old 1.2 second budget lost.
        let tailscale = YapSyncEndpoint(host: "mac.tailnet.ts.net")
        let transport = RacingTransport { _, _ in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            return YapHTTPResponse(status: 200, body: Self.pastedBody)
        }
        let outcome = await YapPeerSyncClient(transport: transport).pasteToMac(
            candidates: [tailscale],
            token: "t",
            request: pasteRequest()
        )
        XCTAssertTrue(outcome.didPaste)
        XCTAssertEqual(transport.calls.first?.timeout ?? 0, 2.2, accuracy: 0.05)
    }

    func testRacedPastesCarryOneIdSoTheMacTypesItOnce() async throws {
        final class Bodies: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: [Data] = []
            func add(_ data: Data) { lock.lock(); stored.append(data); lock.unlock() }
            var all: [Data] { lock.lock(); defer { lock.unlock() }; return stored }
        }
        final class Recorder: YapSyncTransport, @unchecked Sendable {
            let bodies = Bodies()
            func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
                bodies.add(request.body)
                try? await Task.sleep(nanoseconds: 150_000_000)
                return YapHTTPResponse(status: 200, body: YapBuild6Tests.pastedBody)
            }
        }
        let recorder = Recorder()
        let request = pasteRequest()
        _ = await YapPeerSyncClient(transport: recorder).pasteToMac(
            candidates: [YapSyncEndpoint(host: "a.local"), YapSyncEndpoint(host: "b.local")],
            token: "t",
            request: request
        )
        await sleep(0.05)
        let sent = try recorder.bodies.all.map { try JSONDecoder().decode(YapMacPasteRequest.self, from: $0) }
        XCTAssertEqual(sent.count, 2)
        // The Mac remembers what it pasted by this id and answers a repeat without typing.
        XCTAssertEqual(Set(sent.map(\.id)), [request.id])
        XCTAssertEqual(request.id, "CCCCCCCC-1111-4111-8111-111111111111")
    }
}
