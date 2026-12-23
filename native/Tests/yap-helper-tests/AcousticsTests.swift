import AVFoundation
import FluidAudio
import XCTest

@testable import yap_helper

/// Repeatable audio for these tests: no microphone, no files, no clock.
private enum Synth {
    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    static func amplitude(_ db: Float) -> Float { powf(10, db / 20) }

    static func rms(_ x: [Float]) -> Float { (x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))).squareRoot() }

    static func at(_ db: Float, _ x: [Float]) -> [Float] {
        let g = amplitude(db) / max(rms(x), 1e-9)
        return x.map { $0 * g }
    }

    static func noise(seconds: Double, db: Float, seed: UInt64 = 1, sampleRate: Double = 16_000) -> [Float] {
        var rng = Random(state: seed)
        let a = amplitude(db) * 1.732
        return (0..<Int(seconds * sampleRate)).map { _ in Float.random(in: -a...a, using: &rng) }
    }

    /// A voice in outline: a gliding pitch with harmonics, in syllables with gaps between them.
    static func speech(seconds: Double, db: Float, pitch: Float = 120, sampleRate: Double = 16_000) -> [Float] {
        var phase: Float = 0
        let n = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Float(Double(i) / sampleRate)
            let f0 = pitch * (1 + 0.18 * sinf(2 * .pi * 1.3 * t) + 0.06 * sinf(2 * .pi * 3.1 * t))
            phase += 2 * .pi * f0 / Float(sampleRate)
            var v: Float = 0
            for h in 1...12 { v += sinf(phase * Float(h)) / Float(h) }
            // About 3.5 syllables a second, silent for a third of each, and a pause every 2 s.
            let syllable = max(0, sinf(2 * .pi * 3.5 * t) + 0.35) / 1.35
            let phrase: Float = t.truncatingRemainder(dividingBy: 2) > 1.7 ? 0 : 1
            out[i] = v * syllable * phrase
        }
        return at(db, out)
    }

    /// Held chords, one after another, with no gaps.
    static func music(seconds: Double, db: Float) -> [Float] {
        let chords: [[Float]] = [[440, 554.4, 659.3], [392, 493.9, 587.3], [349.2, 440, 523.3]]
        return at(db, (0..<Int(seconds * 16_000)).map { i in
            let t = Float(i) / 16_000
            let chord = chords[Int(t / 1.5) % chords.count]
            return chord.reduce(Float(0)) { $0 + sinf(2 * .pi * $1 * t) + 0.4 * sinf(4 * .pi * $1 * t) }
        })
    }

    static func addClick(to x: inout [Float], at start: Int, peak: Float, seed: UInt64, sampleRate: Double = 16_000) {
        var rng = Random(state: seed)
        for i in 0..<Int(0.02 * sampleRate) where start + i < x.count {
            x[start + i] += peak * expf(-Float(Double(i) / sampleRate) / 0.0025) * Float.random(in: -1...1, using: &rng)
        }
    }

    /// Eight keys a second over a quiet room.
    static func typing(seconds: Double, peak: Float, sampleRate: Double = 16_000) -> [Float] {
        var x = noise(seconds: seconds, db: -62, sampleRate: sampleRate)
        var t = 0.5
        var seed: UInt64 = 10
        while t < seconds - 0.1 {
            addClick(to: &x, at: Int(t * sampleRate), peak: peak, seed: seed, sampleRate: sampleRate)
            addClick(to: &x, at: Int((t + 0.07) * sampleRate), peak: peak * 0.5, seed: seed + 1, sampleRate: sampleRate)
            t += 0.125 + Double(seed % 3) * 0.02
            seed += 2
        }
        return x
    }

    static func mix(_ a: [Float], _ b: [Float]) -> [Float] {
        (0..<max(a.count, b.count)).map { idx in
            let lhs: Float = idx < a.count ? a[idx] : 0
            let rhs: Float = idx < b.count ? b[idx] : 0
            return lhs + rhs
        }
    }
}

// MARK: - Music

final class MusicSuppressorTests: XCTestCase {
    func testHeldChordsAreSilencedAndSpeechIsNot() {
        let music = Synth.music(seconds: 12, db: -28)
        let ranges = MusicSuppressor.musicOnlyRanges(in: music, classifier: nil)
        XCTAssertGreaterThan(MusicSuppressor.seconds(ranges), 9)

        for db in [-24, -36] as [Float] {
            let speech = Synth.mix(Synth.speech(seconds: 12, db: db), Synth.noise(seconds: 12, db: -62))
            XCTAssertEqual(MusicSuppressor.musicOnlyRanges(in: speech, classifier: nil), [])
        }
    }

    func testSpeechAfterMusicIsKeptWhole() {
        let lead = Synth.music(seconds: 12, db: -34)
        let talk = Synth.speech(seconds: 8, db: -26)
        let audio = lead + talk
        let out = MusicSuppressor.silencing(MusicSuppressor.musicOnlyRanges(in: audio, classifier: nil), in: audio)
        XCTAssertEqual(out.count, audio.count, "timestamps depend on the length staying the same")
        XCTAssertEqual(Array(out[lead.count...]), talk)
        XCTAssertLessThan(Synth.rms(Array(out[32_000..<96_000])), 1e-6)
    }

    func testAMomentIsSilencedOnlyWhenEveryWindowOverItAgrees() {
        let ranges = MusicSuppressor.musicOnlyRanges([
            .init(start: 0, end: 100, isMusicOnly: true),
            .init(start: 50, end: 150, isMusicOnly: true),
            .init(start: 100, end: 200, isMusicOnly: false),
            .init(start: 150, end: 250, isMusicOnly: false),
            .init(start: 200, end: 300, isMusicOnly: true),
        ])
        XCTAssertEqual(ranges, [0..<100, 250..<300])
        XCTAssertEqual(MusicSuppressor.musicOnlyRanges([.init(start: 0, end: 9, isMusicOnly: false)]), [])
    }

    func testScoresNearSpeechNeverCountAsMusic() {
        XCTAssertTrue(MusicSuppressor.isMusicOnly(speech: 0.02, music: 0.7))
        XCTAssertFalse(MusicSuppressor.isMusicOnly(speech: 0.3, music: 0.9), "talking over loud music")
        XCTAssertFalse(MusicSuppressor.isMusicOnly(speech: 0.02, music: 0.2))
        XCTAssertFalse(MusicSuppressor.isMusicOnly(speech: .nan, music: 0.9))
    }

    func testBrokenAudioIsHandled() {
        XCTAssertEqual(MusicSuppressor.musicOnlyRanges(in: [], classifier: nil), [])
        XCTAssertEqual(MusicSuppressor.silencing([0..<50], in: []), [])
        var bad = [Float](repeating: .nan, count: 80_000)
        bad[100] = .infinity
        XCTAssertEqual(MusicSuppressor.musicOnlyRanges(in: bad, classifier: nil), [])
        XCTAssertEqual(MusicSuppressor.silencing([90..<500], in: [Float](repeating: 1, count: 100)).count, 100)
    }

    /// The real classifier, on real speech, when both are on this Mac.
    func testTheClassifierKeepsSpokenWordsOverMusic() throws {
        let detector = MeetingSoundEventDetector.cpuOnly
        guard detector.isAvailable else { throw XCTSkip("sound classifier not installed") }
        let speech = try spoken("I will send the revised deck to Priya on Thursday, and then we should talk about the budget. What do you think about the timeline for the release?")
        let music = try ringtone(count: speech.count)
        let answer = try XCTUnwrap(detector.musicVerdicts(
            samples16k: music, patience: .init(stallSeconds: 120, totalSeconds: 240)))
        XCTAssertTrue(answer.contains(where: \.isMusicOnly), "it does answer, and knows music when it hears it")
        for db in [-30, -50] as [Float] {
            let over = Synth.mix(Synth.at(db, speech), Synth.at(db - 5, music))
            XCTAssertEqual(MusicSuppressor.seconds(MusicSuppressor.musicOnlyRanges(in: over, classifier: detector)), 0)
        }
    }

