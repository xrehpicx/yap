import XCTest

@testable import yap_helper

/// Makima's writers on the Mac, and what a paired iPhone may ask this Mac for on her behalf.
final class MakimaConversationTests: XCTestCase {
    private var repository: URL { (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() } }

    func testTheAppleEngineIsTheSameFileOnBothSides() throws {
        let theirs = repository.appendingPathComponent("ios/Yap/Services/YapMakimaAppleEngine.swift")
        guard FileManager.default.fileExists(atPath: theirs.path) else { throw XCTSkip("no iOS sources here") }
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: theirs.path, andPath: repository.appendingPathComponent("native/Sources/yap-helper/YapMakimaAppleEngine.swift").path))
    }

    /// The test runner has no leave to use Private Cloud Compute, whatever the model says of itself.
    @MainActor
    func testPrivateCloudIsShutWithoutTheEntitlement() async {
        XCTAssertFalse(YapMakimaAppleEngine.mayUseCloud)
        XCTAssertNotNil(YapMakimaAppleEngine.obstacle(.cloud))
        var shown = 0
        let written = await YapMakimaAppleEngine.answer(.cloud, toolbox("hey", []), show: { _ in shown += 1; return true })
        XCTAssertNil(written)
        XCTAssertEqual(shown, 0)
        let cloud = MakimaChatWriters.live(keepsModelWarm: { false }, isOpen: { true }).first { $0.backend == .cloud }
        XCTAssertEqual(cloud?.isReady(), false, "it is passed over, and the next one asked")
        XCTAssertNotEqual(MakimaChatWriters.next(.cloudMacDevice)?.backend, .cloud)
    }

    @MainActor
    func testEveryBackendIsThereOnceAndNoneWritesWhileChatsIsShut() async {
        let writers = MakimaChatWriters.live(keepsModelWarm: { false }, isOpen: { false })
        XCTAssertEqual(writers.map(\.backend), [.mac, .cloud, .device])
        for writer in writers {
            let written = await writer.write(toolbox("What happened yesterday?", lines)) { _ in XCTFail("\(writer.backend)"); return true }
            XCTAssertNil(written, "\(writer.backend)")
        }
    }

    func testAPieceOfAStreamIsRead() {
        XCTAssertEqual(SpeechRewriter.streamedPiece(#"{"choices":[{"delta":{"content":"Hi"}}]}"#), "Hi")
        XCTAssertNil(SpeechRewriter.streamedPiece(#"{"choices":[{"delta":{"role":"assistant"}}]}"#))
        XCTAssertNil(SpeechRewriter.streamedPiece("nonsense"))
    }

    // MARK: - What an iPhone may look through

    private func search(_ state: PhoneSyncParityState, _ body: String = #"{"terms":["van"],"people":[]}"#, then: PhoneSyncParityState? = nil) async -> (PhoneSyncHTTPResponse, Int) {
        let looked = LockedValue(0)
        let host = PhoneSyncMakimaHost(state: { looked.get() > 0 ? then ?? state : state }, search: { _ in
            looked.set(looked.get() + 1)
            return [
                YapMakimaSource(kind: .ambient, session: "s", item: "1", speaker: "Maya", text: "The van is booked for Friday.", at: Date()),
                YapMakimaSource(kind: .ambient, session: "s", item: "2", speaker: "Maya", text: "The van password is hunter2hunter2", at: Date()),
            ]
        })
        let request = PhoneSyncHTTPRequest(method: "POST", path: PhoneSyncMakimaSearch.path, headers: [:], body: Data(body.utf8))
        return (await PhoneSyncMakimaSearch.respond(to: request, host: host), looked.get())
    }

    func testTheArchiveIsShutByEveryLockOfThisMac() async throws {
        let open = PhoneSyncParityState(offloadEnabled: true, lylaEnabled: false, paused: false, privacyLocked: false, vaultLocked: false, screenLocked: false, dictating: true)
        let (answer, _) = await search(open)
        XCTAssertEqual(answer.status, 200, "without computer control, and also in the middle of a dictation")
        let lines = try JSONDecoder().decode(YapMakimaArchiveAnswer.self, from: answer.body).lines
        XCTAssertTrue(lines.contains { $0.text.contains("booked") })
        let ways: [(inout PhoneSyncParityState) -> Void] = [
            { $0.offloadEnabled = false }, { $0.paused = true }, { $0.privacyLocked = true }, { $0.vaultLocked = true }, { $0.screenLocked = true },
        ]
        for (index, way) in ways.enumerated() {
            var shut = open
            way(&shut)
            let (no, looked) = await search(shut)
            XCTAssertEqual(no.status, 403, "way \(index)")
            XCTAssertEqual(looked, 0, "nothing is looked through: way \(index)")
            // While it was looking.
            let (late, _) = await search(open, then: shut)
            XCTAssertEqual(late.status, 403, "way \(index)")
            XCTAssertFalse(String(decoding: late.body, as: UTF8.self).contains("van"))
        }
        let (unset, looked) = await search(PhoneSyncParityState())
        XCTAssertEqual(unset.status, 403)
        XCTAssertEqual(looked, 0)
        for body in ["", "{}", #"{"terms":[],"people":[]}"#] {
            let (bad, _) = await search(open, body)
            XCTAssertEqual(bad.status, 400, body)
        }
    }

    func testAnAnswerIsFollowedByTheIPhoneThatAskedAlone() async throws {
        let progress = PhoneSyncChatProgress(), id = UUID().uuidString
        func device(_ id: String) throws -> PhoneSyncDevice { try JSONDecoder().decode(PhoneSyncDevice.self, from: Data(#"{"deviceId":"\#(id)","deviceName":"iPhone","tokenHash":"x","pairedAt":0}"#.utf8)) }
        let mine = try device("a"), theirs = try device("b")
        progress.begin(id, for: mine)
        progress.write("The van", id, for: mine)
        let first = await progress.next(id, for: mine, past: 0)
        XCTAssertEqual(first, .init(content: "The van", isDone: false))
        let other = await progress.next(id, for: theirs, past: 0)
        XCTAssertEqual(other, .init(content: "", isDone: true))
        // It waits for more of it.
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            progress.write("The van is booked", id, for: mine)
        }
        let more = await progress.next(id, for: mine, past: 7)
        XCTAssertEqual(more.content, "The van is booked")
        progress.end(id, for: mine)
        progress.write("late", id, for: mine)
        XCTAssertNil(progress.text(id, for: mine))
        progress.begin("not an id", for: mine)
        XCTAssertNil(progress.text("not an id", for: mine))
    }

    // MARK: - With the real model

    private let day = Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: Date()))!
    private var lines: [YapMakimaSource] {
        func line(_ item: String, _ speaker: String, _ text: String, _ hour: Double, _ kind: YapMakimaSource.Kind = .ambient, _ title: String = "") -> YapMakimaSource {
            YapMakimaSource(kind: kind, session: "s\(title)", item: item, title: title, speaker: speaker, text: text, at: day.addingTimeInterval(hour * 3_600))
        }
        return [
            line("1", "Maya Rao", "The lens hood arrived this morning and it fits the old mount.", 10),
            line("2", "Arjun", "The harbour closes at six in winter, so we have to shoot before that.", 11),
            line("3", "Maya Rao", "I will book the van for Friday if you send me the dates.", 15.5, .meeting, "Shoot Planning"),
            line("4", "Sam", "The budget is fourteen thousand and not more.", 15.7, .meeting, "Shoot Planning"),
            line("5", "You", "I promise to send the dates tonight.", 15.8, .meeting, "Shoot Planning"),
            line("6", "Alex", "The site copy is in review and the launch video cut is ninety seconds, down from two minutes.", 14.00, .meeting, "Weekly Sync · Launch Plan"),
            line("7", "Priya", "Press kit is half done. Who owns the screenshots for the App Store page?", 14.03, .meeting, "Weekly Sync · Launch Plan"),
            line("8", "You", "I'll take the App Store screenshots and have them in the folder by Thursday.", 14.06, .meeting, "Weekly Sync · Launch Plan"),
            line("9", "Maya Rao", "Let's lock the launch date for the fourteenth so marketing can book the newsletter.", 14.09, .meeting, "Weekly Sync · Launch Plan"),
            line("10", "Alex", "That gives us nine working days. Tight, but the build has been stable for a week.", 14.12, .meeting, "Weekly Sync · Launch Plan"),
            line("11", "Priya", "We need to confirm the trademark line with legal before anything goes out.", 14.15, .meeting, "Weekly Sync · Launch Plan"),
            line("12", "You", "The pricing page still says beta. Is that intentional?", 14.18, .meeting, "Weekly Sync · Launch Plan"),
            line("13", "Maya Rao", "No, good catch. We decided to drop the beta label everywhere on launch day.", 14.21, .meeting, "Weekly Sync · Launch Plan"),
            line("14", "Alex", "Ha, I had that on a sticky note for a month.", 14.24, .meeting, "Weekly Sync · Launch Plan"),
            line("15", "Priya", "Then the open item is who signs off the final video. Do we have a name yet?", 14.27, .meeting, "Weekly Sync · Launch Plan"),
        ]
    }

    @MainActor
    private func toolbox(_ question: String, _ lines: [YapMakimaSource]) -> YapMakimaToolbox {
        YapMakimaToolbox(
            YapMakimaPrompt(YapMakimaQuestion(question, known: []), lines, room: .device), canRunOnMac: false, known: { [] }, mayGoOn: { true },
            look: { _ in ([], .nothing) })
    }

    /// `YAP_MAKIMA_REAL=1`: a conversation with Apple's model on this Mac. What it says is printed, to be read by somebody.
    @MainActor
    func testARealConversation() async throws {
        guard ProcessInfo.processInfo.environment["YAP_MAKIMA_REAL"] == "1" else { throw XCTSkip("only when asked for") }
        guard YapMakimaAppleEngine.obstacle(.device) == nil else { throw XCTSkip("no Apple Intelligence here") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("makima-real-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = YapMeshGate { false }
        let chat = YapMakimaChat(store: YapMakimaStore(folder: MeshFolder(directory: folder), secrets: YapperMemorySecrets(), gate: gate), gate: gate)
        let all = lines
        chat.means = YapMakimaMeans(
            known: { ["Maya Rao", "Arjun", "Sam", "You"] }, gather: { _ in (all, [:]) }, writers: MakimaChatWriters.live(keepsModelWarm: { false }, isOpen: { true }))
        let writers = chat.means!.writers
        // What it wrote, as it wrote it: what is shown is what is left of that.
        chat.means?.writers = writers.map { one in
            .init(one.backend, room: one.room, isReady: one.isReady, by: one.by) { toolbox, show in
                let written = await one.write(toolbox, show)
                print("   raw: \(written?.text ?? "nothing")")
                return written
            }
        }
        chat.means?.priority = { .deviceOnly }
        chat.means?.mac = { "this Mac" }
        chat.setLocked(false)
        chat.open()
        var pieces = 0
        let watch = chat.$partial.sink { if $0 != nil { pieces += 1 } }
        defer { watch.cancel() }
        for text in [
            "hey", "summerize yesterday", "tell me more about the second one", "and the third one?", "why?", "what else did Maya say?", "Who has the budget?", "Summarize the launch plan meeting", "What is still open?", "What did Priyanka say about the slides?",
            "did I promise anything?", "what can you do?", "Please get my Packing List shortcut going on the Mac", "no", "thanks!",
        ] {
            let started = Date()
            pieces = 0
            chat.ask(text)
            while chat.isAnswering { try await Task.sleep(for: .milliseconds(20)) }
            let said = try XCTUnwrap(chat.turns.last)
            print("Q: \(text)\nA: \(said.text)\n   [\(said.sources.map(\.item).joined(separator: ","))] \(said.place ?? "-") asks=\(said.asks) pieces=\(pieces) \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        }
    }
}
