import FluidAudio
import XCTest

@testable import yap_helper

/// Expressive / multilingual TTS engines and the experimental Canary + LFM3-Audio ASR engines.
final class ExperimentalEnginesTests: XCTestCase {
    // MARK: - TTS argument parsing

    func testSpeakDefaultsToPhononWithPositionalText() throws {
        let options = try SpeakOptions.parse(["Hello", "there"])
        XCTAssertEqual(options.engine, .phonon)
        XCTAssertEqual(options.text, "Hello there")
        XCTAssertNil(options.emotion)
        XCTAssertNil(options.language)
        XCTAssertTrue(options.play)
        XCTAssertEqual(TTSEngineID.default, .phonon)
    }

    func testSpeakParsesEngineEmotionSpeakerOutputAndIgnoresWrapperFlags() throws {
        let options = try SpeakOptions.parse([
            "--tts-engine", "NeuTTS", "--emotion", "Happy", "--speaker", "Paul",
            "--output", "/tmp/out.wav", "--no-play", "--json", "Finally", "shipped!",
        ])
        XCTAssertEqual(options.engine, .neutts)
        XCTAssertEqual(options.emotion, "happy")
        XCTAssertEqual(options.speaker, "paul")
        XCTAssertEqual(options.output, "/tmp/out.wav")
        XCTAssertFalse(options.play)
        XCTAssertEqual(options.text, "Finally shipped!")
    }

    func testEmotionAloneSelectsNeuTTSAndAliasesNormalize() throws {
        XCTAssertEqual(try SpeakOptions.parse(["--emotion", "sad", "hi"]).engine, .neutts)
        XCTAssertEqual(try SpeakOptions.parse(["--emotion", "surprise", "hi"]).emotion, "surprised")
        XCTAssertEqual(try SpeakOptions.parse(["--emotion", "fear", "hi"]).emotion, "fearful")
        for emotion in NeuTtsConstants.emotions {
            XCTAssertEqual(try SpeakOptions.parse(["--emotion", emotion, "x"]).emotion, emotion)
        }
    }

    func testSpeakRejectsInvalidCombinationsWithFriendlyErrors() {
        XCTAssertThrowsError(try SpeakOptions.parse(["--tts-engine", "siri", "x"])) {
            XCTAssertEqual($0 as? SpeakError, .unknownEngine("siri"))
        }
        XCTAssertThrowsError(try SpeakOptions.parse(["--emotion", "smug", "x"])) {
            XCTAssertEqual($0 as? SpeakError, .unknownEmotion("smug"))
            XCTAssertTrue(($0 as? SpeakError)?.errorDescription?.contains("happy") ?? false)
        }
        XCTAssertThrowsError(try SpeakOptions.parse(["--tts-engine", "supertonic3", "--emotion", "happy", "x"])) {
            XCTAssertEqual($0 as? SpeakError, .emotionNotSupported(.supertonic3))
        }
        XCTAssertThrowsError(try SpeakOptions.parse(["--tts-engine", "neutts", "--lang", "de", "x"])) {
            XCTAssertEqual($0 as? SpeakError, .unsupportedLanguage("de", .neutts))
        }
        XCTAssertThrowsError(try SpeakOptions.parse(["--tts-engine", "chatterbox", "--lang", "ja", "x"])) {
            XCTAssertTrue(($0 as? SpeakError)?.errorDescription?.contains("supertonic3") ?? false)
        }
        XCTAssertThrowsError(try SpeakOptions.parse(["--tts-engine", "chatterbox", "--speaker", "emily", "x"])) {
            XCTAssertEqual($0 as? SpeakError, .speakerNotSupported(.chatterbox))
        }
        XCTAssertThrowsError(try SpeakOptions.parse(["--tts-engine", "neutts", "--speaker", "zoey", "x"]))
        XCTAssertThrowsError(try SpeakOptions.parse(["--emotion"])) {
            XCTAssertEqual($0 as? SpeakError, .missingValue("--emotion"))
        }
    }