    /// Music the classifier knows as music, which it does not think of plain chords.
    private func ringtone(count: Int) throws -> [Float] {
        let url = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/Ringtones/Circuit.m4r")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no ringtone on this Mac") }
        let one = try AudioConverter().resampleAudioFile(path: url.path)
        return Synth.at(-34, (0..<count).map { one[$0 % one.count] })
    }

    /// Captions judge a moment before what follows it has been heard.
    private func checkLateStarts(_ music: [Float], voice: [Float], classifier: MeetingSoundEventDetector?) {
        let quiet = LiveMusicGate(classifier: classifier)
        _ = quiet.process(Array(music[..<96_000]))
        let alone = quiet.process(Array(music[96_000..<128_000]))
        XCTAssertGreaterThan(alone.filter { $0 == 0 }.count, 16_000, "music alone is still silenced")
        for lateMs in [100, 200, 300, 400, 500, 700, 1_000] {
            let gate = LiveMusicGate(classifier: classifier)
            _ = gate.process(Array(music[..<96_000]))
            let lead = 32_000 - lateMs * 16
            let chunk = Synth.mix(
                Array(music[96_000..<128_000]), [Float](repeating: 0, count: lead) + voice.prefix(32_000 - lead))
            XCTAssertEqual(Array(gate.process(chunk)[lead...]), Array(chunk[lead...]), "\(lateMs) ms before the end")
        }
    }

    func testSomebodyStartingToTalkAtTheEndOfALiveChunkIsKept() {
        checkLateStarts(
            Synth.music(seconds: 8, db: -34), voice: Synth.speech(seconds: 2, db: -24), classifier: nil)
    }

    func testTheClassifierKeepsAVoiceThatHasJustStarted() throws {
        let detector = MeetingSoundEventDetector.cpuOnly
        guard detector.isAvailable else { throw XCTSkip("sound classifier not installed") }
        let music = try ringtone(count: 128_000)
        let speech = Synth.at(-26, try spoken("Let us move the launch to Thursday and tell the whole team."))
        let voice = Array(speech[(speech.firstIndex { abs($0) > 0.02 } ?? 0)...])
        // Loads the model without the short wait captions allow.
        _ = MusicSuppressor.musicOnlyRanges(in: music, classifier: detector)
        checkLateStarts(music, voice: voice, classifier: detector)
    }

    // MARK: No answer from the classifier

    private let labels = ["Speech", "Music", "Dog"]

    private func verdicts(_ probs: [Float]?) -> [Range<Int>] {
        let music = Synth.music(seconds: 8, db: -28)
        return MusicSuppressor.musicOnlyRanges(
            MeetingSoundEventDetector.musicVerdicts(samples16k: music, labels: labels) { _ in probs } ?? [])
    }

    func testABrokenAnswerFromTheClassifierSilencesNothing() {
        XCTAssertGreaterThan(MusicSuppressor.seconds(verdicts([0.01, 0.9, 0])), 7, "a clear answer still works")
        for bad: [Float]? in [nil, [], [.nan, 0.9, 0], [0.01, 0.9], [0.01, 0.9, 0, 0], [0.01, .infinity, 0],
                              [-3, 0.9, 0], [0.01, 0.9, .nan], [0, 0, 0]] {
            XCTAssertEqual(verdicts(bad), [], "\(String(describing: bad))")
        }
    }

    func testAModelThatWillNotLoadSilencesNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yap-ced-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = dir.appendingPathComponent("YapSoundTagger.mlmodelc")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data("not a model".utf8).write(to: model.appendingPathComponent("coremldata.bin"))
        try JSONEncoder().encode(labels).write(to: dir.appendingPathComponent("labels.json"))
        let music = Synth.music(seconds: 12, db: -28)
        XCTAssertGreaterThan(
            MusicSuppressor.seconds(MusicSuppressor.musicOnlyRanges(in: music, classifier: nil)), 9,
            "the tone detector would have silenced this")
        for folder in [dir, dir.appendingPathComponent("missing")] {
            let detector = MeetingSoundEventDetector(computeUnits: .cpuOnly, directory: folder)
            XCTAssertEqual(MusicSuppressor.musicOnlyRanges(in: music, classifier: detector), [])
            XCTAssertEqual(LiveMusicGate(classifier: detector).process(music), music)
        }
    }

    func testAClassifierThatHangsIsNotWaitedFor() {
        let work = BoundedWork()
        let release = DispatchSemaphore(value: 0)
        let began = Date()
        XCTAssertNil(work.run(stallSeconds: 0.1, totalSeconds: 5) { _ -> Int? in release.wait(); return 1 })
        for _ in 0..<50 {
            XCTAssertNil(work.run(stallSeconds: 5, totalSeconds: 5) { _ in 2 }, "refused while the first is stuck")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 4)
        release.signal()
        let deadline = Date().addingTimeInterval(20)
        var again: Int?
        while again == nil, Date() < deadline {
            again = work.run(stallSeconds: 5, totalSeconds: 5) { _ in 3 }
            if again == nil { usleep(5_000) }
        }
        XCTAssertEqual(again, 3, "works again once it has returned")
    }

    func testSlowWorkThatMovesOnIsWaitedForUpToItsLimit() {
        let work = BoundedWork()
        XCTAssertEqual(work.run(stallSeconds: 5, totalSeconds: 60) { run -> Int? in
            for _ in 0..<5 { usleep(20_000); guard run.step() else { return nil } }
            return 5
        }, 5)
        XCTAssertNil(work.run(stallSeconds: 5, totalSeconds: 0.2) { run -> Int? in
            while run.step() { usleep(5_000) }
            return 1
        })
    }

    // MARK: Looking for a remote speaker in a long call

    func testTheProbeLeavesMusicOutAndStaysShort() {
        // 20 minutes: music all through, somebody talking for ten seconds at the start and the end.
        let total = 20 * 60 * 16_000, talk = 10 * 16_000
        var track = [Float](repeating: 0.2, count: total)
        for i in 0..<talk { track[i] = 0.1; track[total - 1 - i] = 0.1 }
        let music = [talk..<(total - talk)]
        let probe = MeetingASRRunner.buildSystemSpeechProbeBuffer(track, skipping: music)
        XCTAssertEqual(probe.activeSeconds, 20, accuracy: 0.05)
        XCTAssertFalse(probe.probeSamples.contains(0.2), "no music")
        XCTAssertGreaterThan(probe.probeSamples.count, 19 * 16_000)
        XCTAssertLessThanOrEqual(probe.probeSamples.count, 27 * 16_000)

        XCTAssertEqual(MeetingASRRunner.buildSystemSpeechProbeBuffer(track, skipping: [0..<total]).probeSamples, [])
        XCTAssertLessThanOrEqual(MeetingASRRunner.buildSystemSpeechProbeBuffer(track).probeSamples.count, 27 * 16_000)
    }

    func testSubtractingRanges() {
        XCTAssertEqual(MusicSuppressor.subtracting([2..<4, 6..<7, 9..<20], from: [0..<5, 6..<10, 12..<14]), [0..<2, 4..<5, 7..<9])
        XCTAssertEqual(MusicSuppressor.subtracting([], from: [1..<2]), [1..<2])
        XCTAssertEqual(MusicSuppressor.subtracting([0..<50], from: [1..<2, 40..<60]), [50..<60])
    }

    private func spoken(_ text: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yap-say-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", url.path, "--data-format=LEI16@16000", text]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, let samples = try? PCM16WAVFile.readFloats(from: url), samples.count > 48_000
        else { throw XCTSkip("no system voice available") }
        return samples
    }

    func testOnByDefaultForEveryoneAndCanBeTurnedOff() throws {
        XCTAssertTrue(Config().meetingMusicSuppression)
        let upgraded = try JSONDecoder().decode(Config.self, from: Data(#"{"meetingDenoiseBeforeTranscribe": false}"#.utf8))
        XCTAssertTrue(upgraded.meetingMusicSuppression)
        XCTAssertTrue(upgraded.meetingAutoMicSwitch)
        let off = try JSONDecoder().decode(
            Config.self, from: Data(#"{"meetingMusicSuppression": false, "meetingAutoMicSwitch": false}"#.utf8))
        XCTAssertFalse(off.meetingMusicSuppression)
        XCTAssertFalse(off.meetingAutoMicSwitch)

        var options = MeetingFinalizer.Options()
        XCTAssertFalse(options.suppressMusic, "library callers keep today's behavior")
        options.applyEnhancements(from: upgraded)
        XCTAssertTrue(options.suppressMusic)
        options.applyEnhancements(from: off)
        XCTAssertFalse(options.suppressMusic)
    }

    func testPreparationChangesNothingWhenSwitchedOff() async {
        let mic = Synth.music(seconds: 6, db: -30)
        let out = await MeetingFinalizer.prepareForTranscription(
            mic: mic, sys: [], dualChannel: false, options: .init())
        XCTAssertEqual(out.mic, mic)
    }

    func testWordsHeardInsideSilencedMusicAreDropped() {
        var options = MeetingFinalizer.Options()
        options.suppressMusic = true
        var audio = [Float](repeating: 0.1, count: 48_000)
        for i in 16_000..<32_000 { audio[i] = 0 }
        let words = [
            MeetingWord(text: "kept", start: 0.2, end: 0.5), MeetingWord(text: "lyric", start: 1.3, end: 1.6),
            MeetingWord(text: "edge", start: 1.95, end: 2.2),
            MeetingWord(text: "nowhere", start: .nan, end: .infinity), MeetingWord(text: "late", start: 1e300, end: 1e301),
        ]
        XCTAssertEqual(
            MeetingFinalizer.droppingSilencedWords(words, audio: audio, options: options).map(\.text),
            ["kept", "edge", "nowhere", "late"])
    }
}

// MARK: - Key clicks

final class KeystrokeTransientGateTests: XCTestCase {
    private func seconds(_ kind: KeystrokeTransientGate.Kind, in x: [Float], chunk: Int = 512, rate: Double = 16_000) -> Double {
        var gate = KeystrokeTransientGate()
        var n = 0
        x.withUnsafeBufferPointer { buf in
            var o = 0
            while o < buf.count {
                let c = min(chunk, buf.count - o)
                gate.push(buf.baseAddress! + o, count: c, sampleRate: rate) { if $0.kind == kind { n += $0.count } }
                o += c
            }
        }
        return Double(n) / rate
    }

    func testTypingIsClicksAndNeverASound() {
        for rate in [16_000.0, 48_000.0] {
            let typing = Synth.typing(seconds: 8, peak: 0.3, sampleRate: rate)
            XCTAssertGreaterThan(seconds(.click, in: typing, rate: rate), 0.4)
            XCTAssertEqual(seconds(.sound, in: typing, rate: rate), 0, accuracy: 0.05)
        }
    }

    func testQuietSpeechIsNotClicks() {
        let speech = Synth.mix(Synth.speech(seconds: 8, db: -36), Synth.noise(seconds: 8, db: -62))
        XCTAssertLessThan(seconds(.click, in: speech), 0.08)
        XCTAssertGreaterThan(seconds(.sound, in: speech), 4)
    }

    func testTheAnswerDoesNotDependOnBufferSize() {
        let x = Synth.typing(seconds: 4, peak: 0.2)
        XCTAssertEqual(seconds(.click, in: x, chunk: 64), seconds(.click, in: x, chunk: 4_096))
    }

    func testLoneClicksAreTurnedDownAndSpeechIsUntouched() {
        let typing = Synth.typing(seconds: 6, peak: 0.3)
        let quieted = KeystrokeTransientGate.quietingIsolatedClicks(in: typing)
        XCTAssertEqual(quieted.count, typing.count)
        XCTAssertLessThan(Synth.rms(quieted), Synth.rms(typing) * 0.2)

        var talk = Synth.mix(Synth.speech(seconds: 6, db: -30), Synth.noise(seconds: 6, db: -65))
        Synth.addClick(to: &talk, at: 16_000, peak: 0.2, seed: 4)
        XCTAssertEqual(KeystrokeTransientGate.quietingIsolatedClicks(in: talk), talk)
    }

    func testBrokenInputIsHandled() {
        var gate = KeystrokeTransientGate()
        var calls = 0
        let bad: [Float] = [.nan, .infinity, -.infinity, 0] + [Float](repeating: .nan, count: 400)
        bad.withUnsafeBufferPointer {
            gate.push($0.baseAddress!, count: 0, sampleRate: 16_000) { _ in calls += 1 }
            gate.push($0.baseAddress!, count: $0.count, sampleRate: 0) { _ in calls += 1 }
            gate.push($0.baseAddress!, count: $0.count, sampleRate: .nan) { _ in calls += 1 }
            XCTAssertEqual(calls, 0)
            gate.push($0.baseAddress!, count: $0.count, sampleRate: 16_000) { XCTAssertTrue($0.sumSquares.isFinite) }
        }
        XCTAssertEqual(KeystrokeTransientGate.quietingIsolatedClicks(in: []), [])
    }

    func testImpossibleRatesAndTimesNeverTrap() {
        let odd: [Double] = [.nan, .infinity, -.infinity, 0, -48_000, 1e-9, 1e300]
        let recorder = Recorder(attachToAudioSystem: false)
        var wave = AudioWaveformBuffer()
        var level = VoiceLevelAnalyzer()
        var gate = KeystrokeTransientGate()
        let x = [Float](repeating: 0.1, count: 2_000)
        for rate in odd {
            recorder.ingestMono(x, sampleRate: rate)
            x.withUnsafeBufferPointer {
                wave.ingest(samples: $0, sampleRate: rate, noiseFloor: 0.001)
                level.process($0.baseAddress!, count: $0.count, sampleRate: rate)
                gate.push($0.baseAddress!, count: $0.count, sampleRate: rate) { _ in }
            }
            XCTAssertEqual(KeystrokeTransientGate.quietingIsolatedClicks(in: x, sampleRate: rate), x)
            XCTAssertTrue((0...10).contains(SafeSampleIndex.at(rate, limit: 10)))
            XCTAssertFalse(MicSwitchMark(atSessionSeconds: rate, microphone: "").id.isEmpty)
        }
        XCTAssertEqual(SafeSampleIndex.clamp(.infinity, limit: 7), 7)
        XCTAssertEqual(SafeSampleIndex.clamp(.nan, limit: 7), 0)
        XCTAssertEqual(SafeSampleIndex.clamp(6.9, limit: 7), 6)
        recorder.ingestMono([.nan, .infinity], sampleRate: 48_000)
        recorder.ingestMono(x, sampleRate: 48_000)
        XCTAssertTrue(recorder.level.isFinite)
    }

    func testTypingDoesNotStartADictationButQuietSpeechDoes() {
        func take(_ x: [Float]) -> Recorder {
            let r = Recorder(attachToAudioSystem: false)
            for o in stride(from: 0, to: x.count - 1_024, by: 1_024) { r.ingestMono(Array(x[o..<(o + 1_024)]), sampleRate: 48_000) }
            return r
        }
        XCTAssertFalse(take(Synth.typing(seconds: 5, peak: 0.3, sampleRate: 48_000)).speechMarker.heard)
        let quiet = Synth.noise(seconds: 1, db: -60, sampleRate: 48_000) + Synth.mix(
            Synth.speech(seconds: 3, db: -36, sampleRate: 48_000), Synth.noise(seconds: 3, db: -60, sampleRate: 48_000))
        XCTAssertTrue(take(quiet).speechMarker.heard)
    }

    func testTypingDoesNotOpenAnAmbientConversationButQuietSpeechDoes() {
        func speechChunks(_ x: [Float]) -> Int {
            let gate = TwoStageSpeechGate(voice: PersonalVoiceFloorTracker())
            let n = TwoStageSpeechGate.chunkSamples
            return stride(from: 0, to: x.count - n, by: n).filter { gate.analyzeDSP(Array(x[$0..<($0 + n)])).isSpeech }.count
        }
        XCTAssertEqual(speechChunks(Synth.typing(seconds: 10, peak: 0.3)), 0)
        let talk = Synth.mix(Synth.speech(seconds: 10, db: -36), Synth.noise(seconds: 10, db: -62))
        XCTAssertGreaterThan(speechChunks(talk), 25, "of 39 chunks")
    }
}

// MARK: - Personal voice level

final class PersonalVoiceFloorTrackerTests: XCTestCase {
    private func learned(_ db: Float, seconds: Int = 30) -> PersonalVoiceFloorTracker {
        var t = PersonalVoiceFloorTracker()
        for i in 0..<(seconds * 50) { t.observe(speechRMS: Synth.amplitude(db + Float(i % 9) - 4), seconds: 0.02) }
        return t
    }

    func testLearnsQuietAndLoudTalkersWithinBounds() {
        XCTAssertEqual(learned(-36).typicalDB, -36, accuracy: 2)
        XCTAssertEqual(learned(-20).typicalDB, -20, accuracy: 2)
        XCTAssertLessThan(learned(-36).floorDB, -36)
        XCTAssertEqual(learned(-58).floorDB, -46)
        XCTAssertEqual(learned(-5).floorDB, -16)
    }

    func testLowersTheBarForQuietTalkersOnly() {
        let standard: Float = 0.015
        let quiet = learned(-36).onsetThreshold(standard: standard, noiseRMS: 0.001)
        XCTAssertLessThan(quiet, Synth.amplitude(-40))
        XCTAssertLessThanOrEqual(learned(-14).onsetThreshold(standard: standard, noiseRMS: 0.001), standard)
        XCTAssertGreaterThanOrEqual(
            learned(-36).onsetThreshold(standard: standard, noiseRMS: 0.006), 0.012, "stays 6 dB clear of the room")
    }

    func testMetersReadQuietSpeechClearlyAndLeaveSilenceAlone() {
        let t = learned(-34)
        let noise = Synth.amplitude(-60)
        XCTAssertGreaterThan(t.meterLevel(rms: Synth.amplitude(-34), noiseRMS: noise), 0.3)
        XCTAssertLessThan(Synth.amplitude(-34) * 8, 0.17, "what the meter used to show")
        XCTAssertEqual(t.meterGain(rms: noise, noiseRMS: noise), 1)
        XCTAssertLessThan(t.meterLevel(rms: noise, noiseRMS: noise), 0.01)
        XCTAssertEqual(t.meterLevel(rms: 1, noiseRMS: noise), 1)
    }

    func testIgnoresBrokenLevels() {
        var t = PersonalVoiceFloorTracker()
        for bad in [Float.nan, .infinity, 0, -1] { t.observe(speechRMS: bad, seconds: 0.02) }
        t.observe(speechRMS: 0.1, seconds: .nan)
        XCTAssertEqual(t, PersonalVoiceFloorTracker())
        XCTAssertEqual(t.meterLevel(rms: .nan, noiseRMS: 0.001), 0)
        XCTAssertTrue(t.meterLevel(rms: 0.02, noiseRMS: .infinity).isFinite)
    }

    // MARK: What is remembered

    /// A folder of the test's own, with no link on the way to it.
    private func temporaryFolder() throws -> URL {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("yap-voice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: made) }
        let real = try XCTUnwrap(realpath(made.path, nil))
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    private func openPolicy() -> VoiceLearningPolicy {
        let policy = VoiceLearningPolicy()
        policy.setPrivacyMuted(false, now: 1)
        policy.setVaultOn(false, now: 1)
        return policy
    }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func testIsRememberedBetweenLaunches() throws {
        let folder = try temporaryFolder().appendingPathComponent("a/voice-levels", isDirectory: true)
        let store = PersonalVoiceFloorStore(directory: folder)
        let t = learned(-36)
        XCTAssertEqual(store.settle(t, heardSince: 2, policy: openPolicy()), t)
        store.flush()
        let next = PersonalVoiceFloorStore(directory: folder)
        XCTAssertEqual(next.load().typicalDB, t.typicalDB, accuracy: 0.01)
        XCTAssertEqual(next.load().learnedSeconds, t.learnedSeconds, accuracy: 0.01)
        XCTAssertEqual(try mode(folder), 0o700)
        XCTAssertEqual(try mode(folder.appendingPathComponent("dictation.json")), 0o600)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), [".lock", "dictation.json"],
            "no unfinished file stays")
    }

    func testNothingIsWrittenUnderALockOrBeforeTheLocksAreKnown() throws {
        let folder = try temporaryFolder().appendingPathComponent("voice-levels", isDirectory: true)
        let locked: [(String, (VoiceLearningPolicy) -> Void)] = [
            ("nothing known", { _ in }),
            ("vault unknown", { $0.setPrivacyMuted(false, now: 1) }),
            ("mute unknown", { $0.setVaultOn(false, now: 1) }),
            ("muted", { $0.setVaultOn(false, now: 1); $0.setPrivacyMuted(true, now: 1) }),
            ("vault on", { $0.setPrivacyMuted(false, now: 1); $0.setVaultOn(true, now: 1) }),
            ("muted for a while in the middle", {
                $0.setVaultOn(false, now: 1)
                $0.setPrivacyMuted(false, now: 1)
                $0.setPrivacyMuted(true, now: 20)
                $0.setPrivacyMuted(false, now: 30)
            }),
        ]
        for (name, set) in locked {
            let policy = VoiceLearningPolicy()
            set(policy)
            let store = PersonalVoiceFloorStore(directory: folder)
            XCTAssertEqual(
                store.settle(learned(-36), heardSince: 10, policy: policy), PersonalVoiceFloorTracker(),
                "\(name): what was heard is forgotten")
            store.flush()
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), name)
        }
        XCTAssertFalse(VoiceLearningPolicy().mayPersist(heardSince: .infinity))
    }

    func testALockThatComesOnBeforeTheFileIsInPlaceKeepsItOut() throws {
        let folder = try temporaryFolder().appendingPathComponent("voice-levels", isDirectory: true)
        let store = PersonalVoiceFloorStore(directory: folder)
        var asked = 0
        // Wanted when the write begins, and no longer when all is written but the name.
        XCTAssertFalse(try store.write(learned(-36)) { asked += 1; return asked == 1 })
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [".lock"])
    }

    // MARK: Takes

    private func say(_ db: Float, seconds: Double, to recorder: Recorder) {
        let x = Synth.noise(seconds: 0.5, db: -62, sampleRate: 48_000) + Synth.mix(
            Synth.speech(seconds: seconds, db: db, sampleRate: 48_000),
            Synth.noise(seconds: seconds, db: -62, sampleRate: 48_000))
        for o in stride(from: 0, to: x.count - 1_024, by: 1_024) {
            recorder.ingestMono(Array(x[o..<(o + 1_024)]), sampleRate: 48_000)
        }
    }

    private func savedDictation(_ folder: URL) -> PersonalVoiceFloorTracker? {
        try? PersonalVoiceFloorStore(directory: folder).read()
    }

    func testACancelledMutedTakeIsNotSettledWithTheNextOne() throws {
        let folder = try temporaryFolder().appendingPathComponent("voice-levels", isDirectory: true)
        let store = PersonalVoiceFloorStore(directory: folder)
        let policy = openPolicy()
        let recorder = Recorder(attachToAudioSystem: false, voiceStore: store, voicePolicy: policy)
        policy.setPrivacyMuted(true)
        recorder.resetTakeState()
        say(-36, seconds: 8, to: recorder)
        XCTAssertTrue(recorder.speechMarker.heard)
        recorder.discard()
        policy.setPrivacyMuted(false)
        recorder.resetTakeState()
        XCTAssertTrue(recorder.finishTake().isEmpty)
        store.flush()
        XCTAssertNil(savedDictation(folder))
        XCTAssertEqual(store.load(), PersonalVoiceFloorTracker())
    }

    func testOnlyAFinishedTakeWithNoLockInItIsRemembered() throws {
        // What happens to the first take, and whether it may be remembered.
        let ends: [(name: String, isKept: Bool, act: (Recorder, VoiceLearningPolicy) -> Void)] = [
            ("finished", true, { r, _ in _ = r.finishTake() }),
            ("cancelled", false, { r, _ in r.discard() }),
            ("never ended", false, { _, _ in }),
            ("muted and unmuted, then finished", false, { r, p in
                p.setPrivacyMuted(true)
                p.setPrivacyMuted(false)
                _ = r.finishTake()
            }),
            ("vault on and off, then cancelled", false, { r, p in
                p.setVaultOn(true)
                p.setVaultOn(false)
                r.discard()
            }),
        ]
        for end in ends {
            let folder = try temporaryFolder().appendingPathComponent("voice-levels", isDirectory: true)
            let store = PersonalVoiceFloorStore(directory: folder)
            let policy = openPolicy()
            let recorder = Recorder(attachToAudioSystem: false, voiceStore: store, voicePolicy: policy)
            recorder.resetTakeState()
            say(-36, seconds: 8, to: recorder)
            end.act(recorder, policy)
            recorder.resetTakeState()
            _ = recorder.finishTake()
            store.flush()
            XCTAssertEqual(savedDictation(folder) != nil, end.isKept, end.name)
        }
    }

    /// Everything a take taught goes when its file could not be written, whichever moment that is found out.
    func testLevelsThatWereTakenBackAreNotSavedByTheNextTake() throws {
        for isMuted in [true, false] {
            for hasNextBegun in [true, false] {
                let name = "muted \(isMuted), next take begun \(hasNextBegun)"
                let folder = try temporaryFolder()
                let holder = heldLock(in: folder)
                defer { close(holder) }
                let store = PersonalVoiceFloorStore(directory: folder, lockWait: isMuted ? 60 : 0.3)
                let policy = openPolicy()
                let recorder = Recorder(attachToAudioSystem: false, voiceStore: store, voicePolicy: policy)
                recorder.resetTakeState()
                say(-36, seconds: 8, to: recorder)
                _ = recorder.finishTake()
                XCTAssertGreaterThan(store.load().learnedSeconds, 2, "\(name): good until it cannot be kept")
                if hasNextBegun { recorder.resetTakeState() }
                if isMuted {
                    policy.setPrivacyMuted(true)
                    XCTAssertEqual(store.load(), PersonalVoiceFloorTracker(), "\(name): gone at once")
                    flock(holder, LOCK_UN)
                }
                store.flush()
                flock(holder, LOCK_UN)
                policy.setPrivacyMuted(false)
                if !hasNextBegun { recorder.resetTakeState() }
                _ = recorder.finishTake()
                store.flush()
                XCTAssertNil(savedDictation(folder), name)
                XCTAssertEqual(store.load(), PersonalVoiceFloorTracker(), name)

                // And learning goes on as before.
                recorder.resetTakeState()
                say(-36, seconds: 8, to: recorder)
                _ = recorder.finishTake()
                store.flush()
                XCTAssertGreaterThan(try XCTUnwrap(savedDictation(folder), name).learnedSeconds, 2, name)
            }
        }
    }

    func testALockTakesBackOnlyWhatIsNotInTheFile() throws {
        let folder = try temporaryFolder()
        let store = PersonalVoiceFloorStore(directory: folder)
        let policy = openPolicy()
        let first = learned(-36)
        store.settle(first, heardSince: 2, policy: policy)
        store.flush()
        let holder = open(folder.appendingPathComponent(".lock").path, O_RDWR)
        defer { close(holder) }
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)
        store.settle(learned(-20), heardSince: 3, policy: policy)
        policy.setPrivacyMuted(true)
        XCTAssertEqual(store.load().typicalDB, first.typicalDB, accuracy: 0.01)
    }

    /// A room is full of other people, so what a meeting or Ambient hears is never kept as the user's.
    func testARoomTeachesNothingAboutTheUser() throws {
        // As open as it gets: only the code itself can keep the room out.
        VoiceLearningPolicy.shared.setPrivacyMuted(false)
        VoiceLearningPolicy.shared.setVaultOn(false)
        defer { VoiceLearningPolicy.shared.setPrivacyMuted(true) }
        let before = PersonalVoiceFloorStore.shared.baseline()
        let folder = try temporaryFolder()
        let writer = MeetingRecorder.ChannelWriter(channel: .mic, directory: folder.appendingPathComponent("mic"))
        let talk = Synth.mix(Synth.speech(seconds: 10, db: -18), Synth.noise(seconds: 10, db: -62))
        for o in stride(from: 0, to: talk.count - 1_600, by: 1_600) {
            try writer.append(
                samples16k: Array(talk[o..<(o + 1_600)]), firstHostTime: 0, anchorSessionSeconds: Double(o) / 16_000,
                sessionDir: folder)
        }
        XCTAssertGreaterThan(writer.heard.voice.learnedSeconds, 2, "the meter follows the room")
        writer.flushAndClose(sessionDir: folder, sessionSeconds: 10)
        PersonalVoiceFloorStore.shared.flush()
        XCTAssertEqual(PersonalVoiceFloorStore.shared.baseline(), before)

        // Nothing but a dictation has a way to say when it was heard, which is what saving asks for.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/yap-helper").standardizedFileURL
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let savers = files.compactMap { $0 as? URL }.filter {
            $0.pathExtension == "swift" && ((try? String(contentsOf: $0, encoding: .utf8))?.contains("heardSince:") ?? false)
        }
        XCTAssertEqual(savers.map(\.lastPathComponent).sorted(), ["PersonalVoiceFloorTracker.swift", "Recorder.swift"])
    }

    func testSomebodyElsesVoiceSampleTeachesNothing() throws {
        let folder = try temporaryFolder().appendingPathComponent("voice-levels", isDirectory: true)
        let store = PersonalVoiceFloorStore(directory: folder)
        let recorder = Recorder(
            attachToAudioSystem: false, learnsVoice: false, voiceStore: store, voicePolicy: openPolicy())
        recorder.resetTakeState()
        say(-20, seconds: 8, to: recorder)
        _ = recorder.finishTake()
        store.flush()
        XCTAssertNil(savedDictation(folder))
    }

    // MARK: The file

    func testDamagedSavedLevelsAreIgnored() throws {
        func json(_ q: String, _ t: String, _ n: String) -> String { #"{"quietDB":\#(q),"typicalDB":\#(t),"learnedSeconds":\#(n)}"# }
        let folder = try temporaryFolder()
        let file = folder.appendingPathComponent("dictation.json")
        func loaded(_ text: String) throws -> PersonalVoiceFloorTracker {
            try Data(text.utf8).write(to: file)
            return PersonalVoiceFloorStore(directory: folder).load()
        }
        XCTAssertEqual(try loaded(json("-40", "-30", "12")).quietDB, -40)
        for bad in [
            json("-91", "-30", "12"), json("-40", "0.5", "12"), json("-40", "3e30", "12"), json("-20", "-30", "12"),
            json("-40", "-30", "-1"), json("-40", "-30", "601"), json("1e999", "-30", "1"), json("null", "-30", "1"),
            #"{"quietDB":-40}"#, "", "[]", json("-40", "-30", "12") + String(repeating: " ", count: 300),
        ] {
            XCTAssertEqual(try loaded(bad), PersonalVoiceFloorTracker(), bad)
        }
        // Possible, but not something Yap could have learned.
        let far = try loaded(json("-88", "-1", "600"))
        XCTAssertEqual(far.quietDB, -52)
        XCTAssertEqual(far.typicalDB, -6)
    }

    func testALinkIsNeverFollowed() throws {
        let fm = FileManager.default
        let root = try temporaryFolder()
        let victim = root.appendingPathComponent("victim.json")
        let text = Data(#"{"quietDB":-40,"typicalDB":-30,"learnedSeconds":12}"#.utf8)
        try text.write(to: victim)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try fm.createDirectory(at: elsewhere.appendingPathComponent("inside"), withIntermediateDirectories: true)
        try text.write(to: elsewhere.appendingPathComponent("inside/dictation.json"))

        // The file itself, the lock, the folder, and a folder above it.
        let folder = root.appendingPathComponent("voice-levels", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("dictation.json"), withDestinationURL: victim)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("dangling.json"), withDestinationURL: root.appendingPathComponent("none"))
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: locked.appendingPathComponent(".lock"), withDestinationURL: victim)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: elsewhere)

        for place in [folder, locked, link, link.appendingPathComponent("inside", isDirectory: true),
                      link.appendingPathComponent("new", isDirectory: true)] {
            let store = PersonalVoiceFloorStore(directory: place)
            XCTAssertThrowsError(try store.write(learned(-36)), place.path) {
                XCTAssertEqual($0 as? PrivateFolder.Problem, .notPlain, place.path)
            }
            if place != locked {
                XCTAssertThrowsError(try store.read(), place.path)
            }
            XCTAssertEqual(store.load(), PersonalVoiceFloorTracker(), place.path)
        }
        XCTAssertEqual(try Data(contentsOf: victim), text)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: elsewhere.path), ["inside"], "nothing made behind the link")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: elsewhere.appendingPathComponent("inside").path), ["dictation.json"])
    }

    func testAnAddressThatLeadsElsewhereIsRefused() throws {
        let root = try temporaryFolder()
        let base = root.absoluteString
        let refused: [(String, URL?)] = [
            ("..", URL(string: base + "a/../voice")),
            ("encoded ..", URL(string: base + "a/%2E%2e/voice")),
            ("combining mark after the slash", URL(string: base + "a/../%CC%81voice")),
            ("the same, as a path", URL(fileURLWithPath: root.path + "/a/../\u{0301}voice")),
            ("NUL", URL(string: base + "voice%00/x")),
            ("encoded slash", URL(string: base + "a%2Fvoice")),
            ("encoded slash with ..", URL(string: base + "a%2F..%2Fvoice")),
            ("not UTF-8", URL(string: base + "voice%FF")),
            (".. in the base", URL(string: "voice", relativeTo: URL(string: base + "a/../"))),
            ("NUL in the base", URL(string: "voice", relativeTo: URL(string: base + "a%00/"))),
            ("encoded slash in the base", URL(string: "voice", relativeTo: URL(string: base + "a%2Fb/"))),
            ("not UTF-8 in the base", URL(string: "voice", relativeTo: URL(string: base + "a%FF/"))),
            ("accented ..", URL(string: base + "%CC%81../voice")),
            ("accented .", URL(string: base + "%CC%81./voice")),
            ("one dot and a joiner", URL(string: base + ".%E2%80%8D./voice")),
            ("a space of no width before ..", URL(string: base + "a/%E2%80%8B..")),
            ("a mark after .", URL(string: base + ".%EF%B8%8F/voice")),
            ("an enclosing mark on ..", URL(string: base + "..%E2%83%9D/voice")),
            ("accented .. in the base", URL(string: "voice", relativeTo: URL(string: base + "%CC%81../"))),
            (".. against a base", URL(string: "../voice", relativeTo: URL(string: base + "a/"))),
            ("not a file", URL(string: "https://example.com/voice")),
            ("a base that is not a file", URL(string: "voice", relativeTo: URL(string: "https://example.com/"))),
            ("another computer", URL(string: "file://server/voice")),
            ("a query", URL(string: base + "voice?x")),
            ("the top of the disk", URL(string: "file:///")),
        ]
        for (name, url) in refused {
            let url = try XCTUnwrap(url, name)
            XCTAssertThrowsError(try PrivateFolder.names(of: url), name) {
                XCTAssertEqual($0 as? PrivateFolder.Problem, .badAddress, name)
            }
            let store = PersonalVoiceFloorStore(directory: url)
            XCTAssertThrowsError(try store.write(learned(-36)), name)
            XCTAssertThrowsError(try store.read(), name)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], "nothing was made")

        // Ordinary addresses, one of them with a combining mark that belongs to a name.
        XCTAssertEqual(try PrivateFolder.names(of: URL(fileURLWithPath: "/var/a b/Jose\u{0301}")).first, "private")
        XCTAssertEqual(try PrivateFolder.names(of: URL(fileURLWithPath: "/data/..a/b..")), ["data", "..a", "b.."])
        XCTAssertEqual(
            try PrivateFolder.names(of: XCTUnwrap(URL(string: "b", relativeTo: URL(fileURLWithPath: "/a/", isDirectory: true)))),
            ["a", "b"])
        XCTAssertNoThrow(try PrivateFolder.names(of: PersonalVoiceFloorStore.defaultDirectory))

        // The names of files are held to the same rule.
        let folder = try XCTUnwrap(PrivateFolder.open(root, creating: false))
        for name in ["", ".", "..", "a/b", "a\0b", "\u{0301}..", ".\u{200D}.", "../\u{0301}x"] {
            XCTAssertThrowsError(try folder.read(name, maxBytes: 1), name.debugDescription)
            XCTAssertThrowsError(try folder.write(Data(), to: name), name.debugDescription)
            XCTAssertThrowsError(try folder.withLock(name, waiting: 1) {}, name.debugDescription)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testALockSomebodyElseKeepsIsNotWaitedForForever() throws {
        let folder = try temporaryFolder()
        let holder = open(folder.appendingPathComponent(".lock").path, O_RDWR | O_CREAT, 0o600)
        defer { close(holder) }
        XCTAssertEqual(flock(holder, LOCK_EX), 0)
        let store = PersonalVoiceFloorStore(directory: folder, lockWait: 0.1)
        let began = Date()
        XCTAssertThrowsError(try store.write(learned(-36))) {
            XCTAssertEqual($0 as? PrivateFolder.Problem, .busy)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
        XCTAssertNil(try store.read())
        flock(holder, LOCK_UN)
        XCTAssertTrue(try store.write(learned(-36)))
    }

    /// A `.lock` in `folder` that somebody else holds.
    private func heldLock(in folder: URL) -> Int32 {
        let holder = open(folder.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(holder, 0)
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)
        return holder
    }

    func testALockFileThatIsReplacedWhileWaitingLetsNobodyIn() throws {
        for isNewOneHeld in [true, false] {
            let place = try temporaryFolder()
            let folder = try XCTUnwrap(PrivateFolder.open(place, creating: false))
            let first = heldLock(in: place)
            var second: Int32 = -1
            defer { close(first); if second >= 0 { close(second) } }
            // The clock is asked once for the end, and then each time the lock was not free.
            var asked = 0
            var now: TimeInterval = 0
            func clock() -> TimeInterval {
                asked += 1
                now += 0.01
                if asked == 2 {
                    let path = place.appendingPathComponent(".lock").path
                    XCTAssertEqual(rename(path, place.appendingPathComponent("old").path), 0)
                    second = heldLock(in: place)
                    if !isNewOneHeld { flock(second, LOCK_UN) }
                    flock(first, LOCK_UN)
                }
                return now
            }
            var isIn = false
            func enter() throws { try folder.withLock(waiting: 0.2, clock: clock) { isIn = true } }
            if isNewOneHeld {
                XCTAssertThrowsError(try enter()) { XCTAssertEqual($0 as? PrivateFolder.Problem, .busy) }
                XCTAssertGreaterThan(now, 0.2, "waited for the new one, by the same deadline")
            } else {
                try enter()
            }
            XCTAssertEqual(isIn, !isNewOneHeld)
        }
    }

    func testALockFileThatChangesWhileWaitingLetsNobodyIn() throws {
        for change in ["none", "a byte in it", "a second name"] {
            let place = try temporaryFolder()
            let folder = try XCTUnwrap(PrivateFolder.open(place, creating: false))
            let holder = heldLock(in: place)
            defer { close(holder) }
            // The clock is asked once for the end, and then each time the lock was not free.
            var asked = 0
            func clock() -> TimeInterval {
                asked += 1
                if asked == 2 {
                    switch change {
                    case "a byte in it": XCTAssertEqual(Darwin.write(holder, "x", 1), 1)
                    case "a second name":
                        XCTAssertEqual(
                            link(place.appendingPathComponent(".lock").path, place.appendingPathComponent("other").path), 0)
                    default: break
                    }
                    flock(holder, LOCK_UN)
                }
                return 0
            }
            var isIn = false
            func enter() throws { try folder.withLock(waiting: 1, clock: clock) { isIn = true } }
            if change == "none" {
                try enter()
            } else {
                XCTAssertThrowsError(try enter(), change) { XCTAssertEqual($0 as? PrivateFolder.Problem, .notPlain, change) }
            }
            XCTAssertGreaterThanOrEqual(asked, 2, "it had to wait")
            XCTAssertEqual(isIn, change == "none", change)
            XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0, "nobody kept it")
        }
    }

    /// Reading takes no lock, so the file may be replaced between opening it and looking at it.
    func testReadingWhileItIsReplacedAlwaysGivesAWholeFile() throws {
        let place = try temporaryFolder()
        let folder = try XCTUnwrap(PrivateFolder.open(place, creating: false))
        try folder.write(Data(repeating: 0, count: 64), to: "levels")
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            for i in 1...300 { _ = try? folder.write(Data(repeating: UInt8(i % 256), count: 64), to: "levels") }
            done.signal()
        }
        while done.wait(timeout: .now()) == .timedOut {
            let data = try XCTUnwrap(folder.read("levels", maxBytes: 64))
            XCTAssertEqual(data.count, 64)
            XCTAssertEqual(Set(data).count, 1)
        }
    }

    func testALockThatComesTooLateIsGivenBack() throws {
        let place = try temporaryFolder()
        let folder = try XCTUnwrap(PrivateFolder.open(place, creating: false))
        let holder = heldLock(in: place)
        defer { close(holder) }
        var times: [TimeInterval] = [0, 0.0005, 0.004]
        XCTAssertThrowsError(try folder.withLock(waiting: 0.001, clock: {
            // Let go just before the deadline, and noticed after it.
            if times.count == 2 { flock(holder, LOCK_UN) }
            return times.count > 1 ? times.removeFirst() : times[0]
        }) { XCTFail("too late") }) { XCTAssertEqual($0 as? PrivateFolder.Problem, .busy) }
        XCTAssertEqual(times, [0.004])
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0, "nobody kept it")
    }

    func testALockFileThatIsSomethingElseIsRefused() throws {
        let fm = FileManager.default
        for kind in ["a second name", "not empty", "a folder", "a pipe"] {
            let place = try temporaryFolder()
            let path = place.appendingPathComponent(".lock").path
            switch kind {
            case "a second name":
                XCTAssertTrue(fm.createFile(atPath: path, contents: nil))
                XCTAssertEqual(link(path, place.appendingPathComponent("other").path), 0)
            case "not empty": XCTAssertTrue(fm.createFile(atPath: path, contents: Data("x".utf8)))
            case "a folder": XCTAssertEqual(mkdir(path, 0o700), 0)
            default: XCTAssertEqual(mkfifo(path, 0o600), 0)
            }
            let folder = try XCTUnwrap(PrivateFolder.open(place, creating: false))
            XCTAssertThrowsError(try folder.withLock(waiting: 1) { XCTFail(kind) }, kind)
        }
    }

    func testManyWritersLeaveOneWholeFile() throws {
        let folder = try temporaryFolder().appendingPathComponent("voice-levels", isDirectory: true)
        let levels = (0..<16).map { learned(-40 + Float($0), seconds: 5) }
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            _ = try? PersonalVoiceFloorStore(directory: folder, lockWait: 30).write(levels[i])
        }
        let saved = try XCTUnwrap(PersonalVoiceFloorStore(directory: folder).read())
        XCTAssertTrue(levels.contains { abs($0.typicalDB - saved.typicalDB) < 0.001 })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), [".lock", "dictation.json"])
    }
}

