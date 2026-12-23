import Foundation
import XCTest

@testable import yap_helper

/// The pass over the whole episode hears the same cleaned audio as the slices did.
final class AmbientEpisodeDiarizerTests: XCTestCase {
    private var root: URL!

    /// What the models were given.
    private actor Heard {
        var audio: [[Float]] = []
        var denoised: [(mic: Int, sys: Int, dual: Bool)] = []
        func diarized(_ samples: [Float]) { audio.append(samples) }
        func cleaned(_ mic: [Float], _ sys: [Float], _ dual: Bool) { denoised.append((mic.count, sys.count, dual)) }
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-episode-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func spool(_ channel: String, _ level: Float, seconds: Int = 4) throws {
        let folder = root.appendingPathComponent(channel, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try PCM16WAVFile(creating: folder.appendingPathComponent("chunk_0000.wav"))
        try file.append(floats: (0..<seconds * 16_000).map { level * sinf(2 * .pi * 220 * Float($0) / 16_000) })
        file.close()
    }

    private func run(_ options: MeetingFinalizer.Options, denoiser: @escaping MeetingFinalizer.Denoiser, _ heard: Heard) async throws -> AmbientEpisodeDiarization {
        try await AmbientEpisodeDiarizer.run(sessionDir: root, options: options, denoiser: denoiser) { audio in
            await heard.diarized(audio)
            return MeetingDiarizationOutput(
                engine: .nemotron3Rolling, segments: [],
                matrix: SpeakerProbabilityMatrix(speakerIDs: [], frameDurationSeconds: 0.08, probabilities: []),
                speakerEmbeddings: [:], processingSeconds: 0)
        }
    }

    private func peak(_ samples: [Float]?) -> Float { samples?.map(abs).max() ?? 0 }

    private func options(denoise: Bool) -> MeetingFinalizer.Options {
        var config = Config()
        config.meetingDenoiseBeforeTranscribe = denoise
        config.meetingMusicSuppression = false
        return AmbientFinalizeWorker.options(from: config)
    }

    func testTheDiarizerHearsTheCleanedAudio() async throws {
        try spool("mic", 0.4)
        let heard = Heard()
        let out = try await run(options(denoise: true), denoiser: { mic, sys, dual in
            await heard.cleaned(mic, sys, dual)
            return (mic.map { $0 * 0.5 }, sys)
        }, heard)
        let audio = await heard.audio
        XCTAssertEqual(audio.count, 1)
        XCTAssertEqual(audio.first?.count, 4 * 16_000, "on the clock of the episode")
        XCTAssertEqual(peak(audio.first), 0.2, accuracy: 0.01)
        XCTAssertEqual(out.denoise, .applied)
    }

    func testTheRawAudioIsHeardWhenCleaningIsOffOrFails() async throws {
        try spool("mic", 0.4)
        let off = Heard()
        let out = try await run(options(denoise: false), denoiser: { mic, sys, dual in
            await off.cleaned(mic, sys, dual)
            return ([], [])
        }, off)
        var audio = await off.audio
        let calls = await off.denoised
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(peak(audio.first), 0.4, accuracy: 0.01)
        XCTAssertEqual(out.denoise, .skippedOff)

        let failing = Heard()
        let raw = try await run(options(denoise: true), denoiser: { _, _, _ in nil }, failing)
        audio = await failing.audio
        XCTAssertEqual(peak(audio.first), 0.4, accuracy: 0.01)
        XCTAssertEqual(raw.denoise, .failed)
    }

    func testBothChannelsAreCleanedTogetherWithTheMacsOwnSoundAsTheEcho() async throws {
        try spool("mic", 0.4)
        try spool("sys", 0.3)
        let heard = Heard()
        let out = try await run(options(denoise: true), denoiser: { mic, sys, dual in
            await heard.cleaned(mic, sys, dual)
            return (mic.map { $0 * 0.5 }, sys.map { $0 * 0.5 })
        }, heard)
        let (audio, calls) = (await heard.audio, await heard.denoised)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.dual, true)
        XCTAssertEqual(calls.first?.sys, 4 * 16_000)
        XCTAssertEqual(audio.count, 2)
        XCTAssertEqual(peak(audio.first), 0.2, accuracy: 0.01)
        XCTAssertEqual(peak(audio.last), 0.15, accuracy: 0.01)
        XCTAssertEqual(out.windows, 2)
    }

    func testSilenceIsNeitherCleanedNorDiarized() async throws {
        try spool("mic", 0)
        let heard = Heard()
        let out = try await run(options(denoise: true), denoiser: { mic, sys, dual in
            await heard.cleaned(mic, sys, dual)
            return (mic, sys)
        }, heard)
        let (audio, calls) = (await heard.audio, await heard.denoised)
        XCTAssertTrue(audio.isEmpty)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(out.denoise)
    }
}
