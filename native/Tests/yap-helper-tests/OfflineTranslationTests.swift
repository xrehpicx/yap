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
        var requests: [String] { lock.withLock { asked } }

        init(_ tags: [String] = ["en", "hi", "es", "fr"]) { installed = Set(tags.compactMap { TranslationLanguage($0) }) }

        func install(_ language: TranslationLanguage) { lock.withLock { _ = installed.insert(language) } }

        func status(from source: TranslationLanguage, to target: TranslationLanguage) async -> TranslationPackStatus {
            lock.withLock { installed.isSuperset(of: [source, target]) } ? .installed : missing
        }

        func translate(_ text: String, from source: TranslationLanguage, to target: TranslationLanguage) async throws -> String {
            lock.withLock { asked.append(text) }
            await during?()
            if fails { throw CocoaError(.featureUnsupported) }
            return "[\(target.tag)] \(text)"
        }
    }

    private let hindi = TranslationLanguage("hi")!
    private let spanish = TranslationLanguage("es")!
    private let french = TranslationLanguage("fr")!
    private let hello = "नमस्ते, आज आप कैसे हैं?"
    private let mañana = "Mañana por la mañana tenemos una reunión con el equipo."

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

    func testDictationTranslationKeepsAVoiceCommandAtTheEnd() async throws {
        let translator = Translator()
        let rules = VoiceCommandRule.defaults
        let phrase = try XCTUnwrap(rules.first(where: \.enabled)).phrase
        let result = await DictationTranslator.finish(
            "\(mañana) \(phrase)", plan: try XCTUnwrap(plan("es")), voiceCommands: rules, translator: translator)
        XCTAssertEqual(translator.requests, [mañana])
        let match = try XCTUnwrap(VoiceCommandMatcher.match(in: result.text, rules: rules))
        XCTAssertEqual(match.rule.phrase, phrase)
        XCTAssertEqual(match.remainingText, "[en] \(mañana)")

        // Said on its own, it is a command and not something to translate.
        let alone = await DictationTranslator.finish(
            phrase, plan: try XCTUnwrap(plan("es")), voiceCommands: rules, translator: translator)
        XCTAssertEqual(alone.text, phrase)
        XCTAssertEqual(alone.outcome, .notNeeded)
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
            { engine in engine.wipe() },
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
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper")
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