// MARK: - Overlap

final class OverlapAttributionTests: XCTestCase {
    private func words(_ text: String, from start: Double, _ speaker: String, overlapped: Set<Int> = [], with other: String = "B") -> [MeetingWord] {
        text.split(separator: " ").enumerated().map { i, t in
            var w = MeetingWord(text: String(t), start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.28, speakerId: speaker)
            if overlapped.contains(i) { w.markOverlap(with: [other]) }
            return w
        }
    }

    private func doc(_ turns: [[MeetingWord]]) -> MeetingTranscriptDocument {
        let segments = turns.enumerated().map { i, ws in
            MeetingSegment(
                id: "t\(i)", speakerId: ws[0].speakerId, start: ws[0].start, end: ws[ws.count - 1].end,
                text: MeetingSpeakerAttribution.joinWords(ws.map(\.text)), words: ws,
                isOverlap: ws.contains(where: \.isOverlap))
        }
        return MeetingTranscriptDocument(
            id: "d", title: "t", createdAt: "",
            speakers: Set(segments.map(\.speakerId)).sorted().map { MeetingSpeaker(id: $0, displayName: $0) },
            segments: segments)
    }

    func testTwoActiveSpeakersAreBothNamed() {
        let frames = 200
        var p = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames { p[f * 2] = 0.9; p[f * 2 + 1] = f >= 100 ? 0.8 : 0.02 }
        let matrix = SpeakerProbabilityMatrix(speakerIDs: ["A", "B"], frameDurationSeconds: 0.01, probabilities: p)
        let out = MeetingSpeakerAttribution.attribute(
            words: [MeetingWord(text: "alone", start: 0.2, end: 0.6), MeetingWord(text: "together", start: 1.2, end: 1.7)],
            matrix: matrix)
        XCTAssertEqual(out[0].attribution, .single("A"))
        XCTAssertTrue(out[0].isSafeForAttribution)
        XCTAssertEqual(out[1].attribution, .overlapped(["A", "B"]))
        XCTAssertFalse(out[1].isSafeForAttribution)
    }

