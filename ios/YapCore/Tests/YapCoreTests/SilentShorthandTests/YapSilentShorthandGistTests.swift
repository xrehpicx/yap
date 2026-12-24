import XCTest
@testable import YapCore

/// Gist: which text is fragments, what is made of them at once, and what is taken from the model.
final class YapSilentShorthandGistTests: XCTestCase {
    private func context(
        _ before: String, start: Bool = true, selection: Bool = false, locked: Bool = false,
        _ change: (inout YapSilentTypingConfig) -> Void = { $0.gist = true }
    ) -> YapSilentContext {
        var config = YapSilentTypingConfig()
        change(&config)
        return YapSilentContext(
            before: before, startsAtFieldStart: start, hasSelection: selection,
            gate: YapSilentGate(config: config, isSensitiveField: false, isPrivacyLocked: locked, hasFullAccess: true))
    }

    private func write(_ text: String) -> String? {
        let context = context(text)
        return YapGist(in: context)?.edit(in: context, decoder: YapShorthandDecoder())?.inserted
    }

    // MARK: - Fragments

    func testWhereAFragmentEnds() {
        XCTAssertEqual(YapGist.split("running late\norder without me / back by 8; save a seat"),
                       ["running late", "order without me", "back by 8", "save a seat"])
        XCTAssertEqual(YapGist.split("open 24/7; see a.co/b"), ["open 24/7", "see a.co/b"])
        XCTAssertEqual(YapGist.split("- milk\n• eggs\n2. bread\n\n ; "), ["milk", "eggs", "bread"])
        XCTAssertEqual(YapGist.split("nice ;)"), ["nice ;)"])
        XCTAssertEqual(YapGist.split(" \n "), [])
    }

    func testOnlyTheLastBlockIsTaken() {
        XCTAssertEqual(YapGist(in: context("Dear diary.\n\nrain\nstayed in"))?.source, "rain\nstayed in")
        let cut = String(repeating: "word ", count: 50)
        XCTAssertEqual(YapGist(in: context(cut + "\nrain\nstayed in", start: false))?.source, "rain\nstayed in")
        XCTAssertNil(YapGist(in: context(cut + "; rain", start: false)), "no telling where it begins")
        XCTAssertEqual(YapGist(in: context("late; back by 8", start: false))?.beats.count, 2, "too short to have been cut")
        XCTAssertNil(YapGist(in: context("a\nb", selection: true)))
        XCTAssertNil(YapGist(in: context("a\nb") { $0.gist = false }))
        XCTAssertNil(YapGist(in: context("  \n ")))
        XCTAssertNil(YapGist(in: context(String(repeating: "one; ", count: 40))), "that is no gist")
    }

    // MARK: - At once

    func testASentenceOfEach() {
        for (typed, wanted) in [
            ("running late\norder without me\nback by 8", "I'm running late. Order without me. Back by 8."),
            ("hi sam / need the deck by friday / can you send it", "Hi Sam, I need the deck by Friday. Can you send it?"),
            ("hey team; server is down; on it", "Hey team, server is down. On it."),
            ("cnt mk it; srry", "I can't make it. Sorry."),
            ("where r u / thx", "Where are you? Thanks!"),
            ("Done!\nsee https://a.co/x", "Done! See https://a.co/x")
        ] { XCTAssertEqual(write(typed), wanted, typed) }
        XCTAssertNil(write("Done."), "nothing to write out")
        XCTAssertEqual(YapGist.message(from: ["running late"], curly: true), "I’m running late.", "as the keyboard writes it here")
    }

    func testNothingIsMadeUp() throws {
        for typed in ["late\nnot coming\nno food", "2 tickets / 40 euros each", "ask raj; don't tell mia"] {
            let gist = try XCTUnwrap(YapGist(in: context(typed)))
            let made = YapGist.message(from: gist.beats)
            let checked = YapDraftTasks.resolve(made, draft: gist.beats.joined(separator: "\n"), transform: .expandBeats)
            XCTAssertEqual(try? checked.get(), made)
            XCTAssertFalse(YapSilentComposer.addsWhatNobodySaid(made, beats: gist.beats))
        }
    }

    func testTheEditTakesTheFragmentsPlace() throws {
        let typed = "Old text.\n\nrunnng late; cnt cm tm"
        let context = context(typed), gist = try XCTUnwrap(YapGist(in: context))
        let edit = try XCTUnwrap(gist.edit(in: context, decoder: YapShorthandDecoder()))
        XCTAssertEqual(edit.source, .gist)
        XCTAssertTrue(typed.hasSuffix(edit.replaced))
        XCTAssertEqual(edit.replaced, gist.source)
        XCTAssertEqual(edit.chips.map(\.kind), [.negation, .time])
        for chip in edit.chips { XCTAssertTrue(edit.words[chip.id].text.lowercased().hasPrefix(chip.word.lowercased())) }
        XCTAssertNotNil(edit.choosing(try XCTUnwrap(edit.chips[1].alternates.last), for: edit.chips[1]))
    }

