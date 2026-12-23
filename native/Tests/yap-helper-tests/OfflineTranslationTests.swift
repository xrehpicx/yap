import Foundation
import XCTest

@testable import yap_helper

/// Translating on this Mac: how a dictation is routed (Canary itself, the language packs, or not
/// at all), the subtitles under turns, and that nothing is asked for that could go online.
final class OfflineTranslationTests: XCTestCase {
    private final class Translator: OfflineTranslating, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        private var installed: Set<TranslationLanguage>
        var missing = TranslationPackStatus.downloadable
        var fails = false
        var during: (@Sendable () async -> Void)?
        var duringStatus: (@Sendable () -> Void)?
        var answer: String?
        var requests: [String] { lock.withLock { asked } }

        init(_ tags: [String] = ["en", "hi", "es", "fr"]) { installed = Set(tags.compactMap { TranslationLanguage($0) }) }

        func install(_ language: TranslationLanguage) { lock.withLock { _ = installed.insert(language) } }

        func status(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationPackStatus {
            duringStatus?()
            return lock.withLock { installed.isSuperset(of: [source, target]) } ? .installed : missing
        }

        func translate(
            _ text: String, from source: TranslationLanguage, to target: TranslationLanguage,
            while isWanted: @escaping @Sendable () -> Bool
        ) async throws -> String {
            lock.withLock { asked.append(text) }
            await during?()
            if fails { throw CocoaError(.featureUnsupported) }
            return answer ?? "[\(target.tag)] \(text)"
        }
    }

    private let hindi = TranslationLanguage("hi")!
    private let spanish = TranslationLanguage("es")!
    private let french = TranslationLanguage("fr")!
    private let hello = "नमस्ते, आज आप कैसे हैं?"
    private let mañana = "Mañana por la mañana tenemos una reunión con el equipo."