    func testSpansCoverMarkedWordsAndTurnsThatShareTime() {
        let d = doc([
            words("one two three four", from: 0, "A", overlapped: [2]),
            words("five six seven", from: 10, "A"),
            words("no wait", from: 10.4, "B"),
        ])
        let spans = d.overlapSpans
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].start, 0.6, accuracy: 0.001)
        XCTAssertEqual(spans[0].speakerIds, ["A", "B"])
        XCTAssertEqual(spans[1].speakerIds, ["A", "B"])
        XCTAssertGreaterThanOrEqual(spans[1].start, 10.3)
    }

    func testOnlyTheOverlappedSentenceIsLeftOut() {
        let d = doc([words("I agree. I will send the deck. See you.", from: 0, "A", overlapped: [4])])
        let clean = d.excludingOverlappedSpans()
        XCTAssertEqual(clean.segments.map(\.text), ["I agree.", "See you."])
        XCTAssertTrue(clean.segments.allSatisfy(\.isSafeForAttribution))
        XCTAssertEqual(clean.overlapSpans, [])
        XCTAssertEqual(Set(clean.segments.map(\.id)).count, 2)
    }

    /// Losing the first half of this sentence would turn a refusal into a promise.
    func testAHalfHeardRefusalDoesNotBecomeAPromise() {
        var d = doc([words("I don't think I'll send the invoice to Priya.", from: 0, "YOU", overlapped: [1, 2])])
        d.speakers = [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)]
        XCTAssertEqual(AmbientOpenLoopStore.extract(from: d.excludingOverlappedSpans()), [])

        var clean = doc([words("I'll send the invoice to Priya.", from: 0, "YOU")])
        clean.speakers = d.speakers
        XCTAssertEqual(AmbientOpenLoopStore.extract(from: clean.excludingOverlappedSpans()).count, 1)
    }

    private func you(_ d: MeetingTranscriptDocument) -> MeetingTranscriptDocument {
        var d = d
        d.speakers = [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)]
        return d
    }

    private func temporaryLoops() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("yap-loops-\(UUID().uuidString).json")
    }

    /// The transcript goes in as it was saved; nobody has filtered it first.
    func testPromisesFromCrossTalkNeverReachTheStore() {
        let url = temporaryLoops()
        defer { try? FileManager.default.removeItem(at: url) }
        let talkedOver = you(doc([words("I'll send the invoice to Priya.", from: 0, "YOU", overlapped: [3])]))
        XCTAssertEqual(AmbientOpenLoopStore.extract(from: talkedOver).count, 1, "this is what would have been stored")
        XCTAssertEqual(AmbientOpenLoopStore.ingestCommitments(from: talkedOver, in: url), [])
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [])

        let clear = you(doc([words("I'll send the invoice to Priya.", from: 0, "YOU")]))
        XCTAssertEqual(AmbientOpenLoopStore.ingestCommitments(from: clear, in: url).count, 1)
    }

    /// The same through Ambient itself: a slice is transcribed, committed, and its promises stored.
    func testAnAmbientCommitStoresNoPromiseFromCrossTalk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-amb-overlap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for isTalkedOver in [true, false] {
            let loops = root.appendingPathComponent("loops-\(isTalkedOver).json")
            // Only a Voice ID makes a voice in the room "you", so there is one, and enough speech to match it.
            let meetings = root.appendingPathComponent("m-\(isTalkedOver)")
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            SpeakerVoiceprintStore.save(
                [.init(name: "Raj", samples: [.init(label: "a", embedding: [1, 0])], isSelf: true)], root: meetings)
            let controller = AmbientRecordingController(
                hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
                storage: .init(
                    meetingsRoot: meetings,
                    cuesURL: root.appendingPathComponent("cues.json"), loopsURL: loops))
            let said = words("I'll send the invoice to Priya.", from: 0.5, "A", overlapped: isTalkedOver ? [1, 2] : [])
            let chat = words(Array(repeating: "and the weather was lovely", count: 7).joined(separator: " "), from: 4, "A")
            var slice = doc([said, chat])
            slice.speakers[0].embedding = [1, 0]
            controller.sliceTranscriberOverride = { _, _ in slice }
            var config = Config()
            config.ambientEnabled = true
            config.paused = false
            config.ambientDeferOnBatteryThermal = false
            config.ambientRoomAlerts = false
            config.ambientExtractOpenLoops = true
            config.ambientAgentContext = false
            config.meetingEmotionHeatmap = false
            config.meetingAudioRetentionDays = 0
            controller.applyConfig(config)
            let samples = Synth.speech(seconds: 16, db: -26)
            controller.ingestSealedSliceForTesting(SealedAudioSlice(
                index: 0, episodeIndex: 0, startSeconds: 100, endSeconds: 116, overlapPrefixSeconds: 0,
                trigger: .silence, confirmedSpeechSeconds: 16, primarySamples: samples, secondaryMicSamples: nil,
                episodeStartSeconds: 100, startSample: 0, endSample: Int64(samples.count), overlapPrefixSamples: 0))
            XCTAssertTrue(controller.waitUntilQuiescentForTesting(timeout: 60))
            XCTAssertEqual(AmbientOpenLoopStore.load(from: loops).count, isTalkedOver ? 0 : 1)
            let saved = try FileManager.default.contentsOfDirectory(at: meetings, includingPropertiesForKeys: nil)
                .compactMap { MeetingStore.loadTranscript(in: $0) }
            XCTAssertEqual(saved.first?.speakers.map(\.isYou), [true], "it was you both times")
            controller.stop()
        }
    }

    func testAMarkedTurnIsUnsafeEvenWhenItsWordsAreNot() {
        var d = you(doc([words("I'll send the invoice to Priya.", from: 0, "YOU"), words("See you.", from: 9, "YOU")]))
        d.segments[0].isOverlap = true
        XCTAssertFalse(d.segments[0].isSafeForAttribution)
        XCTAssertEqual(d.overlapSpans.map(\.start), [0])
        let clean = d.excludingOverlappedSpans()
        XCTAssertEqual(clean.segments, [d.segments[1]])
        XCTAssertEqual(AmbientOpenLoopStore.extract(from: clean), [])
        XCTAssertEqual(clean.excludingOverlappedSpans(), clean, "asking twice changes nothing")

        // A mark on a turn with no usable times has no place on the timeline, and still counts.
        d.segments[0].start = .nan
        XCTAssertEqual(d.overlapSpans, [])
        XCTAssertEqual(d.excludingOverlappedSpans().segments, [d.segments[1]])
    }

    func testAnUnfinishedRefusalIsCarriedAcrossALongPause() {
        for pause in [2.5, 6, 30] {
            let half = words("I don't think", from: 0, "YOU", overlapped: [1])
            let d = you(doc([half, words("I'll send the invoice to Priya.", from: half[2].end + pause, "YOU")]))
            XCTAssertEqual(AmbientOpenLoopStore.extract(from: d).count, 1)
            XCTAssertEqual(AmbientOpenLoopStore.extract(from: d.excludingOverlappedSpans()), [], "\(pause) s")

            // The same when the recognizer gave no word times.
            var bare = d
            for i in bare.segments.indices { bare.segments[i].words = [] }
            XCTAssertEqual(AmbientOpenLoopStore.extract(from: bare.excludingOverlappedSpans()), [], "\(pause) s, no words")
        }
        let done = words("I don't think so.", from: 0, "YOU", overlapped: [1])
        let d = you(doc([done, words("I'll send the invoice to Priya.", from: 5, "YOU")]))
        XCTAssertEqual(AmbientOpenLoopStore.extract(from: d.excludingOverlappedSpans()).count, 1, "that sentence had ended")
    }

    func testATurnWithImpossibleTimesIsNeverQuoted() {
        for bad in [Double.nan, .infinity, -5, 1e300] {
            var d = you(doc([words("I'll send the invoice to Priya.", from: 0, "YOU")]))
            d.segments[0].start = bad
            XCTAssertEqual(AmbientOpenLoopStore.extract(from: d.excludingOverlappedSpans()), [])
            d = you(doc([words("I'll send the invoice to Priya.", from: 0, "YOU")]))
            d.segments[0].words[2].start = bad
            XCTAssertEqual(AmbientOpenLoopStore.extract(from: d.excludingOverlappedSpans()), [])
        }
    }

    func testImpossibleTimesAreLeftOutOfTheSpans() {
        func piece(_ a: Double, _ b: Double, _ id: String, marked: Bool = false) -> OverlapSweep.Piece {
            .init(start: a, end: b, speakerId: id, isOverlapped: marked)
        }
        let good = [piece(0, 4, "A"), piece(3, 6, "B")]
        let bad = [
            piece(.nan, 2, "C", marked: true), piece(1, .nan, "C", marked: true), piece(1, .infinity, "C", marked: true),
            piece(-.infinity, 9, "C"), piece(-1, 9, "C", marked: true), piece(5, 1, "C", marked: true),
        ]
        let expected = [OverlapSpan(start: 3, end: 4, speakerIds: ["A", "B"])]
        XCTAssertEqual(OverlapSweep.spans(of: good), expected)
        XCTAssertEqual(OverlapSweep.spans(of: bad + good + bad), expected)
        XCTAssertEqual(OverlapSweep.spans(of: bad), [])
        XCTAssertEqual(OverlapSweep.spans(of: [piece(0, 1, "A"), piece(1, 2, "B")]), [], "touching is not overlapping")
        XCTAssertEqual(OverlapSweep.spans(of: [piece(0, 1, "A"), piece(0.95, 2, "B")]), [], "nor is a hair's breadth")
        XCTAssertEqual(OverlapSweep.spans(of: [piece(0, 9, "A"), piece(1, 5, "A")]), [], "nor is one person")
        XCTAssertEqual(
            OverlapSweep.spans(of: [piece(0, 9, "A"), piece(2, 8, "B"), piece(3, 4, "C")]),
            [OverlapSpan(start: 2, end: 8, speakerIds: ["A", "B", "C"])])
    }

    /// Comparing every pair here would be 800 million pairs.
    func testManyPeopleTalkingAtOnceStaysFast() {
        let n = 40_000
        let pieces = (0..<n).map { OverlapSweep.Piece(start: Double($0) * 1e-4, end: 100, speakerId: "S\($0 % 50)") }
        let began = Date()
        let spans = OverlapSweep.spans(of: pieces)
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].speakerIds.count, 50)
        XCTAssertEqual(spans[0].end, 100)
    }

    func testTheNumberOfSpansIsBounded() {
        let pieces = (0..<500).map { OverlapSweep.Piece(start: Double($0), end: Double($0) + 0.5, speakerId: "A", isOverlapped: true) }
        XCTAssertEqual(OverlapSweep.spans(of: pieces).count, 500)
        let capped = OverlapSweep.spans(of: pieces, maxSpans: 10)
        XCTAssertEqual(capped.count, 10)
        XCTAssertEqual(capped.last?.end, 499.5, "nothing after the limit is called clear")
    }

    func testDamagedDiarizationNeverTraps() {
        let audio = [Float](repeating: 0.1, count: 32_000)
        let word = [MeetingWord(text: "hm", start: 0.3, end: 1.2, speakerId: "A")]
        let odd = [
            MeetingWord(text: "a", start: .nan, end: .nan, speakerId: "A"),
            MeetingWord(text: "b", start: -.infinity, end: .infinity, speakerId: "A"),
            MeetingWord(text: "c", start: 1e300, end: 1e301, speakerId: "A"),
        ]
        let full = [Float](repeating: 0.9, count: 400)
        for (probabilities, frame) in [([], 0.01), ([0.9], 0.01), (Array(full.prefix(3)), 0.01), (full, 0), (full, .nan), (full, 0.01), (full, 1e-300)] as [([Float], Double)] {
            let m = SpeakerProbabilityMatrix(speakerIDs: ["A", "B"], frameDurationSeconds: frame, probabilities: probabilities)
            for w in [word, odd] {
                XCTAssertEqual(DoubleTalkDetector.refine(w, matrix: m, audio: audio).count, w.count)
                XCTAssertEqual(MeetingSpeakerAttribution.attribute(words: w, matrix: m).count, w.count)
            }
        }
        let empty = SpeakerProbabilityMatrix(speakerIDs: ["A", "B"], frameDurationSeconds: 0.01, probabilities: [])
        XCTAssertEqual(empty.meanProbabilities(start: 0, end: 1), [])
        XCTAssertEqual(DoubleTalkDetector.refine(word, matrix: empty, audio: audio), word)
        let built = SpeakerProbabilityMatrix.fromSegments([("A", 0, 1), ("B", .nan, 2), ("C", 0, .infinity), ("D", -5, 0.5)])
        XCTAssertEqual(built.speakerIDs, ["A", "D"])
    }

    func testTinyFramesAndHugeTimesNeverTrap() {
        for dt in [1e-300, 5e-324, 1e-12, 1e-4] {
            let m = SpeakerProbabilityMatrix.fromSegments([("A", 0, 1)], frameDurationSeconds: dt)
            XCTAssertEqual(m.frameDurationSeconds, SpeakerProbabilityMatrix.minFrameSeconds)
            XCTAssertEqual(m.numFrames, 1_002)
            XCTAssertEqual(m.meanProbabilities(start: 0.2, end: 0.8).first ?? 0, 0.95, accuracy: 1e-3)
            // A matrix that was made by hand with such frames has none that can be placed.
            let raw = SpeakerProbabilityMatrix(speakerIDs: ["A"], frameDurationSeconds: dt, probabilities: [1, 1])
            XCTAssertEqual(raw.numFrames, 0)
            XCTAssertEqual(raw.peakProbabilities(start: 0, end: 1e300), [])
        }
        for dt in [0, -1, -1e-300, .nan, .infinity, -.infinity] {
            XCTAssertEqual(SpeakerProbabilityMatrix.fromSegments([("A", 0, 1)], frameDurationSeconds: dt).numFrames, 0)
        }
        // Times past any recording give longer frames, not more of them than fit in memory.
        for (start, end, dt) in [(604_700.0, 1e300, 1e-300), (604_700, 1e18, 0.01), (1e300, 1e301, 1e-300), (-1e300, 1, 1e-300)] {
            let m = SpeakerProbabilityMatrix.fromSegments([("A", start, end), ("B", 1, 2)], frameDurationSeconds: dt)
            XCTAssertLessThanOrEqual(m.numFrames, SpeakerProbabilityMatrix.maxFrameCount + 2)
            XCTAssertGreaterThan(m.meanProbabilities(start: 1.2, end: 1.8).last ?? 0, 0.5)
        }
        for ramp in [1e300, .infinity, .nan, -1] {
            XCTAssertGreaterThan(SpeakerProbabilityMatrix.fromSegments([("A", 0, 1)], edgeRampSeconds: ramp).numFrames, 100)
        }
        let ordinary = SpeakerProbabilityMatrix.fromSegments([("A", 0.5, 1.5)])
        XCTAssertEqual(ordinary.frameDurationSeconds, 0.01)
        XCTAssertEqual(ordinary.numFrames, 152)
    }

    func testMergingVoicesClearsTheTurnsMarkOnlyWhenItsWordsExplainedIt() {
        var d = doc([words("we both talked.", from: 0, "A", overlapped: [1]), words("so did we.", from: 5, "A")])
        d.segments[1].isOverlap = true
        for i in d.segments.indices { d.segments[i].relabelOverlap { _ in "A" } }
        XCTAssertEqual(d.segments.map(\.isOverlap), [false, true])
    }

    func testASentenceSplitAcrossTurnsGoesFromBoth() {
        let d = doc([
            words("I don't think", from: 0, "A", overlapped: [1]),
            words("we should ship.", from: 1.2, "A"),
            words("Agreed.", from: 6, "A"),
        ])
        XCTAssertEqual(d.excludingOverlappedSpans().segments.map(\.text), ["Agreed."])
    }

    func testTranscriptsWithoutOverlapComeBackUnchanged() {
        let d = doc([words("All clear here.", from: 0, "A"), words("Same here.", from: 3, "B")])
        XCTAssertEqual(d.excludingOverlappedSpans(), d)
    }

    func testMergingTwoHalvesOfOneVoiceClearsTheirOverlap() {
        var w = MeetingWord(text: "hi", start: 0, end: 1, speakerId: "A")
        w.markOverlap(with: ["A", "B", "C"])
        XCTAssertEqual(w.overlapWith, ["B", "C"])
        w.relabelOverlap { $0 == "B" ? "A" : $0 }
        XCTAssertEqual(w.attribution, .overlapped(["A", "C"]))
        w.relabelOverlap { _ in "A" }
        XCTAssertEqual(w.attribution, .single("A"))
    }

    func testStitchingKeepsWhoOverlapped() {
        var part = doc([words("we both talked.", from: 1, "L0", overlapped: [1], with: "L1"), words("yes.", from: 5, "L1")])
        for i in part.speakers.indices { part.speakers[i].embedding = i == 0 ? [1, 0, 0] : [0, 1, 0] }
        let stitcher = CrossSliceSpeakerStitcher()
        let map = stitcher.ingestSlice(
            sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 60, overlapPrefixSeconds: 0, doc: part)
        let out = stitcher.buildDocument(
            id: "x", title: "", createdAt: "", endedAt: nil, captureMode: .singleMic, languageMode: .auto,
            durationSeconds: 60, asrEngine: "", diarizerEngine: "", processingSeconds: 0)
        XCTAssertEqual(out.segments[0].words[1].attribution, .overlapped([map["L0"]!, map["L1"]!].sorted()))
    }

    func testOlderTranscriptsStillLoad() throws {
        let old = #"{"text":"hi","start":0,"end":1,"confidence":1,"speakerId":"A","channel":"mic","isOverlap":true}"#
        let w = try JSONDecoder().decode(MeetingWord.self, from: Data(old.utf8))
        XCTAssertEqual(w.attribution, .overlapped(["A"]))
        XCTAssertFalse(w.isSafeForAttribution)
        let plain = try JSONEncoder().encode(MeetingWord(text: "a", start: 0, end: 1))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("overlapWith"))
    }

    func testAnUnsureSecondSpeakerNeedsTwoPitchesInTheAudio() {
        func tone(_ f: Float) -> [Float] {
            Synth.at(-28, (0..<32_000).map { i in (1...6).reduce(Float(0)) { $0 + sinf(2 * .pi * f * Float($1 * i) / 16_000) / Float($1) } })
        }
        let one = tone(110), two = Synth.mix(tone(110), tone(187))
        XCTAssertLessThan(DoubleTalkDetector.twoPitchShare(one), 0.1)
        XCTAssertGreaterThan(DoubleTalkDetector.twoPitchShare(two), 0.6)

        let word = [MeetingWord(text: "hm", start: 0.3, end: 1.2, speakerId: "A")]
        func matrix(_ second: Float) -> SpeakerProbabilityMatrix {
            .init(speakerIDs: ["A", "B"], frameDurationSeconds: 0.01, probabilities: (0..<200).flatMap { _ in [0.9, second] })
        }
        XCTAssertTrue(DoubleTalkDetector.refine(word, matrix: matrix(0.3), audio: two)[0].isOverlap)
        XCTAssertFalse(DoubleTalkDetector.refine(word, matrix: matrix(0.3), audio: one)[0].isOverlap)
        XCTAssertFalse(DoubleTalkDetector.refine(word, matrix: matrix(0.02), audio: two)[0].isOverlap, "sound alone is not enough")
    }
}

