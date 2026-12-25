import XCTest
@testable import yap_helper

final class MakimaSpeakerTests: XCTestCase {
    private func unit(_ x: Float) -> [Float] {
        [x, sqrt(1 - x * x)] + Array(repeating: 0, count: 254)
    }

    func testPinRoleAndIdentityAlongWithClearWinner() throws {
        let me = MakimaSpeaker.Profile(id: "legacy", name: "Sam", centroid: unit(1), isSelf: true)
        let other = MakimaSpeaker.Profile(name: "Sam", centroid: unit(0))
        let speaker = MakimaSpeaker(me)
        let profiles = MakimaSpeaker.available(in: [me, other])
        XCTAssertTrue(speaker.matches(unit(1), against: profiles, seconds: 1))
        XCTAssertTrue(MakimaSpeaker(other).matches(unit(0), against: profiles, seconds: 1))
        XCTAssertFalse(speaker.matches(unit(0), against: profiles, seconds: 1))
        XCTAssertFalse(speaker.matches(unit(1), against: profiles, seconds: 0.30))
        XCTAssertFalse(speaker.matches(unit(0.7), against: [me], seconds: 1))
        XCTAssertTrue(speaker.matches(unit(0.7), against: [me], seconds: 2))
        XCTAssertFalse(speaker.matches(unit(1), against: [me, .init(name: "Kim", centroid: unit(0.94))], seconds: 3))
        XCTAssertFalse(speaker.matches([.nan], against: profiles, seconds: 1))
        var changed = me
        changed.isSelf = nil
        XCTAssertNil(speaker.resolve(in: [changed]))
        XCTAssertNil(speaker.resolve(in: [other]))
        XCTAssertTrue(MakimaSpeaker.available(in: [me, me, .init(name: "Empty")]).isEmpty)
        let stale = MakimaSpeaker.Profile(name: "Old", samples: [.init(label: "a", embedding: unit(1), modelVersion: "old")])
        XCTAssertTrue(MakimaSpeaker.available(in: [stale]).isEmpty)
    }

    func testQuietTimeDoesNotSubstituteForSpeech() {
        let quiet = Array(repeating: Float(0), count: 16_000)
        let voice = Array(repeating: Float(0.04), count: 5120)
        XCTAssertNil(MakimaSpeakerVerifier.voiceSpan(quiet + voice.dropLast(320) + quiet))
        XCTAssertEqual(MakimaSpeakerVerifier.voiceSpan(quiet + voice + quiet)?.samples, 16000..<21120)
        XCTAssertNil(MakimaSpeakerVerifier.voiceSpan(voice + [.nan]))
    }

    func testProfileDeletionRevokesProof() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = MakimaSpeaker.Profile(name: "Sam", centroid: unit(1))
        SpeakerVoiceprintStore.save([entry], root: root)
        let speaker = MakimaSpeaker(entry)
        let proof = MakimaVoiceProof(speaker: speaker, revision: try XCTUnwrap(MakimaVoiceProof.currentRevision(root: root)))
        XCTAssertTrue(proof.allows(speaker, root: root))
        XCTAssertFalse(proof.allows(MakimaSpeaker(.init(name: "Sam")), root: root))
        try FileManager.default.removeItem(at: SpeakerVoiceprintStore.fileURL(root: root))
        XCTAssertFalse(proof.allows(speaker, root: root))
    }

    // Opt in with a folder of mono 16 kHz PCM16 synthetic fixtures. A separate
    // sentence from Samantha enrolls her. Daniel reads the same command as her.
    func testLocalModel() async throws {
        guard let dir = ProcessInfo.processInfo.environment["MAKIMA_SPEAKER_FIXTURES"] else {
            throw XCTSkip("Requires local WeSpeaker and synthetic speech fixtures")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func audio(_ name: String) throws -> [Float] {
            try PCM16WAVFile.readFloats(from: URL(fileURLWithPath: dir).appendingPathComponent(name + ".wav"))
        }
        let verifier = MakimaSpeakerVerifier()
        let speech = try audio("enroll")
        let span = try XCTUnwrap(MakimaSpeakerVerifier.voiceSpan(speech))
        let vectors = try await verifier.embeddings(speech, spans: [span.samples])
        let center = try XCTUnwrap(vectors.first)
        XCTAssertEqual(center.count, 256)
        let entry = MakimaSpeaker.Profile(name: "Sam", centroid: center, isSelf: true)
        SpeakerVoiceprintStore.save([entry], root: root)
        let speaker = MakimaSpeaker(entry)
        for name in ["Samantha", "Daniel"] {
            let pcm = try audio(name)
            let result = await verifier.verify(speaker, pcm: pcm, root: root)
            switch result {
            case .verified(let proof):
                XCTAssertEqual(name, "Samantha")
                XCTAssertTrue(proof.allows(speaker, root: root))
            case .mismatch: XCTAssertEqual(name, "Daniel")
            default: XCTFail("No verification result for synthetic input")
            }
        }
    }
}

