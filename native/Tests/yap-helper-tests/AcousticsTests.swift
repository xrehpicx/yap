import AVFoundation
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
        (0..<max(a.count, b.count)).map { ($0 < a.count ? a[$0] : 0) + ($0 < b.count ? b[$0] : 0) }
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
        let music = Synth.music(seconds: Double(speech.count) / 16_000, db: -35)
        for db in [-30, -50] as [Float] {
            let over = Synth.mix(Synth.at(db, speech), Synth.at(db - 5, music))
            XCTAssertEqual(MusicSuppressor.seconds(MusicSuppressor.musicOnlyRanges(in: over, classifier: detector)), 0)
        }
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
        ]
        XCTAssertEqual(
            MeetingFinalizer.droppingSilencedWords(words, audio: audio, options: options).map(\.text), ["kept", "edge"])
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

    func testIsRememberedBetweenLaunches() throws {
        let suite = "yap.voice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let t = learned(-36)
        PersonalVoiceFloorStore.save(t, .meeting, to: defaults)
        XCTAssertEqual(PersonalVoiceFloorStore.load(.meeting, from: defaults).typicalDB, t.typicalDB, accuracy: 0.01)
        XCTAssertEqual(PersonalVoiceFloorStore.load(.dictation, from: defaults), PersonalVoiceFloorTracker())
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
        lazy var mover = MeetingAutoMic(
            readDevices: { [unowned self] in (devices, defaultID) },
            selectMic: { [unowned self] in selected.append($0) },
            onSwitched: { [unowned self] in switched.append($0) })
        init(_ devices: [MicDevice], defaultID: UInt32) {
            self.devices = devices
            self.defaultID = defaultID
        }
        func hear(_ x: [Float], until stop: () -> Bool = { false }) -> Int {
            var o = 0
            while o < x.count, !stop() {
                mover.ingest(Array(x[o..<min(x.count, o + 640)]))
                mover.waitUntilIdleForTesting()
                o += 640
            }
            return min(o, x.count)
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
        XCTAssertEqual(rig.switched, [], "nothing is marked until the microphone has opened")
        rig.mover.microphoneOpened(studio.id)
        rig.mover.waitUntilIdleForTesting()
        XCTAssertEqual(rig.switched, [studio])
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
