import XCTest
@testable import yap_helper

private final class FixtureField: MakimaTarget, @unchecked Sendable {
    static func == (lhs: FixtureField, rhs: FixtureField) -> Bool { lhs === rhs }
    var value: String? = ""
    var appLaunchOnly = false
    var button: Int? = 1
    var valueReads = 0
    var inserted = [String]()
    var presses = [Int]()
    var insertWorks = true
    var pressWorks = true
    var onButtonLookup: (() -> Void)?
    var narration: @MainActor () async -> String? = { nil }

    func editorValue() -> String? { valueReads += 1; return value }
    func insert(_ body: String) -> Bool {
        guard insertWorks else { return false }
        inserted.append(body)
        value = body
        return true
    }
    func sendButton() -> Int? { onButtonLookup?(); return button }
    func press(_ button: Int) -> Bool {
        presses.append(button)
        return pressWorks
    }
    func visibleNarration() async -> String? { await narration() }
}

private final class FixtureSpeaker: MakimaPlayback {
    var playbackID: UInt64?
    var spoken = [String]()
    var stops = 0
    func readPrivately(_ text: String) {
        spoken.append(text)
        playbackID = UInt64(spoken.count)
    }
    func stopReading() {
        stops += 1
        playbackID = nil
    }
}

@MainActor private final class AssistantFixture {
    let field = FixtureField()
    let speaker = FixtureSpeaker()
    var focus: FixtureField?
    var now: TimeInterval = 10
    var canRead = true
    var allowSend = true
    var responses = [String]()
    var recognized = [[Float]]()
    var transcript: String?
    var onset: TimeInterval?
    var recognition: (() async -> String?)?
    lazy var assistant = MakimaCoordinator<FixtureField>(
        speaker: speaker, allowSend: allowSend, focus: { [unowned self] in focus },
        transcribe: { [unowned self] pcm in
            recognized.append(pcm)
            let text: String?
            if let recognition { text = await recognition() } else { text = transcript }
            return text.map { .init(text: $0, singleWordStart: onset) }
        }, canRead: { [unowned self] in canRead }, notify: { [unowned self] in responses.append($0) },
        clock: { [unowned self] in now })

    init() { focus = field }

    func chunk(_ speech: Bool, level: Float = 0.04, blocked: Bool = false,
               suppressed: Bool = false, age: Double = 0) {
        now += 0.256
        assistant.ingest(Array(repeating: speech ? level : 0, count: 4096), speech: speech,
                         blocked: blocked, suppressed: suppressed, captured: now - age)
    }

    @discardableResult
    func begin(_ words: String, suppressed: Bool = false, age: Double = 0) -> Task<Void, Never>? {
        transcript = words
        for speech in [true, true, true, false, false] { chunk(speech, suppressed: suppressed, age: age) }
        return assistant.operation
    }

    func say(_ words: String, suppressed: Bool = false) async {
        await begin(words, suppressed: suppressed)?.value
    }

    func arm() async {
        await say("Hey Makima, dictate Please send message.")
        await say("Hey Makima, send message.")
    }
}

final class MakimaAssistantTests: XCTestCase {
    @MainActor func testNearSpeechThroughDraftAndOneExplicitConfirmation() async {
        let f = AssistantFixture()
        await f.arm()
        XCTAssertEqual(f.field.inserted, ["Please send message."])
        XCTAssertTrue(f.field.presses.isEmpty)
        XCTAssertEqual(f.responses.count, 2)
        XCTAssertTrue(f.responses[1].contains("confirm send"))
        await f.say("Hey Makima, confirm send.")
        await f.say("Hey Makima, confirm send.")
        XCTAssertEqual(f.field.presses, [1])
        XCTAssertEqual(f.recognized.map(\.count), Array(repeating: 5 * 4096, count: 4))
        XCTAssertTrue(f.speaker.spoken.isEmpty)
    }

    @MainActor func testSendRequiresTheSameDraftButtonFocusAndPermission() async {
        for scenario in ["off", "missing", "changed", "focus", "lock", "edit", "cancel", "expiry",
                         "blocked", "suppressed", "late", "failed insert", "no prompt", "unknown"] {
            let f = AssistantFixture()
            f.allowSend = scenario != "off"
            f.field.insertWorks = scenario != "failed insert"
            if scenario == "missing" { f.field.button = nil }
            await f.say("Hey Makima dictate Hello")
            if scenario != "no prompt" { await f.say("Hey Makima send message") }
            switch scenario {
            case "missing": f.field.button = 1
            case "changed": f.field.button = 2
            case "focus": f.focus = FixtureField()
            case "lock": f.focus = nil
            case "edit": f.field.value = "Hello!"
            case "cancel": await f.say("Hey Makima cancel")
            case "expiry": f.now += 8
            case "blocked": f.chunk(false, blocked: true)
            case "suppressed": f.chunk(false, suppressed: true)
            case "late": f.chunk(true, age: 1)
            case "unknown": await f.say("confirm send")
            default: break
            }
            f.now += 1
            await f.say("Hey Makima confirm send")
            XCTAssertTrue(f.field.presses.isEmpty, scenario)
            XCTAssertTrue(f.focus?.presses.isEmpty ?? true, scenario)
        }
    }

