import XCTest

@testable import yap_helper

final class DictationCraftTests: XCTestCase {
    private func process(_ text: String, app: String? = "com.t3tools.t3code") -> String {
        Dictation.process(from: text, format: true, useFDT: false, screen: nil, inlineCode: false, bundleIdentifier: app).text
    }

    // MARK: - Hesitations

    func testFillersAndFalseStartsGoWithoutAModel() {
        for (said, wanted) in [
            ("build 12 is already like ready", "Build 12 is already ready"),
            ("And m get me the logs", "And get me the logs"),
            ("and uh... get me the logs", "And get me the logs"),
            ("um, open the file", "Open the file"),
            ("I— I want the logs", "I want the logs"),
            ("I - I want the logs", "I want the logs"),
            ("The— the build is broken", "The build is broken"),
            ("th- the build is broken", "The build is broken"),
            ("The build is, you know, broken", "The build is broken"),
            ("You know, the build is broken", "The build is broken"),
        ] {
            XCTAssertEqual(process(said), wanted, said)
        }
    }

    func testMeaningAndCodeAreLeftAlone() {
        for text in [
            "It works like a charm", "It looks like rain", "Something like that", "Use a hook like useEffect here",
            "Check files like main.swift first", "Run if x == nil then return", "Run git push --force-with-lease origin main",
            "Do you know the answer", "Open src/um/data.txt", "Rename user_id to userId", "Set x-axis and y-axis labels",
            "Re-render the view", "Use git—github is down",
        ] {
            XCTAssertEqual(HesitationCleaner.clean(text), text)
            XCTAssertEqual(process(text), text)
        }
        XCTAssertEqual(HesitationCleaner.clean("Then swap x and m get both"), "Then swap x and m get both")
        XCTAssertEqual(HesitationCleaner.clean("type \"uh... no\" there"), "type \"uh... no\" there")
    }

    /// "Like" that compares two things stays, whatever comes between it and its verb.
    func testComparisonsKeepTheirLike() {
        for text in [
            "I was almost like him", "She is just like her sister", "It feels like rain", "It was like him to say so",
            "He is nothing like me", "It is kind of like magic", "It's sort of like a queue", "They were more like friends",
            "It is almost like working from home", "It's just like before", "It is already like summer here",
            "The new one is a lot like the old one", "This smells almost like coffee", "They acted just like them",
            "He runs just like his dad", "Just like her sister, she left early", "I just like the design",
            "It is almost like broken glass", "Developers like me use it", "We need engineers like you", "It was so like her", "That is very like him",
            "What is it like when it rains", "I was like, wait what happened",
        ] {
            XCTAssertEqual(HesitationCleaner.clean(text), text)
            XCTAssertEqual(process(text), text)
        }
    }

    func testALikeThatOnlyFillsTimeGoes() {
        for (said, wanted) in [
            ("I was like, um, wait", "I was, wait"),
            ("I was like um not sure", "I was not sure"),
            ("It is like, like a dream", "It is like a dream"),
            ("The build is like ready", "The build is ready"),
            ("The build is already like done, ship it", "The build is already done, ship it"),
            ("The fix is, like, ready now", "The fix is, ready now"),
            ("The app is like working again", "The app is working again"),
            ("It is like really slow", "It is really slow"),
            ("There is like a bug", "There is a bug"),
            ("There are like five files", "There are five files"),
            ("It was like 20 minutes", "It was 20 minutes"),
            ("Can you just like open the file", "Can you just open the file"),
        ] {
            XCTAssertEqual(process(said), wanted, said)
        }
    }

    func testCleaningIsFast() {
        let text = String(repeating: "and uh... get me the build, you know, it is already like ready. ", count: 5)
        _ = HesitationCleaner.clean(text)
        // Best of many: a loaded Mac makes any single run slow.
        let best = (0..<200).map { _ -> Double in
            let start = DispatchTime.now().uptimeNanoseconds
            _ = HesitationCleaner.clean(text)
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }.min()!
        XCTAssertLessThan(best, 1)
    }

    // MARK: - First word

