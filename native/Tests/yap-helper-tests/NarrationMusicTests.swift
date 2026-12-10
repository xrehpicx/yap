import Foundation
import XCTest

@testable import yap_helper

final class NarrationMusicTests: XCTestCase {
    // MARK: - Curated 6-Genre Palette & Mood Selection

    func testCuratedPaletteHasExactlySixInstrumentalGenres() {
        XCTAssertEqual(NarrationMusicGenre.allCases.count, 6)
        for genre in NarrationMusicGenre.allCases {
            XCTAssertFalse(genre.displayName.isEmpty)
            XCTAssertTrue(genre.prompt.lowercased().contains("instrumental only"))
            XCTAssertTrue(genre.prompt.lowercased().contains("no vocals"))
        }
    }

    func testMoodSelectionCoversAllSixGenresDeterministically() {
        let technical = NarrationMusicMoodSelector.select(
            for: "Let's refactor the Swift async pipeline, optimize Metal shader throughput, and debug the mutex latency in our database query cache.",
            hourOfDay: 14)
        XCTAssertEqual(technical.genre, .airyAmbient)

        let upbeat = NarrationMusicMoodSelector.select(
            for: "Great news everyone! We just shipped our biggest product launch milestone and we are thrilled to celebrate this awesome win with our friends.",
            hourOfDay: 10)
        XCTAssertEqual(upbeat.genre, .acousticFolk)

        let seriousEssay = NarrationMusicMoodSelector.select(
            for: "This historical essay examines the philosophical thesis and structural economic consequences of modern democratic institutions across centuries.",
            hourOfDay: 15)
        XCTAssertEqual(seriousEssay.genre, .chamberStrings)

        let calmReflective = NarrationMusicMoodSelector.select(
            for: "Take a slow breath and reflect in quiet stillness. Tonight's peaceful journaling meditation invites gentle gratitude as soft rain falls outside before sleep.",
            hourOfDay: 20)
        XCTAssertEqual(calmReflective.genre, .organicRainDrone)

        let meetingNotes = NarrationMusicMoodSelector.select(
            for: "Here is the meeting recap and standup notes with attendees, roadmap discussion, and follow-up action items for Q3 stakeholders.",
            hourOfDay: 16)
        XCTAssertEqual(meetingNotes.genre, .minimalJazz)

        let lateNightNeutral = NarrationMusicMoodSelector.select(
            for: "Walking home through the quiet street after a long day, thinking over small plans for tomorrow.",
            hourOfDay: 23)
        XCTAssertEqual(lateNightNeutral.genre, .minimalJazz)

        let conversational = NarrationMusicMoodSelector.select(
            for: "Hey team, here is a quick conversational story and weekly digest update I wanted to share with you today.",
            hourOfDay: 13)
        XCTAssertEqual(conversational.genre, .rhodesLounge)

        let plainFallback = NarrationMusicMoodSelector.select(
            for: "The brown fox stepped across the wooden porch and looked out across the yard.",
            hourOfDay: 13)
        XCTAssertEqual(plainFallback.genre, .rhodesLounge)
    }

    func testDeterministicSeedStabilityAndDistinctness() {
        let a = NarrationMusicMoodSelector.select(for: "Hello world,   this is a test   narration.", hourOfDay: 14)
        let b = NarrationMusicMoodSelector.select(for: "hello world, this is a test narration.", hourOfDay: 14)
        let c = NarrationMusicMoodSelector.select(for: "A completely different narration passage.", hourOfDay: 14)

        XCTAssertEqual(a.genre, b.genre)
        XCTAssertEqual(a.seed, b.seed)
        XCTAssertNotEqual(a.seed, 0)
        XCTAssertNotEqual(a.seed, c.seed)
    }

    // MARK: - >20s Trigger Math at 1.0x vs 1.5x