    @MainActor func testQueuedSpeechCannotRequestOrConfirmSend() async {
        for confirm in [false, true] {
            for age in [0.02, 0.4] {
                let f = AssistantFixture()
                await f.say("Hey Makima dictate Hello")
                if confirm { await f.say("Hey Makima send message") }
                // The first chunk overlaps or precedes the prompt, but its age
                // alone would still pass the ordinary 750 ms freshness check.
                await f.begin(confirm ? "Hey Makima confirm send" : "Hey Makima send message", age: age)?.value
                f.now += 1.1
                await f.say("Hey Makima confirm send")
                XCTAssertEqual(f.responses.count, confirm ? 2 : 1)
                XCTAssertTrue(f.field.presses.isEmpty)
            }
        }
        let f = AssistantFixture()
        await f.arm()
        f.chunk(false, age: 0.1)
        await f.say("Hey Makima confirm send")
        XCTAssertEqual(f.field.presses, [1])
        XCTAssertEqual(f.recognized.last?.count, 5 * 4096)
    }

    @MainActor func testUnarmedSendDoesNotReadTheFocusedField() async {
        for enabled in [false, true] {
            let f = AssistantFixture()
            f.allowSend = enabled
            f.field.value = "Existing draft"
            await f.say("Hey Makima send message")
            f.now += 1.1
            await f.say("Hey Makima confirm send")
            XCTAssertEqual(f.field.valueReads, 0)
            XCTAssertTrue(f.field.presses.isEmpty)
        }
    }

    @MainActor func testExpiredWhileCheckingButtonCannotPromptOrSubmit() async {
        for confirm in [false, true] {
            let f = AssistantFixture()
            await f.say("Hey Makima dictate Hello")
            if confirm { await f.say("Hey Makima send message") }
            f.field.onButtonLookup = { [unowned f] in f.now += confirm ? 8 : 30 }
            await f.say(confirm ? "Hey Makima confirm send" : "Hey Makima send message")
            XCTAssertEqual(f.responses.count, confirm ? 2 : 1)
            XCTAssertTrue(f.field.presses.isEmpty)
        }
    }

    @MainActor func testRejectsStaleInterruptedAndQuietTakesBeforeRecognition() async {
        for scenario in ["locked", "quiet", "gap", "old", "future", "blocked", "suppressed", "focus"] {
            let f = AssistantFixture()
            f.transcript = "Hey Makima dictate unsafe"
            if scenario == "locked" { f.focus = nil }
            for i in 0..<5 {
                if i == 1, scenario == "focus" { f.focus = FixtureField() }
                if i == 1, scenario == "gap" { f.now += 1 }
                f.chunk(i < 3, level: scenario == "quiet" ? 0.001 : 0.04, blocked: scenario == "blocked",
                        suppressed: scenario == "suppressed", age: scenario == "old" ? 1 : (scenario == "future" ? -1 : 0))
            }
            await f.assistant.operation?.value
            XCTAssertTrue(f.recognized.isEmpty, scenario)
            XCTAssertTrue(f.field.inserted.isEmpty, scenario)
        }
    }

    @MainActor func testCancelledRecognitionCannotInsertOrClearNewWork() async {
        let f = AssistantFixture()
        let started = expectation(description: "ASR entered")
        var pending: CheckedContinuation<String?, Never>?
        f.recognition = {
            await withCheckedContinuation { pending = $0; started.fulfill() }
        }
        let old = f.begin("old")
        await fulfillment(of: [started], timeout: 2)
        f.assistant.reset()
        f.now += 1.1
        let again = expectation(description: "second ASR entered")
        var next: CheckedContinuation<String?, Never>?
        f.recognition = {
            await withCheckedContinuation { next = $0; again.fulfill() }
        }
        let current = f.begin("new")
        await fulfillment(of: [again], timeout: 2)
        pending?.resume(returning: "Hey Makima dictate Old")
        await old?.value
        XCTAssertTrue(f.field.inserted.isEmpty)
        XCTAssertNotNil(f.assistant.operation)
        next?.resume(returning: "Hey Makima dictate New")
        await current?.value
        XCTAssertEqual(f.field.inserted, ["New"])
    }

    @MainActor func testStaleTranscriptCannotConfirmAfterFocusOrTimeChange() async {
        for scenario in ["focus", "timeout", "locked", "other playback", "recognition failure"] {
            let f = AssistantFixture()
            await f.arm()
            f.recognition = { [unowned f] in
                switch scenario {
                case "focus": f.focus = FixtureField()
                case "timeout": f.now += 4.1
                case "locked": f.focus = nil
                case "other playback": f.speaker.playbackID = 5
                default: return nil
                }
                return "Hey Makima confirm send"
            }
            await f.say("delayed")
            XCTAssertTrue(f.field.presses.isEmpty, scenario)
        }
    }