// MARK: - Moving the microphone

final class AutoMicSwitchEngineTests: XCTestCase {
    private let headset = MicDevice(id: 1, label: "AirPods", kind: .bluetooth, sampleRate: 16_000, isInUse: true)
    private let mac = MicDevice(id: 2, label: "MacBook Pro Microphone", kind: .builtIn, sampleRate: 48_000)
    private let studio = MicDevice(id: 3, label: "Studio Mic", kind: .wired, sampleRate: 48_000)
    private let poor = MicQuality(snrDB: 9)
    private let good = MicQuality(snrDB: 28)

    private func engine(_ devices: [MicDevice], active: UInt32) -> AutoMicSwitchEngine {
        var e = AutoMicSwitchEngine()
        e.updateDevices(devices, activeID: active)
        return e
    }

    func testMovesOnlyAfterItHasStayedPoorAndOnlyInAPause() {
        var e = engine([mac, studio], active: mac.id)
        e.evaluate(quality: poor, now: 10)
        XCTAssertNil(e.pending)
        e.evaluate(quality: poor, now: 19)
        XCTAssertEqual(e.pending, studio)
        XCTAssertNil(e.takeSwitch(silenceSeconds: 0), "somebody is talking")
        XCTAssertNil(e.takeSwitch(silenceSeconds: 0.34))
        XCTAssertEqual(e.takeSwitch(silenceSeconds: 0.36), studio)
        XCTAssertNil(e.takeSwitch(silenceSeconds: 5), "asked once")
    }