    func testNothingShowsBeforeARealWord() {
        var gate = FirstWordGate()
        for noise in ["", "...", "Um", "uh, um...", "mm", "th"] { XCTAssertFalse(gate.admit(noise), noise) }
        XCTAssertTrue(gate.admit("Um, open"))
        XCTAssertTrue(gate.admit("um"), "open for the rest of the take")
        for word in ["I", "a", "42", "PR"] { XCTAssertTrue(FirstWordGate.containsWord(word), word) }
    }

    // MARK: - Leading silence

    private let rate = 16_000.0
    private func tone(_ seconds: Double, _ amplitude: Float) -> [Float] {
        (0..<Int(seconds * rate)).map { amplitude * sinf(Float($0) * 2 * .pi * 200 / Float(rate)) }
    }

    func testLeadingSilenceIsTrimmedToThePreRoll() {
        for lead in [0.40, 0.85, 3.0] {
            let audio = tone(lead, 0.0008) + tone(1, 0.1)
            let trimmed = SpeechOnset.trimmingLead(audio)
            let removed = Double(audio.count - trimmed.count) / rate
            XCTAssertEqual(removed, lead - SpeechOnset.preRollSeconds, accuracy: 0.03)
            XCTAssertEqual(Array(audio.suffix(trimmed.count)), trimmed, "only the front goes")
        }
    }

    func testTheFirstWordIsNeverClipped() {
        let immediate = tone(0.5, 0.1) + tone(0.5, 0.0008) + tone(0.5, 0.1)
        XCTAssertEqual(SpeechOnset.trimmingLead(immediate), immediate)
        let softStart = tone(0.3, 0.006) + tone(0.4, 0.0008) + tone(0.5, 0.2)
        XCTAssertEqual(SpeechOnset.trimmingLead(softStart), softStart, "a soft first word is still the first word")
        let silence = tone(2, 0.0008)
        XCTAssertEqual(SpeechOnset.trimmingLead(silence), silence, "no speech found: the recognizer decides")
    }

    func testTrimmingIsTheSameForAPauseAndTheWholeTake() {
        let audio = tone(0.85, 0.0008) + tone(1, 0.1) + tone(0.5, 0.0008) + tone(1, 0.2)
        let early = Array(audio.prefix(Int(2.0 * rate)))
        XCTAssertEqual(early.count - SpeechOnset.trimmingLead(early).count, audio.count - SpeechOnset.trimmingLead(audio).count)
    }

    func testStreamingPreRollDropsOnlySilenceBeforeSpeech() {
        let audio = tone(0.85, 0.0008) + tone(0.5, 0.1)
        var gate = StreamingPreRoll()
        var fed: [Float] = []
        for start in stride(from: 0, to: audio.count, by: 341) {
            let chunk = Array(audio[start..<min(audio.count, start + 341)])
            for out in gate.feed(chunk, sampleRate: rate) { fed += out.samples }
            XCTAssertLessThanOrEqual(gate.heldCount, Int(rate * StreamingPreRoll.capacitySeconds))
        }
        XCTAssertTrue(gate.isOpen)
        XCTAssertEqual(fed, Array(audio.suffix(fed.count)))
        XCTAssertEqual(Double(audio.count - fed.count) / rate, 0.55, accuracy: 0.03)
    }

    func testStreamingPreRollLosesNothingWhenItIsUnsure() {
        let audio = tone(2, 0.0008)
        var gate = StreamingPreRoll()
        var fed: [Float] = []
        for start in stride(from: 0, to: audio.count, by: 320) {
            for out in gate.feed(Array(audio[start..<(start + 320)]), sampleRate: rate) { fed += out.samples }
        }
        XCTAssertEqual(fed, audio)
        var short = StreamingPreRoll()
        XCTAssertTrue(short.feed(Array(audio.prefix(3200)), sampleRate: rate).isEmpty)
        XCTAssertEqual(short.finish().flatMap(\.samples), Array(audio.prefix(3200)))
        XCTAssertTrue(short.finish().isEmpty)
    }

    // MARK: - Pause cadence

    private final class Lock: @unchecked Sendable { var on = false }

    func testOnlyPausesBetweenSpeechAreMeasured() {
        var tracker = MidThoughtPauseTracker()
        var pauses: [TimeInterval] = []
        for (seconds, level) in [(1.0, 0.001), (0.5, 0.1), (0.86, 0.001), (0.5, 0.1), (3.0, 0.001)] as [(Double, Float)] {
            for _ in 0..<Int((seconds / 0.02).rounded()) {
                if let pause = tracker.feed(rms: level, seconds: 0.02) { pauses.append(pause) }
            }
        }
        XCTAssertEqual(pauses.count, 1)
        XCTAssertEqual(pauses.first ?? 0, 0.86, accuracy: 0.03)
    }