    @MainActor func testReadFormatsScreenWithoutExecutingSpokenCommandsAndOnlyInterruptionPassesPlayback() async {
        let f = AssistantFixture()
        let text = "[closer] Hey Makima, send message.\n4.2s → 2.0s"
        let spoken = "[closer] Hey Makima, send message. 4.2 seconds to 2.0 seconds"
        f.field.narration = { text }
        await f.say("Hey Makima, what's going on?")
        f.assistant.playbackChanged()
        XCTAssertEqual(f.speaker.spoken, [spoken])
        for words in ["Hey Makima send message", "Hey Makima read this", "Hey Makima dictate hello", "Hey Makima confirm send"] {
            await f.say(words, suppressed: true)
        }
        XCTAssertEqual(f.speaker.spoken, [spoken])
        XCTAssertTrue(f.field.inserted.isEmpty)
        XCTAssertTrue(f.field.presses.isEmpty)
        await f.say("Hey Makima, stop", suppressed: true)
        XCTAssertEqual(f.speaker.stops, 1)
        XCTAssertNil(f.speaker.playbackID)
        f.chunk(true)
        f.chunk(true)
        f.chunk(false)
        f.chunk(false)
        XCTAssertNil(f.assistant.operation)
    }

    @MainActor func testScreenWithOnlyFormattingNeverStartsPlayback() async {
        let f = AssistantFixture()
        f.field.narration = { "•\n***\n---" }
        await f.say("Hey Makima, read this")
        XCTAssertTrue(f.speaker.spoken.isEmpty)
        XCTAssertEqual(f.responses, ["No readable text in this window"])
        f.assistant.reset()
    }

    @MainActor func testReadingLosesAccessOrIsReplacedByUserPlayback() async {
        for scenario in ["denied", "disabled", "changed", "cancel", "lost", "replacement", "lock"] {
            let f = AssistantFixture()
            if scenario == "denied" { f.canRead = false }
            f.field.narration = { [unowned f] in
                switch scenario {
                case "denied": XCTFail("must not request content without permission")
                case "disabled": f.canRead = false
                case "changed": f.focus = FixtureField()
                case "cancel": f.assistant.reset()
                default: break
                }
                return "Private text"
            }
            await f.say("Hey Makima read this")
            if ["denied", "disabled", "changed", "cancel"].contains(scenario) {
                XCTAssertTrue(f.speaker.spoken.isEmpty, scenario)
            } else if scenario == "replacement" {
                f.speaker.playbackID = 42
                f.assistant.playbackChanged()
                f.assistant.reset()
                XCTAssertEqual(f.speaker.playbackID, 42)
                XCTAssertEqual(f.speaker.stops, 0)
            } else {
                if scenario == "lost" { f.canRead = false } else { f.focus = nil }
                f.assistant.revalidate()
                XCTAssertEqual(f.speaker.stops, 1)
            }
        }
    }
}

final class MakimaAmbientTests: XCTestCase {
    func testHardwareFreeMicCallbackDropsSystemSpeechAndResetsOnMute() throws {
        let tmp = FileManager.default.temporaryDirectory
        XCTAssertTrue(AmbientAgentContextBridge.recentMarkdownURL.path.hasPrefix(tmp.path + "/"))
        let root = tmp.appendingPathComponent("makima-ambient-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = AmbientRecordingController(hardwareEnabled: false, storage: .init(
            meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
            loopsURL: root.appendingPathComponent("loops.json")))
        var config = Config()
        config.ambientEnabled = true
        config.paused = false
        config.ambientRoomAlerts = false
        config.ambientAgentContext = false
        config.ambientExtractOpenLoops = false
        let chunk = [Float](repeating: 0.02, count: 4096)
        var calls = [(Int, Bool, Bool, TimeInterval)]()
        var resets = 0
        controller.onAssistantMic = { pcm, _, blocked, suppressed, captured in
            calls.append((pcm.count, blocked, suppressed, captured))
        }
        controller.onAssistantReset = { resets += 1 }
        controller.ingestLiveChunksForTesting([(chunk, false)]) // off
        controller.applyConfig(config)
        controller.ingestLiveChunksForTesting([(chunk, false), (chunk, false)], batchEnd: 10)
        controller.ingestLiveChunksForTesting([(chunk, false)], dictationActive: true, batchEnd: 11)
        controller.ingestLiveChunksForTesting([(chunk, false)], systemSpeech: true, batchEnd: 12)
        controller.setPrivacyMuted(true)
        controller.ingestLiveChunksForTesting([(chunk, false)], batchEnd: 13)
        controller.stop() // serializes after the synthetic input, with hardware disabled
        XCTAssertEqual(calls.map { $0.0 }, [4096, 4096, 4096, 0])
        XCTAssertEqual(calls.map { $0.1 }, [false, false, false, true])
        XCTAssertEqual(calls.map { $0.2 }, [false, false, true, false])
        XCTAssertEqual(calls.map { $0.3 }, [9.744, 10, 11, 12])
        XCTAssertEqual(resets, 2)
    }
}