extension MakimaSpeakerTests {
    func testOneBlockLauncherMeasuresSpeechOnBothSidesOfBlock() {
        let quiet = Array(repeating: Float(0), count: 4096)
        var audio = quiet + quiet + quiet + quiet
        let block = 4096..<8192
        for i in 3200..<8000 { audio[i] = 0.026 }
        XCTAssertNil(MakimaSpeakerVerifier.voiceSpan(Array(audio[block])))
        XCTAssertEqual(MakimaSpeakerVerifier.launcherWindow(audio, speech: block), 800..<10400)
        XCTAssertNil(MakimaSpeakerVerifier.launcherWindow(audio, speech: 8192..<12288))
        XCTAssertNil(MakimaSpeakerVerifier.launcherWindow(audio, speech: 0..<20000))
        for i in 3200..<5440 { audio[i] = 0 }
        XCTAssertNil(MakimaSpeakerVerifier.launcherWindow(audio, speech: block))
    }

    func testLauncherNeedsAgreementAndEnoughDistinctEnrollmentSamples() {
        let samples = [Float(1), 0.999, 0.998].map { SpeakerVoiceprintStore.VoiceSample(label: "a", embedding: unit($0)) }
        let profile = MakimaSpeaker.Profile(name: "Sam", samples: samples)
        let speaker = MakimaSpeaker(profile)
        let competitor = MakimaSpeaker.Profile(name: "Pat", centroid: unit(-1))
        let profiles = [profile, competitor]
        let short = unit(0.48)
        XCTAssertTrue(speaker.matchesLauncher(whole: short, word: short, against: profiles))
        XCTAssertFalse(speaker.matches(short, against: profiles, seconds: 0.42))
        XCTAssertFalse(speaker.matchesLauncher(whole: short, word: short, against: [profile]))
        XCTAssertFalse(speaker.matchesLauncher(whole: short, word: unit(0), against: profiles))
        XCTAssertFalse(speaker.matchesLauncher(whole: unit(0), word: short, against: profiles))
        XCTAssertFalse(speaker.matchesLauncher(whole: short, word: short,
                                                against: profiles + [.init(name: "Twin", samples: samples)]))
        var sparse = profile
        sparse.samples = Array(repeating: samples[0], count: 4)
        XCTAssertFalse(speaker.matchesLauncher(whole: short, word: short, against: [sparse, competitor]))
    }
}

extension MakimaSpeakerTests {
    func testDominantWordNeedsTimingAndDistinctSpeech() {
        var pcm = [Float](repeating: 0.005, count: 40_960)
        for i in 16_000..<22_400 { pcm[i] = 0.035 }
        func window(_ onset: Double?, speech: Range<Int> = 4096..<32768) -> Range<Int>? {
            MakimaForeground.dominantWord(pcm, speech: speech, onset: onset)
        }
        XCTAssertEqual(window(0.82), 12_800..<25_600)
        XCTAssertNil(window(nil))
        XCTAssertNil(window(.nan))
        XCTAssertNil(window(0.1))
        XCTAssertNil(window(1.7))
        XCTAssertNil(window(0.82, speech: 4096..<12288))
        XCTAssertNil(window(0.82, speech: 0..<50_000))
        for i in 6_400..<12_800 { pcm[i] = 0.035 }
        XCTAssertNil(window(0.82), "Two equally loud bursts")
        for i in 12_800..<16_000 { pcm[i] = 0.035 }
        XCTAssertNil(window(0.82), "Sustained speech")
        pcm = Array(repeating: 0.005, count: 40_960)
        for i in 16_000..<18_880 { pcm[i] = 0.04 }
        XCTAssertNil(window(0.82), "Less than 200 ms")
    }
}