    func testMultilingualEnginesAcceptLanguagesAndVoices() throws {
        let supertonic = try SpeakOptions.parse(["--tts-engine", "supertonic3", "--lang", "KO", "--speaker", "F3", "안녕"])
        XCTAssertEqual(supertonic.language, "ko")
        XCTAssertEqual(supertonic.speaker, "f3")
        XCTAssertEqual(supertonic.resolvedLanguage, "ko")

        let chatterbox = try SpeakOptions.parse(["--tts-engine", "chatterbox", "--lang", "de", "Guten", "Tag"])
        XCTAssertEqual(chatterbox.resolvedLanguage, "de")
        XCTAssertNil(chatterbox.resolvedSpeaker)

        // Defaults when no language / speaker is given.
        XCTAssertEqual(try SpeakOptions.parse(["--tts-engine", "chatterbox", "x"]).resolvedLanguage, "en")
        XCTAssertEqual(try SpeakOptions.parse(["--tts-engine", "supertonic3", "x"]).resolvedSpeaker, "m1")
        XCTAssertEqual(try SpeakOptions.parse(["--tts-engine", "neutts", "x"]).resolvedEmotion, "neutral")
        XCTAssertEqual(try SpeakOptions.parse(["--tts-engine", "neutts", "x"]).resolvedSpeaker, "emily")
    }

    func testEngineCatalogSampleRatesAndCapabilities() {
        XCTAssertEqual(TTSEngineID.phonon.sampleRate, 24_000)
        XCTAssertEqual(TTSEngineID.neutts.sampleRate, 24_000)
        XCTAssertEqual(TTSEngineID.chatterbox.sampleRate, 24_000)
        XCTAssertEqual(TTSEngineID.supertonic3.sampleRate, 44_100)
        XCTAssertEqual(TTSEngineID.allCases.filter(\.supportsEmotion), [.neutts])
        XCTAssertEqual(TTSEngineID.neutts.speakers, ["emily", "paul", "sophie", "steven"])
        XCTAssertEqual(TTSEngineID.supertonic3.speakers.count, 10)
        XCTAssertTrue(TTSEngineID.supertonic3.languages.contains("ja"))
        XCTAssertTrue(TTSEngineID.chatterbox.languages.contains("fr"))
        XCTAssertFalse(TTSEngineID.chatterbox.languages.contains("ja"))
    }

    // MARK: - macOS availability guards

    func testMacOS15GuardsGiveCrispErrorsOnMacOS14() throws {
        let neutts = try SpeakOptions.parse(["--tts-engine", "neutts", "x"])
        XCTAssertThrowsError(try neutts.checkAvailability(macOSMajorVersion: 14)) {
            XCTAssertEqual($0 as? SpeakError, .requiresMacOS15(.neutts))
            XCTAssertTrue(($0 as? SpeakError)?.errorDescription?.contains("macOS 15") ?? false)
        }
        let chatterbox = try SpeakOptions.parse(["--tts-engine", "chatterbox", "x"])
        XCTAssertThrowsError(try chatterbox.checkAvailability(macOSMajorVersion: 14))
        // Supertonic-3 has no MLState dependency and runs on macOS 14.
        let supertonic = try SpeakOptions.parse(["--tts-engine", "supertonic3", "x"])
        XCTAssertNoThrow(try supertonic.checkAvailability(macOSMajorVersion: 14))
        XCTAssertNoThrow(try neutts.checkAvailability(macOSMajorVersion: 15))
        XCTAssertNoThrow(try chatterbox.checkAvailability(macOSMajorVersion: 26))
    }