extension MakimaAssistantTests {
    @MainActor func testCustomCommandRevalidatesAndRespectsSendAndPlayback() async throws {
        let calendar = try MakimaTrigger(phrase: "open calendar", mode: .semantic,
                                       action: .app, value: "Calendar").hook(id: "cal")
        for scenario in ["normal", "reset", "pending", "playing", "blocked", "changed", "focus", "stale",
                         "dictation", "prefixed", "embedded"] {
            let f = AssistantFixture()
            var runs = [String]()
            var permit: MakimaRunPermit?
            var reads = 0
            f.assistant.customCommands = {
                reads += 1
                return scenario == "changed" && reads > 1 ? [] : [calendar]
            }
            f.assistant.runCommand = { hook, rules, token in
                XCTAssertEqual(rules, [calendar])
                runs.append(hook.id)
                permit = token
            }
            var spoken = "Launch calendar."
            switch scenario {
            case "pending": await f.arm()
            case "playing":
                f.field.narration = { "A short reply" }
                await f.say("Hey Makima read this")
            case "blocked": f.chunk(true, blocked: true)
            case "focus": f.recognition = { [unowned f] in f.focus = FixtureField(); return f.transcript }
            case "stale": f.recognition = { [unowned f] in f.now += 5; return f.transcript }
            case "dictation": spoken = "Hey Makima dictate launch calendar."
            case "prefixed": spoken = "Hey Makeema, launch calendar."
            case "embedded": spoken = "Launch calendar and close mail."
            default: break
            }
            await f.say(spoken)
            if scenario == "reset" { f.assistant.reset() }
            if ["normal", "reset", "prefixed"].contains(scenario) {
                XCTAssertEqual(runs, ["cal"], scenario)
                XCTAssertEqual(permit?.consume(), scenario != "reset", scenario)
                XCTAssertEqual(permit?.consume(), false)
            } else {
                XCTAssertTrue(runs.isEmpty, scenario)
            }
            if scenario == "dictation" { XCTAssertEqual(f.field.inserted, ["launch calendar."]) }
            XCTAssertTrue(f.field.presses.isEmpty)
        }
    }
}

extension MakimaAssistantTests {
    @MainActor func testQuietTakesAndYapWindowCanOnlyOpenAnExactApp() async throws {
        let app = try MakimaTrigger(phrase: "T3", action: .app, value: "T3 Code (Nightly)").hook(id: "editor")
        let shell = try MakimaTrigger(phrase: "test script", action: .shell, value: "true").hook(id: "shell")
        let cal = try MakimaTrigger(phrase: "open Calendar", mode: .semantic, action: .app, value: "Calendar").hook(id: "cal")
        for inYap in [true, false] {
            for words in ["T three.", "test script", "Hey Makima dictate hello", "Launch calendar"] {
                let f = AssistantFixture()
                f.field.appLaunchOnly = inYap
                f.assistant.customCommands = { [app, shell, cal] }
                var actions = [String]()
                f.assistant.runCommand = { hook, _, _ in actions.append(hook.id) }
                f.transcript = words
                for _ in 0..<8 { f.chunk(false) }
                for _ in 0..<2 { f.chunk(true, level: inYap ? 0.04 : 0.007) }
                f.chunk(false)
                f.chunk(false)
                await f.assistant.operation?.value
                XCTAssertEqual(actions, words == "T three." ? ["editor"] : [])
                XCTAssertTrue(f.field.inserted.isEmpty)
                XCTAssertTrue(f.field.presses.isEmpty)
                f.assistant.reset()
            }
        }
    }
}

extension MakimaAssistantTests {
    @MainActor func testSingleSyllableOnlyRunsAnExactOneWordAppLauncher() async throws {
        let launch = try MakimaTrigger(phrase: "code", action: .app, value: "Editor").hook(id: "editor")
        let shortcut = try MakimaTrigger(phrase: "work", action: .shortcut, value: "Work").hook(id: "shortcut")
        let shell = try MakimaTrigger(phrase: "deploy", action: .shell, value: "true").hook(id: "shell")
        let wake = try MakimaTrigger(phrase: "browse", requiresWake: true, action: .app, value: "Safari").hook(id: "wake")
        let calendar = try MakimaTrigger(phrase: "open calendar", mode: .semantic, action: .app, value: "Calendar")
            .hook(id: "calendar")
        for words in ["Code.", "work", "deploy", "Hey Makima browse", "Hey Makima dictate hello",
                      "launch calendar", "open calendar", "Hey Makima code", "code review"] {
            let f = AssistantFixture()
            f.assistant.customCommands = { [launch, shortcut, shell, wake, calendar] }
            var actions = [String]()
            f.assistant.runCommand = { hook, _, _ in actions.append(hook.id) }
            f.transcript = words
            f.chunk(false)
            f.chunk(true)
            f.chunk(false)
            f.chunk(false)
            await f.assistant.operation?.value
            XCTAssertEqual(f.recognized.count, 1)
            XCTAssertEqual(actions, words == "Code." ? ["editor"] : [], words)
            XCTAssertTrue(f.field.inserted.isEmpty)
            XCTAssertTrue(f.field.presses.isEmpty)
            f.assistant.reset()
        }
    }

    @MainActor func testShortSpeechSkipsDecodingWithoutEligibleAppLauncher() async throws {
        let f = AssistantFixture()
        let other = try MakimaTrigger(phrase: "work", action: .shortcut, value: "Work").hook(id: "shortcut")
        f.assistant.customCommands = { [other] }
        f.chunk(true)
        f.chunk(false)
        f.chunk(false)
        XCTAssertNil(f.assistant.operation)
        XCTAssertTrue(f.recognized.isEmpty)
        f.assistant.reset()
    }
}

