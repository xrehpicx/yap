import Foundation
import XCTest

@testable import yap_helper

/// Who a command line is taken for, and what each of them may do. The safe answer is the default.
final class SpeakerSyncCLITests: XCTestCase {
    private var root: URL!
    private var dir: URL { MeetingStore.sessionDirectory(id: "session-one", root: root) }

    private let terminal = CLICaller(environment: [:], isInteractiveTTY: { true })
    private let script = CLICaller(environment: [:], isInteractiveTTY: { false })
    private let agent = CLICaller(environment: ["YAP_AGENT": "1"], isInteractiveTTY: { true })

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-speaker-cli-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        SpeakerVoiceprintStore.upsertSelfSample(name: "Raj Sharma", embedding: axis(9), label: "Voice ID", root: root)
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(0), root: root)
        try save()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func axis(_ i: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 16)
        v[i] = 1
        return v
    }

    private func save() throws {
        let segments = [("a", "YOU", 0.0, 5.0), ("b", "S1", 6, 12), ("c", "S2", 14, 20)].map {
            MeetingSegment(id: $0.0, speakerId: $0.1, start: $0.2, end: $0.3, text: "turn \($0.0)")
        }
        let doc = MeetingTranscriptDocument(
            id: "session-one", title: "Standup", createdAt: "2026-12-23T10:00:00Z", captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true, totalSpeakingSeconds: 5, turnCount: 1),
                MeetingSpeaker(id: "S1", displayName: "Speaker 1", totalSpeakingSeconds: 6, turnCount: 1, embedding: axis(1)),
                MeetingSpeaker(id: "S2", displayName: "Speaker 2", totalSpeakingSeconds: 6, turnCount: 1, embedding: axis(2)),
            ],
            segments: segments)
        try MeetingStore.createSession(id: doc.id, title: doc.title, captureMode: .singleMic, languageMode: .auto, root: root)
        try MeetingStore.saveTranscript(doc, in: dir)
    }

    @discardableResult
    private func speakers(_ caller: CLICaller, _ arguments: String...) throws -> [String: Any] {
        let output = try SpeakersCLI.execute(arguments, sort: SpeakerSort(root: root), caller: caller)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.json.utf8)) as? [String: Any])
    }

    private func refusal(_ caller: CLICaller, _ arguments: String..., file: StaticString = #filePath, line: UInt = #line) -> SpeakerSort.Failure? {
        do {
            _ = try SpeakersCLI.execute(arguments, sort: SpeakerSort(root: root), caller: caller)
            XCTFail("should have been refused", file: file, line: line)
            return nil
        } catch { return error as? SpeakerSort.Failure }
    }

    private var doc: MeetingTranscriptDocument { MeetingStore.loadTranscript(in: dir)! }
    private var transcript: Data { (try? Data(contentsOf: dir.appendingPathComponent("transcript.json"))) ?? Data() }
    private var voiceprints: Data { (try? Data(contentsOf: SpeakerVoiceprintStore.fileURL(root: root))) ?? Data() }

    func testWhoIsAsking() throws {
        func actor(_ caller: CLICaller, _ arguments: String...) throws -> SpeakerOperation.Actor {
            try CLIArguments(arguments).actor(caller)
        }
        XCTAssertEqual(try actor(terminal), .cli, "leaving --by out is not a way to be the user")
        XCTAssertEqual(try actor(script), .cli)
        XCTAssertEqual(try actor(terminal, "--by", "user"), .user)
        XCTAssertEqual(try actor(terminal, "--by", "User"), .user)
        XCTAssertEqual(try actor(script, "--by", "user"), .cli)
        XCTAssertEqual(try actor(agent, "--by", "user"), .cli)
        XCTAssertEqual(try actor(terminal, "--by", "codex"), .agent("codex"))
        XCTAssertThrowsError(try actor(terminal, "--by", " "))
        XCTAssertEqual(SpeakerOperation.Actor.cli, .agent("cli"))
        for (mark, mayBeUser) in [("1", false), ("true", false), ("codex", false), ("0", true), ("", true)] {
            XCTAssertEqual(CLICaller(environment: ["YAP_AGENT": mark], isInteractiveTTY: { true }).mayBeUser, mayBeUser, mark)
        }
    }

    func testNobodyButTheUserAtATerminalTeachesAVoiceID() async throws {
        let voices = voiceprints
        for (caller, by) in [(terminal, []), (script, []), (agent, []), (script, ["--by", "user"]), (agent, ["--by", "user"])]
            as [(CLICaller, [String])]
        {
            let output = try SpeakersCLI.execute(
                ["assign", "session-one:S1", "--to", "Priya"] + by, sort: SpeakerSort(root: root), caller: caller)
            let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.json.utf8)) as? [String: Any])
            XCTAssertEqual(reply["approval"] as? String, "pendingApproval")
            XCTAssertEqual((reply["actor"] as? [String: Any])?["name"] as? String, "cli")
            XCTAssertNotNil(doc.activeSuggestion(for: "S1"), "shown with a ?")
            XCTAssertEqual(voiceprints, voices)

            let before = transcript
            XCTAssertThrowsError(try SpeakersCLI.execute(
                ["assign", "session-one:S2", "--to", "Priya", "--enroll-voice"] + by, sort: SpeakerSort(root: root), caller: caller)
            ) { XCTAssertEqual(($0 as? SpeakerSort.Failure)?.code, .refused) }
            XCTAssertEqual(transcript, before)
            XCTAssertEqual(voiceprints, voices)
            try speakers(caller, "undo", try XCTUnwrap(reply["operationId"] as? String))
        }
        XCTAssertThrowsError(try SpeakerSort(root: root).assign(
            "session-one:S1", to: "Priya", by: .agent("codex"), enrollingVoice: true))
        XCTAssertEqual(voiceprints, voices)
    }

    func testTheUsersNameStandsButTeachesNothingUnlessTheySaySo() async throws {
        let voices = voiceprints
        let reply = try speakers(terminal, "assign", "session-one:S1", "--to", "Priya", "--by", "user")
        XCTAssertEqual(reply["approval"] as? String, "applied")
        XCTAssertNil(doc.activeSuggestion(for: "S1"))
        XCTAssertEqual(doc.resolvedLabel(for: "S1"), "Priya")
        XCTAssertEqual(voiceprints, voices)

        // Nor does anything pick the voice up afterwards.
        MeetingStore.backfillVoiceprintsFromLabeledSessions(root: root)
        let harvested = await MeetingFinalizer.harvestMultiTurnVoiceSamples(sessionId: "session-one", speakerName: "Priya", root: root)
        XCTAssertEqual(harvested, 0)
        XCTAssertTrue(MeetingFinalizer.eligibleVoiceTurns(in: doc, matchingIds: ["S1"], reviewedIDs: nil).isEmpty)
        XCTAssertEqual(voiceprints, voices)

        // Naming them in Yap is another matter.
        try MeetingStore.renameSpeaker(id: "session-one", speakerId: "S1", displayName: "Priya", root: root)
        XCTAssertNil(doc.voiceOptOutSpeakers)
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).first { $0.name == "Priya" }?.samples.count, 2)

        try speakers(terminal, "assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice")
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).first { $0.name == "Sam" }?.samples.count, 1)
    }

    func testNobodyTouchesMeFromTheCommandLine() throws {
        let (before, voices) = (transcript, voiceprints)
        let mine = try XCTUnwrap(SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load(root: root)))
        for caller in [terminal, script, agent] {
            for by in ["user", "codex", "cli"] {
                for name in ["me", "Me", "you", "Raj Sharma", "raj"] {
                    XCTAssertEqual(refusal(caller, "assign", "session-one:S1", "--to", name, "--by", by)?.code, .refused, name)
                }
                XCTAssertEqual(refusal(caller, "assign", "session-one:S1", "--profile", mine.id, "--by", by)?.code, .refused)
                XCTAssertEqual(refusal(caller, "assign", "session-one:YOU", "--to", "Sam", "--by", by)?.code, .refused)
                XCTAssertEqual(refusal(caller, "merge", "session-one", "--keep", "YOU", "--drop", "S1", "--by", by)?.code, .refused)
                XCTAssertEqual(refusal(caller, "merge", "session-one", "--keep", "S1", "--drop", "YOU", "--by", by)?.code, .refused)
            }
            XCTAssertEqual(refusal(caller, "assign", "session-one:S1", "--to", "me")?.code, .refused)
        }
        XCTAssertEqual(refusal(terminal, "assign", "session-one:S1", "--to", "me", "--by", "user", "--enroll-voice")?.code, .refused)
        XCTAssertEqual(transcript, before)
        XCTAssertEqual(voiceprints, voices)
        XCTAssertTrue(SpeakerOperationJournal.load(in: dir).isEmpty)
    }

    func testKeepingAPersonTakesTheUserAndTheirWord() throws {
        let ledger = SyncProvenanceLedger.forMeetings(root)
        let targets = SyncLedgerTargets.files(
            config: root.appendingPathComponent("config.json"), learned: root.appendingPathComponent("learned.json"), meetingsRoot: root)
        let card = VoiceprintSyncCard(
            id: "card", name: "Ana", role: nil, colorHex: nil, centroid: axis(5),
            modelVersion: SpeakerVoiceprintStore.currentModelVersion, updatedAt: "")
        VoiceprintSyncEngine.receive(
            [card], from: SyncPeer(id: "mac-a", name: "Ana’s Mac", kind: .mac), accepted: false, root: root, ledger: ledger)
        let sync = try XCTUnwrap(try ledger.history().first)
        let voices = voiceprints
        func keep(_ caller: CLICaller, _ more: String...) throws -> [String: Any] {
            let output = try SyncCLI.execute(
                ["keep", sync.syncId, "--items", sync.items[0].id] + more, ledger: ledger, targets: targets, caller: caller)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.json.utf8)) as? [String: Any])
        }

        for caller in [terminal, script, agent] {
            XCTAssertEqual((try keep(caller)["awaitingUser"] as? [String])?.count, 1, "noted, not done")
            XCTAssertThrowsError(try keep(caller, "--apply-profiles"))
        }
        for caller in [script, agent] {
            XCTAssertEqual((try keep(caller, "--by", "user")["awaitingUser"] as? [String])?.count, 1)
            XCTAssertThrowsError(try keep(caller, "--by", "user", "--apply-profiles"))
        }
        XCTAssertThrowsError(try keep(terminal, "--by", "user")) {
            XCTAssertTrue($0.localizedDescription.contains("--apply-profiles"))
        }
        XCTAssertEqual(voiceprints, voices)
        XCTAssertEqual(try ledger.show(sync.syncId).status, .needsReview)

        XCTAssertEqual((try keep(terminal, "--by", "user", "--apply-profiles")["applied"] as? [String])?.count, 1)
        XCTAssertTrue(SpeakerVoiceprintStore.load(root: root).contains { $0.name == "Ana" })
    }

    func testTheUndoHintWorksAsPrinted() throws {
        for by in ["user", "codex"] {
            let made = try SpeakersCLI.execute(
                ["assign", "session-one:S1", "--to", "Sam", "--by", by], sort: SpeakerSort(root: root), caller: terminal)
            let hint = try XCTUnwrap(made.text.components(separatedBy: "yap speakers ").last)
            XCTAssertNoThrow(try SpeakersCLI.execute(
                hint.split(separator: " ").map(String.init), sort: SpeakerSort(root: root), caller: terminal))
        }
    }
}
