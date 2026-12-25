import FluidAudio
import XCTest
@testable import yap_helper

/// Synthetic speech stays in memory. No mic, playback, AX, user vocabulary or live commands.
@available(macOS 15.0, *)
final class MakimaWakeTests: XCTestCase {
    func testOptInSuppressesFluidAudioTranscriptLogs() {
        let prior = AppLogger.minimumLevel
        defer { AppLogger.minimumLevel = prior }
        AppLogger.minimumLevel = .debug
        Speaker.configureMakimaLogging(environment: [:])
        XCTAssertEqual(AppLogger.minimumLevel, .debug)
        for flag in ["YAP_MAKIMA_VOICE", "YAP_MAKIMA_HANDSFREE"] {
            AppLogger.minimumLevel = .info
            Speaker.configureMakimaLogging(environment: [flag: "1"])
            XCTAssertEqual(AppLogger.minimumLevel, .warning)
            AppLogger.minimumLevel = .error
            Speaker.configureMakimaLogging(environment: [flag: "1"])
            XCTAssertEqual(AppLogger.minimumLevel, .error)
        }
    }

    private func detectedTakes(_ rendered: [Float]) -> [[Float]] {
        let resampler = StreamingResampler(targetSampleRate: 16_000)
        let detector = TwoStageSpeechGate()
        var gate = MakimaUtterance()
        let size = TwoStageSpeechGate.chunkSamples
        let quiet = [Float](repeating: 0, count: size)
        let pcm = resampler.process(rendered, sampleRate: Double(PocketTtsConstants.audioSampleRate))
        let audio = quiet + pcm + resampler.flush() + quiet + quiet + quiet
        var takes = [[Float]]()
        for start in stride(from: 0, through: audio.count - size, by: size) {
            let chunk = Array(audio[start..<(start + size)])
            let speech = detector.analyzeDSP(chunk).isSpeech
            if let take = gate.feed(chunk, speech: speech) { takes.append(take) }
        }
        return takes
    }

    func testInstalledRecognizerWithSyntheticWakePhrases() async throws {
        guard ProcessInfo.processInfo.environment["MAKIMA_TEST_LOCAL_WAKE"] == "1",
              ModelID.fluidPro.isCached else { throw XCTSkip("optional offline speech recognition probe") }
        let prior = AppLogger.minimumLevel
        defer { AppLogger.minimumLevel = prior }
        Speaker.configureMakimaLogging(environment: ["YAP_MAKIMA_HANDSFREE": "1"])
        let voice = PocketTtsSmallManager(model: .phonon31m)
        try await Speaker.loadLocalPhonon(voice, roots: .live)
        let recognizer = Transcriber(model: .fluidPro)
        try await recognizer.load()
        let scripts: [(String, MakimaIntent?)] = [
            ("Hey Makima, dictate I'll be there in ten minutes.", .dictate("I'll be there in ten minutes.")),
            ("Hey Makima, send message.", .requestSend),
            ("Hey Makima, confirm send.", .confirmSend),
            ("Hey Makima, stop.", .stop),
            ("Hey Makima, cancel.", .cancel),
            ("Hey Makima, what's going on?", .read),
            ("Hey Makima, read this.", .read),
            ("Confirm send.", nil),
            ("I said hey Makima, send message.", nil),
            ("Hey Makima, don't send message.", nil),
            ("Hey Makima, confirm send later.", nil)
        ]
        for (text, expected) in scripts {
            let rendered = try await voice.synthesizeSamples(text: text, voice: "en_us_Everly", seed: 42)
            let takes = detectedTakes(rendered)
            XCTAssertEqual(takes.count, 1, text)
            XCTAssertTrue(detectedTakes(rendered.map { $0 * 0.01 }).isEmpty, text)
            var transcripts = [String]()
            for take in takes { transcripts.append(try await recognizer.transcribe(take)) }
            let intents = transcripts.compactMap(MakimaIntent.init)
            XCTAssertEqual(intents, expected.map { [$0] } ?? [], text)
            for transcript in transcripts {
                let interruption = expected == .stop || expected == .cancel ? expected : nil
                XCTAssertEqual(MakimaIntent.admitted(transcript, duringPlayback: true), interruption, text)
            }
        }
        let rules = ["open Calendar", "launch Safari", "start recording", "enable focus mode", "take a screenshot"]
            .map { MakimaMatchRule(id: $0, phrase: $0, semantic: true, threshold: 0.90) }
        let custom: [(String, String?)] = [
            ("Open Calendar.", "open Calendar"),
            ("Launch the calendar.", "open Calendar"),
            ("Hey Makima, open Safari.", "launch Safari"),
            ("Begin recording.", "start recording"),
            ("Turn on focus mode.", "enable focus mode"),
            ("Take a screenshot.", "take a screenshot"),
            ("Turn off focus mode.", nil),
            ("Don't open Calendar.", nil),
            ("Open Safari and start recording.", nil),
            ("Please begin recording.", "start recording"),
            ("Somebody said open Safari.", nil)
        ]
        for (text, expected) in custom {
            let audio = try await voice.synthesizeSamples(text: text, voice: "en_us_Everly", seed: 42)
            var hits = [String]()
            for pcm in detectedTakes(audio) {
                let sentence = try await recognizer.transcribe(pcm)
                if let hit = MakimaMatcher.match(sentence, rules: rules) { hits.append(hit.id) }
            }
            XCTAssertEqual(hits, expected.map { [$0] } ?? [], text)
        }
    }
}