extension MakimaAssistantTests {
    @MainActor func testCustomScreenNarrationRechecksApprovalFocusAndAccess() async throws {
        let hook = try MakimaTrigger(phrase: "what is this", action: .narrateScreen).hook(id: "screen")
        for scenario in ["normal", "embedded", "off", "denied", "pending send", "revoked", "lost focus",
                         "context off", "stale", "reset", "new playback", "rules changed", "empty", "no permit"] {
            let f = AssistantFixture()
            var rules = [hook]
            var steps: [MakimaNarrationStep] = []
            var scans = 0
            f.assistant.customCommands = { rules }
            f.assistant.runCommand = { _, _, _ in XCTFail("Native actions cannot use shell execution") }
            if scenario != "no permit" {
                f.assistant.authorizeNarration = { [unowned f] selected, snapshot, permit, step in
                    XCTAssertEqual(selected, hook)
                    XCTAssertEqual(snapshot, [hook])
                    steps.append(step)
                    if step == .play {
                        if scenario == "revoked" { return false }
                        if scenario == "new playback" { f.speaker.playbackID = 33 }
                    }
                    return scenario != "denied" && permit.consume()
                }
            }
            f.field.narration = { [unowned f] in
                scans += 1
                switch scenario {
                case "lost focus": f.focus = FixtureField()
                case "context off": f.canRead = false
                case "stale": f.now += 4.1
                case "reset": f.assistant.reset()
                case "rules changed": rules = []
                case "empty": return nil
                default: break
                }
                return "## The latest reply\n• **Latency** dropped from 122ms → 11ms."
            }
            if scenario == "pending send" { await f.arm() }
            if scenario == "off" { f.canRead = false }
            await f.say(scenario == "embedded" ? "What is this about?" : "What is this?")
            XCTAssertEqual(scans, ["off", "denied", "pending send", "embedded", "no permit"].contains(scenario) ? 0 : 1, scenario)
            if scenario == "normal" {
                XCTAssertEqual(steps, [.scan, .play])
                XCTAssertEqual(f.speaker.spoken, ["The latest reply. Latency dropped from 122 milliseconds to 11 milliseconds."])
                f.canRead = false
                f.assistant.revalidate()
                XCTAssertEqual(f.speaker.stops, 1)
            } else {
                XCTAssertTrue(f.speaker.spoken.isEmpty, scenario)
            }
            if scenario == "new playback" { XCTAssertEqual(f.speaker.playbackID, 33) }
            if scenario == "empty" { XCTAssertEqual(f.responses, ["No readable text in this window"]) }
            f.assistant.reset()
        }
    }

    @MainActor func testReadSavedTextIsIndependentOfScreenAndRespectsWakeAndStop() async throws {
        let literal = "Wallet, keys, phone. **Keep 122ms**.\nDon't forget $(date)."
        for wake in [false, true] {
            let f = AssistantFixture()
            f.canRead = false
            let hook = try MakimaTrigger(phrase: "packing checklist", requiresWake: wake,
                                       action: .speak, value: literal).hook(id: "message")
            f.assistant.customCommands = { [hook] }
            f.assistant.runCommand = { _, _, _ in XCTFail("Unexpected shell action") }
            f.assistant.authorizeNarration = { _, _, permit, step in
                XCTAssertEqual(step, .play)
                return permit.consume()
            }
            f.field.narration = { XCTFail("Saved text cannot access the screen"); return nil }
            await f.say("Packing checklist.")
            if wake {
                XCTAssertTrue(f.speaker.spoken.isEmpty)
                await f.say("Hey Makima, packing checklist.")
            }
            f.assistant.playbackChanged()
            f.assistant.revalidate()
            XCTAssertEqual(f.speaker.playbackID, 1)
            await f.say("Packing checklist.", suppressed: true)
            XCTAssertEqual(f.speaker.spoken, [literal])
            await f.say("Hey Makima, stop", suppressed: true)
            XCTAssertEqual(f.speaker.stops, 1)
            XCTAssertEqual(f.field.valueReads, 0)
        }
    }
}