    func testASRMacOSAndPrecisionGuards() {
        XCTAssertTrue(ModelID.lfm3.requiresMacOS15)
        XCTAssertFalse(ModelID.canary.requiresMacOS15)
        XCTAssertFalse(ModelID.fluidPro.requiresMacOS15)
        if #available(macOS 15.0, *) {
            XCTAssertEqual(ModelID.canaryPrecision, .int4)
        } else {
            XCTAssertEqual(ModelID.canaryPrecision, .fp16)
        }
        XCTAssertTrue(ASROptionsError.requiresMacOS15(.lfm3).errorDescription?.contains("macOS 15") ?? false)
    }

    // MARK: - Config round-trips

    func testTTSConfigDefaultsAndRoundTrip() throws {
        let defaults = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertEqual(defaults.ttsEngine, "phonon")
        XCTAssertNil(defaults.ttsEmotion)
        XCTAssertNil(SpeakOptions.fromConfig(defaults), "Phonon default keeps the untouched fast path")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("config.json")
        var original = Config()
        original.ttsEngine = TTSEngineID.neutts.rawValue
        original.ttsEmotion = "happy"
        original.ttsSpeaker = "sophie"
        original.save(to: file)
        let loaded = Config.load(from: file)
        XCTAssertEqual(loaded, original)

        let voice = try XCTUnwrap(SpeakOptions.fromConfig(loaded))
        XCTAssertEqual(voice.engine, .neutts)
        XCTAssertEqual(voice.emotion, "happy")
        XCTAssertEqual(voice.speaker, "sophie")
    }

    func testInvalidTTSConfigFallsBackToPhonon() throws {
        let bogusEmotion = try JSONDecoder().decode(
            Config.self, from: Data(#"{"ttsEngine": "supertonic3", "ttsEmotion": "happy"}"#.utf8))
        XCTAssertNil(SpeakOptions.fromConfig(bogusEmotion))
        let unknownEngine = try JSONDecoder().decode(Config.self, from: Data(#"{"ttsEngine": "nope"}"#.utf8))
        XCTAssertNil(SpeakOptions.fromConfig(unknownEngine))
        let german = try JSONDecoder().decode(
            Config.self, from: Data(#"{"ttsEngine": "supertonic3", "ttsLanguage": "DE", "ttsSpeaker": "F2"}"#.utf8))
        XCTAssertEqual(SpeakOptions.fromConfig(german)?.language, "de")
        XCTAssertEqual(SpeakOptions.fromConfig(german)?.speaker, "f2")
    }

    // MARK: - Text chunking and WAV export

    func testChunkingCleansEnglishAndKeepsMultilingualTextIntact() {
        let english = ExpressiveTTS.chunks(for: "See **this** -> done", engine: .neutts, language: "en")
        XCTAssertEqual(english.joined(separator: " ").contains("**"), false)
        XCTAssertTrue(english.joined(separator: " ").contains("to done"))
        let german = ExpressiveTTS.chunks(for: "Das ist gut -> ja", engine: .supertonic3, language: "de")
        XCTAssertEqual(german, ["Das ist gut -> ja"])
        XCTAssertEqual(ExpressiveTTS.chunks(for: "   ", engine: .chatterbox, language: "en"), [])
    }

    func testChunkingPreservesExpressiveTagsWhileCleaningEnglish() {
        let nano = ExpressiveTTS.chunks(
            for: "Build **passed** -> ship it [chuckle]. [sigh] All 120ms checks green [clear throat].",
            engine: .chatterboxNano,
            language: "en")
        let nanoJoined = nano.joined(separator: " ")
        XCTAssertFalse(nanoJoined.contains("**"))
        XCTAssertTrue(nanoJoined.contains("to ship it [chuckle]"))
        XCTAssertTrue(nanoJoined.contains("[sigh]"))
        XCTAssertTrue(nanoJoined.contains("120 milliseconds"))
        XCTAssertTrue(nanoJoined.contains("[clear throat]"))

        let neutts = ExpressiveTTS.chunks(
            for: "[surprised] Wait, **that** -> worked! [happy] All 4 refactors shipped cleanly. [neutral] Next up, fade-in.",
            engine: .neutts,
            language: "en")
        XCTAssertEqual(neutts.count, 3)
        XCTAssertTrue(neutts[0].hasPrefix("[surprised] "))
        XCTAssertFalse(neutts[0].contains("**"))
        XCTAssertTrue(neutts[0].contains("to worked!"))
        XCTAssertTrue(neutts[1].hasPrefix("[happy] "))
        XCTAssertTrue(neutts[2].hasPrefix("[neutral] "))
    }

    func testSpeakSpeedFlagParsesClampsAndValidates() throws {
        XCTAssertNil(try SpeakOptions.parse(["--tts-engine", "kokoro", "hi"]).speed)
        XCTAssertEqual(try SpeakOptions.parse(["--tts-engine", "kokoro", "--speed", "1.5", "hi"]).speed, 1.5)
        XCTAssertEqual(try SpeakOptions.parse(["--tts-engine", "kokoro", "--speed", "0.2", "hi"]).speed, 0.5)
        XCTAssertEqual(try SpeakOptions.parse(["--tts-engine", "supertonic3", "--speed", "3.0", "hi"]).speed, 2.0)
        XCTAssertThrowsError(try SpeakOptions.parse(["--tts-engine", "kokoro", "--speed", "fast", "hi"])) {
            XCTAssertEqual($0 as? SpeakError, .invalidSpeed("fast"))
        }
        XCTAssertEqual(TTSEngineID.phonon.canonicalSpeaker("en_us_everly"), "en_us_Everly")
        XCTAssertEqual(
            TTSEngineID.phonon.canonicalSpeaker("characters_morwenna of the deep"),
            "characters_Morwenna of the Deep")
    }

    func testWAVHeaderCarriesTheEngineSampleRate() {
        let data = WAVFile.data(samples: [0, 0.5, -0.5, 2.0], sampleRate: 44_100)
        XCTAssertEqual(data.count, 44 + 4 * 2)
        XCTAssertEqual(String(decoding: data[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
        let rate = data[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(UInt32(littleEndian: rate), 44_100)
        let last = data[(44 + 6)..<(44 + 8)].withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }
        XCTAssertEqual(Int16(littleEndian: last), Int16.max, "out-of-range samples clamp")
    }

    // MARK: - ASR catalog

    func testExperimentalModelsAreCataloguedWithoutDisturbingDefaults() {
        XCTAssertEqual(ModelID(rawValue: "canary-1b-v2"), .canary)
        XCTAssertEqual(ModelID(rawValue: "lfm3-audio-2b"), .lfm3)
        XCTAssertEqual(ModelID.allCases.first, .fluidPro)
        XCTAssertEqual(Config().model, "fluid-speech-pro")
        XCTAssertEqual(ModelID.allCases.filter(\.isExperimental), [.canary, .lfm3])
        XCTAssertFalse(ModelID.speedPresets.contains(where: \.isExperimental))
        XCTAssertTrue(ModelID.otherModels.contains(.canary))
        XCTAssertTrue(ModelID.otherModels.contains(.lfm3))
        for model in [ModelID.canary, .lfm3] {
            XCTAssertEqual(model.speedProfile.badge, "Experimental")
            XCTAssertTrue(model.summary.hasPrefix("Experimental"))
            XCTAssertFalse(model.downloadSize.isEmpty)
        }
        // Existing IDs keep their raw values.
        XCTAssertEqual(
            ["fluid-speech-pro", "parakeet-v2", "parakeet-v3", "parakeet-ultra", "parakeet-unified",
             "parakeet-unified-streaming", "fluid-speech-mini"].compactMap(ModelID.init(rawValue:)).count, 7)
    }

    func testVocabularySupportRouting() {
        XCTAssertTrue(ModelID.canary.usesCtcVocabulary)
        XCTAssertFalse(ModelID.lfm3.usesCtcVocabulary)
        XCTAssertTrue(ModelID.fluidPro.usesCtcVocabulary)
        XCTAssertFalse(ModelID.unifiedStreaming.usesCtcVocabulary)
        XCTAssertTrue(ModelID.canary.supportsTranslation)
        XCTAssertFalse(ModelID.lfm3.supportsTranslation)
    }

    // MARK: - ASR options (--lang / --translate-to)

    func testCanaryTranscribeAndTranslateOptions() throws {
        let plain = try ASROptions.parse(["a.wav", "--model", "canary-1b-v2"], model: .canary)
        XCTAssertFalse(plain.isTranslating)
        let pair = try plain.canaryLanguages()
        XCTAssertEqual(pair.source, .english)
        XCTAssertEqual(pair.target, .english)

        let toEnglish = try ASROptions.parse(["a.wav", "--lang", "DE", "--translate-to", "en"], model: .canary)
        XCTAssertTrue(toEnglish.isTranslating)
        XCTAssertEqual(try toEnglish.canaryLanguages().source, .german)
        XCTAssertEqual(try toEnglish.canaryLanguages().target, .english)

        let fromEnglish = try ASROptions.parse(["a.wav", "--translate-to", "fr"], model: .canary)
        XCTAssertEqual(try fromEnglish.canaryLanguages().target, .french)

        let sameLanguage = try ASROptions.parse(["a.wav", "--lang", "es", "--translate-to", "es"], model: .canary)
        XCTAssertFalse(sameLanguage.isTranslating)
    }

    func testASROptionsRejectUnsupportedRequests() {
        XCTAssertThrowsError(try ASROptions.parse(["a.wav", "--lang", "de", "--translate-to", "fr"], model: .canary)) {
            XCTAssertEqual($0 as? ASROptionsError, .unsupportedTranslation(source: "de", target: "fr"))
        }
        XCTAssertThrowsError(try ASROptions.parse(["a.wav", "--translate-to", "en"], model: .fluidPro)) {
            XCTAssertEqual($0 as? ASROptionsError, .translationNeedsCanary(.fluidPro))
        }
        XCTAssertThrowsError(try ASROptions.parse(["a.wav", "--translate-to", "en"], model: .lfm3))
        XCTAssertThrowsError(try ASROptions.parse(["a.wav", "--lang", "ja"], model: .canary)) {
            XCTAssertEqual($0 as? ASROptionsError, .unknownLanguage("ja", .canary))
        }
        XCTAssertThrowsError(try ASROptions.parse(["a.wav", "--lang", "de"], model: .fluidPro)) {
            XCTAssertEqual($0 as? ASROptionsError, .languageNotSupported(.fluidPro))
        }
        XCTAssertThrowsError(try ASROptions.parse(["a.wav", "--translate-to"], model: .canary)) {
            XCTAssertEqual($0 as? ASROptionsError, .missingValue("--translate-to"))
        }
        // Default models are untouched by the new flags when they are absent.
        XCTAssertNoThrow(try ASROptions.parse(["a.wav", "--model", "fluid-speech-pro", "--runs", "3"], model: .fluidPro))
    }

    func testLFM3LanguageNames() throws {
        XCTAssertEqual(ASROptions().lfm3LanguageName, "English")
        XCTAssertEqual(try ASROptions.parse(["a.wav", "--lang", "fr"], model: .lfm3).lfm3LanguageName, "French")
        XCTAssertNil(try ASROptions.parse(["a.wav", "--lang", "auto"], model: .lfm3).lfm3LanguageName)
        XCTAssertThrowsError(try ASROptions.parse(["a.wav", "--lang", "zzzz"], model: .lfm3))
    }

    // MARK: - CanaryKeywordBooster vocabulary mapping

    func testCanaryBoostContextKeepsScreenTermsAndDropsClassBOnlyTerms() {
        let context = CustomVocabularyContext(
            terms: [
                CustomVocabularyTerm(text: "retryQueue", aliases: ["retry queue"], ctcTokenIds: [10, 11]),
                CustomVocabularyTerm(text: "Supabase", ctcTokenIds: [12]),
                CustomVocabularyTerm(text: "prod", ctcTokenIds: [13]),
            ],
            alpha: 0.7, minCtcScore: -9, minSimilarity: 0.55, minCombinedConfidence: 0.4, minTermLength: 2)
        let boosted = Transcriber.canaryBoostContext(context, excluding: ["prod"])
        XCTAssertEqual(boosted.terms.map(\.text), ["retryQueue", "Supabase"])
        XCTAssertEqual(boosted.terms.first?.aliases, ["retry queue"])
        XCTAssertEqual(boosted.terms.first?.ctcTokenIds, [10, 11])
        XCTAssertEqual(boosted.alpha, 0.7)
        XCTAssertEqual(boosted.minCtcScore, -9)
        XCTAssertEqual(boosted.minSimilarity, 0.55)
        XCTAssertEqual(boosted.minTermLength, 2)

        XCTAssertEqual(Transcriber.canaryBoostContext(context, excluding: []).terms.count, 3)
        XCTAssertTrue(
            Transcriber.canaryBoostContext(context, excluding: ["retryqueue", "supabase", "prod"]).terms.isEmpty)
    }
}
