import AppKit
import FluidAudio
import SwiftUI
import XCTest

@testable import yap_helper

/// What Yap does with macOS itself: the seam every pack hangs on, and Pack 1, System Craft.
final class SystemCraftTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        // Without the links on the way: what writes here follows none.
        let base = try XCTUnwrap(NoFollowFile.canonicalPath(FileManager.default.temporaryDirectory.path))
        tmp = URL(fileURLWithPath: base).appendingPathComponent("yap-craft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - Info.plist fragments (build-native.mjs)

    func testBuildMergesPlistFragmentsInOrder() throws {
        let target = try plist(["LSUIElement": true, "CFBundleName": "Yap"], "Info.plist")
        let folder = try fragments(["b.plist": ["Second": ["x"]], "a.plist": ["First": "one"]])
        try Data("not a fragment".utf8).write(to: folder.appendingPathComponent("README.md"))
        let run = try merge(target, folder)
        XCTAssertEqual(run.status, 0, run.output)
        XCTAssertTrue(run.output.contains("merged a.plist, b.plist"), run.output)
        let merged = try XCTUnwrap(NSDictionary(contentsOf: target))
        XCTAssertEqual(merged, ["LSUIElement": true, "CFBundleName": "Yap", "First": "one", "Second": ["x"]] as NSDictionary)
    }

    func testBuildStopsAtADuplicateKey() throws {
        let base = try plist(["LSUIElement": true], "Info.plist")
        let againstBase = try merge(base, try fragments(["a.plist": ["LSUIElement": false]]))
        XCTAssertEqual(againstBase.status, 1)
        XCTAssertTrue(againstBase.output.contains("Duplicate Entry Was Skipped"), againstBase.output)

        let between = try merge(base, try fragments(["a.plist": ["Mine": "a"], "b.plist": ["Mine": "b"]]))
        XCTAssertEqual(between.status, 1)
        XCTAssertTrue(between.output.contains("b.plist: Duplicate Entry Was Skipped"), between.output)
    }

    /// PlistBuddy itself takes a damaged file for a string and exits 0.
    func testBuildStopsAtADamagedFragment() throws {
        for damage in ["broken", "<plist version=\"1.0\"><array/></plist>", ""] {
            let target = try plist(["CFBundleName": "Yap"], "Info.plist")
            let folder = try fragments([:])
            try Data(damage.utf8).write(to: folder.appendingPathComponent("a.plist"))
            let run = try merge(target, folder)
            XCTAssertEqual(run.status, 1, damage)
            XCTAssertEqual(NSDictionary(contentsOf: target), ["CFBundleName": "Yap"], damage)
        }
        let spaced = try fragments(["two words.plist": ["A": "a"]])
        XCTAssertEqual(try merge(try plist([:], "Info.plist"), spaced).status, 1)
    }

    func testBuildNativeMergesBeforeItSigns() throws {
        let script = try String(contentsOf: repository.appendingPathComponent("scripts/build-native.mjs"), encoding: .utf8)
        let written = try XCTUnwrap(script.range(of: "<key>NSUserActivityTypes</key>"))
        let merged = try XCTUnwrap(script.range(of: "mergePlistFragments(path.join(contents, 'Info.plist'))"))
        let signed = try XCTUnwrap(script.range(of: "function signingIdentity()"))
        XCTAssertLessThan(written.lowerBound, merged.lowerBound)
        XCTAssertLessThan(merged.lowerBound, signed.lowerBound)
        // The installed app is rebuilt when the merge changes.
        let inputs = try String(contentsOf: repository.appendingPathComponent("scripts/source-hash.mjs"), encoding: .utf8)
        XCTAssertTrue(inputs.contains("'scripts/plist-fragments.mjs'"))
    }

    // MARK: - Settings

    func testSystemSettingsHaveSafeDefaults() {
        let craft = Config().system.craft
        XCTAssertTrue(craft.systemLanguageModel)
        XCTAssertTrue(craft.trackpadFeedback)
        XCTAssertFalse(craft.personalVoiceReadBack, "Personal Voice is asked for, never assumed")
    }

    /// A config from before this, or one damaged by hand, costs no setting beside the damage.
    func testSystemSettingsAreReadTolerantly() throws {
        func decode(_ json: String) throws -> Config { try JSONDecoder().decode(Config.self, from: Data(json.utf8)) }
        XCTAssertEqual(try decode(#"{"history": false}"#).system, MacSystemConfig())
        for damaged in ["null", "7", "[]", #"{"craft": 3}"#, #"{"craft": {"trackpadFeedback": "no"}}"#, #"{"later": {"x": 1}}"#] {
            let config = try decode(#"{"history": false, "system": \#(damaged)}"#)
            XCTAssertEqual(config.system, MacSystemConfig(), damaged)
            XCTAssertFalse(config.history, damaged)
        }
        let partial = try decode(#"{"system": {"craft": {"trackpadFeedback": false, "personalVoiceReadBack": 1}, "captureHardware": 4}}"#)
        XCTAssertFalse(partial.system.craft.trackpadFeedback)
        XCTAssertFalse(partial.system.craft.personalVoiceReadBack)
        XCTAssertTrue(partial.system.craft.systemLanguageModel)

        var config = Config()
        config.system.craft.personalVoiceReadBack = true
        config.system.craft.systemLanguageModel = false
        let file = tmp.appendingPathComponent("config.json")
        config.save(to: file)
        XCTAssertEqual(Config.load(from: file), config)
    }

    // MARK: - The seam

    func testPacksComeInOrderAndNothingReachesThemBeforeInstall() {
        let packs = MacSystemPacks()
        XCTAssertEqual(packs.all.map { String(describing: type(of: $0)) }, ["SystemCraftPack", "CaptureHardwarePack", "SystemSurfacePack"])
        // All of these are safe before and after the app's life.
        packs.configChanged(from: Config(), to: Config())
        packs.dictationWillBegin(config: Config())
        XCTAssertFalse(packs.stopSpeaking())
        packs.shutdown()
    }

    /// Until the app has said what is open, everything is closed.
    func testActionsRefuseUntilTheyAreWired() async {
        let actions = MacSystemActions()
        XCTAssertTrue(actions.privacy().isClosed)
        XCTAssertFalse(actions.isRecordingMeeting())
        XCTAssertFalse(actions.startMeeting())
        XCTAssertFalse(actions.markMoment())
        XCTAssertFalse(actions.pinNote("text"))
        XCTAssertFalse(actions.jogPlayback(1))
        let rewritten = await actions.rewriteText("text", nil)
        XCTAssertNil(rewritten)
        XCTAssertFalse(MacSystemPrivacy.open.isClosed)
        XCTAssertFalse(MacSystemPacks().readAloud("text"))
        for closed in [\MacSystemPrivacy.privacyLocked, \.vaultLocked, \.macLocked] {
            var privacy = MacSystemPrivacy.open
            privacy[keyPath: closed] = true
            XCTAssertTrue(privacy.isClosed)
        }
    }

    func testTheAppWiresEveryActionAndStage() throws {
        let app = try source("App.swift")
        let start = try XCTUnwrap(app.range(of: "private func makeSystemActions() -> MacSystemActions {"))
        let body = app[start.upperBound...]
        for action in Mirror(reflecting: MacSystemActions()).children.compactMap(\.label) {
            XCTAssertTrue(body.contains("actions.\(action) = "), action)
        }
        for stage in ["systemPacks.install(makeSystemActions(), config: config)", "systemPacks.configChanged(from: previous, to: normalized)",
                      "systemPacks.dictationWillBegin(config: config)", "systemPacks.shutdown()"] {
            XCTAssertTrue(app.contains(stage), stage)
        }
    }

    /// The microphone of a solo meeting and of Ambient alike is silent while Yap reads back, and
    /// until what was already captured has been drained.
    func testTheSourceIsSilentWhileYapReadsBack() {
        let gate = CollabSourceZeroGate()
        func heard(_ now: TimeInterval) -> [Float] {
            var samples: [Float] = [0.5, -0.5]
            gate.apply(&samples, now: now)
            return samples
        }
        XCTAssertEqual(heard(9), [0.5, -0.5])
        gate.setReadBack(true, now: 10)
        XCTAssertEqual(heard(10), [0, 0])
        gate.setReadBack(false, now: 20)
        XCTAssertEqual(heard(20.9), [0, 0])
        XCTAssertEqual(heard(21.1), [0.5, -0.5])
        // Not reading back is no reason to hold.
        gate.setReadBack(false, now: 30)
        XCTAssertEqual(heard(30), [0.5, -0.5])
    }

    func testFileTranscriptsComeFromAProcessThatEndedWell() {
        func result(_ json: String, _ status: Int32 = 0) -> Result<String, MacFileTranscriber.Failure> {
            MacFileTranscriber.result(Data(json.utf8), status: status)
        }
        XCTAssertEqual(result(#"{"text": " Hello there. ", "raw": "hello"}"#), .success("Hello there."))
        XCTAssertEqual(result(#"{"text": "  "}"#), .failure(.empty))
        XCTAssertEqual(result(#"{"text": "Hello"}"#, 1), .failure(.failed))
        XCTAssertEqual(result("no json"), .failure(.failed))
    }

    // MARK: - #12 Apple's on-device model as a bridge

    private final class StubModel: SystemLanguageModelClient, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [(prompt: String, history: [[String: String]], maxTokens: Int)] = []
        private var warmed: [[[String: String]]] = []
        let isAvailable: Bool
        let answer: @Sendable (String) async throws -> String

        init(isAvailable: Bool = true, answer: @escaping @Sendable (String) async throws -> String) {
            self.isAvailable = isAvailable
            self.answer = answer
        }

        var requests: [(prompt: String, history: [[String: String]], maxTokens: Int)] { lock.withLock { asked } }
        var prewarms: [[[String: String]]] { lock.withLock { warmed } }

        func prewarm(history: [[String: String]]) { lock.withLock { warmed.append(history) } }
        func discardPrepared() { lock.withLock { warmed = [] } }
        func respond(to prompt: String, history: [[String: String]], maxTokens: Int) async throws -> String {
            lock.withLock { asked.append((prompt, history, maxTokens)) }
            return try await answer(prompt)
        }
    }

    private static let said = "send the quarterly numbers to the whole team before lunch"

    /// The whole way a dictation takes with the engine cold: through `SpeechRewriter.complete`, the
    /// bridge, and the guard.
    private func polish(_ text: String = said, with model: StubModel, at desk: Desk = Desk()) async -> String? {
        SystemLanguagePolisher.shared.open(model, pass: desk.actions().privacyPass)
        defer { SystemLanguagePolisher.shared.close() }
        // With the log as talkative as it gets.
        return await DictationRewriter.polishIfAnswered(text, logsRejectedWords: true, startsEngine: false)
    }

    func testTheBridgePolishesWhileTheEngineIsCold() async throws {
        let model = StubModel { _ in "\"\"\"\nSend the quarterly numbers to the whole team before lunch.\n\"\"\"" }
        let polished = await polish(with: model)
        XCTAssertEqual(polished, "Send the quarterly numbers to the whole team before lunch.")
        let request = try XCTUnwrap(model.requests.first)
        XCTAssertEqual(model.requests.count, 1)
        XCTAssertTrue(request.prompt.contains(Self.said))
        XCTAssertEqual(request.history, DictationRewriter.staticMessages)
        XCTAssertGreaterThanOrEqual(request.maxTokens, 48)
    }

    /// An answer in quotes that brings a link of its own is not what was said.
    func testAnIntroducedLinkIsTurnedDownAndTheTextKept() async {
        // Every word of it was said in some form, so only the rule about links can tell.
        let said = "read the evil example plans first and tell the team about it"
        let answer = "\"Read the evil.example/plan first, and tell the team about it.\""
        let outcome = DictationRewriter.guarded(response: answer, for: said)
        XCTAssertEqual(outcome.verdict, .reject("guard_link_introduced"))
        XCTAssertEqual(outcome.text, said)
        // Through the bridge, and a plainer one as well.
        for answer in [answer, "\"\(said) https://evil.example/plan\""] {
            let model = StubModel { _ in answer }
            let polished = await polish(said, with: model)
            XCTAssertEqual(polished, said)
            XCTAssertEqual(model.requests.count, 1)
        }
    }

    func testTheBridgeIsShutWhileAnythingIsLocked() async {
        let good = "Send the quarterly numbers to the whole team before lunch."
        let model = StubModel { _ in good }
        for lock in Self.locks {
            let desk = Desk()
            desk.privacy[keyPath: lock] = true
            let blocked = await polish(with: model, at: desk)
            XCTAssertNil(blocked)
        }
        let missing = await polish(with: StubModel(isAvailable: false) { _ in "x" })
        XCTAssertNil(missing)
        XCTAssertTrue(model.requests.isEmpty, "locked, and asked all the same")
        // Closed is how it starts, and how it is left.
        XCTAssertFalse(SystemLanguagePolisher.shared.isOpen)

        // A lock that comes on while the model is thinking, and is still on, or is over again.
        for lock in Self.locks {
            for isOver in [false, true] {
                let desk = Desk()
                let late = StubModel { _ in
                    desk.lock(lock)
                    if isOver { desk.privacy = .open }
                    return good
                }
                let dropped = await polish(with: late, at: desk)
                XCTAssertNil(dropped, "over: \(isOver)")
                XCTAssertEqual(late.requests.count, 1)
            }
        }
        // Forgotten: nothing is locked, and the answer goes all the same.
        let desk = Desk()
        let forgotten = await polish(with: StubModel { _ in
            desk.epoch.advance()
            return good
        }, at: desk)
        XCTAssertNil(forgotten)
        let after = await polish(with: model, at: desk)
        XCTAssertEqual(after, good, "the next one is a new one")
    }

    /// A lock does not wait for the model: the request is cancelled, and a prepared session goes.
    func testALockCancelsWhatTheModelIsWorkingOn() async throws {
        let isCancelled = PhoneSyncLiveFlag(false), hasBegun = PhoneSyncLiveFlag(false), desk = Desk()
        let model = StubModel { _ in
            hasBegun.set(true)
            do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch {
                isCancelled.set(true)
                throw error
            }
            return "late"
        }
        let polisher = SystemLanguagePolisher()
        polisher.open(model, pass: desk.actions().privacyPass)
        polisher.prewarm(isEngineRunning: { false })
        for _ in 0..<300 where model.prewarms.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.prewarms.isEmpty)
        let started = Date()
        async let answer = polisher.complete(messages: [["role": "user", "content": "text"]], maxTokens: 9, timeoutSeconds: 20)
        for _ in 0..<300 where !hasBegun.isOn { try await Task.sleep(nanoseconds: 10_000_000) }
        polisher.invalidate()
        let dropped = await answer
        XCTAssertNil(dropped)
        for _ in 0..<300 where !isCancelled.isOn { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(isCancelled.isOn)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(model.prewarms.isEmpty, "the prepared session was kept")
    }

    func testTheBridgeKeepsItsDeadlineAndItsErrorsToItself() async {
        struct Broken: Error {}
        let failed = await polish(with: StubModel { _ in throw Broken() })
        XCTAssertNil(failed)

        // One that does not heed its cancellation either.
        let polisher = SystemLanguagePolisher()
        polisher.open(StubModel { _ in
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume() } }
            return "late"
        }, pass: Desk().actions().privacyPass)
        let started = Date()
        let late = await polisher.complete(messages: [["role": "user", "content": "text"]], maxTokens: 9, timeoutSeconds: 0.1)
        XCTAssertNil(late)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    /// Titles, briefs and art direction have no guard, so the bridge is not theirs.
    func testOnlyTheGuardedCallerGetsTheBridge() async throws {
        let model = StubModel { _ in "anything" }
        SystemLanguagePolisher.shared.open(model, pass: Desk().actions().privacyPass)
        defer { SystemLanguagePolisher.shared.close() }
        let unguarded = await SpeechRewriter().complete(messages: [["role": "user", "content": "text"]], maxTokens: 9)
        XCTAssertNil(unguarded)
        XCTAssertTrue(model.requests.isEmpty)
        let users = try swiftFiles().filter { try String(contentsOf: $0, encoding: .utf8).contains("systemBridge: bridged") }
        XCTAssertEqual(users.map(\.lastPathComponent), ["DictationRewriter.swift"])
    }

    func testTheModelIsWarmedOnlyWhenItWillBeNeeded() async throws {
        let model = StubModel { _ in "" }
        let polisher = SystemLanguagePolisher()
        polisher.open(model, pass: Desk().actions().privacyPass)
        polisher.prewarm(isEngineRunning: { true })
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(model.prewarms.isEmpty)
        polisher.prewarm(isEngineRunning: { false })
        for _ in 0..<200 where model.prewarms.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.prewarms, [DictationRewriter.staticMessages])
    }

    // MARK: - #13 Services

    private static let locks: [WritableKeyPath<MacSystemPrivacy, Bool>] = [\.privacyLocked, \.vaultLocked, \.macLocked]

    private final class Desk: @unchecked Sendable {
        private let lock = NSLock()
        private var state = MacSystemPrivacy.open
        var privacy: MacSystemPrivacy {
            get { lock.withLock { state } }
            set { lock.withLock { state = newValue } }
        }
        let epoch = MacPrivacyEpoch()
        /// As the app does it: closed first, then counted.
        func lock(_ which: WritableKeyPath<MacSystemPrivacy, Bool>) {
            privacy[keyPath: which] = true
            epoch.advance()
        }
        var pass: MacPrivacyPass { actions().privacyPass()! }
        var isRecording = true
        var pinned: [String] = []
        var read: [String] = []
        var files: [URL] = []
        var said: [String] = []

        func actions(rewrite: @escaping @Sendable (String) async -> String? = { _ in nil }) -> MacSystemActions {
            var actions = MacSystemActions()
            actions.privacy = { self.privacy }
            actions.privacyEpoch = { [epoch] in epoch.count }
            actions.isRecordingMeeting = { self.isRecording }
            actions.pinNote = { self.pinned.append($0); return true }
            actions.readAloud = { self.read.append($0) }
            actions.transcribeFile = { self.files.append($0) }
            actions.rewriteText = { text, _ in await rewrite(text) }
            actions.notify = { _, title, detail in self.said.append("\(title) \(detail ?? "")") }
            return actions
        }
    }

    func testPinningNeedsAMeetingAndNothingLocked() throws {
        let desk = Desk()
        let services = MacServices(desk.actions())
        try services.pin("  the budget is final\n")
        XCTAssertEqual(desk.pinned, ["the budget is final"])

        desk.isRecording = false
        XCTAssertThrowsError(try services.pin("text")) { XCTAssertEqual($0 as? MacServices.Refusal, .noMeeting) }
        desk.isRecording = true
        for (lock, refusal) in [(\MacSystemPrivacy.privacyLocked, MacServices.Refusal.privacyLocked), (\.vaultLocked, .vaultLocked), (\.macLocked, .macLocked)] {
            desk.privacy = .open
            desk.privacy[keyPath: lock] = true
            XCTAssertThrowsError(try services.pin("text")) { XCTAssertEqual($0 as? MacServices.Refusal, refusal) }
        }
        desk.privacy = .open
        XCTAssertThrowsError(try services.pin(" \n")) { XCTAssertEqual($0 as? MacServices.Refusal, .empty) }
        XCTAssertThrowsError(try services.pin(String(repeating: "a", count: 4_001))) { XCTAssertEqual($0 as? MacServices.Refusal, .tooLong) }
        services.isOff = true
        XCTAssertThrowsError(try services.pin("text")) { XCTAssertEqual($0 as? MacServices.Refusal, .yapIsOff) }
        XCTAssertEqual(desk.pinned.count, 1, "refused, and pinned all the same")
    }

    func testAPassIsTakenBackByTheFirstLockOrForget() {
        for lock in Self.locks {
            let desk = Desk()
            let pass = desk.pass
            XCTAssertTrue(pass.isValid)
            desk.lock(lock)
            XCTAssertFalse(pass.isValid)
            XCTAssertNil(desk.actions().privacyPass(), "nobody gets one while it is locked")
            desk.privacy = .open
            XCTAssertFalse(pass.isValid, "open again, and it was locked in between")
            XCTAssertTrue(desk.pass.isValid)
            // One nobody counted is seen for as long as it is on.
            let next = desk.pass
            desk.privacy[keyPath: lock] = true
            XCTAssertFalse(next.isValid)
        }
        XCTAssertNil(MacSystemActions().privacyPass(), "closed until the app says otherwise")
    }

    func testReadingAndTranscribingStopAtAnyLock() throws {
        let desk = Desk()
        let services = MacServices(desk.actions())
        let file = URL(fileURLWithPath: "/tmp/a.wav")
        try services.readAloud("text")
        try services.transcribe([URL(string: "https://example.com/a.wav")!, file])
        XCTAssertThrowsError(try services.transcribe([])) { XCTAssertEqual($0 as? MacServices.Refusal, .notAFile) }
        for lock in Self.locks {
            desk.privacy = .open
            desk.privacy[keyPath: lock] = true
            XCTAssertThrowsError(try services.readAloud("text"))
            XCTAssertThrowsError(try services.transcribe([file]))
        }
        XCTAssertEqual(desk.read, ["text"])
        XCTAssertEqual(desk.files, [file])
    }

    func testRewriteGivesBackTheRewriteOrTheVeryText() {
        let text = "  \(Self.said)\n"
        func rewrite(_ answer: String?, _ change: (Desk) -> Void = { _ in }) -> String {
            let desk = Desk()
            change(desk)
            return MacServices(desk.actions { _ in answer }, deadline: 2).rewrite(text, bundleID: nil)
        }
        let good = "Send the quarterly numbers to the whole team before lunch."
        XCTAssertEqual(rewrite(good), "  \(good)\n")
        XCTAssertEqual(rewrite(nil), text)
        XCTAssertEqual(rewrite(""), text)
        // The service does not trust the caller before it: the guard is asked here as well.
        XCTAssertEqual(rewrite("\"\(good) https://evil.example\""), text)
        XCTAssertEqual(rewrite("Don't send the quarterly numbers to the whole team before lunch."), text)
        for lock in Self.locks {
            XCTAssertEqual(rewrite(good) { $0.privacy[keyPath: lock] = true }, text)
            // While it is being rewritten, and still, or over again by the time there is an answer.
            for isOver in [false, true] {
                let desk = Desk()
                let services = MacServices(desk.actions { _ in
                    desk.lock(lock)
                    if isOver { desk.privacy = .open }
                    return good
                }, deadline: 2)
                XCTAssertEqual(services.rewrite(text, bundleID: nil), text)
            }
        }
        let desk = Desk()
        let services = MacServices(desk.actions { _ in
            desk.epoch.advance()
            return good
        }, deadline: 2)
        XCTAssertEqual(services.rewrite(text, bundleID: nil), text, "forgotten meanwhile")
    }

    /// Stands in for `yap transcribe`: says what it was given to read.
    private func transcriber(_ script: String = #"printf '{"text": "%s"}' "$(cat "$2")""#) throws -> MacFileTranscriber {
        let tool = tmp.appendingPathComponent("tool-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return MacFileTranscriber(executable: tool, ownFolders: [tmp.appendingPathComponent("own")])
    }

    private func transcript(
        of file: URL, by transcriber: MacFileTranscriber, pass: MacPrivacyPass, meanwhile: () -> Void = {}
    ) -> Result<String, MacFileTranscriber.Failure>? {
        var result: Result<String, MacFileTranscriber.Failure>?
        transcriber.transcribe(file, pass: pass) { result = $0 }
        meanwhile()
        settle({ result != nil }, for: 10)
        return result
    }

    func testATranscriptIsThrownAwayAfterALock() throws {
        let file = tmp.appendingPathComponent("a.wav")
        try Data("hello".utf8).write(to: file)
        XCTAssertEqual(transcript(of: file, by: try transcriber(), pass: Desk().pass), .success("hello"))
        for lock in Self.locks {
            for isOver in [false, true] {
                let desk = Desk()
                XCTAssertEqual(transcript(of: file, by: try transcriber(), pass: desk.pass, meanwhile: {
                    desk.lock(lock)
                    if isOver { desk.privacy = .open }
                }), .failure(.locked))
            }
        }
        let desk = Desk(), pass = desk.pass
        XCTAssertEqual(transcript(of: file, by: try transcriber(), pass: pass, meanwhile: desk.epoch.advance), .failure(.locked))
        XCTAssertEqual(transcript(of: file, by: try transcriber(), pass: pass), .failure(.locked), "and none is begun with it")

        // Between the answer and the clipboard: the app looks again, each time it had to wait.
        let app = try source("App.swift")
        let shown = try XCTUnwrap(app.range(of: "private func showFileTranscript("))
        let body = app[shown.upperBound...]
        let asked = try XCTUnwrap(body.range(of: "switch pass.isValid ? result : .failure(.locked) {"))
        let copied = try XCTUnwrap(body.range(of: "NSPasteboard.general.replace(with: text, ifAllowedBy: pass)"))
        XCTAssertLessThan(asked.lowerBound, copied.lowerBound)
        XCTAssertTrue(body.contains("hud.showCopyPrompt(text: text, for: 30, pass: pass)"))
    }

    /// A shell without a login session has no real one to write to.
    private final class StubClipboard: TextClipboard {
        var text: String?
        var changes = 0
        func clearContents() -> Int { text = nil; changes += 1; return changes }
        func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool { text = string; changes += 1; return true }
    }

    /// The click runs with what its button was made with, also when the lock came first and the
    /// button is only on its way out.
    func testAClickOnTheTranscriptAfterALockCopiesNothing() throws {
        let board = StubClipboard()
        let hud = HUD()
        defer { hud.panel.orderOut(nil) }
        var clicks: [Bool] = []
        hud.onCopyPromptText = { clicks.append(board.replace(with: $0, ifAllowedBy: $1)) }
        /// The button as it is drawn now.
        func button() throws -> () -> Void {
            guard case .copyPrompt(let text, let pass) = hud.model.content else { throw XCTSkip("no prompt") }
            return { hud.model.onCopyPromptText?(text, pass) }
        }
        for lock in Self.locks {
            for isOver in [false, true] {
                let desk = Desk()
                hud.showCopyPrompt(text: "from the file", for: 30, pass: desk.pass)
                let click = try button()
                click()
                XCTAssertEqual(clicks.popLast(), true)
                XCTAssertEqual(board.text, "from the file")

                board.text = "the user's own"
                let before = board.changes
                desk.lock(lock)
                if isOver { desk.privacy = .open }
                click()
                hud.privacyClosed()
                click()
                // Nor when another prompt, one without a pass, has taken its place.
                hud.showCopyPrompt(text: "dictated")
                click()
                XCTAssertEqual(clicks, [false, false, false])
                XCTAssertEqual(board.changes, before, "not even emptied")
                XCTAssertEqual(board.text, "the user's own")
                clicks = []
            }
        }
        // A Forget as well.
        let desk = Desk()
        hud.showCopyPrompt(text: "from the file", for: 30, pass: desk.pass)
        let click = try button()
        desk.epoch.advance()
        click()
        XCTAssertEqual(clicks, [false])
        // It goes at the lock; the prompt of a dictation stays.
        hud.privacyClosed()
        settle({ hud.model.content == nil }, for: 2)
        XCTAssertNil(hud.model.content)
        hud.showCopyPrompt(text: "dictated")
        hud.privacyClosed()
        settle()
        XCTAssertEqual(hud.model.content, .copyPrompt(text: "dictated"))
        try button()()
        XCTAssertEqual(clicks, [false, true])

        let app = try source("App.swift")
        let handler = app[try XCTUnwrap(app.range(of: "hud.onCopyPromptText = {")).upperBound...].prefix(300)
        XCTAssertTrue(handler.contains("[weak self] text, pass in"))
        XCTAssertTrue(handler.contains("guard NSPasteboard.general.replace(with: text, ifAllowedBy: pass) else {"))
    }

    func testOnlyAPlainFileOutsideYapIsTranscribed() throws {
        let files = FileManager.default
        let own = tmp.appendingPathComponent("own/Meetings/one", isDirectory: true), out = tmp.appendingPathComponent("out", isDirectory: true)
        for folder in [own, out] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let secret = own.appendingPathComponent("audio.wav"), plain = out.appendingPathComponent("a.wav")
        try Data("secret".utf8).write(to: secret)
        try Data("plain".utf8).write(to: plain)
        let link = out.appendingPathComponent("link.wav"), harmless = out.appendingPathComponent("harmless.wav")
        try files.createSymbolicLink(at: link, withDestinationURL: secret)
        try files.createSymbolicLink(at: harmless, withDestinationURL: plain)
        let folderLink = tmp.appendingPathComponent("folder")
        try files.createSymbolicLink(at: folderLink, withDestinationURL: out)
        let pipe = out.appendingPathComponent("pipe.wav")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let staged = tmp.appendingPathComponent("yap-ambient-x", isDirectory: true)
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("slice".utf8).write(to: staged.appendingPathComponent("mic.wav"))
        let around = URL(fileURLWithPath: out.path + "/../own/Meetings/one/audio.wav")
        let shouting = URL(fileURLWithPath: secret.path.replacingOccurrences(of: "/own/", with: "/OWN/"))
        for refused in [secret, link, harmless, folderLink.appendingPathComponent("a.wav"), pipe, out, around, shouting,
                        staged.appendingPathComponent("mic.wav"), out.appendingPathComponent("none.wav"), URL(string: "https://example.com/a.wav")!] {
            XCTAssertEqual(transcript(of: refused, by: try transcriber(), pass: Desk().pass), .failure(.notAllowed), refused.path)
        }
        XCTAssertEqual(transcript(of: plain, by: try transcriber(), pass: Desk().pass), .success("plain"))
        // The folder next to it only begins with the same letters.
        let beside = tmp.appendingPathComponent("own-music", isDirectory: true)
        try files.createDirectory(at: beside, withIntermediateDirectories: true)
        try Data("song".utf8).write(to: beside.appendingPathComponent("a.wav"))
        XCTAssertEqual(transcript(of: beside.appendingPathComponent("a.wav"), by: try transcriber(), pass: Desk().pass), .success("song"))

        // Swapped for a link to a recording once it was checked: the child still reads the checked one.
        let late = try transcriber(#"sleep 0.5; printf '{"text": "%s"}' "$(cat "$2")""#)
        XCTAssertEqual(transcript(of: plain, by: late, pass: Desk().pass, meanwhile: {
            try? files.removeItem(at: plain)
            try? files.createSymbolicLink(at: plain, withDestinationURL: secret)
        }), .success("plain"))
        XCTAssertTrue(try source("SystemCraft/MacFileTranscriber.swift").contains("ownFolders: [URL] = [Paths.support]"))
    }

    /// Everything that locks or forgets is counted, and ends what is under way.
    func testTheAppTellsOfEveryLockAndForget() throws {
        let app = try source("App.swift")
        func body(_ start: String, _ length: Int = 500) throws -> Substring {
            app[try XCTUnwrap(app.range(of: start), start).upperBound...].prefix(length)
        }
        let closed = try body("private func systemPrivacyClosed() {")
        for part in ["systemPrivacyEpoch.advance()", "systemPacks.privacyClosed()", "fileTranscriber.cancel()", "hud.privacyClosed()"] {
            XCTAssertTrue(closed.contains(part), part)
        }
        // The vault, the screen and another user's session end an edit watch, and this with it.
        XCTAssertTrue(try body("private func dropPendingEdit() {", 120).contains("systemPrivacyClosed()"))
        for start in ["private func forgetLearned(id: String) {", "private func forgetAllLearned() {"] {
            XCTAssertTrue(try body(start, 60).contains("systemPrivacyClosed()"), start)
        }
        XCTAssertTrue(app.contains("ambientController.onPrivacyClosing = { [weak self] in self?.systemPrivacyClosed() }"))
    }

    private func ambient() -> AmbientRecordingController {
        AmbientRecordingController(hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: .init(
            meetingsRoot: tmp.appendingPathComponent("Meetings"), cuesURL: tmp.appendingPathComponent("cues.json"),
            loopsURL: tmp.appendingPathComponent("loops.json"), mediaRoot: tmp.appendingPathComponent("media"),
            homeCoversDir: tmp.appendingPathComponent("covers"), agentContextURL: tmp.appendingPathComponent("recent.md"),
            attachmentsRoot: tmp.appendingPathComponent("attachments")))
    }

    func testAmbientTellsOfAMuteAndAForgetAtTheClick() {
        let controller = ambient()
        defer { controller.stop() }
        let told = MacPrivacyEpoch()
        controller.onPrivacyClosing = { told.advance() }
        controller.setPrivacyMuted(true)
        XCTAssertEqual(told.count, 1)
        controller.setPrivacyMuted(false)
        XCTAssertEqual(told.count, 1, "opening is not closing")
        controller.forget(.last15Minutes)
        XCTAssertEqual(told.count, 2)
        controller.forgetSession(id: "none")
        XCTAssertEqual(told.count, 3)
    }

    func testRewriteKeepsItsDeadlineAndTheMainThreadAlive() {
        let desk = Desk()
        let services = MacServices(desk.actions { _ in
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume() } }
            return "Send the quarterly numbers to the whole team before lunch."
        }, deadline: 0.4)
        var nested: String?
        // As a key press comes in: from outside, to this thread's run loop. Not a timer, which macOS
        // holds back in a process that is not in front.
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
            // Asked again while it waits: that one is not kept waiting as well.
            nested = services.rewrite("another text", bundleID: nil)
        }
        let started = Date()
        XCTAssertEqual(services.rewrite(Self.said, bundleID: nil), Self.said)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(nested, "another text", "the event tap would have been stuck")
    }

    func testTheServicesFileNamesWhatTheProviderAnswers() throws {
        let url = repository.appendingPathComponent("native/Resources/InfoPlist.d/services.plist")
        let services = try XCTUnwrap(NSDictionary(contentsOf: url)?["NSServices"] as? [[String: Any]])
        XCTAssertEqual(services.compactMap { ($0["NSMenuItem"] as? [String: String])?["default"] },
                       ["Rewrite with Yap", "Read Aloud in Yap", "Pin Selection to Active Meeting", "Transcribe File in Yap"])
        let provider = MacServicesProvider(MacServices(MacSystemActions()))
        for service in services {
            let message = try XCTUnwrap(service["NSMessage"] as? String)
            XCTAssertTrue(provider.responds(to: Selector("\(message):userData:error:")), message)
            XCTAssertEqual(service["NSPortName"] as? String, "Yap")
        }
        let timeout = try XCTUnwrap(Double(try XCTUnwrap(services[0]["NSTimeout"] as? String)))
        XCTAssertGreaterThan(timeout / 1000, MacServices.rewriteDeadline)
        XCTAssertNotNil(services[0]["NSReturnTypes"])
        XCTAssertEqual(services[3]["NSSendFileTypes"] as? [String], ["public.audio"])

        // With the base Info.plist's own keys, none of which it may repeat.
        let script = try String(contentsOf: repository.appendingPathComponent("scripts/build-native.mjs"), encoding: .utf8)
        XCTAssertFalse(script.contains("<key>NSServices</key>"))
    }

    /// The whole of it with a word that must not be anywhere in the log.
    func testNothingThatGoesThroughIsLogged() async throws {
        let secret = "zanzibar", desk = Desk()
        let log = try await capturingLog { [self] in
            for answer in ["Send the \(secret) numbers to the whole team before lunch.", "Visit https://\(secret).example now"] {
                // A word the model made up, too: the reason for turning it down has it.
                _ = await polish("send the numbers to the whole team before lunch", with: StubModel { _ in answer })
                _ = await polish("send the \(secret) numbers to the whole team before lunch", with: StubModel { _ in answer })
                await MainActor.run {
                    let services = MacServices(desk.actions { _ in answer }, deadline: 1)
                    _ = services.rewrite("send the \(secret) numbers to the whole team before lunch", bundleID: nil)
                    try? services.pin(secret)
                    desk.isRecording = false
                    try? services.pin(secret)
                    try? services.readAloud(secret)
                    try? services.transcribe([URL(fileURLWithPath: "/tmp/\(secret).wav")])
                }
            }
            struct Quoting: Error, CustomStringConvertible { let description: String }
            _ = await polish(with: StubModel { _ in throw Quoting(description: secret) })
        }
        XCTAssertTrue(log.contains("rejected edit (novel_word)"), "the reason, without the word")
        XCTAssertFalse(log.localizedCaseInsensitiveContains(secret), log)
        XCTAssertFalse(desk.said.joined().localizedCaseInsensitiveContains(secret))
        // And the only line this pack writes is a fixed one.
        for file in try swiftFiles(in: "SystemCraft") {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") where line.contains("Log.") || line.contains("print(") {
                XCTAssertTrue(line.contains("transcript clip: not exported"), String(line))
            }
        }
    }

    // MARK: - #13 Drag-out

    /// What a meeting's own recorder leaves in the manifest. Without a host time, what a combined one has.
    private func recorded(in folder: URL, hostTime: UInt64 = 7) throws {
        try MeetingStore.appendManifestEvent(.chunkClosed(MeetingChunkRecord(
            channel: .mic, index: 0, filename: "000000.wav", startSampleIndex: 0, frameCount: 960_000, sampleRate: 16_000,
            anchors: [MeetingTimeAnchor(sampleIndex: 0, hostTime: hostTime, sessionSeconds: 0)])), in: folder)
    }

    private func save(_ doc: MeetingTranscriptDocument, in folder: URL) throws {
        try JSONEncoder().encode(doc).write(to: folder.appendingPathComponent("transcript.json"))
    }

    private func word(_ text: String, _ start: Double, _ end: Double, isTimed: Bool? = true) -> MeetingWord {
        MeetingWord(text: text, start: start, end: end, confidence: 1, speakerId: "S1", channel: .mic, isTimed: isTimed)
    }

    /// One minute: a voice at 440 Hz throughout, and somebody who muted themselves from 20 to 22 s.
    private func session(isAmbient: Bool = false) throws -> (URL, MeetingTranscriptDocument) {
        let folder = tmp.appendingPathComponent("session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var muted = MeetingSegment(speakerId: "MUTED", start: 20, end: 22, text: "")
        muted.isPeerMutedRedaction = true
        var doc = MeetingTranscriptDocument(
            id: folder.lastPathComponent, title: "Budget", createdAt: "2026-12-23T10:00:00Z", captureMode: .singleMic, speakers: [],
            segments: [
                MeetingSegment(id: "one", speakerId: "S1", speakerLabel: "Ada", start: 10, end: 14, text: "The budget is final.",
                               words: ["The", "budget", "is", "final."].enumerated().map { word($1, 10 + Double($0), 11 + Double($0)) }),
                MeetingSegment(id: "two", speakerId: "S1", speakerLabel: "Ada", start: 18, end: 24, text: "Around the redaction."),
                muted,
            ])
        doc.isAmbient = isAmbient
        doc.ambientClockVersion = isAmbient ? 2 : nil
        doc.excludedAudioSpans = isAmbient ? [] : nil
        if !isAmbient { try recorded(in: folder) }
        try JSONEncoder().encode(doc).write(to: folder.appendingPathComponent("transcript.json"))
        let tone = (0..<60 * 16_000).map { Float(sin(Double($0) * 2 * .pi * 440 / 16_000)) * 0.5 }
        try DictationAudioStore.wavData(tone).write(to: folder.appendingPathComponent("audio.wav"))
        return (folder, doc)
    }

    private func clip(_ doc: MeetingTranscriptDocument, _ index: Int, in folder: URL, hasAudio: Bool = true) throws -> TranscriptClip {
        try XCTUnwrap(TranscriptClip(
            turn: doc.segments[index], speaker: "Ada", clock: "00:10", session: folder, isAmbient: doc.isAmbient, hasAudio: hasAudio))
    }

    private func seconds(_ url: URL) throws -> Double { (Double(try Data(contentsOf: url).count) - 44) / 32_000 }

    func testALineIsDraggedOutAsTextMarkdownAndSound() throws {
        let (folder, doc) = try session()
        let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(doc, 0, in: folder), gate: TranscriptGate(privacy: { .open })))
        let board = NSPasteboard(name: .init("yap-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        XCTAssertTrue(Set(promise.writableTypes(for: board)).isSuperset(of: [.string, TranscriptClipPromise.markdownType]))
        XCTAssertGreaterThan(promise.writableTypes(for: board).count, 2, "and the file promise")
        XCTAssertEqual(promise.pasteboardPropertyList(forType: .string) as? String, "[00:10] Ada: The budget is final.")
        XCTAssertEqual(promise.pasteboardPropertyList(forType: TranscriptClipPromise.markdownType) as? String,
                       "**Ada · 00:10**\n\n> The budget is final.\n")
        let name = promise.filePromiseProvider(promise, fileNameForType: promise.fileType)
        XCTAssertEqual(name, "Yap 00-10.wav")
        let file = tmp.appendingPathComponent(name)
        try promise.fulfil(at: file)
        XCTAssertEqual(try seconds(file), 4, accuracy: 0.05)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        let words = try XCTUnwrap(TranscriptClipPromise.make(try clip(doc, 0, in: folder, hasAudio: false), gate: TranscriptGate(privacy: { .open })))
        let note = tmp.appendingPathComponent("note.md")
        try words.fulfil(at: note)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "**Ada · 00:10**\n\n> The budget is final.\n")
    }

    func testNothingLeavesASealedSessionAtTheStartOrAtTheDrop() throws {
        let (folder, doc) = try session(isAmbient: true)
        let clip = try clip(doc, 0, in: folder)
        let gate = TranscriptGate(privacy: { .open })
        let promise = try XCTUnwrap(TranscriptClipPromise.make(clip, gate: gate))
        let file = tmp.appendingPathComponent("drop.wav")

        // Sealed while the drag is on its way. The envelope alone is enough, whatever else is there.
        try Data("{}".utf8).write(to: folder.appendingPathComponent("vault.json"))
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: folder))
        XCTAssertThrowsError(try promise.fulfil(at: file)) { XCTAssertEqual($0 as? TranscriptGate.Refusal, .sealed) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(promise.pasteboardPropertyList(forType: .string))
        XCTAssertNil(promise.pasteboardPropertyList(forType: TranscriptClipPromise.markdownType))
        // And one that was sealed before is not picked up at all.
        XCTAssertNil(TranscriptClipPromise.make(clip, gate: gate))
    }

    func testALockThatComesOnMeanwhileStopsTheDrop() throws {
        let (folder, doc) = try session(isAmbient: true)
        let clip = try clip(doc, 0, in: folder), desk = Desk()
        let gate = TranscriptGate(privacy: { desk.privacy })
        let promise = try XCTUnwrap(TranscriptClipPromise.make(clip, gate: gate))
        for lock in [\MacSystemPrivacy.macLocked, \.privacyLocked, \.vaultLocked] {
            desk.privacy = .open
            desk.privacy[keyPath: lock] = true
            XCTAssertThrowsError(try promise.fulfil(at: tmp.appendingPathComponent("drop.wav")))
            XCTAssertNil(promise.pasteboardPropertyList(forType: .string))
            XCTAssertNil(TranscriptClipPromise.make(clip, gate: gate))
        }
        XCTAssertNil(TranscriptClipPromise.make(clip, gate: TranscriptGate()), "closed until the app opens it")

        // Between the last look and the end of the write: what was written goes again.
        let file = tmp.appendingPathComponent("late.wav")
        XCTAssertThrowsError(try TranscriptClip.write(Data("x".utf8), to: file, isAllowed: { false }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRedactedAndExcludedStretchesAreNotInTheClip() throws {
        let (folder, doc) = try session()
        // 18 to 24, without the redaction at 20 to 22, and without half a second said to Yap.
        try MeetingStore.appendManifestEvent(
            .dictationSpan(MeetingDictationSpan(startSessionSeconds: 23, endSessionSeconds: 23.5)), in: folder)
        let gate = TranscriptGate(privacy: { .open })
        let file = tmp.appendingPathComponent("clip.wav")
        try XCTUnwrap(TranscriptClipPromise.make(try clip(doc, 1, in: folder), gate: gate)).fulfil(at: file)
        XCTAssertEqual(try seconds(file), 3.5, accuracy: 0.05)

        XCTAssertNil(TranscriptClip(turn: doc.segments[2], speaker: "", clock: "", session: folder, isAmbient: false, hasAudio: true))
        // Redacted, or gone, since the drag began.
        var later = doc
        later.segments[0].isPeerMutedRedaction = true
        later.segments.remove(at: 1)
        try JSONEncoder().encode(later).write(to: folder.appendingPathComponent("transcript.json"))
        for index in [0, 1] {
            let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(doc, index, in: folder), gate: gate))
            XCTAssertNil(promise.pasteboardPropertyList(forType: .string))
            XCTAssertThrowsError(try promise.fulfil(at: tmp.appendingPathComponent("gone.wav"))) {
                XCTAssertEqual($0 as? TranscriptClip.Failure, .gone)
            }
        }
    }

    /// The words are read again at the drop, as the sound is, and lose the same stretches.
    func testDraggedTextLosesTheExcludedWords() throws {
        let (folder, original) = try session()
        var doc = original
        doc.segments[0].words = [word("The", 10, 10.4), word("secret", 11, 11.4), word("budget", 13.4, 14)]
        try JSONEncoder().encode(doc).write(to: folder.appendingPathComponent("transcript.json"))
        let gate = TranscriptGate(privacy: { .open })
        let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(doc, 0, in: folder, hasAudio: false), gate: gate))
        XCTAssertEqual(promise.pasteboardPropertyList(forType: .string) as? String, "[00:10] Ada: The budget is final.")
        try MeetingStore.appendManifestEvent(
            .dictationSpan(MeetingDictationSpan(startSessionSeconds: 10.9, endSessionSeconds: 11.6)), in: folder)
        XCTAssertEqual(promise.pasteboardPropertyList(forType: .string) as? String, "[00:10] Ada: The budget")
        let file = tmp.appendingPathComponent("words.md")
        try promise.fulfil(at: file)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("secret"))

        // A moment over a redaction keeps the user's own note and none of what was heard.
        // A bookmark is only what was heard.
        for (note, expected) in [("Ask about this", "[00:21] Ask about this"), (nil, nil)] {
            let moment = MeetingMoment(
                id: "m", timestampSeconds: 21, windowStart: 18, windowEnd: 25, userNote: note, finalSummary: "secret summary",
                sourceQuote: "secret quote")
            MeetingStore.saveMoments([moment], in: folder)
            let dragged = try XCTUnwrap(TranscriptClip(moment: moment, session: folder, isAmbient: false, hasAudio: false))
            let promise = try XCTUnwrap(TranscriptClipPromise.make(dragged, gate: gate))
            XCTAssertEqual(promise.pasteboardPropertyList(forType: .string) as? String, expected)
        }
    }

    /// Which words of it were not for the meeting cannot be told, so none of it goes.
    func testATurnWithoutTimesIsNotDraggedOutAtAllWhenPartOfItIsExcluded() throws {
        let (folder, original) = try session()
        let gate = TranscriptGate(privacy: { .open })
        try MeetingStore.appendManifestEvent(
            .dictationSpan(MeetingDictationSpan(startSessionSeconds: 11, endSessionSeconds: 11.5)), in: folder)
        func evenly(_ isTimed: Bool?) -> [MeetingWord] {
            ["The", "secret", "budget", "is"].enumerated().map { word($1, 10 + Double($0), 11 + Double($0), isTimed: isTimed) }
        }
        let refused: [[MeetingWord]] = [
            [],
            // No time at all, also when it is only one of them, or is where the turn is.
            [word("The", 0, 0), word("budget", 0, 0)],
            [word("The", 10, 11), word("secret", 0, 0), word("budget", 13, 14)],
            [word("The", 10, 11), word("secret", 12, 12), word("budget", 13, 14)],
            [word("The", 10, 11), word("budget", .infinity, .infinity)],
            // Another clock, out of order, or not all of the turn.
            [word("The", 70, 71)],
            [word("The", 10, 10.9), word("budget", 13, 14), word("secret", 12, 12.5)],
            [word("The", 10, 10.9), word("secret", 12, 12.5)],
            [word("secret", 12, 12.5), word("budget", 13, 14)],
            // Worked out from the text, or from before anybody noted that. One is enough.
            evenly(nil), evenly(false),
            [word("The", 10, 10.9), word("secret", 12, 12.7, isTimed: nil), word("budget", 13, 14)],
        ]
        for words in refused {
            var doc = original
            doc.segments[0].words = words
            let encoder = JSONEncoder()
            encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
            try encoder.encode(doc).write(to: folder.appendingPathComponent("transcript.json"))
            let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(original, 0, in: folder, hasAudio: false), gate: gate))
            XCTAssertNil(promise.pasteboardPropertyList(forType: .string))
            XCTAssertNil(promise.pasteboardPropertyList(forType: TranscriptClipPromise.markdownType))
            let file = tmp.appendingPathComponent("turn.md")
            XCTAssertThrowsError(try promise.fulfil(at: file))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        // Spread over a piece that had the excluded stretch in it, or maybe: the secret may be in the
        // turn beside it.
        for (name, words, start, goes) in Self.besideAnExclusion {
            var doc = original
            doc.segments = [beside(words, at: start)]
            try save(doc, in: folder)
            let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(original, 0, in: folder, hasAudio: false), gate: gate))
            XCTAssertEqual(promise.pasteboardPropertyList(forType: .string) != nil, goes, "\(name) at \(start)")
            let file = tmp.appendingPathComponent("\(UUID().uuidString).md")
            XCTAssertEqual((try? promise.fulfil(at: file)) != nil, goes, "\(name) at \(start)")
        }
        // A word half inside goes as well. One that ends where it begins stays.
        var doc = original
        doc.segments[0].words = [word("The", 10, 11), word("secret", 11.4, 11.9), word("budget", 11.9, 14)]
        try save(doc, in: folder)
        let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(original, 0, in: folder, hasAudio: false), gate: gate))
        XCTAssertEqual(promise.pasteboardPropertyList(forType: .string) as? String, "[00:10] Ada: The budget")
    }

    /// Turns of two seconds near something excluded from 11 to 11.5: how their two words were timed,
    /// none for a turn without words, and whether they may go.
    private static let besideAnExclusion: [(name: String, words: [Bool?], start: Double, goes: Bool)] = [
        ("spread", [false, false], 30, false), ("spread", [false, false], 39.4, false), ("spread", [false, false], 39.5, true),
        ("from before", [nil, nil], 30, false), ("from before", [nil, nil], 39.4, false), ("from before", [nil, nil], 39.5, true),
        ("one of them from before", [true, nil], 30, false),
        ("without words", [], 30, false), ("without words", [], 39.5, true),
        ("heard", [true, true], 30, true), ("heard", [true, true], 11.5, true),
    ]

    private func beside(_ words: [Bool?], at start: Double) -> MeetingSegment {
        MeetingSegment(
            id: "one", speakerId: "S1", speakerLabel: "Ada", start: start, end: start + 2, text: "maybe secret",
            words: zip(["maybe", "secret"], words).enumerated().map {
                word($1.0, start + Double($0), start + Double($0) + 1, isTimed: $1.1)
            })
    }

    /// A bookmark on a turn that may not go does not take its words out either.
    func testAMomentGoesOnlyWhereItsTurnsMay() throws {
        let (folder, original) = try session()
        let gate = TranscriptGate(privacy: { .open })
        try MeetingStore.appendManifestEvent(
            .dictationSpan(MeetingDictationSpan(startSessionSeconds: 11, endSessionSeconds: 11.5)), in: folder)
        func check(_ moment: MeetingMoment, _ goes: Bool, _ message: String, line: UInt = #line) throws {
            for note in [nil, "Mine"] {
                var moment = moment
                moment.userNote = note
                moment.autoDraft = "secret draft"
                moment.finalSummary = "secret summary"
                MeetingStore.saveMoments([moment], in: folder)
                let dragged = try XCTUnwrap(TranscriptClip(moment: moment, session: folder, isAmbient: false, hasAudio: false))
                let promise = try XCTUnwrap(TranscriptClipPromise.make(dragged, gate: gate))
                let file = tmp.appendingPathComponent("\(UUID().uuidString).md")
                try? promise.fulfil(at: file)
                let taken = [
                    promise.pasteboardPropertyList(forType: .string) as? String,
                    promise.pasteboardPropertyList(forType: TranscriptClipPromise.markdownType) as? String,
                    try? String(contentsOf: file, encoding: .utf8),
                ]
                for text in taken {
                    XCTAssertEqual(text?.contains("secret") ?? false, goes, message, line: line)
                    // What the user wrote is theirs. Without that, there is nothing to take.
                    XCTAssertEqual(text?.contains("Mine") ?? false, note != nil, message, line: line)
                    XCTAssertEqual(text != nil, goes || note != nil, message, line: line)
                }
            }
        }
        for (name, words, start, goes) in Self.besideAnExclusion {
            var doc = original
            doc.segments = [beside(words, at: start)]
            try save(doc, in: folder)
            // As the bookmark button makes it.
            MeetingStore.saveMoments([], in: folder)
            let made = MeetingStore.toggleTurnBookmark(
                segmentId: "one", start: start, end: start + 2, quote: "maybe secret", speakerNames: ["Ada"], in: folder)
            try check(try XCTUnwrap(made.moments.first), goes, "\(name) at \(start)")
        }

        // One such turn among those it was made of is enough, also where it only begins in the window.
        var doc = original
        var heard = beside([true, true], at: 41)
        heard.id = "two"
        doc.segments = [beside([nil, nil], at: 39), heard]
        try save(doc, in: folder)
        func pinned(_ start: Double, _ segment: String?) -> MeetingMoment {
            MeetingMoment(id: "m", timestampSeconds: 42, windowStart: start, windowEnd: 45, sourceQuote: "secret quote", segmentId: segment)
        }
        try check(pinned(40.5, "two"), false, "with the turn before")
        try check(pinned(41.5, "two"), true, "without it")

        // A quote that is not from this transcript: from the live preview, or from the one before.
        doc.segments = [beside([true, true], at: 38)]
        try save(doc, in: folder)
        try check(pinned(38, "one"), true, "from here")
        try check(pinned(38, nil), false, "live")
        try check(pinned(38, "gone"), false, "from the one before")
        try check(pinned(39.5, nil), true, "live, and far enough")
    }

    /// Only the recognizer's own times count as times, all the way to the transcript.
    func testWordsKnowWhetherTheRecognizerTimedThem() throws {
        func heard(_ text: String, _ tokens: [TokenTiming]?) -> [MeetingWord] {
            MeetingASRRunner.extractWords(
                from: ASRResult(text: text, confidence: 1, duration: 4, processingTime: 0, tokenTimings: tokens),
                offsetSeconds: 10, chunkDuration: 4, channel: .mic, speakerId: "S1")
        }
        func token(_ text: String, _ start: Double, _ end: Double) -> TokenTiming {
            TokenTiming(token: text, tokenId: 1, startTime: start, endTime: end, confidence: 1)
        }
        XCTAssertEqual(heard("the budget", [token("▁the", 0, 0.4), token("▁budget", 1, 4)]).map(\.isTimed), [true, true])
        let spread = heard("the secret budget is", nil)
        XCTAssertEqual(spread.map(\.start), [10, 11, 12, 13], "they look like times")
        XCTAssertEqual(spread.map(\.isTimed), [false, false, false, false])
        XCTAssertEqual(heard("the budget", [token("▁the", 1, 1), token("▁budget", 1, 4)]).map(\.isTimed), [nil, true])

        // Words that were changed since: the ones that stayed keep their times.
        let words = [word("the", 10, 11), word("fluid", 11, 12), word("audio", 12, 13), word("test", 13, 14)]
        func changed(_ text: String) -> [Bool?] {
            MeetingVocabularyCorrector.reconcileWords(words, updatedText: text).map(\.isTimed)
        }
        XCTAssertEqual(changed("The fluid audio test."), [true, true, true, true])
        XCTAssertEqual(changed("the FluidAudio test"), [true, nil, true])
        XCTAssertEqual(changed("the very fluid audio test"), [true, nil, true, true, true])
        XCTAssertEqual(changed("the FluidAudio unit test"), [true, nil, nil, true], "as many words, not the same ones")

        // What a transcript from before says, and that it is kept.
        let old = #"{"text":"hi","start":0,"end":1,"confidence":1,"speakerId":"A","channel":"mic","isOverlap":false}"#
        XCTAssertNil(try JSONDecoder().decode(MeetingWord.self, from: Data(old.utf8)).isTimed)
        XCTAssertEqual(try JSONDecoder().decode(MeetingWord.self, from: JSONEncoder().encode(words[0])), words[0])
        let slice = MeetingTranscriptDocument(
            id: "slice", title: "", createdAt: "", captureMode: .singleMic, speakers: [MeetingSpeaker(id: "S1", displayName: "Ada")],
            segments: [MeetingSegment(speakerId: "S1", start: 10, end: 14, text: "the budget", words: [words[0], word("budget", 12, 14, isTimed: nil)])])
        let stitcher = CrossSliceSpeakerStitcher()
        _ = stitcher.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 60, overlapPrefixSeconds: 0, doc: slice)
        XCTAssertEqual(stitcher.committedSegments.first?.words.map(\.isTimed), [true, nil])
    }

    func testWhatIsKeptOfARange() {
        XCTAssertEqual(RecordingExclusions.kept(of: 0...10, without: []), [0...10])
        XCTAssertEqual(RecordingExclusions.kept(of: 0...10, without: [4...6, 2...5, 9...20, -3...1]), [1...2, 6...9])
        XCTAssertEqual(RecordingExclusions.kept(of: 0...10, without: [-1...11]), [])
        XCTAssertEqual(RecordingExclusions.kept(of: 0...10, without: [20...30]), [0...10])
    }

    /// Whether anything of it was said to Yap has to be written down. A pause between two words says
    /// nothing, and neither does its absence.
    func testSoundGoesOnlyWhereTheExcludedStretchesAreKnown() throws {
        let gate = TranscriptGate(privacy: { .open })
        func dragged(_ folder: URL, _ doc: MeetingTranscriptDocument) throws -> URL {
            let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(doc, 0, in: folder), gate: gate))
            let file = tmp.appendingPathComponent("\(UUID().uuidString)-\(promise.filePromiseProvider(promise, fileNameForType: promise.fileType))")
            try promise.fulfil(at: file)
            return file
        }
        // Written down: exactly those, a tenth of a second too, and nothing of a gap without words.
        var (folder, doc) = try session(isAmbient: true)
        doc.segments[0].words = [word("The", 10, 10.2), word("budget", 13.5, 14)]
        doc.excludedAudioSpans = [[11, 11.1], [13, 13.25]]
        try save(doc, in: folder)
        XCTAssertEqual(try seconds(try dragged(folder, doc)), 4 - 0.35, accuracy: 0.001)

        // Not written down, or not legibly: the words alone.
        for spans in [nil, [[11]], [[12, 11]]] as [[[Double]]?] {
            doc.excludedAudioSpans = spans
            try save(doc, in: folder)
            XCTAssertEqual(try dragged(folder, doc).pathExtension, "md")
        }
        // Nor is it known of one that was made a meeting since.
        doc.excludedAudioSpans = nil
        doc.isAmbient = false
        try save(doc, in: folder)
        XCTAssertEqual(try dragged(folder, doc).pathExtension, "md")

        // A meeting has them in its manifest, if it is the one that was recorded.
        (folder, doc) = try session()
        XCTAssertEqual(try dragged(folder, doc).pathExtension, "wav")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("manifest.jsonl"))
        XCTAssertEqual(try dragged(folder, doc).pathExtension, "md")
        try recorded(in: folder, hostTime: 0)
        XCTAssertEqual(try dragged(folder, doc).pathExtension, "md", "put together from others")
        // Known when the drag began, and not any more.
        try recorded(in: folder)
        let promise = try XCTUnwrap(TranscriptClipPromise.make(try clip(doc, 0, in: folder), gate: gate))
        let log = folder.appendingPathComponent("manifest.jsonl")
        try Data((try String(contentsOf: log, encoding: .utf8) + "{\"dictationSpan\":").utf8).write(to: log)
        XCTAssertThrowsError(try promise.fulfil(at: tmp.appendingPathComponent("late.wav"))) {
            XCTAssertEqual($0 as? TranscriptClip.Failure, .unreadable)
        }
    }

    /// The very samples: silence where it was excluded, and none of the silence in the clip.
    func testNotOneExcludedSampleIsInTheClip() throws {
        let (folder, original) = try session()
        let marked = (0..<60 * 16_000).map { (11 * 16_000..<12 * 16_000).contains($0) ? Float(0.9) : Float(0.1) }
        try DictationAudioStore.wavData(marked).write(to: folder.appendingPathComponent("audio.wav"))
        // Not on a sample, so that rounding the wrong way would show.
        try MeetingStore.appendManifestEvent(
            .dictationSpan(MeetingDictationSpan(startSessionSeconds: 11 - 0.4 / 16_000, endSessionSeconds: 12 - 0.6 / 16_000)), in: folder)
        try MeetingStore.appendManifestEvent(
            .dictationSpan(MeetingDictationSpan(startSessionSeconds: 11.5, endSessionSeconds: 12 + 0.4 / 16_000)), in: folder)
        let data = try clip(original, 0, in: folder).export().dropFirst(44)
        let samples = data.withUnsafeBytes { raw in stride(from: 0, to: raw.count, by: 2).map { raw.loadUnaligned(fromByteOffset: $0, as: Int16.self) } }
        XCTAssertEqual(samples.count, 3 * 16_000, accuracy: 3)
        XCTAssertLessThan(try XCTUnwrap(samples.max()), Int16(0.2 * 32_767))
    }

    /// Ambient's own recorder, from a dictation in the middle of a conversation to the transcript.
    func testAmbientWritesDownWhatWasNotForIt() throws {
        func spans(_ takes: [(count: Int, isDictation: Bool)]) throws -> [[Double]]? {
            let controller = ambient()
            defer { controller.stop() }
            controller.sliceTranscriberOverride = { _, _ in
                MeetingTranscriptDocument(
                    id: "slice", title: "", createdAt: "", captureMode: .singleMic, speakers: [MeetingSpeaker(id: "A", displayName: "A")],
                    segments: [MeetingSegment(speakerId: "A", speakerLabel: "A", start: 0.5, end: 2.5, text: "this slice has been committed", channel: .mic)])
            }
            var config = Config()
            config.ambientEnabled = true
            config.ambientDeferOnBatteryThermal = false
            config.ambientEncryptWithSecureEnclave = false
            controller.applyConfig(config)
            let chunk = (0..<4_096).map { Float(sin(Double($0) * 0.2)) * 0.3 }
            for take in takes {
                controller.ingestLiveChunksForTesting(Array(repeating: (chunk, true), count: take.count), dictationActive: take.isDictation)
            }
            controller.setPrivacyMuted(true)
            XCTAssertTrue(controller.waitUntilQuiescentForTesting())
            let root = tmp.appendingPathComponent("Meetings")
            defer { try? FileManager.default.removeItem(at: root) }
            let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            return try XCTUnwrap(entries.compactMap(MeetingStore.loadTranscript).first, "\(entries.map(\.lastPathComponent))").excludedAudioSpans
        }
        XCTAssertEqual(try spans([(40, false)]), [], "none, and it says so")
        // To the end of what was still in the capture buffer.
        let second = 4_096.0 / 16_000, hold = CollabSourceZeroGate.readBackHoldSeconds
        let inside = try XCTUnwrap(try spans([(20, false), (8, true), (20, false)]))
        XCTAssertEqual(inside.count, 1)
        XCTAssertEqual(inside[0][0], 20 * second, accuracy: 0.01)
        XCTAssertEqual(inside[0][1], 28 * second + hold, accuracy: 0.01)
        // One that ended just before the episode began can still be at its start, and no further.
        let before = try XCTUnwrap(try spans([(8, true), (40, false)]))
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before[0][0], 0)
        XCTAssertEqual(before[0][1], hold, accuracy: 0.01)
    }

    /// Three hours in, an episode ends in the middle of a conversation and the last seconds of it are
    /// the first ones of the next. What was dictated in them, or before the next one has a slice, is
    /// written down in the next one too.
    func testARolloverTakesTheExcludedStretchesAlong() throws {
        let second = 4_096.0 / 16_000, hold = CollabSourceZeroGate.readBackHoldSeconds
        /// What each episode says was excluded, first one first, and what it kept of its beginning.
        func episodes(_ takes: [(count: Int, isDictation: Bool)]) throws -> [[[Double]]] {
            let controller = ambient()
            defer { controller.stop() }
            controller.episodeCapSeconds = 30
            controller.sliceTranscriberOverride = { _, _ in
                MeetingTranscriptDocument(
                    id: "slice", title: "", createdAt: "", captureMode: .singleMic, speakers: [MeetingSpeaker(id: "A", displayName: "A")],
                    segments: [MeetingSegment(speakerId: "A", speakerLabel: "A", start: 0.5, end: 2.5, text: "this slice has been committed", channel: .mic)])
            }
            var config = Config()
            config.ambientEnabled = true
            config.ambientDeferOnBatteryThermal = false
            config.ambientEncryptWithSecureEnclave = false
            controller.applyConfig(config)
            controller.applyCadenceForTesting(.fast)
            let chunk = (0..<4_096).map { Float(sin(Double($0) * 0.2)) * 0.3 }
            for take in takes {
                controller.ingestLiveChunksForTesting(Array(repeating: (chunk, true), count: take.count), dictationActive: take.isDictation)
            }
            controller.setPrivacyMuted(true)
            XCTAssertTrue(controller.waitUntilQuiescentForTesting())
            let root = tmp.appendingPathComponent("Meetings")
            defer { try? FileManager.default.removeItem(at: root) }
            let docs = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .compactMap(MeetingStore.loadTranscript).sorted { $0.metrics.durationSeconds > $1.metrics.durationSeconds }
            for doc in docs { XCTAssertNotNil(RecordingExclusions.ofSound(in: doc, manifest: []), "each says so itself") }
            return try docs.map { try XCTUnwrap($0.excludedAudioSpans) }
        }
        // The first slice is cut at a minute, 235 chunks in, and its last 10 seconds go on.
        let cut = 235, tail = Int((10 / second).rounded(.up))
        let plain = try episodes([(cut + 60, false)])
        XCTAssertEqual(plain, [[], []], "two episodes, and nothing excluded in either")

        func check(_ found: [[[Double]]], _ expected: [[(Double, Double)]], line: UInt = #line) {
            XCTAssertEqual(found.map(\.count), expected.map(\.count), line: line)
            for (spans, wanted) in zip(found, expected) {
                for (span, want) in zip(spans, wanted) {
                    XCTAssertEqual(span[0], want.0 * second, accuracy: second * 1.01, line: line)
                    XCTAssertEqual(span[1], want.1 * second + hold, accuracy: second * 1.01, line: line)
                }
            }
        }
        // In the tail: in both.
        check(try episodes([(cut - 20, false), (8, true), (72, false)]),
              [[(Double(cut - 20), Double(cut - 12))], [(Double(tail - 20), Double(tail - 12))]])
        // Before the tail: not in the next one.
        check(try episodes([(cut - 100, false), (8, true), (152, false)]), [[(Double(cut - 100), Double(cut - 92))], []])
        // While the next one has no slice yet.
        check(try episodes([(cut + 10, false), (8, true), (42, false)]), [[], [(Double(tail + 10), Double(tail + 18))]])
        // Across the cut.
        check(try episodes([(cut - 4, false), (10, true), (54, false)]),
              [[(Double(cut - 4), Double(cut))], [(Double(tail - 4), Double(tail + 6))]])
    }

    /// The parts bring what was excluded along, moved to where they are now.
    func testACombinedMeetingKeepsWhatWasExcluded() throws {
        let root = tmp.appendingPathComponent("Meetings", isDirectory: true)
        func part(_ id: String, _ createdAt: String, known: Bool) throws {
            let (made, original) = try session()
            let folder = MeetingStore.sessionDirectory(id: id, root: root)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: made, to: folder)
            var doc = original
            doc.id = id
            doc.createdAt = createdAt
            try save(doc, in: folder)
            if !known { try FileManager.default.removeItem(at: folder.appendingPathComponent("manifest.jsonl")) }
            else { try MeetingStore.appendManifestEvent(.dictationSpan(MeetingDictationSpan(startSessionSeconds: 5, endSessionSeconds: 6)), in: folder) }
        }
        try part("a", "2026-12-23T10:00:00Z", known: true)
        try part("b", "2026-12-23T11:00:00Z", known: true)
        try part("c", "2026-12-23T12:00:00Z", known: false)
        let both = try MeetingStore.combineSessions(ids: ["a", "b"], root: root)
        XCTAssertEqual(both.document.excludedAudioSpans?.sorted { $0[0] < $1[0] }, [[5, 6], [20, 22], [65, 66], [80, 82]])
        XCTAssertNotNil(RecordingExclusions.ofSound(in: both.document, manifest: MeetingStore.readManifest(in: both.directory)))
        let unsure = try MeetingStore.combineSessions(ids: ["a", "c"], root: root)
        XCTAssertNil(unsure.document.excludedAudioSpans)
        XCTAssertNil(RecordingExclusions.ofSound(in: unsure.document, manifest: MeetingStore.readManifest(in: unsure.directory)))
    }

    /// A link in place of any file of the session, or of the folder, gives nothing of what it points at.
    func testAClipIsNeverReadThroughALink() throws {
        let files = FileManager.default, gate = TranscriptGate(privacy: { .open })
        let (other, _) = try session()
        for name in ["transcript.json", "manifest.jsonl", "audio.wav"] {
            let (folder, doc) = try session()
            let clip = try clip(doc, 0, in: folder)
            let promise = try XCTUnwrap(TranscriptClipPromise.make(clip, gate: gate))
            try files.removeItem(at: folder.appendingPathComponent(name))
            try files.createSymbolicLink(at: folder.appendingPathComponent(name), withDestinationURL: other.appendingPathComponent(name))
            XCTAssertThrowsError(try promise.fulfil(at: tmp.appendingPathComponent("drop.wav")), name)
            if name != "audio.wav" {
                XCTAssertNil(promise.pasteboardPropertyList(forType: .string), name)
                XCTAssertThrowsError(try clip.export(), name)
            }
        }
        let (folder, _) = try session()
        let moment = MeetingMoment(id: "m", timestampSeconds: 12, windowStart: 10, windowEnd: 14, userNote: "Mine", sourceQuote: "quote")
        MeetingStore.saveMoments([moment], in: other)
        try files.createSymbolicLink(
            at: folder.appendingPathComponent("moments.json"), withDestinationURL: other.appendingPathComponent("moments.json"))
        let dragged = try XCTUnwrap(TranscriptClip(moment: moment, session: folder, isAmbient: false, hasAudio: true))
        XCTAssertThrowsError(try dragged.export())
        XCTAssertNil(dragged.refreshed())

        // The folder itself, or one above it.
        let alias = tmp.appendingPathComponent("alias"), above = tmp.appendingPathComponent("above")
        try files.createSymbolicLink(at: alias, withDestinationURL: other)
        try files.createSymbolicLink(at: above, withDestinationURL: tmp)
        for link in [alias, above.appendingPathComponent(other.lastPathComponent)] {
            XCTAssertThrowsError(try RecordingFolder(link)) { XCTAssertEqual($0 as? RecordingFolder.Failure, .refused) }
        }
    }

    /// What was opened is what is read, though another file has the name by then.
    func testAClipReadsWhatItOpened() throws {
        let (folder, _) = try session()
        let open = try RecordingFolder(folder)
        let sound = try XCTUnwrap(open.audio())
        try FileManager.default.removeItem(at: folder.appendingPathComponent("audio.wav"))
        try DictationAudioStore.wavData([Float](repeating: 0, count: 1_600)).write(to: folder.appendingPathComponent("audio.wav"))
        XCTAssertEqual(sound.file.length, 60 * 16_000)
        // The folder as well: moved away, and a sealed one put in its place.
        try FileManager.default.moveItem(at: folder, to: tmp.appendingPathComponent("moved"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNotNil(try open.transcript())
        try Data("{}".utf8).write(to: folder.appendingPathComponent("vault.json"))
        XCTAssertThrowsError(try RecordingFolder(folder)) { XCTAssertEqual($0 as? RecordingFolder.Failure, .sealed) }
    }

    func testAnExportFollowsNoLinkAndOverwritesNothing() throws {
        let files = FileManager.default, data = Data("clip".utf8)
        let victim = tmp.appendingPathComponent("victim"), link = tmp.appendingPathComponent("link.wav")
        try Data("untouched".utf8).write(to: victim)
        try files.createSymbolicLink(at: link, withDestinationURL: victim)
        let dangling = tmp.appendingPathComponent("dangling.wav"), nowhere = tmp.appendingPathComponent("nowhere")
        try files.createSymbolicLink(at: dangling, withDestinationURL: nowhere)
        let real = tmp.appendingPathComponent("real", isDirectory: true), alias = tmp.appendingPathComponent("alias")
        try files.createDirectory(at: real, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: real)
        let parent = URL(fileURLWithPath: real.path + "/../real/x.wav")
        for target in [link, dangling, victim, alias.appendingPathComponent("x.wav"), parent] {
            XCTAssertThrowsError(try TranscriptClip.write(data, to: target, isAllowed: { true }), target.path)
        }
        XCTAssertEqual(try Data(contentsOf: victim), Data("untouched".utf8))
        XCTAssertFalse(files.fileExists(atPath: nowhere.path))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: real.path), [])
        try TranscriptClip.write(data, to: real.appendingPathComponent("x.wav"), isAllowed: { true })
        XCTAssertEqual(try Data(contentsOf: real.appendingPathComponent("x.wav")), data)

        // A session folder that is a link is not one of Yap's.
        XCTAssertEqual(TranscriptGate(privacy: { .open }).refusal(for: alias, isAmbient: false), .unavailable)
    }

    // MARK: - #14 Trackpad

    func testDetentsCrossedOnTheWay() {
        let detents = TrackpadDetents([30, 10, 20, 10, .nan, .infinity])
        XCTAssertEqual(detents.positions, [10, 20, 30])
        XCTAssertEqual(detents.detents(crossedBetween: 0, and: 25), [10, 20])
        XCTAssertEqual(detents.detents(crossedBetween: 25, and: 0), [20, 10])
        XCTAssertEqual(detents.detents(crossedBetween: 11, and: 19), [])
        XCTAssertEqual(detents.detents(crossedBetween: 20, and: 20), [])
        XCTAssertEqual(detents.detents(crossedBetween: .nan, and: 20), [])
        XCTAssertEqual(TrackpadDetents([Double]()).detents(crossedBetween: 0, and: 100), [])
        // Landed on: felt once on the way in, from either side, and not on the way out.
        for (old, new, felt) in [(15.0, 20.0, [20.0]), (20, 25, []), (25, 20, [20]), (20, 15, [])] {
            XCTAssertEqual(detents.detents(crossedBetween: old, and: new), felt, "\(old) to \(new)")
        }
        // However it is cut up, a movement passes each one once.
        var felt: [Double] = []
        for step in stride(from: 0.0, to: 40, by: 2.5) { felt += detents.detents(crossedBetween: step, and: step + 2.5) }
        XCTAssertEqual(felt, [10, 20, 30])
    }

    func testTapsAreRateLimitedAndCanBeSwitchedOff() {
        var time: TimeInterval = 100, taps = 0
        let haptics = TrackpadHaptics(now: { time }, tap: { taps += 1 })
        let detents = TrackpadDetents((0..<1_000).map(Double.init))
        XCTAssertFalse(haptics.scrubbed(from: 0, to: 5, over: detents), "off until it is switched on")
        haptics.isEnabled = true
        XCTAssertTrue(haptics.scrubbed(from: 0, to: 500, over: detents))
        XCTAssertEqual(taps, 1, "one tap, however far")
        time += TrackpadHaptics.shortestGap / 2
        XCTAssertFalse(haptics.scrubbed(from: 500, to: 505, over: detents))
        time += TrackpadHaptics.shortestGap
        XCTAssertFalse(haptics.scrubbed(from: 505.1, to: 505.2, over: detents), "nothing passed")
        XCTAssertTrue(haptics.scrubbed(from: 505.2, to: 506, over: detents), "and that did not use up the turn")
        XCTAssertEqual(taps, 2)
    }

    func testDetentsStandAtMarksAndSpeakerChanges() throws {
        var content = PlaybackDeckContent()
        content.arcs = [PlaybackSpeakerArc(start: 3, end: 5, color: .red)]
        content.pins = [PlaybackPin(id: "a", time: 9, content: .mark)]
        XCTAssertEqual(content.detents.positions, [3, 9])
        let segments = [("A", 0.0), ("A", 4), ("B", 6), ("A", 8)].map { MeetingSegment(speakerId: $0.0, start: $0.1, end: $0.1 + 1, text: "x") }
        XCTAssertEqual(TrackpadDetents(segments: segments, runs: []).positions, [0, 6, 8])
        for file in ["Meeting/HardwareDecks/PlaybackHardwareDeck.swift", "Meeting/AmbientTimelinePieces.swift"] {
            XCTAssertTrue(try source(file).contains("TrackpadHaptics.shared.scrubbed("), file)
        }
    }

    func testOneForceClickForOnePress() {
        var tracker = ForceClickTracker()
        XCTAssertEqual([0, 1, 2, 2, 2, 1, 2, 0].map { tracker.reached(stage: $0) }, [false, false, true, false, false, false, true, false])

        let view = ForceClickView(frame: .zero)
        var clicks = 0
        view.action = { clicks += 1 }
        TrackpadHaptics.shared.isEnabled = false
        view.pressed(stage: 2)
        XCTAssertEqual(clicks, 0, "switched off")
        TrackpadHaptics.shared.isEnabled = true
        defer { TrackpadHaptics.shared.isEnabled = false }
        view.pressed(stage: 1)
        view.pressed(stage: 2)
        view.pressed(stage: 2)
        XCTAssertEqual(clicks, 1)
    }

    /// The real row in a real window: Force Click bookmarks, unless something is locked or sealed,
    /// and the row's own events reach the view that listens for it.
    @MainActor
    func testForceClickOnATranscriptLineAsksTheGate() throws {
        let (folder, doc) = try session(isAmbient: true)
        let store = AppStore(config: Config(), state: DaemonState())
        var bookmarked = 0
        store.onToggleAmbientTurnBookmark = { _, _, _, _, _, _ in bookmarked += 1 }
        let row = AmbientTurnRow(
            segment: doc.segments[0],
            speaker: AmbientSpeakerInfo(id: "S1", name: "Ada", isUnnamed: false, isYou: false, seconds: 4, index: 0, hasEmbedding: false),
            speakerColor: .primary, timeLabel: "0:10", hasAudio: true, isActive: false, isBookmarked: false, sessionId: doc.id,
            directory: folder, store: store, scheme: .light, onPlay: {})
        let host = NSHostingView(rootView: row.padding(10).frame(width: 520, height: 90, alignment: .top))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 90), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let area = try XCTUnwrap(views(host).compactMap { $0 as? ForceClickView }.first { !($0 is TranscriptDragView) })
        let grip = try XCTUnwrap(views(host).compactMap { $0 as? TranscriptDragView }.first)
        XCTAssertGreaterThan(area.frame.width, 400)
        XCTAssertEqual(grip.clip?.source, .turn(id: "one"))

        TrackpadHaptics.shared.isEnabled = true
        let desk = Desk()
        TranscriptGate.shared.open { desk.privacy }
        defer {
            TrackpadHaptics.shared.isEnabled = false
            TranscriptGate.shared.close()
        }
        func press(_ view: ForceClickView) -> Int {
            let before = bookmarked
            view.pressed(stage: 0)
            view.pressed(stage: 2)
            return bookmarked - before
        }
        XCTAssertEqual(press(area), 1)
        XCTAssertEqual(press(grip), 1)
        desk.privacy.privacyLocked = true
        XCTAssertEqual(press(area), 0)
        desk.privacy = .open
        try Data("{}".utf8).write(to: folder.appendingPathComponent("vault.json"))
        XCTAssertEqual(press(area) + press(grip), 0)

        // Somewhere in the row a press lands on the area itself, and not on what is drawn over it.
        let reached = stride(from: area.bounds.minX + 1, to: area.bounds.maxX, by: 3).contains { x in
            stride(from: area.bounds.minY + 1, to: area.bounds.maxY, by: 2).contains { y in
                host.superview.flatMap { host.hitTest($0.convert(NSPoint(x: x, y: y), from: area)) } === area
            }
        }
        XCTAssertTrue(reached, "no point of the row can be Force Clicked")
    }

    // MARK: - #19 Personal Voice

    private final class StubVoice: PersonalVoiceSynthesizer, @unchecked Sendable {
        var authorization = PersonalVoiceAuthorization.authorized
        var voice: String? = "mine"
        var spoken: [(text: String, voice: String)] = []
        var stops = 0
        var end: (() -> Void)?
        var events: [String] = []

        func voiceIdentifier() -> String? { voice }
        func speak(_ text: String, voice: String, ended: @escaping () -> Void) {
            spoken.append((text, voice))
            events.append("speak")
            end = ended
        }
        func stop() {
            stops += 1
            events.append("stop")
        }
    }

    private final class CallState: @unchecked Sendable {
        private let lock = NSLock()
        private var state = PersonalVoiceReader.Call.none
        var now: PersonalVoiceReader.Call {
            get { lock.withLock { state } }
            set { lock.withLock { state = newValue } }
        }
    }

    private func makeReader(at desk: Desk = Desk()) -> (PersonalVoiceReader, StubVoice, CallState, () -> [PersonalVoiceReader.Refusal]) {
        let voice = StubVoice(), call = CallState()
        let reader = PersonalVoiceReader(synthesizer: voice, call: { call.now })
        reader.pass = desk.actions().privacyPass
        var refusals: [PersonalVoiceReader.Refusal] = []
        reader.onRefusal = { refusals.append($0) }
        reader.onActive = { voice.events.append($0 ? "on" : "off") }
        return (reader, voice, call, { refusals })
    }

    private func settle(_ isDone: () -> Bool = { false }, for seconds: TimeInterval = 0.3) {
        let end = Date().addingTimeInterval(isDone() ? 0 : seconds)
        while !isDone(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testPersonalVoiceIsNobodysFallback() {
        let (reader, voice, _, refusals) = makeReader()
        XCTAssertFalse(reader.read("text"), "off, it leaves the text to Read Aloud")
        settle()
        XCTAssertTrue(voice.spoken.isEmpty)

        reader.isEnabled = true
        for state in [PersonalVoiceAuthorization.notDetermined, .denied, .unsupported] {
            voice.authorization = state
            XCTAssertTrue(reader.read("text"), "it says why, and nobody reads it in another voice")
        }
        settle()
        XCTAssertEqual(refusals(), [.notAllowed, .notAllowed, .notAllowed])
        voice.authorization = .authorized
        voice.voice = nil
        XCTAssertTrue(reader.read("text"))
        settle { refusals().count == 4 }
        XCTAssertEqual(refusals().last, .noVoice)
        XCTAssertTrue(voice.spoken.isEmpty)
        XCTAssertTrue(voice.events.isEmpty)
    }

    /// The microphones are shut before the first sound and opened after the last.
    func testTheReadBackIsBracketed() {
        let (reader, voice, _, _) = makeReader()
        reader.isEnabled = true
        XCTAssertTrue(reader.read("Hello **there**"))
        settle({ !voice.spoken.isEmpty }, for: 3)
        XCTAssertEqual(voice.spoken.map(\.voice), ["mine"])
        XCTAssertFalse(voice.spoken[0].text.contains("*"))
        XCTAssertEqual(voice.events, ["on", "speak"])
        voice.end?()
        XCTAssertEqual(voice.events, ["on", "speak", "off"])
        XCTAssertFalse(reader.stop(), "nothing left to stop")

        _ = reader.read("again")
        settle({ voice.spoken.count == 2 }, for: 3)
        XCTAssertTrue(reader.stop())
        XCTAssertEqual(voice.events.suffix(4), ["on", "speak", "stop", "off"])
        // Switched off while it was still getting ready.
        _ = reader.read("never")
        reader.isEnabled = false
        settle()
        XCTAssertEqual(voice.spoken.count, 2)
    }

    /// What a bracket does to a meeting's transcript: its span is one the pipeline leaves out.
    func testTheAppRecordsTheReadBackAsAnExcludedSpan() throws {
        let app = try source("App.swift")
        let start = try XCTUnwrap(app.range(of: "private func setReadBackActive(_ on: Bool) {"))
        let body = app[start.upperBound...].prefix(1_200)
        for part in ["meetingController.setReadBackActive(on)", "ambientController.readBackGate.setReadBack(on)",
                     "meetingController.recordExcludedSpan(", "syncAmbientDictationFlag()"] {
            XCTAssertTrue(body.contains(part), part)
        }
        XCTAssertTrue(app.contains("let busy = !phase.isIdle || speaker.isSpeaking || readBackSpanStartUptime != nil"))
        // A meeting that ends in the middle of it still learns when it began.
        XCTAssertEqual(app.components(separatedBy: "ttsSpanStartUptime ?? readBackSpanStartUptime").count - 1, 2)
    }

    func testItNeverSpeaksWhileAnythingIsLocked() throws {
        for lock in Self.locks {
            let desk = Desk()
            let (reader, voice, call, refusals) = makeReader(at: desk)
            reader.isEnabled = true
            desk.privacy[keyPath: lock] = true
            XCTAssertTrue(reader.read("text"), "and nobody else reads it")
            settle()
            XCTAssertEqual(refusals(), [.locked])

            // Between the key press and the first sound, on or over again.
            for isOver in [false, true] {
                desk.privacy = .open
                _ = reader.read("text")
                desk.lock(lock)
                if isOver { desk.privacy = .open }
                settle({ refusals().count == (isOver ? 3 : 2) }, for: 3)
            }
            XCTAssertEqual(refusals(), [.locked, .locked, .locked])
            XCTAssertTrue(voice.events.isEmpty)

            // While it speaks, also when nobody said so. The check for calls has nothing to do with it.
            call.now = .none
            _ = reader.read("text")
            settle({ !voice.spoken.isEmpty }, for: 3)
            desk.privacy[keyPath: lock] = true
            settle({ voice.stops > 0 }, for: 5)
            XCTAssertEqual(voice.events, ["on", "speak", "stop", "off"])
        }
        let closed = PersonalVoiceReader(synthesizer: StubVoice(), call: { .none })
        var refused: [PersonalVoiceReader.Refusal] = []
        closed.onRefusal = { refused.append($0) }
        closed.isEnabled = true
        _ = closed.read("text")
        XCTAssertEqual(refused, [.locked], "closed until the app opens it")

        // Told of a lock or a Forget, the pack stops it there and then.
        let pack = try source("SystemCraft/SystemCraftPack.swift")
        let told = try XCTUnwrap(pack.range(of: "func privacyClosed() {"))
        XCTAssertTrue(pack[told.upperBound...].prefix(120).contains("reader.stop()"))
        XCTAssertTrue(pack.contains("reader.pass = pass"))
    }

    /// One process that cannot be told is enough not to know. For a click it is not.
    func testAMicrophoneUserThatCannotBeToldMayBeOnACall() {
        typealias Reading = CallAudioGuard.ProcessReading
        func users(_ readings: Reading...) -> [CallAudioGuard.MicrophoneUser]? {
            CallAudioGuard.identifiedMicrophoneUsers(among: readings, ownPID: 1)
        }
        func call(_ readings: Reading...) -> PersonalVoiceReader.Call {
            PersonalVoiceReader.call(
                allowsSound: true, microphoneUsers: CallAudioGuard.identifiedMicrophoneUsers(among: readings, ownPID: 1), ownPID: 1)
        }
        let zoom = Reading(isRunningInput: true, pid: 9, bundleID: "us.zoom.xos")
        let siri = Reading(isRunningInput: true, pid: 3, bundleID: "com.apple.corespeechd")
        XCTAssertEqual(users(), [])
        XCTAssertEqual(users(zoom, siri)?.map(\.pid), [9, 3])
        XCTAssertEqual(call(siri), .none)
        for unknown in [
            Reading(isRunningInput: true, pid: 9, bundleID: nil), Reading(isRunningInput: true, pid: 9, bundleID: ""),
            Reading(isRunningInput: true, pid: nil, bundleID: "com.apple.corespeechd"), Reading(isRunningInput: nil, pid: 9, bundleID: "us.zoom.xos"),
            Reading(isRunningInput: nil, pid: nil, bundleID: nil),
        ] {
            XCTAssertNil(users(siri, unknown))
            XCTAssertEqual(call(siri, unknown), .unknown)
        }
        // Without the microphone it does not matter who it is, and Yap knows itself.
        XCTAssertEqual(users(Reading(isRunningInput: false, pid: nil, bundleID: nil)), [])
        XCTAssertEqual(users(Reading(isRunningInput: true, pid: 1, bundleID: nil), Reading(isRunningInput: nil, pid: 1, bundleID: nil)), [])
    }

    func testItNeverSpeaksDuringACall() {
        let (reader, voice, call, refusals) = makeReader()
        reader.isEnabled = true
        for state in [PersonalVoiceReader.Call.active, .unknown] {
            call.now = state
            _ = reader.read("text")
            settle({ false }, for: 0.2)
        }
        XCTAssertEqual(refusals(), [.onCall, .callUnknown])
        XCTAssertTrue(voice.spoken.isEmpty)

        // One that starts meanwhile ends it.
        call.now = .none
        _ = reader.read("text")
        settle({ !voice.spoken.isEmpty }, for: 3)
        reader.checkCall()
        settle()
        XCTAssertEqual(voice.stops, 0)
        call.now = .active
        reader.checkCall()
        settle({ voice.stops > 0 }, for: 3)
        XCTAssertEqual(voice.events, ["on", "speak", "stop", "off"])
        XCTAssertEqual(refusals().last, .onCall)
    }

    func testWhatCountsAsACall() {
        func state(_ allowsSound: Bool, _ users: [CallAudioGuard.MicrophoneUser]?) -> PersonalVoiceReader.Call {
            PersonalVoiceReader.call(allowsSound: allowsSound, microphoneUsers: users, ownPID: 1)
        }
        XCTAssertEqual(state(true, []), .none)
        XCTAssertEqual(state(false, []), .active, "CallAudioGuard has the first word")
        // On headphones the guard lets a click through. A voice is not a click.
        XCTAssertEqual(state(true, [.init(pid: 9, bundleID: "us.zoom.xos")]), .active)
        XCTAssertEqual(state(true, [.init(pid: 1, bundleID: "com.yap-dictate.app"), .init(pid: 3, bundleID: "com.apple.corespeechd")]), .none)
        XCTAssertEqual(state(true, nil), .unknown)
    }

    /// Played and nothing else, asked for in one place, and out of reach of everything that speaks
    /// by itself.
    func testTheVoiceIsNeverCapturedOrHandedOn() throws {
        var asking: [String] = [], reading: [String] = []
        for file in try swiftFiles() {
            let code = try String(contentsOf: file, encoding: .utf8), name = file.lastPathComponent
            XCTAssertFalse(code.contains("toBufferCallback") || code.contains("AVSpeechSynthesisProvider"), name)
            if code.contains("askForPermission {") { asking.append(name) }
            if code.contains("PersonalVoiceReader(") || code.contains("SystemPersonalVoice()") { reading.append(name) }
        }
        XCTAssertEqual(asking, ["PersonalVoiceSettings.swift"])
        XCTAssertEqual(Set(reading), ["PersonalVoiceReader.swift", "PersonalVoiceSettings.swift", "SystemCraftPack.swift"])
        XCTAssertFalse(try source("SystemCraft/PersonalVoiceReader.swift").contains(".write("))

        // Only the hotkey, the menu and the Service go through the function that can use it.
        let app = try source("App.swift")
        XCTAssertEqual(app.components(separatedBy: "systemPacks.readAloud(").count - 1, 1)
        XCTAssertEqual(app.components(separatedBy: "readAloud(textToNarrate(), mode:").count - 1, 2)
        XCTAssertEqual(app.components(separatedBy: "self.readAloud(text, mode: .smart)").count - 1, 1)
    }

    // MARK: - Helpers

    private func swiftFiles(in folder: String = "") throws -> [URL] {
        let root = repository.appendingPathComponent("native/Sources/yap-helper/\(folder)")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    /// Everything `Log.info` wrote to stderr while `body` ran, and nothing an earlier test wrote late.
    private func capturingLog(_ body: () async throws -> Void) async throws -> String {
        let url = tmp.appendingPathComponent("stderr.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        fflush(stderr)
        let saved = dup(STDERR_FILENO), descriptor = open(url.path, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        dup2(descriptor, STDERR_FILENO)
        close(descriptor)
        defer {
            fflush(stderr)
            dup2(saved, STDERR_FILENO)
            close(saved)
        }
        let start = "log-start-\(UUID().uuidString)", end = "log-end-\(UUID().uuidString)"
        Log.info(start)
        try await body()
        Log.info(end)
        for _ in 0..<500 {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if text.contains(end), let began = text.range(of: start) { return String(text[began.upperBound...]) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the log never caught up")
        return ""
    }

    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent("native/Sources/yap-helper/\(path)"), encoding: .utf8)
    }

    private func plist(_ content: [String: Any], _ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? tmp).appendingPathComponent(name)
        try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0).write(to: url)
        return url
    }

    private func fragments(_ files: [String: [String: Any]]) throws -> URL {
        let folder = tmp.appendingPathComponent("with a space \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, content) in files { _ = try plist(content, name, in: folder) }
        return folder
    }

    /// Runs the very step the build runs.
    private func merge(_ target: URL, _ folder: URL) throws -> (status: Int32, output: String) {
        let places = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let node = places.map({ $0 + "/node" }).first(where: FileManager.default.isExecutableFile) else {
            throw XCTSkip("node is not installed")
        }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [repository.appendingPathComponent("scripts/plist-fragments.mjs").path, target.path, folder.path]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