    func testAGoodMicrophoneIsLeftAlone() {
        var e = engine([mac, studio], active: mac.id)
        for t in stride(from: 0.0, to: 60, by: 1) { e.evaluate(quality: good, now: t) }
        XCTAssertNil(e.pending)
    }

    func testAPhoneBandHeadsetGivesWayToTheMac() {
        var e = engine([headset, mac], active: headset.id)
        let q = MicQuality(snrDB: 24, isNarrowband: headset.isNarrowband)
        e.evaluate(quality: q, now: 0)
        e.evaluate(quality: q, now: 9)
        XCTAssertEqual(e.pending, mac)
    }

    func testClippingAndMufflingCountAgainstAMicrophone() {
        XCTAssertGreaterThanOrEqual(good.score, 60)
        XCTAssertLessThan(MicQuality(snrDB: 28, clippedShare: 0.05).score, 60)
        XCTAssertLessThan(MicQuality(snrDB: 26, brightness: 0.005).score, 60)
        XCTAssertEqual(MicQuality(snrDB: .nan).score, 0)
    }

    func testDoesNotBounceBack() {
        var e = engine([mac, studio], active: mac.id)
        e.evaluate(quality: poor, now: 0)
        e.evaluate(quality: poor, now: 9)
        XCTAssertNotNil(e.takeSwitch(silenceSeconds: 1))
        e.noteSwitched(to: studio.id, now: 10)
        // The new one is no better than what was measured on the old one.
        for t in stride(from: 11.0, to: 300, by: 1) {
            e.evaluate(quality: MicQuality(snrDB: 10), now: t)
            XCTAssertNil(e.pending)
        }
    }