    func testDurationThresholdRespectsPlaybackRate() {
        let words75 = Array(repeating: "narration", count: 75).joined(separator: " ")
        let dur1x = NarrationMusicMoodSelector.estimatedDurationSeconds(for: words75, playbackRate: 1.0)
        let dur15x = NarrationMusicMoodSelector.estimatedDurationSeconds(for: words75, playbackRate: 1.5)

        XCTAssertEqual(dur1x, 75.0 / 3.1, accuracy: 0.05)
        XCTAssertEqual(dur15x, (75.0 / 3.1) / 1.5, accuracy: 0.05)
        XCTAssertTrue(NarrationMusicMoodSelector.shouldEnableMusic(estimatedSeconds: dur1x))
        XCTAssertFalse(NarrationMusicMoodSelector.shouldEnableMusic(estimatedSeconds: dur15x))

        let words100 = Array(repeating: "narration", count: 100).joined(separator: " ")
        let dur100At15x = NarrationMusicMoodSelector.estimatedDurationSeconds(for: words100, playbackRate: 1.5)
        XCTAssertTrue(NarrationMusicMoodSelector.shouldEnableMusic(estimatedSeconds: dur100At15x))

        XCTAssertEqual(NarrationMusicMoodSelector.estimatedDurationSeconds(for: "   ", playbackRate: 1.0), 0)
        XCTAssertFalse(NarrationMusicMoodSelector.shouldEnableMusic(estimatedSeconds: 0))
        XCTAssertFalse(NarrationMusicMoodSelector.shouldEnableMusic(estimatedSeconds: 19.9))
        XCTAssertTrue(NarrationMusicMoodSelector.shouldEnableMusic(estimatedSeconds: 20.0))
    }

    // MARK: - Pause-Anchored S-Curve Fade-In

    func testFadeInSCurveIsMonotonicAndBounded() {
        let anchor = 8.7
        let ramp = 5.5

        XCTAssertEqual(NarrationMusicMoodSelector.fadeInGain(elapsedSeconds: 0.0, anchorSeconds: anchor, rampDuration: ramp), 0)
        XCTAssertEqual(NarrationMusicMoodSelector.fadeInGain(elapsedSeconds: anchor, anchorSeconds: anchor, rampDuration: ramp), 0)

        var prev: Float = 0
        let steps = 55
        for step in 1...steps {
            let elapsed = anchor + ramp * (Double(step) / Double(steps))
            let gain = NarrationMusicMoodSelector.fadeInGain(elapsedSeconds: elapsed, anchorSeconds: anchor, rampDuration: ramp)
            XCTAssertGreaterThan(gain, prev, "Fade-in must be strictly monotonic at step \(step)")
            XCTAssertGreaterThanOrEqual(gain, 0)
            XCTAssertLessThanOrEqual(gain, 1)
            prev = gain
        }

        XCTAssertEqual(
            NarrationMusicMoodSelector.fadeInGain(elapsedSeconds: anchor + ramp, anchorSeconds: anchor, rampDuration: ramp),
            1.0, accuracy: 1e-5)
        XCTAssertEqual(
            NarrationMusicMoodSelector.fadeInGain(elapsedSeconds: anchor + ramp + 10.0, anchorSeconds: anchor, rampDuration: ramp),
            1.0, accuracy: 1e-5)

        // Logarithmic S-curve (-48 dB -> 0 dB) stays quiet at midpoint (~-24 dB ≈ 0.06 linear).
        let mid = NarrationMusicMoodSelector.fadeInGain(
            elapsedSeconds: anchor + ramp * 0.5, anchorSeconds: anchor, rampDuration: ramp)
        XCTAssertGreaterThan(mid, 0.03)
        XCTAssertLessThan(mid, 0.12)
    }

    // MARK: - Post-EQ Perceptual RMS Normalization