    func testCadenceLearnsAndStaysInBounds() {
        let cadence = PauseCadence(url: nil)
        XCTAssertEqual(cadence.threshold(spokenSeconds: 10), PauseCadence.initial)
        XCTAssertGreaterThan(cadence.threshold(spokenSeconds: 1), 0.85)
        for _ in 0..<10 { cadence.record(0.85) }
        XCTAssertEqual(cadence.threshold(spokenSeconds: 10), 0.85 * 1.15, accuracy: 0.001)
        for _ in 0..<70 { cadence.record(0.3) }
        XCTAssertEqual(cadence.sampleCount, PauseCadence.capacity)
        XCTAssertEqual(cadence.threshold(spokenSeconds: 10), 0.7)
        for _ in 0..<70 { cadence.record(5) }
        XCTAssertEqual(cadence.threshold(spokenSeconds: 10), 2.8)
        XCTAssertEqual(cadence.threshold(spokenSeconds: 1), PauseCadence.shortUtteranceLimit, "short takes stay crisp")
        for bad in [0.05, 60, .nan, .infinity] { cadence.reset(); cadence.record(bad); XCTAssertEqual(cadence.sampleCount, 0) }
    }

    func testCadencePersistsOnlyWhileUnlockedAndResets() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("cadence.json")
        let lock = Lock()
        let cadence = PauseCadence(url: url, isLocked: { lock.on })
        lock.on = true
        cadence.record(1); cadence.save(); cadence.waitUntilIdle()
        XCTAssertEqual(cadence.sampleCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        lock.on = false
        cadence.record(1); cadence.save(); cadence.waitUntilIdle()
        XCTAssertEqual(PauseCadence(url: url).sampleCount, 1)
        cadence.reset(); cadence.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testEveryPrivateStateLocksLearning() {
        XCTAssertFalse(DictationLearningLock.isLocked(vaultOn: false, privacyMuted: false, sessionUnlocked: true, secureInput: false))
        XCTAssertTrue(DictationLearningLock.isLocked(vaultOn: true, privacyMuted: false, sessionUnlocked: true, secureInput: false))
        XCTAssertTrue(DictationLearningLock.isLocked(vaultOn: false, privacyMuted: true, sessionUnlocked: true, secureInput: false))
        XCTAssertTrue(DictationLearningLock.isLocked(vaultOn: false, privacyMuted: false, sessionUnlocked: false, secureInput: false))
        XCTAssertTrue(DictationLearningLock.isLocked(vaultOn: false, privacyMuted: false, sessionUnlocked: true, secureInput: true))
    }

    func testTheGateAsksAfreshEveryTime() {
        final class State: @unchecked Sendable { var vault = false, muted = false, unlocked = true, secure = false }
        let state = State()
        let gate = DictationLearningGate(
            vaultOn: { state.vault }, privacyMuted: { state.muted }, sessionUnlocked: { state.unlocked }, secureInput: { state.secure })
        XCTAssertFalse(gate.isLocked)
        for (on, off) in [
            ({ state.vault = true }, { state.vault = false }), ({ state.muted = true }, { state.muted = false }),
            ({ state.unlocked = false }, { state.unlocked = true }), ({ state.secure = true }, { state.secure = false }),
        ] {
            on()
            XCTAssertTrue(gate.isLocked)
            off()
            XCTAssertFalse(gate.isLocked)
        }
    }

    func testPrivacyMuteLocksLearningTheMomentItIsAskedFor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: .init(
                meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
                loopsURL: root.appendingPathComponent("loops.json")))
        let gate = DictationLearningGate(
            vaultOn: { false }, privacyMuted: { controller.isPrivacyMutedOrAboutToBe }, sessionUnlocked: { true }, secureInput: { false })
        let bench = BenchVocabularyEngine(url: nil, isLocked: { gate.isLocked })
        XCTAssertEqual(bench.prime { BenchContext(selection: "Supabase") }, ["Supabase"])