    func testStaysAWhileAfterMovingAndStopsAfterAFewMoves() {
        var e = engine([mac, studio], active: studio.id)
        e.noteSwitched(to: studio.id, now: 0)
        e.evaluate(quality: poor, now: 5)
        e.evaluate(quality: poor, now: 20)
        XCTAssertNil(e.pending)
        e.evaluate(quality: poor, now: 61)
        e.evaluate(quality: poor, now: 70)
        XCTAssertEqual(e.pending, mac)
        for i in 1...4 { e.noteSwitched(to: studio.id, now: Double(i)) }
        e.evaluate(quality: poor, now: 500)
        e.evaluate(quality: poor, now: 520)
        XCTAssertNil(e.pending)
    }

    func testTheUsersChoiceWinsUntilItIsUnplugged() {
        var e = engine([mac, studio], active: studio.id)
        e.noteManualSelection(mac.id)
        for t in stride(from: 0.0, to: 100, by: 5) { e.evaluate(quality: poor, now: t) }
        XCTAssertNil(e.pending)
        e.updateDevices([studio], activeID: studio.id)
        XCTAssertTrue(e.isManuallyChosen, "the active microphone is judged first")
        e.updateDevices([mac], activeID: studio.id)
        XCTAssertFalse(e.isManuallyChosen)
    }

    func testNeverOpensAnIdleHeadsetOrAVirtualMicrophone() {
        let idle = MicDevice(id: 4, label: "AirPods", kind: .bluetooth, sampleRate: 48_000)
        let loopback = MicDevice(id: 5, label: "BlackHole", kind: .other, sampleRate: 48_000)
        var e = engine([mac, idle, loopback], active: mac.id)
        e.evaluate(quality: poor, now: 0)
        e.evaluate(quality: poor, now: 60)
        XCTAssertNil(e.pending)
    }

    func testAMicrophoneThatWouldNotOpenIsNotTriedAgain() {
        var e = engine([mac, studio], active: mac.id)
        e.noteSwitchFailed(studio.id)
        e.evaluate(quality: poor, now: 0)
        e.evaluate(quality: poor, now: 60)
        XCTAssertNil(e.pending)
    }

    // MARK: Audio in, switch out

    private final class Rig: @unchecked Sendable {
        var devices: [MicDevice]
        var defaultID: UInt32
        var selected: [UInt32?] = []
        var switched: [MicDevice] = []
        /// The clock on the wall. Runs along with the audio in `hear`, and by itself in `wait`.
        var now: TimeInterval = 1_000
        lazy var mover = MeetingAutoMic(
            readDevices: { [unowned self] in (devices, defaultID) }, pollSeconds: nil,
            uptime: { [unowned self] in now },
            selectMic: { [unowned self] in selected.append($0) },
            onSwitched: { [unowned self] in switched.append($0) })
        init(_ devices: [MicDevice], defaultID: UInt32) {
            self.devices = devices
            self.defaultID = defaultID
        }
        func hear(_ x: [Float], until stop: () -> Bool = { false }) -> Int {
            var o = 0
            while o < x.count, !stop() {
                now += 0.04
                mover.ingest(Array(x[o..<min(x.count, o + 640)]))
                mover.waitUntilIdleForTesting()
                o += 640
            }
            return min(o, x.count)
        }
        /// Time passes and no audio arrives.
        func wait(_ seconds: Double) {
            for _ in 0..<Int((seconds * 10).rounded()) {
                now += 0.1
                mover.poll()
                mover.waitUntilIdleForTesting()
            }
        }
    }