    private var sources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper")
    }

    private func plan(_ source: String, _ target: String = "en", _ model: ModelID = .fluidPro) -> DictationTranslationPlan? {
        .make(enabled: true, source: source, target: target, model: model)
    }

    // MARK: - Config

    func testTranslationConfigIsOffAndSurvivesARoundTrip() throws {
        let fresh = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertFalse(fresh.dictationTranslateEnabled)
        XCTAssertEqual(fresh.dictationTranslateSource, "auto")
        XCTAssertEqual(fresh.dictationTranslateTarget, "en")
        XCTAssertFalse(fresh.ambientBilingualSubtitlesEnabled)
        XCTAssertEqual(fresh.ambientBilingualSubtitleTarget, "en")

        var config = Config()
        config.dictationTranslateEnabled = true
        config.dictationTranslateSource = "hi"
        config.dictationTranslateTarget = "fr"
        config.ambientBilingualSubtitlesEnabled = true
        config.ambientBilingualSubtitleTarget = "es"
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config)), config)

        let odd = #"{"dictationTranslateEnabled": "yes", "dictationTranslateSource": "", "dictationTranslateTarget": "nonsense", "ambientBilingualSubtitleTarget": 7, "history": false}"#
        let read = try JSONDecoder().decode(Config.self, from: Data(odd.utf8))
        XCTAssertFalse(read.dictationTranslateEnabled)
        XCTAssertEqual(read.dictationTranslateSource, "auto")
        XCTAssertEqual(read.dictationTranslateTarget, "en")
        XCTAssertEqual(read.ambientBilingualSubtitleTarget, "en")
        XCTAssertFalse(read.history, "One bad value does not cost the others")
    }

    // MARK: - Routing

    func testTranslationInCanaryIsOnePassWhereItKnowsThePair() throws {
        let direct = try XCTUnwrap(plan("es", "en", .canary))
        XCTAssertTrue(direct.translatesInModel)
        XCTAssertEqual(direct.recognition, ASROptions(language: "es", translateTo: "en"))
        let away = try XCTUnwrap(plan("en", "de", .canary))
        XCTAssertEqual(away.recognition, ASROptions(language: "en", translateTo: "de"))
        // Canary cannot tell the language by itself: without one it hears English, as ever.
        let untold = try XCTUnwrap(plan("auto", "fr", .canary))
        XCTAssertEqual(untold.recognition, ASROptions(language: "en", translateTo: "fr"))
        XCTAssertEqual(untold.source, .english)
    }

    func testTranslationThatCanaryCannotDoIsDoneAfterwards() throws {
        // Neither is English: heard in Spanish first.
        let between = try XCTUnwrap(plan("es", "fr", .canary))
        XCTAssertFalse(between.translatesInModel)
        XCTAssertEqual(between.recognition, ASROptions(language: "es"))
        for (source, target, model) in [
            ("hi", "en", ModelID.canary), ("auto", "en", .canary), ("en", "ja", .canary),
            ("hi", "en", .fluidPro), ("es", "en", .v3), ("auto", "en", .unifiedStreaming),
        ] {
            let after = try XCTUnwrap(plan(source, target, model))
            XCTAssertFalse(after.translatesInModel, "\(source) \(target) \(model)")
            if model != .canary { XCTAssertNil(after.recognition, "\(model)") }
        }
        XCTAssertEqual(plan("hi", "en", .lfm3)?.recognition, ASROptions(language: "hi"))
        XCTAssertEqual(plan("auto", "en", .lfm3)?.recognition, ASROptions(language: "auto"))
        // Whatever a model is told, it can be told.
        for model in ModelID.allCases {
            for source in ["auto"] + TranslationLanguage.offered.map(\.tag) {
                for target in TranslationLanguage.offered.map(\.tag) {
                    XCTAssertNoThrow(try plan(source, target, model)?.recognition?.validate(for: model), "\(model) \(source) \(target)")
                }
            }
        }
    }

    func testTranslationIsNotPlannedWhenOffOrIntoTheSameLanguage() {
        XCTAssertNil(DictationTranslationPlan.make(enabled: false, source: "es", target: "en", model: .canary))
        XCTAssertNil(plan("en-GB", "en-US"))
        XCTAssertNil(plan("es", "nonsense"))
    }

    // MARK: - Dictation

    func testDictationTranslationSpeaksHindiAndPastesEnglish() async throws {
        let translator = Translator()
        let result = await DictationTranslator.finish(
            hello, plan: try XCTUnwrap(plan("auto")), voiceCommands: [], translator: translator)
        XCTAssertEqual(result.text, "[en] \(hello)")
        XCTAssertEqual(result.outcome, .translated(from: hindi, inModel: false))
        XCTAssertEqual(result.historyTag, "hi>en")
        XCTAssertEqual(result.notice?.title, "HI → EN · Offline")
    }

    func testDictationTranslationByCanaryAsksNothingElse() async throws {
        let translator = Translator()
        let result = await DictationTranslator.finish(
            "See you tomorrow.", plan: try XCTUnwrap(plan("es", "en", .canary)), voiceCommands: [], translator: translator)
        XCTAssertEqual(result.text, "See you tomorrow.")
        XCTAssertEqual(result.outcome, .translated(from: spanish, inModel: true))
        XCTAssertEqual(result.historyTag, "es>en canary-1b-v2")
        XCTAssertEqual(translator.requests, [])
    }

    func testDictationTranslationWithoutThePackPastesWhatWasSaid() async throws {
        let translator = Translator(["en", "es"])
        let auto = try XCTUnwrap(plan("auto"))
        let missing = await DictationTranslator.finish(hello, plan: auto, voiceCommands: [], translator: translator)
        XCTAssertEqual(missing.text, hello)
        XCTAssertEqual(missing.outcome, .packMissing(hindi))
        XCTAssertNil(missing.historyTag)
        XCTAssertTrue(missing.notice?.detail?.contains(hindi.displayName()) == true)

        // There is no pack to send anybody to Settings for.
        translator.missing = .unsupported
        let unsupported = await DictationTranslator.finish(hello, plan: auto, voiceCommands: [], translator: translator)
        XCTAssertEqual(unsupported.text, hello)
        XCTAssertEqual(unsupported.outcome, .failed)
        XCTAssertEqual(translator.requests, [], "Asking for a language that is not here is what could go online")
    }

    func testDictationTranslationLeavesTheSameLanguageAlone() async throws {
        let translator = Translator()
        for text in ["We should ship this before the end of the week.", "OK", ""] {
            let result = await DictationTranslator.finish(
                text, plan: try XCTUnwrap(plan("auto")), voiceCommands: [], translator: translator)
            XCTAssertEqual(result.text, text)
            XCTAssertEqual(result.outcome, .notNeeded)
            XCTAssertNil(result.notice)
        }
        XCTAssertEqual(translator.requests, [])
    }

    func testDictationTranslationFollowsAVoiceCommandThatWasSaid() async throws {
        let translator = Translator()
        let rules = VoiceCommandRule.defaults
        let result = await DictationTranslator.finish(
            "\(mañana) send message", plan: try XCTUnwrap(plan("es")), voiceCommands: rules, translator: translator)
        XCTAssertEqual(translator.requests, [mañana])
        XCTAssertEqual(result.text, "[en] \(mañana)")
        XCTAssertEqual(result.voiceCommand?.action, .pressReturn)

        // Said on its own, it is a command and not something to translate.
        let alone = await DictationTranslator.finish(
            "Send message.", plan: try XCTUnwrap(plan("es")), voiceCommands: rules, translator: translator)
        XCTAssertEqual(alone.text, "")
        XCTAssertEqual(alone.voiceCommand?.action, .pressReturn)
        XCTAssertEqual(alone.outcome, .notNeeded)

        // Without the pack it is pasted as it was said, and the command is followed all the same.
        let missing = await DictationTranslator.finish(
            "\(mañana) send message", plan: try XCTUnwrap(plan("es")), voiceCommands: rules, translator: Translator(["en"]))
        XCTAssertEqual(missing.text, mañana)
        XCTAssertEqual(missing.voiceCommand?.action, .pressReturn)
    }

    func testATranslationThatEndsInAVoiceCommandIsOnlyText() async throws {
        let rules = VoiceCommandRule.defaults + [VoiceCommandRule(phrase: "run hook", action: .hook)]
        for ending in ["send message", "Submit message.", "run hook"] {
            let translator = Translator()
            let english = "He asked me how to \(ending)"
            translator.answer = english
            let after = await DictationTranslator.finish(
                "Me preguntó cómo se envía un mensaje.", plan: try XCTUnwrap(plan("es")), voiceCommands: rules, translator: translator)
            // Canary leaves no original to look in, whatever rules it is given.
            let direct = await DictationTranslator.finish(
                english, plan: try XCTUnwrap(plan("es", "en", .canary)), voiceCommands: rules, translator: translator)
            for result in [after, direct] {
                XCTAssertTrue(result.isTranslated)
                XCTAssertNil(result.voiceCommand)
                let delivered = TakeVoiceCommand.decided(result.voiceCommand).split(result.text, rules: rules, isSuppressed: false)
                XCTAssertEqual(delivered.body, english, "Pasted to the letter")
                XCTAssertNil(delivered.rule)
            }
            XCTAssertNotNil(VoiceCommandMatcher.match(in: english, rules: rules), "It would have been one")
        }
    }

    func testTheVoiceCommandOfATakeThatIsNotTranslatedIsInItsText() {
        let rules = VoiceCommandRule.defaults
        let said = TakeVoiceCommand.inText.split("See you. Send message", rules: rules, isSuppressed: false)
        XCTAssertEqual(said.body, "See you.")
        XCTAssertEqual(said.rule?.action, .pressReturn)
        XCTAssertNil(TakeVoiceCommand.inText.split("See you. Send message", rules: [], isSuppressed: false).rule)
        for command in [TakeVoiceCommand.inText, .decided(rules[0])] {
            XCTAssertNil(command.split("Send message", rules: rules, isSuppressed: true).rule)
        }
    }

    /// Delivery is in the app delegate, which no test can run.
    func testTranslationDeliveryLooksForNoVoiceCommandInATranslation() throws {
        let app = try String(contentsOf: sources.appendingPathComponent("App.swift"), encoding: .utf8)
        XCTAssertFalse(app.contains("VoiceCommandMatcher.match("), "Only by way of TakeVoiceCommand")
        XCTAssertTrue(app.contains("voiceCommand: translation.map { .decided($0.voiceCommand) } ?? .inText"))
        XCTAssertTrue(app.contains("self.config.voiceCommandsEnabled && !transcript.isTranslated"))
        XCTAssertTrue(app.contains("plan: translationPlan.after(isTranslated: transcript.isTranslated)"))
    }

    // MARK: - Canary

    private struct Lost: Error {}
    private let windows = [0..<10, 10..<20, 20..<30]

    func testCanaryTranslationIsPutTogetherFromItsWindows() async throws {
        var heard: [Range<Int>] = []
        let whole = try await DirectSpeechTranslation.run(
            windows, translate: { $0.lowerBound == 10 ? "" : " to \($0.lowerBound) " }, transcribe: { heard.append($0); return " " })
        XCTAssertEqual(whole, .init(text: "to 0 to 20", isTranslated: true))
        XCTAssertEqual(heard, [10..<20], "Nobody spoke there: it was listened to, and nothing is missing")
        let silence = try await DirectSpeechTranslation.run(windows, translate: { _ in "" }, transcribe: { _ in "" })
        XCTAssertEqual(silence, .init(text: "", isTranslated: false))
        let nothing = try await DirectSpeechTranslation.run([], translate: { _ in "x" }, transcribe: { _ in "x" })
        XCTAssertEqual(nothing.text, "")
    }

    func testCanaryTranslationThatFailsOrLeavesAWindowOutFallsBackToWhatWasSaid() async throws {
        for bad in windows {
            for fails in [true, false] {
                var heard: [Range<Int>] = []
                let output = try await DirectSpeechTranslation.run(windows, translate: {
                    guard $0 == bad else { return "translated" }
                    if fails { throw Lost() }
                    return "  "
                }, transcribe: { heard.append($0); return "dicho \($0.lowerBound)-\($0.upperBound)" })
                XCTAssertEqual(output, .init(text: "dicho 0-30", isTranslated: false), "\(bad) \(fails)")
                XCTAssertEqual(heard.last, 0..<30, "All of it, and no half of each")
            }
        }
        // The window cannot be heard either: that is no proof that it was silent.
        var isFirst = true
        let unsure = try await DirectSpeechTranslation.run(windows, translate: { _ in "" }, transcribe: { _ in
            defer { isFirst = false }
            if isFirst { throw Lost() }
            return "todo"
        })
        XCTAssertEqual(unsure, .init(text: "todo", isTranslated: false))
    }

    func testCanaryTranslationThatFellBackIsTranslatedAfterwardsOrPastedAsSaid() async throws {
        let direct = try XCTUnwrap(plan("es", "en", .canary))
        XCTAssertEqual(direct.after(isTranslated: true), direct)
        let after = direct.after(isTranslated: false)
        let translated = await DictationTranslator.finish(mañana, plan: after, voiceCommands: [], translator: Translator())
        XCTAssertEqual(translated.text, "[en] \(mañana)")
        XCTAssertEqual(translated.historyTag, "es>en", "Not by Canary")
        let asSaid = await DictationTranslator.finish(mañana, plan: after, voiceCommands: [], translator: Translator(["en"]))
        XCTAssertEqual(asSaid.text, mañana)
        XCTAssertEqual(asSaid.outcome, .packMissing(spanish))
    }

    func testCancelledCanaryTranslationDoesNotStartOver() async {
        let task = Task {
            try await DirectSpeechTranslation.run([0..<1], translate: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }, transcribe: { _ in XCTFail("Nobody waits for it"); return "" })
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    // MARK: - Right Before Each Translation

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    func testTranslationStopsBetweenThePackCheckAndTheWordsWhenItIsNoLongerWanted() async throws {
        let translator = Translator(), isLocked = Flag()
        translator.duringStatus = { isLocked.set() }
        do {
            _ = try await translator.translateIfInstalled(mañana, from: spanish, to: .english) { !isLocked.isSet }
            XCTFail("Translated")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(translator.requests, [])
        let result = await DictationTranslator.finish(
            mañana, plan: try XCTUnwrap(plan("es")), voiceCommands: [], translator: translator, while: { !isLocked.isSet })
        XCTAssertEqual(result.text, mañana)
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertEqual(translator.requests, [])
    }

    func testALockedMacTranslatesNoDictation() async throws {
        let engine = BilingualSubtitles.engine
        defer { engine.setLocked(.screen, false); engine.setLocked(.vault, false) }
        XCTAssertTrue(DictationTranslator.isMacOpen())
        engine.setLocked(.vault, true)
        XCTAssertTrue(DictationTranslator.isMacOpen(), "Ambient's lock is not a dictation's")
        engine.setLocked(.screen, true)
        XCTAssertFalse(DictationTranslator.isMacOpen())

        // Canary direct speech translation falls back to as-said when already locked or locked mid-flight.
        let alreadyLocked = try await DirectSpeechTranslation.run(
            windows,
            while: { false },
            translate: { _ in XCTFail("Must not translate while locked"); return "translated" },
            transcribe: { "heard \($0.lowerBound)-\($0.upperBound)" })
        XCTAssertEqual(alreadyLocked, .init(text: "heard 0-30", isTranslated: false))

        let lockedDuringWindow = Flag()
        let midFlightCanary = try await DirectSpeechTranslation.run(
            windows,
            while: { !lockedDuringWindow.isSet },
            translate: { window in
                lockedDuringWindow.set()
                return "translated \(window.lowerBound)"
            },
            transcribe: { "heard \($0.lowerBound)-\($0.upperBound)" })
        XCTAssertEqual(midFlightCanary, .init(text: "heard 0-30", isTranslated: false))

        // Apple dictation translation rejects an in-flight result if the Mac locks before completion.
        let lockedDuringApple = Flag()
        let translator = Translator()
        translator.during = { lockedDuringApple.set() }
        let afterLock = await DictationTranslator.finish(
            mañana, plan: try XCTUnwrap(plan("es")), voiceCommands: [], translator: translator,
            while: { !lockedDuringApple.isSet })
        XCTAssertEqual(afterLock.text, mañana)
        XCTAssertEqual(afterLock.outcome, .failed)
        XCTAssertNil(afterLock.historyTag)

        // An already-translated Canary result is also refused by DictationTranslator.finish when locked.
        let lockedDirect = await DictationTranslator.finish(
            "See you tomorrow.", plan: try XCTUnwrap(plan("es", "en", .canary)), voiceCommands: [],
            translator: Translator(), while: { false })
        XCTAssertEqual(lockedDirect.text, "")
        XCTAssertEqual(lockedDirect.outcome, .failed)
        XCTAssertNil(lockedDirect.historyTag)
    }

    /// On macOS 15 a session comes some time after it was asked for.
    @MainActor
    func testHostedTranslationIsNotStartedOnceSomethingChanged() async throws {
        enum Change: CaseIterable { case lockedBefore, lockedDuring, removed, cancelledBefore, cancelledDuring }
        for change in Change.allCases {
            let isLocked = Flag()
            var waiting: Task<String, any Error>?
            let cancel: @Sendable () async -> Void = { await MainActor.run { waiting?.cancel() } }
            let job = HostedTranslationJob(from: spanish, to: .english, while: { !isLocked.isSet }) {
                if change == .lockedDuring { isLocked.set() }
                if change == .cancelledDuring { await cancel() }
                return change == .removed ? .downloadable : .installed
            }
            let asked = expectation(description: "asked for a session")
            waiting = Task { try await job.answer(within: 30) { asked.fulfill() } }
            await fulfillment(of: [asked], timeout: 10)
            if change == .lockedBefore { isLocked.set() }
            if change == .cancelledBefore { waiting?.cancel(); _ = await waiting?.result }
            await job.run { XCTFail("\(change)"); return "late" }
            let answer = await waiting?.result
            XCTAssertThrowsError(try answer?.get(), "\(change)")
            if change == .removed { XCTAssertThrowsError(try answer?.get()) { XCTAssertEqual($0 as? TranslationFailure, .packMissing(spanish)) } }
        }
    }

    @MainActor
    func testHostedTranslationIsAnsweredOnceAndNeverStartedLate() async throws {
        let job = HostedTranslationJob(from: spanish, to: .english, while: { true }) { .installed }
        do {
            _ = try await job.answer(within: 0.05) {}
            XCTFail("No session came")
        } catch { XCTAssertEqual(error as? TranslationFailure, .failed) }
        await job.run { XCTFail("Its caller has gone on"); return "" }

        let good = HostedTranslationJob(from: spanish, to: .english, while: { true }) { .installed }
        let text = try await good.answer(within: 30) { Task { await good.run { "done" } } }
        XCTAssertEqual(text, "done")
        await good.run { XCTFail("Twice"); return "" }
    }

    func testDictationTranslationIsAllOrNothingAndNeverHoldsAPasteUp() async throws {
        let translator = Translator()
        translator.fails = true
        let text = "\(mañana)\n\(mañana)"
        let failed = await DictationTranslator.finish(
            text, plan: try XCTUnwrap(plan("es")), voiceCommands: [], translator: translator)
        XCTAssertEqual(failed.text, text)
        XCTAssertEqual(failed.outcome, .failed)

        let slow = Translator()
        slow.during = {
            // Takes no notice of being cancelled, as the system's service does not.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 4) { continuation.resume() }
            }
        }
        let started = Date()
        let late = await DictationTranslator.finish(
            mañana, plan: try XCTUnwrap(plan("es")), voiceCommands: [], translator: slow, limit: 0.05)
        XCTAssertEqual(late.text, mañana)
        XCTAssertEqual(late.outcome, .failed)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testTranslationKeepsLinesAndLosesNothingOfALongText() async throws {
        let translator = Translator()
        let list = try await translator.translateIfInstalled("Uno.\n\nDos.", from: spanish, to: .english)
        XCTAssertEqual(list, "[en] Uno.\n\n[en] Dos.")
        let long = Array(repeating: mañana, count: 60).joined(separator: " ")
        let whole = try await translator.translateIfInstalled(long, from: spanish, to: .english)
        XCTAssertEqual(whole.replacingOccurrences(of: "[en] ", with: ""), long)
        XCTAssertTrue(translator.requests.allSatisfy { $0.count <= TranslationPieces.longest })
    }

    func testTranslationHistoryHasTheLanguagesAndWhatWasSaid() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yap-translation-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        var telemetry = HistoryTelemetry()
        telemetry.translation = "hi>en"
        History.append(
            text: "Hello", raw: hello, audioSeconds: 1, transcribeMs: 1, delivery: "pasted", telemetry: telemetry, to: url)
        let line = try String(contentsOf: url, encoding: .utf8)
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(entry["translation"] as? String, "hi>en")
        XCTAssertEqual(entry["raw"] as? String, hello)
    }

    func testTranslationAudioIsCutWhereItIsQuiet() {
        XCTAssertEqual(TranslationAudioWindows.split([Float](repeating: 0.5, count: 1_000)), [0..<1_000])
        XCTAssertEqual(TranslationAudioWindows.split([]), [])
        var samples = [Float](repeating: 0.5, count: 40 * 16_000)
        for i in (11 * 16_000)..<(11 * 16_000 + 4_800) { samples[i] = 0 }
        let windows = TranslationAudioWindows.split(samples)
        XCTAssertTrue(((11 * 16_000)..<(11 * 16_000 + 4_800)).contains(windows[0].upperBound))
        XCTAssertTrue(windows.allSatisfy { $0.count <= 15 * 16_000 })
        XCTAssertEqual(windows.first?.lowerBound, 0)
        XCTAssertEqual(windows.last?.upperBound, samples.count)
        for (a, b) in zip(windows, windows.dropFirst()) { XCTAssertEqual(a.upperBound, b.lowerBound) }
    }

    // MARK: - Subtitles

    private func turn(_ text: String, session: String = "s", id: String = "1", isAmbient: Bool = true) -> BilingualSubtitleEngine.Turn {
        .init(sessionID: session, id: id, text: text, isAmbient: isAmbient)
    }

    private func subtitles(_ translator: Translator, limit: Int = 400) -> BilingualSubtitleEngine {
        let engine = BilingualSubtitleEngine(translator: translator, limit: limit)
        engine.setTarget(.english)
        return engine
    }

    func testSubtitleTranslationGoesUnderATurnInAnotherLanguage() async {
        let translator = Translator()
        let engine = subtitles(translator)
        await engine.makeLine(for: turn(hello))
        await engine.makeLine(for: turn(hello))
        XCTAssertEqual(translator.requests, [hello], "Made once")
        XCTAssertEqual(engine.line(for: turn(hello)), .subtitle(BilingualSubtitle(
            original: hello, translated: "[en] \(hello)", source: hindi, target: .english)))
        XCTAssertNil(engine.line(for: turn("corrected since")))

        await engine.makeLine(for: turn("We should ship this before the end of the week.", id: "2"))
        XCTAssertEqual(translator.requests.count, 1, "The same language needs none")
    }

    func testSubtitleTranslationAsksNothingWhileOffAndSaysWhenAPackIsMissing() async {
        let translator = Translator(["en"])
        let engine = BilingualSubtitleEngine(translator: translator)
        await engine.makeLine(for: turn(hello))
        XCTAssertNil(engine.line(for: turn(hello)))
        engine.setTarget(.english)
        await engine.makeLine(for: turn(hello))
        XCTAssertEqual(engine.line(for: turn(hello)), .packMissing(hindi))
        XCTAssertEqual(translator.requests, [])

        translator.install(hindi)
        engine.forgetMissingPacks()
        await engine.makeLine(for: turn(hello))
        guard case .subtitle? = engine.line(for: turn(hello)) else { return XCTFail("Installed since") }
        engine.setTarget(nil)
        XCTAssertEqual(engine.count, 0)
    }

    func testEveryLockWipesSubtitleTranslations() async {
        for lock in [BilingualSubtitleEngine.Lock.vault, .privacyMute, .screen, .userSession] {
            let engine = subtitles(Translator())
            let (ambient, meeting) = (turn(hello), turn(hello, session: "m", isAmbient: false))
            await engine.makeLine(for: ambient)
            await engine.makeLine(for: meeting)
            XCTAssertEqual(engine.count, 2)
            engine.setLocked(lock, true)
            XCTAssertEqual(engine.count, 0, "\(lock)")

            await engine.makeLine(for: ambient)
            await engine.makeLine(for: meeting)
            XCTAssertNil(engine.line(for: ambient), "\(lock)")
            // Ambient's own locks are not a meeting's.
            XCTAssertEqual(engine.line(for: meeting) != nil, lock.hidesOnlyAmbient, "\(lock)")

            engine.setLocked(lock, false)
            XCTAssertNil(engine.line(for: ambient), "Unlocking does not bring them back")
            await engine.makeLine(for: ambient)
            XCTAssertNotNil(engine.line(for: ambient), "\(lock)")
        }
    }

    func testSubtitleTranslationUnderWayIsDroppedByALockOrADeletion() async {
        for wipe in [
            { (engine: BilingualSubtitleEngine) in engine.setLocked(.screen, true) },
            { engine in engine.forget(sessionID: "s") },
            { engine in engine.beginForgetting() },
            { engine in engine.setSession("s", locked: true) },
            // Open again before the answer comes: that is another look at it.
            { engine in engine.setSession("s", locked: true); engine.setSession("s", locked: false) },
            { engine in engine.setTarget(TranslationLanguage("fr")) },
        ] {
            let translator = Translator()
            let engine = subtitles(translator)
            translator.during = { wipe(engine) }
            await engine.makeLine(for: turn(hello))
            XCTAssertEqual(translator.requests.count, 1)
            XCTAssertEqual(engine.count, 0)
        }
    }

    func testDeletingASessionTakesOnlyItsSubtitleTranslations() async {
        let engine = subtitles(Translator())
        await engine.makeLine(for: turn(hello, session: "gone"))
        await engine.makeLine(for: turn(hello, session: "kept"))
        engine.forget(sessionID: "gone")
        XCTAssertNil(engine.line(for: turn(hello, session: "gone")))
        XCTAssertNotNil(engine.line(for: turn(hello, session: "kept")))
    }

    func testAMomentLockedByItselfHasNoSubtitleTranslations() async {
        let translator = Translator()
        let engine = subtitles(translator)
        let (locked, open) = (turn(hello, session: "locked"), turn(hello, session: "open"))
        await engine.makeLine(for: locked)
        await engine.makeLine(for: open)
        engine.setSession("locked", locked: true)
        XCTAssertEqual(engine.count, 1, "Wiped from memory, not only hidden")
        XCTAssertNotNil(engine.line(for: open))
        await engine.makeLine(for: locked)
        XCTAssertNil(engine.line(for: locked))
        XCTAssertEqual(translator.requests.count, 2, "Nothing is asked for it while it is locked")

        let before = engine.generation
        engine.setSession("locked", locked: false)
        XCTAssertGreaterThan(engine.generation, before)
        XCTAssertNil(engine.line(for: locked), "Opening it does not bring them back")
        await engine.makeLine(for: locked)
        XCTAssertNotNil(engine.line(for: locked))
    }

    func testForgettingDoesNotHaveTurnsAskAgainBeforeTheyAreGone() async {
        let translator = Translator()
        let engine = subtitles(translator)
        let (gone, kept, meeting) = (turn(hello, session: "gone"), turn(hello, session: "kept"), turn(hello, session: "m", isAmbient: false))
        await engine.makeLine(for: gone)
        let before = engine.generation
        engine.beginForgetting()
        XCTAssertEqual(engine.count, 0)
        XCTAssertEqual(engine.generation, before, "What is on screen is not told to ask again")
        for turn in [gone, kept] { await engine.makeLine(for: turn) }
        XCTAssertEqual(engine.count, 0)
        XCTAssertEqual(translator.requests.count, 1)
        await engine.makeLine(for: meeting)
        XCTAssertNotNil(engine.line(for: meeting))

        // Two at once: the first to be done does not speak for the other.
        engine.beginForgetting()
        engine.endForgetting(["other"])
        XCTAssertFalse(engine.canShow(kept))
        engine.endForgetting(["gone"])
        XCTAssertGreaterThan(engine.generation, before)
        await engine.makeLine(for: gone)
        XCTAssertNil(engine.line(for: gone), "Its row may be on screen a moment longer")
        await engine.makeLine(for: kept)
        XCTAssertNotNil(engine.line(for: kept))
    }

    /// The app's own engine, switched on for as long as `body` takes. What it would translate with
    /// says it is unavailable in a test, so this is about what it lets through.
    private func withAppSubtitles(_ body: (BilingualSubtitleEngine) throws -> Void) rethrows {
        let engine = BilingualSubtitles.engine
        let onChange = engine.onChange
        // Other tests mute Ambient, and leave it muted.
        for lock in [BilingualSubtitleEngine.Lock.vault, .privacyMute, .screen, .userSession] { engine.setLocked(lock, false) }
        engine.setTarget(.english)
        defer {
            engine.onChange = onChange
            engine.setTarget(nil)
        }
        try body(engine)
    }

    private func ambientSession(in root: URL) throws -> (dir: URL, doc: MeetingTranscriptDocument) {
        let made = try MeetingStore.createSession(title: "Moment", captureMode: .singleMic, languageMode: .auto, root: root)
        let now = ISO8601DateFormatter().string(from: Date())
        var doc = MeetingTranscriptDocument(
            id: made.id, title: "Moment", createdAt: now, endedAt: now, captureMode: .singleMic,
            segments: [MeetingSegment(speakerId: "S0", speakerLabel: "S0", start: 0, end: 2, text: hello, channel: .mic)])
        doc.isAmbient = true
        try MeetingStore.saveTranscript(doc, in: made.directory)
        return (made.directory, doc)
    }

    func testSealingAMomentTakesItsSubtitleTranslationsAndDecryptingGivesThemBack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-translation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try withAppSubtitles { engine in
            let (dir, doc) = try ambientSession(in: root)
            let said = turn(hello, session: doc.id)
            let backend = SoftwareVaultBackend()
            XCTAssertTrue(engine.canShow(said))
            let key = try AmbientVault.sealSession(in: dir, doc: doc, backend: backend)
            XCTAssertFalse(engine.canShow(said))

            // Opened with Touch ID, and edited while open: it stays open.
            engine.setSession(doc.id, locked: false)
            _ = try AmbientVault.sealSession(in: dir, existingDEK: key, backend: backend)
            XCTAssertTrue(engine.canShow(said))

            engine.setSession(doc.id, locked: true)
            try AmbientVault.decryptSessionPermanently(in: dir, reason: "test", backend: backend)
            XCTAssertTrue(engine.canShow(said))
        }
    }

    @MainActor
    func testAMomentAboutToBeSealedLosesItsSubtitleTranslationsAtOnce() {
        withAppSubtitles { engine in
            let store = AppStore(config: Config(), state: DaemonState())
            let said = turn(hello, session: "none-\(UUID().uuidString)")
            store.ambientMomentsWillSeal([said.sessionID])
            XCTAssertFalse(engine.canShow(said), "Before the seal is written")
            // There is no seal on disk: it did not work, and the moment is as readable as before.
            store.ambientMomentsDidSeal([said.sessionID])
            XCTAssertTrue(engine.canShow(said))
        }
    }

    /// The view that opens and closes a moment needs Touch ID and a window.
    func testOpeningAndClosingAMomentTellsItsSubtitleTranslations() throws {
        let view = try String(contentsOf: sources.appendingPathComponent("Meeting/AmbientTimelineView.swift"), encoding: .utf8)
        let close = try XCTUnwrap(view.range(of: "private func lockActiveUnlockedSession() {"))
        let locks = try XCTUnwrap(view.range(of: "BilingualSubtitles.engine.setSession(unlocked.sessionId, locked: true)"))
        let gone = try XCTUnwrap(view.range(of: "docs[unlocked.sessionId] = nil"))
        XCTAssertLessThan(close.lowerBound, locks.lowerBound)
        XCTAssertLessThan(locks.lowerBound, gone.lowerBound)
        XCTAssertEqual(view.components(separatedBy: "unlockedSession = nil").count, 2, "Closed in that one place")
        XCTAssertEqual(view.components(separatedBy: "unlockedSession = session").count, 2, "And opened in one")
        XCTAssertTrue(view.contains("BilingualSubtitles.engine.setSession(session.sessionId, locked: false)"))
        XCTAssertTrue(view.contains("store.ambientMomentsWillSeal(sealing)"))
    }

    func testForgettingAmbientDeletesBeforeSubtitleTranslationsAreAskedForAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-translation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try withAppSubtitles { engine in
            let (dir, doc) = try ambientSession(in: root)
            let said = turn(hello, session: doc.id), other = turn(hello, session: "other")
            let controller = AmbientRecordingController(
                hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
                storage: .init(meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"), loopsURL: root.appendingPathComponent("loops.json")))
            let before = engine.generation
            let askedEarly = Flag(), wasHeldBack = Flag()
            engine.onChange = { [weak engine] in
                guard let engine else { return }
                if FileManager.default.fileExists(atPath: dir.path) {
                    if engine.generation != before { askedEarly.set() }
                    if !engine.canShow(other) { wasHeldBack.set() }
                }
            }
            let forgot = expectation(description: "forgot")
            controller.forget(.last15Minutes) { count in
                XCTAssertEqual(count, 1)
                forgot.fulfill()
            }
            wait(for: [forgot], timeout: 20)
            XCTAssertTrue(wasHeldBack.isSet)
            XCTAssertFalse(askedEarly.isSet, "Rows on screen asked again while the moment was still there")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
            XCTAssertFalse(engine.canShow(said), "Deleted, whatever is still on screen")
            XCTAssertTrue(engine.canShow(other))
            XCTAssertGreaterThan(engine.generation, before)
        }
    }

    func testSubtitleTranslationsAreBounded() async {
        let engine = subtitles(Translator(), limit: 3)
        for id in 0..<6 { await engine.makeLine(for: turn(hello, id: "\(id)")) }
        XCTAssertEqual(engine.count, 3)
        XCTAssertNil(engine.line(for: turn(hello, id: "0")))
        XCTAssertNotNil(engine.line(for: turn(hello, id: "5")))
    }

    func testDeletingAMeetingForgetsItsSubtitleTranslations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-translation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let before = BilingualSubtitles.engine
        // The app's own engine: off in a test, so this only shows that deleting reaches it.
        XCTAssertNil(before.target)
        let changed = expectation(description: "told")
        changed.assertForOverFulfill = false
        let onChange = before.onChange
        defer { before.onChange = onChange }
        before.onChange = { changed.fulfill() }
        try MeetingStore.deleteSession(id: "none-\(UUID().uuidString)", root: root)
        wait(for: [changed], timeout: 1)
    }

    // MARK: - Offline Only

    /// A session is what could lead to a download, and `prepareTranslation` is what starts one.
    func testTranslationSessionsAreOnlyMadeBehindTheInstalledCheckAndTheButton() throws {
        var importers: [String] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            if lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "import Translation" }) {
                importers.append(file.lastPathComponent)
            }
        }
        XCTAssertEqual(importers, ["AppleOfflineTranslator.swift"])
        let adapter = try String(
            contentsOf: sources.appendingPathComponent("Translation/AppleOfflineTranslator.swift"), encoding: .utf8)
        XCTAssertEqual(adapter.components(separatedBy: ".prepareTranslation()").count, 2)
        let translate = try XCTUnwrap(adapter.range(of: "func translate("))
        let check = try XCTUnwrap(adapter.range(of: ".problem(from: source, to: target) { throw problem }"))
        let session = try XCTUnwrap(adapter.range(of: "TranslationSession("))
        XCTAssertLessThan(translate.lowerBound, check.lowerBound)
        XCTAssertLessThan(check.lowerBound, session.lowerBound)
        // Asked again between the two, and by the job in the session macOS 15 hands over.
        let wanted = try XCTUnwrap(adapter.range(of: "try TranslationLeave.check(isWanted)"))
        XCTAssertLessThan(check.lowerBound, wanted.lowerBound)
        XCTAssertLessThan(wanted.lowerBound, session.lowerBound)
        XCTAssertEqual(adapter.components(separatedBy: "session.translate(").count, 3)
        XCTAssertTrue(adapter.contains("await job.run { try await session.translate(text).targetText }"))
    }

    func testTranslationLanguagesAreTheSameByLanguageAndScript() {
        XCTAssertEqual(TranslationLanguage("en-US"), TranslationLanguage("en_GB"))
        XCTAssertEqual(TranslationLanguage("zh-TW"), TranslationLanguage("zh-Hant"))
        XCTAssertNotEqual(TranslationLanguage("zh-Hans"), TranslationLanguage("zh-Hant"))
        for tag in ["", "auto", "und", "123"] { XCTAssertNil(TranslationLanguage(tag), tag) }
        XCTAssertEqual(Set(TranslationLanguage.offered).count, 26)
        XCTAssertEqual(SpokenLanguageDetector.language(of: hello), hindi)
        XCTAssertEqual(SpokenLanguageDetector.language(of: mañana), spanish)
        XCTAssertNil(SpokenLanguageDetector.language(of: "OK"))
    }
}