extension MakimaAssistantTests {
    @MainActor func testNoisyRetryUsesWholeTakeAndCannotPromoteOtherActions() async throws {
        let launch = try MakimaTrigger(phrase: "code", action: .app, value: "Editor").hook(id: "editor")
        let read = try MakimaTrigger(phrase: "read out", action: .narrateScreen).hook(id: "screen")
        let shell = try MakimaTrigger(phrase: "deploy", action: .shell, value: "true").hook(id: "shell")
        let wake = try MakimaTrigger(phrase: "work", requiresWake: true, action: .app, value: "Calendar").hook(id: "wake")
        for (first, retry, count, outcome) in [
            ("Code.", "deploy", 1, "editor"), ("", "Code.", 2, "editor"),
            ("unknown", "Read out.", 2, "screen"), ("", "Hey Makima dictate hello", 2, ""),
            ("", "deploy", 2, ""), ("", "work", 2, ""), ("", "Hey Makima work", 2, ""),
            ("", "code review", 2, ""), ("not", "code", 1, ""), ("don't", "code", 1, ""),
            ("Do not open code", "code", 1, ""), ("Code review", "code", 1, ""),
            ("Someone said read out.", "read out", 1, ""), ("", "lost focus", 2, "")
        ] {
            let f = AssistantFixture()
            f.assistant.customCommands = { [launch, read, shell, wake] }
            var result = ""
            f.assistant.runCommand = { hook, _, _ in result = hook.id }
            f.assistant.authorizeNarration = { _, _, permit, _ in permit.consume() }
            f.field.narration = { "An answer." }
            f.recognition = { [unowned f] in
                if f.recognized.count == 1 { return first }
                if retry == "lost focus" { f.focus = nil; return "Code." }
                return retry
            }
            for level: Float in [0.005, 0.045, 0.03, 0.005, 0.005] {
                f.now += 0.256
                f.assistant.ingest([Float](repeating: level, count: 4096), speech: level > 0.01,
                                   blocked: false, suppressed: false, captured: f.now)
            }
            await f.assistant.operation?.value
            XCTAssertEqual(f.recognized.count, count, first + " / " + retry)
            XCTAssertTrue(f.recognized.allSatisfy { $0.count == 5 * 4096 })
            if !f.speaker.spoken.isEmpty { result = "screen" }
            XCTAssertEqual(result, outcome, first + " / " + retry)
            XCTAssertTrue(f.field.inserted.isEmpty && f.field.presses.isEmpty)
            if result == "editor" { XCTAssertEqual(f.assistant.diagnostics.last, .matched) }
            if result == "screen" { XCTAssertEqual(f.assistant.diagnostics.last, .reading) }
            f.assistant.reset()
        }
    }

    @MainActor func testShiftedVoiceWindowsAreRestrictedToExactAppOrShortScreenCommand() async throws {
        let launch = try MakimaTrigger(phrase: "code", action: .app, value: "Editor").hook(id: "editor")
        let read = try MakimaTrigger(phrase: "read out", action: .narrateScreen).hook(id: "screen")
        let shell = try MakimaTrigger(phrase: "deploy", action: .shell, value: "true").hook(id: "shell")
        let half = [Float](repeating: 0.015, count: 2048)
        let zero = [Float](repeating: 0, count: 2048)
        for word in ["code", "read out", "deploy", "Hey Makima dictate hello", "Hey Makima read this", "code review"] {
            let f = AssistantFixture()
            f.transcript = word
            f.assistant.customCommands = { [launch, read, shell] }
            var ran = [String]()
            f.assistant.runCommand = { hook, _, _ in ran.append(hook.id) }
            f.assistant.authorizeNarration = { _, _, permit, _ in permit.consume() }
            f.field.narration = { "An answer." }
            for block in [zero + half, half + half, half + zero] {
                f.now += 0.256
                f.assistant.ingest(block, speech: true, blocked: false, suppressed: false, captured: f.now)
            }
            f.chunk(false)
            f.chunk(false)
            await f.assistant.operation?.value
            XCTAssertEqual(ran, word == "code" ? ["editor"] : [])
            XCTAssertEqual(f.speaker.spoken, word == "read out" ? ["An answer."] : [])
            XCTAssertTrue(f.field.inserted.isEmpty)
            f.assistant.reset()
        }
    }

    @MainActor func testListenerFeedbackAndSingleSyllableAcrossQuietEdges() async throws {
        let f = AssistantFixture()
        f.chunk(true, level: 0.001)
        f.chunk(false)
        f.chunk(false)
        XCTAssertEqual(f.assistant.diagnostics.last, .unclear)
        let launch = try MakimaTrigger(phrase: "code", action: .app, value: "Editor").hook(id: "editor")
        f.assistant.customCommands = { [launch] }
        f.transcript = "code"
        let voice = [Float](repeating: 0.019, count: 960)
        let zero = [Float](repeating: 0, count: 3136)
        for block in [zero + voice, voice + zero] {
            f.now += 0.256
            f.assistant.ingest(block, speech: true, blocked: false, suppressed: false, captured: f.now)
        }
        f.chunk(false)
        f.chunk(false)
        await f.assistant.operation?.value
        XCTAssertEqual(f.assistant.diagnostics.last, .matched)
        f.chunk(false, blocked: true)
        XCTAssertEqual(f.assistant.diagnostics.last, .blocked)
        XCTAssertNil(MakimaForeground.enhance(Array(repeating: 0.002, count: 16000)))
        XCTAssertNil(MakimaForeground.enhance(Array(repeating: Float.nan, count: 16000)))
        XCTAssertNil(MakimaForeground.enhance(Array(repeating: 0.042, count: 16000)))
        f.assistant.reset()
    }
}