    func testPerceptualRMSNormalizesSubBassHeavySignalToFlatMidSignal() {
        let sr = 44_100
        let count = sr * 2 // 2 seconds
        var flatMid = [Float](repeating: 0, count: count)
        var bassHeavy = [Float](repeating: 0, count: count)

        for i in 0..<count {
            let t = Double(i) / Double(sr)
            let mid = Float(0.10 * sin(2.0 * Double.pi * 1_000.0 * t))
            let subBass = Float(0.85 * sin(2.0 * Double.pi * 60.0 * t))
            flatMid[i] = mid
            bassHeavy[i] = mid + subBass
        }

        // Raw wideband RMS differs massively (>18 dB), mimicking Rhodes + heavy sub-bass.
        let rawFlat = sqrt(flatMid.reduce(Float(0)) { $0 + $1 * $1 } / Float(count))
        let rawBass = sqrt(bassHeavy.reduce(Float(0)) { $0 + $1 * $1 } / Float(count))
        let rawDiffDB = 20.0 * log10(rawBass / rawFlat)
        XCTAssertGreaterThan(rawDiffDB, 15.0)

        // Band-limited perceptual RMS (180–4000 Hz) ignores the 60 Hz sub-bass and matches within <0.5 dB!
        let percFlat = NarrationMusicMoodSelector.perceptualRMS(samples: flatMid, sampleRate: sr)
        let percBass = NarrationMusicMoodSelector.perceptualRMS(samples: bassHeavy, sampleRate: sr)
        let percDiffDB = abs(20.0 * log10(percBass / percFlat))
        XCTAssertLessThan(percDiffDB, 0.5)

        // Post-EQ perceptual RMS also matches tightly across both signals.
        let postFlat = NarrationMusicMoodSelector.postEQPerceptualRMS(samples: flatMid, sampleRate: sr)
        let postBass = NarrationMusicMoodSelector.postEQPerceptualRMS(samples: bassHeavy, sampleRate: sr)
        let postDiffDB = abs(20.0 * log10(postBass / postFlat))
        XCTAssertLessThan(postDiffDB, 0.5)

        // Recommended gains for both signals are practically identical and honor level dB offsets.
        let voiceRMS: Float = 0.10
        let gainFlatBalanced = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: postFlat, voiceRMS: voiceRMS, level: .balanced)
        let gainBassBalanced = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: postBass, voiceRMS: voiceRMS, level: .balanced)
        XCTAssertEqual(gainFlatBalanced, gainBassBalanced, accuracy: gainFlatBalanced * 0.06)

        let gainSubtle = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: postFlat, voiceRMS: voiceRMS, level: .subtle)
        let gainPresent = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: postFlat, voiceRMS: voiceRMS, level: .present)
        XCTAssertLessThan(gainSubtle, gainFlatBalanced)
        XCTAssertLessThan(gainFlatBalanced, gainPresent)
        XCTAssertEqual(20.0 * log10(gainFlatBalanced / gainSubtle), 4.0, accuracy: 0.05)
        XCTAssertEqual(20.0 * log10(gainPresent / gainFlatBalanced), 3.5, accuracy: 0.05)
    }

    func testMusicLevelPerceptualDBTargetsAndDucking() {
        XCTAssertEqual(NarrationMusicLevel.subtle.targetRelativeDB, -15.0, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicLevel.balanced.targetRelativeDB, -11.0, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicLevel.present.targetRelativeDB, -7.5, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicLevel.speechDuckDB, -2.5, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicLevel.pauseBloomDB, 2.0, accuracy: 1e-5)

        // When bed perceptual RMS matches active voice RMS, recommendedBedGain equals 10^(targetRelativeDB / 20).
        let refRMS: Float = 0.12
        let gainSubtle = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: refRMS, voiceRMS: refRMS, level: .subtle)
        let gainBalanced = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: refRMS, voiceRMS: refRMS, level: .balanced)
        let gainPresent = NarrationMusicMoodSelector.recommendedBedGain(
            bedPerceptualRMS: refRMS, voiceRMS: refRMS, level: .present)

        XCTAssertEqual(gainSubtle, pow(10.0, -15.0 / 20.0), accuracy: 1e-5)
        XCTAssertEqual(gainBalanced, pow(10.0, -11.0 / 20.0), accuracy: 1e-5)
        XCTAssertEqual(gainPresent, pow(10.0, -7.5 / 20.0), accuracy: 1e-5)

        // Active-speech ducked level sits 2.5 dB below nominal target.
        let duckLinear: Float = pow(10.0, NarrationMusicLevel.speechDuckDB / 20.0)
        XCTAssertEqual(20.0 * log10(gainBalanced * duckLinear), -13.5, accuracy: 0.01)
    }

    func testFadeInProgressTracksSCurveSymmetry() {
        let anchor = 8.5
        let ramp = 5.5
        XCTAssertEqual(NarrationMusicMoodSelector.fadeInProgress(elapsedSeconds: 8.5, anchorSeconds: anchor, rampDuration: ramp), 0, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicMoodSelector.fadeInProgress(elapsedSeconds: anchor + ramp * 0.5, anchorSeconds: anchor, rampDuration: ramp), 0.5, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicMoodSelector.fadeInProgress(elapsedSeconds: anchor + ramp, anchorSeconds: anchor, rampDuration: ramp), 1.0, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicMoodSelector.fadeInProgress(elapsedSeconds: anchor + ramp + 5.0, anchorSeconds: anchor, rampDuration: ramp), 1.0, accuracy: 1e-5)
    }

    func testSpeakerToggleMusicMuteStateTransitionsAndRamps() {
        let speaker = Speaker()
        XCTAssertFalse(speaker.isMusicActive)
        XCTAssertEqual(speaker.musicFadeProgress, 0, accuracy: 1e-5)
        XCTAssertFalse(speaker.isMusicMuted)
        XCTAssertEqual(speaker.musicState, .inactive)

        var observed: [Speaker.MusicState] = []
        let mutedExp = expectation(description: "mute notification")
        let unmutedExp = expectation(description: "unmute notification")
        speaker.onMusicStateChange = { state in
            observed.append(state)
            if observed.count == 1 {
                mutedExp.fulfill()
            } else if observed.count == 2 {
                unmutedExp.fulfill()
            }
        }

        // Toggle false -> true
        XCTAssertTrue(speaker.toggleMusicMute())
        XCTAssertTrue(speaker.isMusicMuted)
        XCTAssertTrue(speaker.musicState.isMuted)

        // Toggle true -> false
        XCTAssertFalse(speaker.toggleMusicMute())
        XCTAssertFalse(speaker.isMusicMuted)
        XCTAssertFalse(speaker.musicState.isMuted)

        wait(for: [mutedExp, unmutedExp], timeout: 2.0)
        XCTAssertEqual(observed.map(\.isMuted), [true, false])

        // Mute again, then stop() resets mute cleanly for the next narration.
        speaker.setMusicMuted(true)
        XCTAssertTrue(speaker.isMusicMuted)
        speaker.stop(notify: false)
        XCTAssertFalse(speaker.isMusicMuted)
        XCTAssertFalse(speaker.isMusicActive)
        XCTAssertEqual(speaker.musicFadeProgress, 0, accuracy: 1e-5)

        // Verify smooth 150 ms mute ramp and 200 ms unmute ramp math.
        XCTAssertEqual(Speaker.musicMuteRampDuration, 0.15, accuracy: 1e-6)
        XCTAssertEqual(Speaker.musicUnmuteRampDuration, 0.20, accuracy: 1e-6)

        let muteRamp = Speaker.MusicScalarRamp(startUptime: 10.0, duration: Speaker.musicMuteRampDuration, from: 1.0, to: 0.0)
        XCTAssertEqual(muteRamp.evaluate(at: 10.0).value, 1.0, accuracy: 1e-5)
        XCTAssertFalse(muteRamp.evaluate(at: 10.0).finished)
        XCTAssertEqual(muteRamp.evaluate(at: 10.075).value, 0.5, accuracy: 1e-5)
        XCTAssertEqual(muteRamp.evaluate(at: 10.15).value, 0.0, accuracy: 1e-5)
        XCTAssertTrue(muteRamp.evaluate(at: 10.15).finished)

        let unmuteRamp = Speaker.MusicScalarRamp(startUptime: 20.0, duration: Speaker.musicUnmuteRampDuration, from: 0.0, to: 1.0)
        XCTAssertEqual(unmuteRamp.evaluate(at: 20.0).value, 0.0, accuracy: 1e-5)
        XCTAssertEqual(unmuteRamp.evaluate(at: 20.10).value, 0.5, accuracy: 1e-5)
        XCTAssertEqual(unmuteRamp.evaluate(at: 20.20).value, 1.0, accuracy: 1e-5)
        XCTAssertTrue(unmuteRamp.evaluate(at: 20.20).finished)
    }

    // MARK: - Seamless Loop Crossfade

    func testSeamlessCrossfadeLoopIsClickFreeAtWrapBoundary() {
        let sr = 4_000.0
        let total = 16_000 // 4 seconds
        let xfadeSeconds = 0.5 // 2000 samples
        let rawL = (0..<total).map { Float(sin(2.0 * Double.pi * 220.0 * Double($0) / sr)) }
        let rawR = (0..<total).map { Float(cos(2.0 * Double.pi * 220.0 * Double($0) / sr)) }

        let looped = NarrationMusicLoopBuilder.makeLoopableStereo(
            left: rawL, right: rawR, sampleRate: sr, crossfadeSeconds: xfadeSeconds)
        XCTAssertEqual(looped.left.count, total - 2_000)
        XCTAssertEqual(looped.right.count, total - 2_000)

        // Frame 0 of the loop equals raw[outLen], seamlessly continuing from frame outLen - 1 == raw[outLen - 1].
        let outLen = looped.left.count
        XCTAssertEqual(looped.left[0], rawL[outLen], accuracy: 1e-5)
        XCTAssertEqual(looped.left[outLen - 1], rawL[outLen - 1], accuracy: 1e-5)
        XCTAssertEqual(looped.right[0], rawR[outLen], accuracy: 1e-5)
    }

    // MARK: - Live Speed Handoff Math

    func testSpeakerEffectiveTimePitchRateHandoffMath() {
        // When TTS model already baked the target speed natively, residual time-pitch is 1.0 (zero artifacts).
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 1.0, bakedSpeed: 1.0), 1.0, accuracy: 1e-5)
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 1.25, bakedSpeed: 1.25), 1.0, accuracy: 1e-5)
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 1.5, bakedSpeed: 1.5), 1.0, accuracy: 1e-5)
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 2.0, bakedSpeed: 2.0), 1.0, accuracy: 1e-5)

        // When user changes speed mid-chunk, residual ratio smoothly bridges current chunk to target speed.
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 1.5, bakedSpeed: 1.0), 1.5, accuracy: 1e-5)
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 1.0, bakedSpeed: 1.5), 1.0 / 1.5, accuracy: 1e-5)
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 2.0, bakedSpeed: 1.25), 1.6, accuracy: 1e-5)

        // Clamped safely within [0.5, 2.5].
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 2.5, bakedSpeed: 0.5), 2.5, accuracy: 1e-5)
        XCTAssertEqual(Speaker.effectiveTimePitchRate(targetRate: 0.5, bakedSpeed: 2.5), 0.5, accuracy: 1e-5)
    }

    // MARK: - Config Backwards Compatibility & Persistence

    func testConfigBackwardsCompatibleDecodingAndRoundTripForNarrationMusic() throws {
        // Default music level is subtle (-15.0 dB), while all 3 options remain selectable.
        XCTAssertEqual(NarrationMusicLevel.default, .subtle)
        XCTAssertEqual(NarrationMusicLevel.default.targetRelativeDB, -15.0, accuracy: 1e-5)
        XCTAssertEqual(NarrationMusicLevel.allCases, [.subtle, .balanced, .present])
        XCTAssertEqual(Speaker().narrationMusicLevel, .subtle)

        // Legacy configs without music keys default cleanly to off + subtle.
        let legacy = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.narrationMusic)
        XCTAssertEqual(legacy.narrationMusicLevel, "subtle")
        XCTAssertEqual(NarrationMusicLevel(configValue: legacy.narrationMusicLevel), .subtle)

        // Invalid level string falls back safely to "subtle" without failing decode.
        let malformed = try JSONDecoder().decode(
            Config.self,
            from: Data(#"{"narrationMusic": true, "narrationMusicLevel": "super_loud"}"#.utf8))
        XCTAssertTrue(malformed.narrationMusic)
        XCTAssertEqual(malformed.narrationMusicLevel, "subtle")

        // Valid save/load round-trip.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("config.json")

        var original = Config()
        original.narrationMusic = true
        original.narrationMusicLevel = NarrationMusicLevel.present.rawValue
        original.save(to: file)

        let loaded = Config.load(from: file)
        XCTAssertEqual(loaded, original)
        XCTAssertTrue(loaded.narrationMusic)
        XCTAssertEqual(loaded.narrationMusicLevel, "present")
    }
}
