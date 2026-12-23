import Foundation
import XCTest
@testable import YapCore

/// What is translated on this iPhone and what is not: finished dictations, and subtitles under
/// turns. Apple's framework is the app's; here a stand-in answers, and counts what it was asked.
final class YapOfflineTranslationPolicyTests: XCTestCase {
    private final class Translator: YapOfflineTranslating, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [YapTranslationRequest] = []
        var during: (@Sendable () async -> Void)?
        var failure: YapTranslationFailure?
        var requests: [YapTranslationRequest] { lock.withLock { asked } }

        func translate(_ request: YapTranslationRequest, while isWanted: @escaping @Sendable () -> Bool) async throws -> String {
            lock.withLock { asked.append(request) }
            await during?()
            if let failure { throw failure }
            return "[\(request.target.tag)] \(request.text)"
        }
    }

    private let translator = Translator()
    private let hindi = YapTranslationLanguage("hi")!
    private let spanish = YapTranslationLanguage("es")!
    private let hello = "नमस्ते, आज आप कैसे हैं?"

    private func engine(locked: Bool = false, packs: [String] = ["en", "hi", "es"]) -> YapOfflineTranslationEngine {
        let engine = YapOfflineTranslationEngine(translator: translator, privacyLockEnabled: locked)
        engine.setInstalledPacks(tags: packs)
        return engine
    }

    private func turn(_ text: String) -> YapTranscriptTurn { YapTranscriptTurn(speaker: "Priya", text: text) }

    @MainActor
    private func board(_ engine: YapOfflineTranslationEngine, _ settings: YapSubtitleSettings) -> YapSubtitleBoard {
        let board = YapSubtitleBoard(engine: engine, settings: settings)
        board.status = { [weak engine] source, target in
            guard case .packsMissing? = engine?.problem(from: source, to: target) else { return .installed }
            return .downloadable
        }
        return board
    }

    // MARK: - Languages

    func testTranslationDetectorNamesALanguageOrSaysItCannot() {
        XCTAssertEqual(YapTurnLanguageDetector.language(of: hello), hindi)
        XCTAssertEqual(YapTurnLanguageDetector.language(of: "Mañana por la mañana tenemos una reunión con el equipo."), spanish)
        XCTAssertEqual(YapTurnLanguageDetector.language(of: "We should ship this before the end of the week."), .english)
        for unsure in ["", "  ", "OK", "42 %", "👍👍", "no"] {
            XCTAssertNil(YapTurnLanguageDetector.language(of: unsure), unsure)
        }
    }

    func testTranslationTargetFollowsTheDeviceAndFallsBackToEnglish() {
        XCTAssertEqual(YapTranslationLanguage.device(preferred: ["hi-IN", "en-IN"]), hindi)
        XCTAssertEqual(YapTranslationLanguage.device(preferred: ["cy-GB", "es-MX"]), spanish)
        XCTAssertEqual(YapTranslationLanguage.device(preferred: ["cy-GB"]), .english)
        XCTAssertEqual(YapTranslationLanguage.device(preferred: []), .english)
        XCTAssertEqual(Set(YapTranslationLanguage.offered).count, 26)
        XCTAssertEqual(hindi.badge, "HI")
        XCTAssertEqual(hindi.pack(for: .english), hindi)
        XCTAssertEqual(YapTranslationLanguage.english.pack(for: hindi), hindi)
    }

    // MARK: - Settings

    func testTranslationSettingsAreOffAndSurviveARoundTrip() throws {
        let name = "yap.translation.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        var dictation = YapDictationTranslationSettings.load(from: defaults)
        XCTAssertFalse(dictation.isEnabled)
        XCTAssertNil(dictation.source)
        XCTAssertEqual(dictation.sourceTag, "auto")
        XCTAssertEqual(dictation.target, .english)
        XCTAssertFalse(YapSubtitleSettings.load(from: defaults).isEnabled)

        dictation.isEnabled = true
        dictation.source = hindi
        dictation.target = spanish
        dictation.save(to: defaults)
        XCTAssertEqual(YapDictationTranslationSettings.load(from: defaults), dictation)
        XCTAssertEqual(dictation.badge(), "HI → ES · Offline")
        dictation.source = nil
        XCTAssertEqual(dictation.badge(), "Auto → ES · Offline")
        XCTAssertEqual(dictation.badge(from: hindi), "HI → ES · Offline")

        let subtitles = YapSubtitleSettings(isEnabled: true, target: hindi)
        subtitles.save(to: defaults)
        XCTAssertEqual(YapSubtitleSettings.load(from: defaults), subtitles)

        // What cannot be read is a default, never a switch that is on with nowhere to go.
        defaults.set("nonsense", forKey: YapDictationTranslationSettings.targetKey)
        defaults.set("", forKey: YapDictationTranslationSettings.sourceKey)
        XCTAssertEqual(YapDictationTranslationSettings.load(from: defaults).target, .english)
        XCTAssertNil(YapDictationTranslationSettings.load(from: defaults).source)
    }

    // MARK: - Dictation

    func testDictationTranslationSpeaksHindiAndPastesEnglish() async {
        let engine = engine()
        let result = await engine.translateDictation(hello, settings: .init(isEnabled: true))
        XCTAssertEqual(result.text, "[en] \(hello)")
        XCTAssertEqual(result.outcome, .translated(from: hindi))
        XCTAssertNil(result.notice)
        XCTAssertEqual(engine.cachedCount, 0, "A dictation is not kept once it is out")
    }

    func testDictationTranslationLeavesAloneWhatNeedsNone() async {
        let engine = engine()
        let english = "We should ship this before the end of the week."
        let cases: [(String, YapDictationTranslationSettings)] = [
            (hello, .init(isEnabled: false)),
            (english, .init(isEnabled: true)),
            (english, .init(isEnabled: true, sourceTag: "en-GB", targetTag: "en-US")),
            ("OK", .init(isEnabled: true)),
            ("", .init(isEnabled: true, sourceTag: "hi"))
        ]
        for (text, settings) in cases {
            let result = await engine.translateDictation(text, settings: settings)
            XCTAssertEqual(result, YapDictationTranslation(text: text, outcome: .notNeeded), text)
        }
        XCTAssertEqual(translator.requests, [])
    }

    func testDictationTranslationWithoutThePackPastesWhatWasSaid() async {
        let result = await engine(packs: ["en", "es"]).translateDictation(hello, settings: .init(isEnabled: true))
        XCTAssertEqual(result, YapDictationTranslation(text: hello, outcome: .missingPack(hindi)))
        XCTAssertTrue(result.notice?.contains("Hindi") == true)
        XCTAssertEqual(translator.requests, [], "Asking for a language that is not here is what could go online")

        // The system may say so only when it is asked to translate: a pack was just deleted.
        translator.failure = .packsMissing([hindi])
        let deleted = await engine().translateDictation(hello, settings: .init(isEnabled: true))
        XCTAssertEqual(deleted, YapDictationTranslation(text: hello, outcome: .missingPack(hindi)))
    }

    func testDictationTranslationIsAllOrNothing() async {
        translator.failure = .failed
        let failed = await engine().translateDictation("\(hello)\n\(hello)", settings: .init(isEnabled: true))
        XCTAssertEqual(failed, YapDictationTranslation(text: "\(hello)\n\(hello)", outcome: .failed))
        let locked = await engine(locked: true).translateDictation(hello, settings: .init(isEnabled: true))
        XCTAssertEqual(locked, YapDictationTranslation(text: hello, outcome: .privacyLocked))
    }

    func testDictationTranslationKeepsLinesAndTakesLongTexts() async {
        let list = "Primero la leche.\n\nSegundo el pan y la mantequilla."
        let result = await engine().translateDictation(list, settings: .init(isEnabled: true))
        XCTAssertEqual(result.text, "[en] Primero la leche.\n\n[en] Segundo el pan y la mantequilla.")

        let long = Array(repeating: "Mañana hablamos con el equipo de diseño.", count: 90).joined(separator: " ")
        XCTAssertGreaterThan(long.count, YapOfflineTranslationEngine.maxCharacters)
        let translated = await engine().translateDictation(long, settings: .init(isEnabled: true))
        XCTAssertTrue(translated.isTranslated)
        XCTAssertTrue(translator.requests.allSatisfy { $0.text.count <= YapTranslationPieces.longest })
        XCTAssertEqual(translated.text.replacingOccurrences(of: "[en] ", with: ""), long, "Nothing is lost at the cuts")
    }

    func testTranslationPiecesCutAtWordsWhenASentenceHasNoEnd() {
        let text = Array(repeating: "palabra", count: 40).joined(separator: " ")
        let pieces = YapTranslationPieces.split(text, longest: 50)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.body.count <= 50 })
        XCTAssertEqual(pieces.map { $0.body + $0.separator }.joined(), text)
        XCTAssertEqual(YapTranslationPieces.split("a\n").map(\.separator), ["\n", ""])
    }

    func testPrivacyLockDuringADictationTranslationPastesWhatWasSaid() async {
        let engine = engine()
        translator.during = { engine.setPrivacyLock(true) }
        let result = await engine.translateDictation(hello, settings: .init(isEnabled: true))
        XCTAssertEqual(result, YapDictationTranslation(text: hello, outcome: .privacyLocked))
    }

    // MARK: - Subtitles

    @MainActor
    func testSubtitleTranslationGoesUnderATurnInAnotherLanguage() async {
        let board = board(engine(), YapSubtitleSettings(isEnabled: true, target: .english))
        let said = turn(hello)
        await board.makeLine(for: said)
        guard case .subtitle(let subtitle)? = board.line(for: said) else { return XCTFail("No subtitle") }
        XCTAssertEqual(subtitle.originalText, hello)
        XCTAssertEqual(subtitle.translatedText, "[en] \(hello)")
        await board.makeLine(for: said)
        XCTAssertEqual(translator.requests.count, 1, "Made once")

        // Another language chosen: the old line is not passed off as the new one.
        board.settings.target = spanish
        XCTAssertNil(board.line(for: said))
        await board.makeLine(for: said)
        guard case .subtitle(let other)? = board.line(for: said) else { return XCTFail("No subtitle") }
        XCTAssertEqual(other.targetLanguage, spanish)
    }

    @MainActor
    func testSubtitleTranslationDoesNothingWhenOffOrInTheSameLanguage() async {
        let cases = [(hello, false, YapTranslationLanguage.english), (hello, true, hindi), ("Hm.", true, hindi)]
        for (text, isEnabled, target) in cases {
            let board = board(engine(), .init(isEnabled: isEnabled, target: target))
            board.status = { _, _ in
                XCTFail("Not even the pack is asked about")
                return .installed
            }
            await board.makeLine(for: turn(text))
            XCTAssertNil(board.line(for: turn(text)))
        }
        XCTAssertEqual(translator.requests, [])
    }

    @MainActor
    func testSubtitleTranslationWithoutThePackSaysSoAndAsksNothing() async {
        let engine = engine(packs: ["en"])
        let board = board(engine, .init(isEnabled: true, target: .english))
        let said = turn(hello)
        await board.makeLine(for: said)
        XCTAssertEqual(board.line(for: said), .missingPack(hindi))
        XCTAssertEqual(board.line(for: said)?.note, "Install offline \(hindi.displayName()) pack in Settings for subtitles")
        XCTAssertEqual(translator.requests, [])

        engine.setInstalledPacks(tags: ["en", "hi"])
        let round = board.round
        board.forgetMissingPacks()
        XCTAssertGreaterThan(board.round, round, "Rows on screen ask again")
        await board.makeLine(for: said)
        guard case .subtitle? = board.line(for: said) else { return XCTFail("Installed since") }
    }

    @MainActor
    func testPrivacyLockWipesSubtitleTranslationsAtOnce() async {
        let engine = engine()
        let board = board(engine, YapSubtitleSettings(isEnabled: true, target: .english))
        let (said, late) = (turn(hello), turn("Mañana por la mañana tenemos una reunión."))
        await board.makeLine(for: said)
        XCTAssertNotNil(board.line(for: said))

        translator.during = { engine.setPrivacyLock(true) }
        await board.makeLine(for: late)
        XCTAssertNil(board.line(for: late))
        XCTAssertNil(board.line(for: said))
        XCTAssertEqual(engine.cachedCount, 0)
        board.setPrivacyLocked(false)
        XCTAssertNil(board.line(for: said), "Unlocking does not bring them back")
        XCTAssertNil(board.line(for: late))
    }

    @MainActor
    func testADeletedTurnGetsNoSubtitleTranslation() async {
        let engine = engine()
        let board = board(engine, .init(isEnabled: true, target: .english))
        let said = turn(hello)
        translator.during = { engine.removeSubtitle(turnID: said.id) }
        await board.makeLine(for: said)
        XCTAssertNil(board.line(for: said))
        XCTAssertNil(engine.subtitle(for: said))
        XCTAssertEqual(engine.cachedCount, 0)
    }

    // MARK: - Limits

    func testTranslationDeadlineReturnsEvenWhenTheWorkNeverDoes() async {
        let answered = await YapTranslationDeadline.value(within: 5) { 7 }
        XCTAssertEqual(answered, 7)
        let started = Date()
        let late: Int? = await YapTranslationDeadline.value(within: 0.05) {
            // Takes no notice of being cancelled, as the system's service does not.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) { continuation.resume(returning: 1) }
            }
        }
        XCTAssertNil(late)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    // MARK: - Privacy And Processes

    func testTranslationsDoNotPrintWhatIsInThem() {
        let secret = "secret words"
        let values: [Any] = [
            YapDictationTranslation(text: secret, outcome: .failed),
            YapSubtitleLine.subtitle(YapBilingualSubtitle(
                turnID: UUID(), originalText: secret, translatedText: secret, sourceLanguage: hindi, targetLanguage: spanish))
        ]
        for value in values {
            XCTAssertFalse("\(value)".contains("secret"))
            XCTAssertFalse(String(reflecting: value).contains("secret"))
        }
    }

    /// The framework is the app's alone. YapCore is in the keyboard, the Live Activity and the
    /// locked camera as well, so an import there would link it into all three.
    func testOnlyTheAppImportsTheTranslationFramework() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var importers: [String] = []
        for folder in ["Yap", "Shared", "YapKeyboard", "YapLiveActivity", "YapLockedCameraCapture", "YapCore/Sources"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: ios.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                if lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasSuffix("import Translation") }) {
                    importers.append("\(folder)/\(file.lastPathComponent)")
                }
            }
        }
        XCTAssertEqual(importers, ["Yap/YapAppleOfflineTranslator.swift"])

        // And in it, a download is only ever behind the button that asks for one.
        let adapter = try String(contentsOf: ios.appendingPathComponent("Yap/Services/YapAppleOfflineTranslator.swift"), encoding: .utf8)
        XCTAssertEqual(adapter.components(separatedBy: ".prepareTranslation()").count, 2)
        let check = try XCTUnwrap(adapter.range(of: "switch await Self.status(from: request.source, to: request.target)"))
        let session = try XCTUnwrap(adapter.range(of: "TranslationSession("))
        XCTAssertLessThan(check.lowerBound, session.lowerBound)
        // Privacy Lock is looked at again between the two, as asking takes a moment.
        let wanted = try XCTUnwrap(adapter.range(of: "guard isWanted() else"))
        XCTAssertLessThan(check.lowerBound, wanted.lowerBound)
        XCTAssertLessThan(wanted.lowerBound, session.lowerBound)
        // Before iOS 26 the queue does all of that, and no session is used past it.
        XCTAssertEqual(adapter.components(separatedBy: "session.translate(").count, 3)
        XCTAssertTrue(adapter.contains(") { try await session.translate($0).targetText }"))

        // Linked weakly, by the app and by nothing else.
        let project = try String(contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        let links = project.split(separator: "\n").filter { $0.contains("Translation.framework in Frameworks */") }
        XCTAssertEqual(links.filter { $0.contains("isa = PBXBuildFile") }.map { $0.contains("ATTRIBUTES = (Weak, );") }, [true])
        XCTAssertEqual(links.count, 2, "One build file, in one target")
    }
}