    /// Speech barely above a noisy room, with a pause every two seconds.
    private func noisyTalk(seconds: Double) -> [Float] {
        Synth.mix(Synth.speech(seconds: seconds, db: -27), Synth.noise(seconds: seconds, db: -36))
    }

    func testTheSwitchLandsInAPauseAndLeavesOneMark() {
        let rig = Rig([mac, studio], defaultID: mac.id)
        let talk = noisyTalk(seconds: 60)
        let at = rig.hear(talk) { !rig.selected.isEmpty }
        XCTAssertEqual(rig.selected, [studio.id])
        // The voice is silent in the last 0.3 s of every 2 s, plus the gap in the syllable around it.
        let clean = Synth.speech(seconds: 60, db: -27)
        XCTAssertLessThan(Synth.rms(Array(clean[max(0, at - 640)..<at])), Synth.amplitude(-45))
        rig.mover.microphoneOpened(studio.id)
        rig.mover.waitUntilIdleForTesting()
        XCTAssertEqual(rig.switched, [], "nothing is marked until the new microphone has been heard")
        _ = rig.hear(noisyTalk(seconds: 1))
        XCTAssertEqual(rig.switched, [studio])
        rig.wait(4)
        XCTAssertEqual(rig.selected, [studio.id])
    }

    func testPickingAnInputInSystemSettingsStopsIt() {
        let rig = Rig([mac, studio], defaultID: studio.id)
        _ = rig.hear(Synth.noise(seconds: 4, db: -60))
        rig.defaultID = mac.id
        _ = rig.hear(noisyTalk(seconds: 60))
        XCTAssertEqual(rig.selected.compactMap { $0 }, [])
    }

    func testAFailedMoveIsNotMarkedAndNotRepeated() {
        let rig = Rig([mac, studio], defaultID: mac.id)
        _ = rig.hear(noisyTalk(seconds: 60)) { !rig.selected.isEmpty }
        rig.mover.microphoneOpened(mac.id)
        _ = rig.hear(noisyTalk(seconds: 60))
        XCTAssertEqual(rig.selected, [studio.id, nil])
        XCTAssertEqual(rig.switched, [])
    }

    private func movedRig() -> Rig {
        let rig = Rig([mac, studio], defaultID: mac.id)
        _ = rig.hear(noisyTalk(seconds: 60)) { !rig.selected.isEmpty }
        XCTAssertEqual(rig.selected, [studio.id])
        return rig
    }

    /// It opens, and then no buffer ever comes. Nothing may wait for audio here.
    func testAMicrophoneThatOpensAndDeliversNothingIsGivenUpByTheClock() {
        let rig = movedRig()
        rig.mover.microphoneOpened(studio.id)
        rig.wait(4.5)
        XCTAssertEqual(rig.selected, [studio.id], "it gets five seconds")
        rig.wait(1)
        XCTAssertEqual(rig.selected, [studio.id, nil])
        XCTAssertEqual(rig.switched, [], "it never took over, so there is no mark")
        rig.mover.microphoneOpened(mac.id)
        _ = rig.hear(noisyTalk(seconds: 60))
        XCTAssertEqual(rig.selected, [studio.id, nil], "and it is not tried again")
    }

    func testAMicrophoneThatNeverOpensIsGivenUpByTheClock() {
        let rig = movedRig()
        rig.wait(5.5)
        XCTAssertEqual(rig.selected, [studio.id, nil])
    }

    func testAMicrophoneThatDeliversOnlyZerosIsGivenUp() {
        let rig = movedRig()
        rig.mover.microphoneOpened(studio.id)
        _ = rig.hear([Float](repeating: 0, count: 16_000 * 7))
        XCTAssertEqual(rig.selected, [studio.id, nil])
        XCTAssertEqual(rig.switched, [])
    }

    func testAMicrophoneThatDiesLaterIsGivenUp() {
        let rig = movedRig()
        rig.mover.microphoneOpened(studio.id)
        _ = rig.hear(noisyTalk(seconds: 2))
        XCTAssertEqual(rig.switched, [studio])
        rig.wait(9)
        XCTAssertEqual(rig.selected, [studio.id, nil])
    }

    /// The Mac's own input was the poor one, so a failed second move does not go back to that.
    func testAFailedMoveGoesBackToTheMicrophoneThatWorked() throws {
        let desk = MicDevice(id: 6, label: "Desk Mic", kind: .wired, sampleRate: 48_000)
        let rig = Rig([mac, studio, desk], defaultID: mac.id)
        _ = rig.hear(noisyTalk(seconds: 60)) { !rig.selected.isEmpty }
        let first = try XCTUnwrap(rig.selected.first ?? nil)
        rig.mover.microphoneOpened(first)
        _ = rig.hear(noisyTalk(seconds: 150)) { rig.selected.count > 1 }
        let second = try XCTUnwrap(rig.selected.last ?? nil)
        XCTAssertEqual(Set([first, second]), [studio.id, desk.id])
        rig.mover.microphoneOpened(second)
        rig.wait(6)
        XCTAssertEqual(rig.selected, [first, second, first])
        XCTAssertEqual(rig.switched.map(\.id), [first])
    }

    func testDevicesAreWatchedWhileNoAudioArrives() {
        let rig = movedRig()
        rig.mover.microphoneOpened(studio.id)
        rig.wait(0.2)
        rig.devices = [mac]
        rig.wait(3.2)
        XCTAssertEqual(rig.selected, [studio.id, nil], "unplugged")
    }

    func testAPauseSaysNothingAboutTheMicrophone() {
        let rig = movedRig()
        rig.mover.microphoneOpened(studio.id)
        rig.wait(2)
        rig.mover.setPaused(true)
        rig.wait(120)
        rig.mover.setPaused(false)
        rig.wait(2)
        XCTAssertEqual(rig.selected, [studio.id])
        _ = rig.hear(noisyTalk(seconds: 1))
        XCTAssertEqual(rig.switched, [studio])
    }

    /// Yap's real timer, and a real capture whose audio engine is played by the test.
    func testTheTimerRunsByItselfAndTheCaptureStopsRetryingTheBrokenMicrophone() {
        for opensButIsSilent in [true, false] {
            let lock = NSLock()
            var opened: [UInt32?] = []
            var delivers = false
            let mac = mac, studio = studio
            let capture = MeetingMicCapture(
                ringBuffer: SPSCFloatRingBuffer(), retryDelaysSeconds: [0.01, 0.01],
                openForTesting: { id in
                    lock.lock(); defer { lock.unlock() }
                    opened.append(id)
                    delivers = id != studio.id
                    if id == studio.id, !opensButIsSilent { throw Recorder.RecorderError.noInputDevice }
                    return id ?? mac.id
                })
            let mover = MeetingAutoMic(
                readDevices: { ([mac, studio], mac.id) }, pollSeconds: 0.02, bindTimeoutSeconds: 0.3,
                selectMic: { [weak capture] in capture?.setPreferredInputDevice($0) }, onSwitched: { _ in XCTFail() })
            mover.follow(capture)
            XCTAssertNoThrow(try capture.start())
            func state() -> (opened: [UInt32?], delivers: Bool) {
                lock.lock(); defer { lock.unlock() }
                return (opened, delivers)
            }
            let talk = noisyTalk(seconds: 60)
            var o = 0
            while o < talk.count, !state().opened.contains(studio.id) {
                if state().delivers { mover.ingest(Array(talk[o..<min(talk.count, o + 1_600)])) }
                mover.waitUntilIdleForTesting()
                capture.waitUntilIdleForTesting()
                o += 1_600
            }
            XCTAssertTrue(state().opened.contains(studio.id))
            // From here on not one sample arrives.
            let deadline = Date().addingTimeInterval(30)
            while state().opened.last != .some(nil), Date() < deadline { usleep(10_000) }
            XCTAssertEqual(state().opened.last, .some(nil), "back on the Mac's own input")
            capture.stop()
        }
    }

    /// The live mic picker on the deck: a pick is made at once, and not moved away from however
    /// poor it sounds.
    func testAMicrophoneTheUserPickedIsUsedAtOnceAndKept() {
        let studio = MicDevice(id: 7, label: "Studio", kind: .wired)
        let mac = MicDevice(id: 8, label: "Mac", kind: .builtIn)
        let rig = Rig([studio, mac], defaultID: studio.id)
        rig.mover.poll()
        rig.mover.userPicked(mac.id)
        rig.mover.waitUntilIdleForTesting()
        XCTAssertEqual(rig.selected, [mac.id])
        _ = rig.hear(noisyTalk(seconds: 60))
        XCTAssertEqual(rig.selected, [mac.id])
        XCTAssertEqual(rig.switched, [])

        // Unplugged, the Mac's own input takes over.
        rig.devices = [studio]
        rig.wait(4)
        XCTAssertEqual(rig.selected, [mac.id, nil])

        rig.mover.userPicked(studio.id)
        rig.mover.userPicked(nil)
        rig.mover.waitUntilIdleForTesting()
        XCTAssertEqual(rig.selected, [mac.id, nil, studio.id, nil], "Automatic gives the choice back")
    }

    func testTheRecorderListensForAMicrophoneThatCannotBeOpened() {
        let recorder = MeetingRecorder()
        recorder.isAutoMicSwitchEnabled = true
        let capture = MeetingMicCapture(ringBuffer: SPSCFloatRingBuffer())
        let mover = recorder.connect(capture)
        XCTAssertNotNil(mover)
        XCTAssertNotNil(capture.onRecoveryFailed)
        XCTAssertNotNil(capture.onDeviceOpened)
        XCTAssertNotNil(capture.onRecovered)
    }

    func testTheStartOfAWordEndsASilenceAtOnce() {
        var a = VoiceLevelAnalyzer()
        let room = Synth.noise(seconds: 2, db: -60)
        room.withUnsafeBufferPointer { a.process($0.baseAddress!, count: $0.count, sampleRate: 16_000) }
        XCTAssertGreaterThan(a.silenceSeconds, 1.5)
        let onset = (0..<240).map { 0.1 * sinf(2 * .pi * 150 * Float($0) / 16_000) }
        onset.withUnsafeBufferPointer { a.process($0.baseAddress!, count: $0.count, sampleRate: 16_000) }
        XCTAssertEqual(a.silenceSeconds, 0)
    }

    func testTheMarkSurvivesTheManifestAndTheTranscript() throws {
        let mark = MicSwitchMark(atSessionSeconds: 62.5, microphone: "Studio Mic")
        let event = MeetingManifestEvent.micSwitched(mark)
        XCTAssertEqual(try JSONDecoder().decode(MeetingManifestEvent.self, from: JSONEncoder().encode(event)), event)
        var d = MeetingTranscriptDocument(id: "d", title: "", createdAt: "")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(d), as: UTF8.self).contains("micSwitches"))
        d.micSwitches = [mark]
        XCTAssertEqual(try JSONDecoder().decode(MeetingTranscriptDocument.self, from: JSONEncoder().encode(d)).micSwitches, [mark])
    }
}