extension MakimaAssistantTests {
    @MainActor func testCustomSpeakerRequiresFreshMatchingEvidence() async throws {
        let me = MakimaSpeaker(.init(name: "Sam", isSelf: true))
        let other = MakimaSpeaker(.init(name: "Other"))
        for scenario in ["yes", "any", "no match", "short", "missing", "wrong", "wrong proof",
                         "focus", "changed", "playback", "cancelled", "timeout"] {
            let f = AssistantFixture()
            let rule = try MakimaTrigger(phrase: "open my calendar", action: .app, value: "Calendar",
                                      speaker: scenario == "any" ? nil : me).hook(id: "calendar")
            var rules = [rule]
            f.assistant.customCommands = { rules }
            var checks = 0, runs = 0
            f.assistant.verifySpeaker = { [unowned f] selected, pcm in
                checks += 1
                XCTAssertEqual(selected, me)
                XCTAssertEqual(pcm, Array(repeating: Float(0.04), count: 3 * 4096))
                await Task.yield()
                switch scenario {
                case "short": return .tooShort
                case "missing": return .unavailable
                case "wrong": return .mismatch
                case "focus": f.focus = FixtureField()
                case "changed": rules = []
                case "playback": f.speaker.playbackID = 5
                case "cancelled": f.assistant.reset()
                case "timeout": f.now += 5
                default: break
                }
                return .verified(.init(speaker: scenario == "wrong proof" ? other : me, revision: Date()))
            }
            f.assistant.runCommand = { hook, _, permit in
                XCTAssertEqual(hook, rule)
                XCTAssertEqual(permit.voiceProof?.speaker, rule.makima?.speaker)
                runs += 1
            }
            f.chunk(false)
            await f.say(scenario == "no match" ? "do not open my calendar" : "open my calendar")
            XCTAssertEqual(checks, ["any", "no match"].contains(scenario) ? 0 : 1, scenario)
            XCTAssertEqual(runs, ["yes", "any"].contains(scenario) ? 1 : 0, scenario)
            if scenario == "short" { XCTAssertEqual(f.assistant.diagnostics.last, .speakerShort) }
            if scenario == "missing" { XCTAssertEqual(f.assistant.diagnostics.last, .speakerUnavailable) }
            if scenario == "wrong" { XCTAssertEqual(f.assistant.diagnostics.last, .speakerMismatch) }
        }
    }

    @MainActor func testCustomVoiceProofPrecedesScreenAccessAndFollowsBothPermits() async throws {
        for accepted in [false, true] {
            let f = AssistantFixture()
            let me = MakimaSpeaker(.init(name: "Sam", isSelf: true))
            let hook = try MakimaTrigger(phrase: "what is this", action: .narrateScreen, speaker: me).hook(id: "screen")
            f.assistant.customCommands = { [hook] }
            f.assistant.verifySpeaker = { _, _ in
                accepted ? .verified(.init(speaker: me, revision: Date())) : .mismatch
            }
            var steps = [String]()
            f.assistant.authorizeNarration = { _, _, permit, step in
                XCTAssertEqual(permit.voiceProof?.speaker, me)
                steps.append(step == .scan ? "scan" : "play")
                return permit.consume()
            }
            f.field.narration = { steps.append("read"); return "Good morning." }
            await f.say("what is this")
            XCTAssertEqual(steps, accepted ? ["scan", "read", "play"] : [])
            XCTAssertEqual(f.speaker.spoken.count, accepted ? 1 : 0)
        }
    }
}

extension MakimaAssistantTests {
    @MainActor func testSingleBlockSpeakerAndHeliumRetryCannotRedirect() async throws {
        let me = MakimaSpeaker(.init(name: "Sam", isSelf: true))
        let helium = try MakimaTrigger(phrase: "helium", action: .app, value: "Helium", speaker: me).hook(id: "helium")
        let code = try MakimaTrigger(phrase: "code", action: .app, value: "Editor", speaker: me).hook(id: "code")
        let shortcut = try MakimaTrigger(phrase: "start", action: .shortcut, value: "Start", speaker: me).hook(id: "start")
        for (first, retry, expected) in [
            ("code", "", "code"), ("helium", "", "helium"), ("Илим.", "Helium!", "helium"),
            ("hillium", "helium", "helium"), ("hilium", "code", ""), ("ilium", "start", ""),
            ("илим", "helium browser", ""), ("илим", "Hey Makima, helium", ""),
            ("William", "", ""), ("или он", "", ""), ("don't open helium", "", ""),
            ("code review", "", ""), ("hilium", "wrong voice", ""), ("hilium", "lost focus", "")
        ] {
            let f = AssistantFixture()
            f.field.appLaunchOnly = true
            f.assistant.customCommands = { [helium, code, shortcut] }
            var ran: [String] = []
            f.assistant.runCommand = { hook, _, permit in
                XCTAssertEqual(permit.voiceProof?.speaker, me)
                ran.append(hook.id)
            }
            f.assistant.verifySpeaker = { _, _ in XCTFail("Unexpected generic speaker check"); return .mismatch }
            f.assistant.verifyLauncher = { [unowned f] speaker, pcm, range, onset in
                XCTAssertNil(onset)
                XCTAssertEqual(pcm, f.recognized.first)
                XCTAssertEqual(range, 4096..<8192)
                if retry == "lost focus" { f.focus = nil }
                return retry == "wrong voice" ? .mismatch : .verified(.init(speaker: speaker, revision: Date()))
            }
            f.recognition = { [unowned f] in
                if f.recognized.count == 1 { return first }
                XCTAssertFalse(retry.isEmpty)
                XCTAssertEqual(f.recognized.last, Array(repeating: Float(0), count: 640) + f.recognized[0])
                return ["wrong voice", "lost focus"].contains(retry) ? "helium" : retry
            }
            for speech in [false, true, false, false] { f.chunk(speech) }
            await f.assistant.operation?.value
            XCTAssertEqual(ran, expected.isEmpty ? [] : [expected], first + "/" + retry)
            XCTAssertEqual(f.recognized.count, retry.isEmpty ? 1 : 2)
            if first == "William" { XCTAssertEqual(f.assistant.diagnostics.last, .noMatch) }
        }
    }