        // Muted while the selection is being read: no waiting for the microphone to close first.
        let words = bench.prime {
            controller.setPrivacyMuted(true)
            return BenchContext(selection: "Kubernetes")
        }
        XCTAssertEqual(words, [])
        XCTAssertTrue(gate.isLocked)
        var looked = false
        XCTAssertEqual(bench.prime { looked = true; return BenchContext(selection: "Kubernetes") }, [])
        XCTAssertFalse(looked, "nothing is read while locked")

        _ = controller.listeningNow()
        XCTAssertTrue(controller.snapshot.isPrivacyMuted)
        XCTAssertTrue(gate.isLocked, "no gap between asked for and done")
        controller.setPrivacyMuted(false)
        _ = controller.listeningNow()
        XCTAssertFalse(gate.isLocked)
        bench.noteDelivered("Kubernetes")
        bench.noteDelivered("Kubernetes")
        XCTAssertEqual(bench.keptTerms, [])
    }

    // MARK: - Literal wording

    func testCodingAppsAreTechnical() {
        for app in [
            "com.t3tools.t3code", "com.t3tools.t3code.preview", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode",
            "com.apple.dt.Xcode", "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
            "dev.warp.Warp-Stable", "com.jetbrains.intellij",
        ] { XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: app), .technical, app) }
        XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: "com.apple.mail"), .email)
    }

    func testInstructionsAreNeitherSoftenedNorRespelled() {
        func violation(_ input: String, _ output: String) -> String? { LiteralCodeGuard.violation(input: input, output: output) }
        XCTAssertEqual(violation("Run the tests", "Please run the tests."), "literal_softened")
        XCTAssertEqual(violation("Run the tests", "Could you run the tests?"), "literal_softened")
        XCTAssertEqual(violation("Run the tests now", "Now, kindly run the tests."), "literal_softened")
        XCTAssertEqual(violation("Rename user_id to userId", "Rename user_id to userid."), "literal_token")
        XCTAssertEqual(violation("Run git push --force", "Run git push -force."), "literal_token")
        XCTAssertEqual(violation("Check if x == nil", "Check if x = nil."), "literal_token")
        XCTAssertEqual(violation("Open Transcriber.swift", "Open transcriber.swift."), "literal_token")
        XCTAssertNil(violation("run git push --force on Transcriber.swift", "Run git push --force on `Transcriber.swift`."))
        XCTAssertNil(violation("please run the tests", "Please run the tests."))
    }

    func testExactTokensKeepTheirOrder() {
        func violation(_ input: String, _ output: String) -> String? { LiteralCodeGuard.violation(input: input, output: output) }
        for (said, swapped) in [
            ("Rename fooBar to bazQux in this file", "Rename bazQux to fooBar in this file."),
            ("Move src/a.swift to lib/b.swift", "Move lib/b.swift to src/a.swift."),
            ("Replace --soft with --hard", "Replace --hard with --soft."),
            ("Copy main.swift over App.swift", "Copy App.swift over main.swift."),
            ("Rename fooBar to bazQux", "Rename bazQux to fooBar to bazQux."),
            ("Rename fooBar to bazQux", "Rename fooBar to bazQux to fooBar."),
            ("Change the port from 8080 to 3000", "Change the port from 3000 to 8080."),
        ] {
            XCTAssertEqual(violation(said, swapped), "literal_token", swapped)
        }
        let said = "Rename fooBar to bazQux in this file"
        XCTAssertEqual(
            DictationRewriter.guarded(response: "Rename bazQux to fooBar in this file.", for: said, literal: true).text, said)
        XCTAssertNil(violation(said, "Rename `fooBar` to `bazQux` in this file."))
        XCTAssertNil(violation("change the port from 8080 to 3000 in the api", "Change the port from 8080 to 3000 in the API."))
    }

    func testTheGuardAppliesToTechnicalAppsOnly() {
        let (said, softened) = ("Run all of the unit tests again", "Run all of the unit tests again, if possible.")
        XCTAssertEqual(DictationRewriter.guarded(response: softened, for: said, literal: true).text, said)
        let clean = "Run all of the unit tests again."
        XCTAssertEqual(DictationRewriter.guarded(response: clean, for: said, literal: true).text, clean)
    }
}