    // MARK: - The model

    private final class Model: YapOnDeviceTextModel, @unchecked Sendable {
        var isAvailable = true
        var answer: String?
        var delay: TimeInterval = 0
        var asked: [YapOnDevicePrompt] = []
        init(_ answer: String?) { self.answer = answer }
        func respond(to prompt: YapOnDevicePrompt) async throws -> String {
            asked.append(prompt)
            if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            struct Failed: Error {}
            guard let answer else { throw Failed() }
            return answer
        }
    }

    private let beats = ["running late", "order without me"]

    func testTheModelsMessageIsUsedWhenItSaysTheSame() async {
        let model = Model("Hey, I'm running late, so please order without me.")
        let result = await YapSilentComposer(model: model, isPrivacyLocked: { false }).compose(.gist(beats: beats))
        XCTAssertEqual(result.text, model.answer)
        XCTAssertTrue(result.usedModel)
        XCTAssertTrue(model.asked[0].prompt.contains("running late\norder without me"))
        XCTAssertTrue(model.asked[0].instructions.contains("one fragment on each line"))
    }

    func testWhatItMadeUpIsThrownAway() async {
        for (answer, reason) in [
            ("I'm running late, order without me. See you at 9.", YapDraftRejection.changedFacts),
            ("I'm running late tonight, please order without me.", .changedFacts),
            ("Hi Peter, I'm running late, so order without me.", .changedFacts),
            ("I'm not running late, order without me.", .changedFacts),
            ("I'm running late, order with me.", .changedNegation),
            ("", .empty)
        ] {
            let result = await YapSilentComposer(model: Model(answer), isPrivacyLocked: { false }).compose(.gist(beats: beats))
            XCTAssertEqual(result.rejection, reason, answer)
            XCTAssertEqual(result.text, "I'm running late. Order without me.")
        }
    }