    @MainActor func testOneWordNonAppRetainsStandardVerification() async throws {
        let me = MakimaSpeaker(.init(name: "Sam", isSelf: true))
        for action in [MakimaTrigger.Action.shortcut, .shell, .speak, .narrateScreen] {
            let hook = try MakimaTrigger(phrase: "begin", action: action, value: action == .narrateScreen ? "" : "fixed",
                                       speaker: me).hook(id: "begin")
            let f = AssistantFixture()
            f.assistant.customCommands = { [hook] }
            f.assistant.verifyLauncher = { _, _, _, _ in XCTFail("Only app launches qualify"); return .mismatch }
            f.assistant.verifySpeaker = { _, _ in .mismatch }
            f.assistant.runCommand = { _, _, _ in XCTFail("Unexpected action") }
            await f.say("begin")
            XCTAssertEqual(f.assistant.diagnostics.last, .speakerMismatch)
        }
    }
}

extension MakimaAssistantTests {
    @MainActor func testExtendedLauncherChecksOriginalVoiceAtMatchedWord() async throws {
        let me = MakimaSpeaker(.init(name: "Sam", isSelf: true))
        let app = try MakimaTrigger(phrase: "code", action: .app, value: "Editor", speaker: me).hook(id: "editor")
        for scenario in ["exact", "retry", "different speaker", "code review", "do not open code", "interrupted"] {
            let f = AssistantFixture()
            f.assistant.customCommands = { [app] }
            var ran = false
            f.assistant.runCommand = { _, _, permit in
                XCTAssertEqual(permit.voiceProof?.speaker, me)
                ran = true
            }
            f.recognition = { [unowned f] in
                if ["code review", "do not open code"].contains(scenario) { return scenario }
                if scenario == "retry", f.recognized.count == 1 { return "coat" }
                f.onset = 0.9
                return "Code."
            }
            var checked = false
            f.assistant.verifyLauncher = { [unowned f] speaker, pcm, speech, onset in
                checked = true
                XCTAssertEqual(pcm, f.recognized.first)
                XCTAssertEqual(onset, 0.9)
                XCTAssertNotNil(MakimaForeground.dominantWord(pcm, speech: speech, onset: onset))
                if scenario == "different speaker" { return .mismatch }
                if scenario == "interrupted" { f.chunk(true) }
                return .verified(.init(speaker: speaker, revision: Date()))
            }
            for i in 0..<10 {
                f.now += 0.256
                let block = [Float](repeating: (4...5).contains(i) ? 0.04 : 0.005, count: 4096)
                f.assistant.ingest(block, speech: (1...7).contains(i), blocked: false, suppressed: false, captured: f.now)
            }
            await f.assistant.operation?.value
            XCTAssertEqual(checked, !["code review", "do not open code"].contains(scenario), scenario)
            XCTAssertEqual(ran, ["exact", "retry"].contains(scenario), scenario)
            XCTAssertEqual(f.recognized.count, scenario == "retry" ? 2 : 1)
        }
    }
}

extension MakimaAssistantTests {
    @MainActor func testExtendedHeliumRetryCannotRedirectOrDropWords() async throws {
        let me = MakimaSpeaker(.init(name: "Sam", isSelf: true))
        let helium = try MakimaTrigger(phrase: "helium", action: .app, value: "Helium", speaker: me).hook(id: "helium")
        let code = try MakimaTrigger(phrase: "code", action: .app, value: "Editor", speaker: me).hook(id: "code")
        for (second, last, expected) in [
            ("ilium", "Helium!", true), ("ilium", "code", false), ("ilium", "helium browser", false),
            ("ilium", "ilium", false), ("other", "", false), ("code", "", false), ("not helium", "", false)
        ] {
            let f = AssistantFixture()
            f.assistant.customCommands = { [helium, code] }
            var ran = false
            f.assistant.runCommand = { hook, _, _ in
                XCTAssertEqual(hook, helium)
                ran = true
            }
            f.recognition = { [unowned f] in
                switch f.recognized.count {
                case 1: return "ilium"
                case 2: return second
                default:
                    XCTAssertEqual(f.recognized.last, Array(repeating: Float(0), count: 640) + f.recognized[1])
                    f.onset = 1.04
                    return last
                }
            }
            f.assistant.verifyLauncher = { [unowned f] speaker, pcm, _, onset in
                XCTAssertTrue(expected)
                XCTAssertEqual(pcm, f.recognized.first)
                XCTAssertEqual(onset, 1)
                return .verified(.init(speaker: speaker, revision: Date()))
            }
            for i in 0..<10 {
                f.now += 0.256
                let block = [Float](repeating: (4...5).contains(i) ? 0.04 : 0.005, count: 4096)
                f.assistant.ingest(block, speech: (1...7).contains(i), blocked: false, suppressed: false, captured: f.now)
            }
            await f.assistant.operation?.value
            XCTAssertEqual(f.recognized.count, last.isEmpty ? 2 : 3)
            XCTAssertEqual(ran, expected)
        }
    }
}