    func testWithoutAModelOrInTime() async {
        let none = Model("x")
        none.isAvailable = false
        var result = await YapSilentComposer(model: none, isPrivacyLocked: { false }).compose(.gist(beats: beats))
        XCTAssertEqual(result.rejection, .modelUnavailable)
        result = await YapSilentComposer(model: Model(nil), isPrivacyLocked: { false }).compose(.gist(beats: beats))
        XCTAssertEqual(result.rejection, .modelFailed)
        let slow = Model("I'm running late, order without me.")
        slow.delay = 20
        let started = Date()
        result = await YapSilentComposer(model: slow, patience: 0.1, isPrivacyLocked: { false }).compose(.gist(beats: beats))
        XCTAssertEqual(result.rejection, .modelFailed)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    /// Makes a prompt whatever it is told of the lock.
    private final class Careless: YapSilentPromptBuilder, @unchecked Sendable {
        var asked = 0
        func prompt(for request: YapSilentComposeRequest, privacyLockEnabled: Bool) -> Result<YapOnDevicePrompt, YapDraftRejection> {
            asked += 1
            return .success(YapOnDevicePrompt(instructions: "own", prompt: request.draft, maxTokens: 9))
        }
    }

    private final class Lock: @unchecked Sendable { var isOn = false }

    private var requests: [YapSilentComposeRequest] { [.gist(beats: beats), .reply(to: "Coming?", stance: .neutral)] }

    func testLockedBeforehandThereIsNoPromptAndNoText() async {
        let model = Model("I'm running late, order without me."), prompts = Careless()
        for request in requests {
            for composer in [
                YapSilentComposer(model: model, isPrivacyLocked: { true }),
                YapSilentComposer(model: model, prompts: prompts, isPrivacyLocked: { true })
            ] {
                let result = await composer.compose(request)
                XCTAssertEqual(result, YapDraftResult(text: "", rejection: .privacyLocked))
            }
        }
        model.isAvailable = false
        let without = await YapSilentComposer(model: model, prompts: prompts, isPrivacyLocked: { true }).compose(requests[0])
        XCTAssertEqual(without, YapDraftResult(text: "", rejection: .privacyLocked), "not the fragments, without a model either")
        XCTAssertTrue(model.asked.isEmpty)
        XCTAssertEqual(prompts.asked, 0)
    }

    /// The lock goes on while the prompt is being made: the model never hears of it.
    func testLockedWhileThePromptIsMadeTheModelIsNotAsked() async {
        struct Locking: YapSilentPromptBuilder {
            let lock: Lock, turnsOn: Bool
            func prompt(for request: YapSilentComposeRequest, privacyLockEnabled: Bool) -> Result<YapOnDevicePrompt, YapDraftRejection> {
                lock.isOn = turnsOn
                return .success(YapOnDevicePrompt(instructions: "own", prompt: request.draft, maxTokens: 9))
            }
        }
        for request in requests {
            for turnsOn in [false, true] {
                let model = Model("I'm running late, order without me."), lock = Lock()
                let result = await YapSilentComposer(
                    model: model, prompts: Locking(lock: lock, turnsOn: turnsOn), isPrivacyLocked: { lock.isOn }).compose(request)
                XCTAssertEqual(model.asked.count, turnsOn ? 0 : 1)
                if turnsOn { XCTAssertEqual(result, YapDraftResult(text: "", rejection: .privacyLocked)) }
            }
        }
    }

    /// The lock goes on while the model is at it, which then answers, fails, or takes too long.
    func testLockedMeanwhileThereIsNoTextWhateverBecomesOfTheModel() async {
        final class Locking: YapOnDeviceTextModel, @unchecked Sendable {
            let lock: Lock, answer: String?, delay: TimeInterval
            var isAvailable: Bool { true }
            init(_ lock: Lock, answer: String?, delay: TimeInterval = 0) { (self.lock, self.answer, self.delay) = (lock, answer, delay) }
            func respond(to prompt: YapOnDevicePrompt) async throws -> String {
                lock.isOn = true
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
                guard let answer else { throw CancellationError() }
                return answer
            }
        }
        for request in requests {
            for (answer, delay) in [("I'm running late, order without me.", 0), (nil, 0), ("", 0), ("Too late.", 20)] as [(String?, TimeInterval)] {
                let lock = Lock()
                let result = await YapSilentComposer(
                    model: Locking(lock, answer: answer, delay: delay), prompts: Careless(), patience: delay > 0 ? 0.1 : 8,
                    isPrivacyLocked: { lock.isOn }).compose(request)
                XCTAssertEqual(result, YapDraftResult(text: "", rejection: .privacyLocked), answer ?? "failed")
            }
        }
    }

    /// A prompt builder that says it is locked is believed.
    func testABuilderMayRefuseForTheLock() async {
        struct Refusing: YapSilentPromptBuilder {
            func prompt(for request: YapSilentComposeRequest, privacyLockEnabled: Bool) -> Result<YapOnDevicePrompt, YapDraftRejection> {
                .failure(.privacyLocked)
            }
        }
        let result = await YapSilentComposer(model: Model("x"), prompts: Refusing(), isPrivacyLocked: { false }).compose(requests[0])
        XCTAssertEqual(result, YapDraftResult(text: "", rejection: .privacyLocked))
    }

    func testOnlyASavedUnlockLetsItWrite() async throws {
        let name = "yap-compose-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let model = Model(nil), composer = YapSilentComposer(model: model, store: store)
        var result = await composer.compose(requests[0])
        XCTAssertEqual(result.text, "", "nothing saved: no telling")
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        result = await composer.compose(requests[0])
        XCTAssertEqual(result.text, "")
        XCTAssertTrue(model.asked.isEmpty)
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        result = await composer.compose(requests[0])
        XCTAssertEqual(result, YapDraftResult(text: "I'm running late. Order without me.", rejection: .modelFailed))
    }

    func testUnderPrivacyLockThereIsNoGist() {
        XCTAssertNotNil(YapGist(in: context("late; back by 8")))
        XCTAssertNil(YapGist(in: context("late; back by 8", locked: true)))
    }

    /// The Reply Pad asks the same way, with a prompt of its own if it has one.
    func testAReplyAndAnotherPrompt() async {
        struct Prompts: YapSilentPromptBuilder {
            func prompt(for request: YapSilentComposeRequest, privacyLockEnabled: Bool) -> Result<YapOnDevicePrompt, YapDraftRejection> {
                .success(YapOnDevicePrompt(instructions: "own", prompt: "own", maxTokens: 9))
            }
        }
        let model = Model("Yes, count me in.")
        let composer = YapSilentComposer(model: model, prompts: Prompts(), isPrivacyLocked: { false })
        let result = await composer.compose(.reply(to: "Dinner on Friday?", stance: YapReplyStance(agreement: 1, warmth: 0)))
        XCTAssertEqual(result.text, "Yes, count me in.")
        XCTAssertEqual(model.asked.map(\.instructions), ["own"])
        XCTAssertEqual(YapSilentComposer.fallback(for: .reply(to: "Dinner?", stance: .neutral)), "")
    }
}
