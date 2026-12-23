import Foundation
import XCTest

@testable import yap_helper

/// `yap speakers`: the queue, what a user and an agent may do with it, and the way back.
final class SpeakerSortTests: XCTestCase {
    private var root: URL!
    private var dir: URL { MeetingStore.sessionDirectory(id: "session-one", root: root) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-speakers-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

    private func save(_ change: (inout MeetingTranscriptDocument) -> Void = { _ in }) throws {
        func turn(_ id: String, _ speaker: String, _ start: Double, _ end: Double, overlap: Bool = false) -> MeetingSegment {
            MeetingSegment(
                id: id, speakerId: speaker, speakerLabel: speaker, start: start, end: end, text: "turn \(id)",
                words: [MeetingWord(text: "turn", start: start, end: end, speakerId: speaker, isOverlap: overlap),
                        MeetingWord(text: id, start: start, end: end, speakerId: speaker, isOverlap: overlap)],
                isOverlap: overlap)
        }
        var doc = MeetingTranscriptDocument(
            id: "session-one", title: "Standup", createdAt: "2026-12-23T10:00:00Z", captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true, totalSpeakingSeconds: 5, turnCount: 1),
                MeetingSpeaker(id: "S1", displayName: "Speaker 1", totalSpeakingSeconds: 14, turnCount: 2, embedding: axis(0)),
                MeetingSpeaker(id: "S2", displayName: "Speaker 2", totalSpeakingSeconds: 6, turnCount: 1, embedding: axis(1)),
                MeetingSpeaker(id: "UNKNOWN", displayName: "Unknown", totalSpeakingSeconds: 1, turnCount: 1),
            ],
            segments: [
                turn("a", "YOU", 0, 5), turn("b", "S1", 6, 10), turn("c", "S1", 12, 22), turn("d", "S2", 24, 30),
                turn("e", "UNKNOWN", 31, 32),
            ], isAmbient: true)
        doc.ambientPresence = AmbientPresenceLog(farField: [[24, 27]])
        change(&doc)
        try MeetingStore.createSession(id: doc.id, title: doc.title, captureMode: .singleMic, languageMode: .auto, root: root)
        try MeetingStore.saveTranscript(doc, in: dir)
    }

    /// Somebody at a terminal. That alone does not make them the user.
    private let terminal = CLICaller(environment: [:], isInteractiveTTY: { true })

    @discardableResult
    private func run(_ arguments: String...) throws -> [String: Any] {
        let output = try SpeakersCLI.execute(arguments, sort: SpeakerSort(root: root), caller: terminal)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.json.utf8)) as? [String: Any])
    }

    private func refusal(_ arguments: String..., file: StaticString = #filePath, line: UInt = #line) -> SpeakerSort.Failure? {
        do {
            _ = try SpeakersCLI.execute(arguments, sort: SpeakerSort(root: root), caller: terminal)
            XCTFail("should have been refused", file: file, line: line)
            return nil
        } catch { return error as? SpeakerSort.Failure }
    }

    private var transcript: Data { (try? Data(contentsOf: dir.appendingPathComponent("transcript.json"))) ?? Data() }
    private var voiceprints: Data { (try? Data(contentsOf: SpeakerVoiceprintStore.fileURL(root: root))) ?? Data() }
    private var doc: MeetingTranscriptDocument { MeetingStore.loadTranscript(in: dir)! }

    func testQueueDescribesEachUnnamedVoice() throws {
        let reply = try run("pending", "--json")
        XCTAssertEqual(reply["count"] as? Int, 2, "not the user, and not the Unknown fragments")
        let items = try XCTUnwrap(reply["speakers"] as? [[String: Any]])
        let first = items[0]
        XCTAssertEqual(first["id"] as? String, "session-one:S1")
        XCTAssertEqual(first["state"] as? String, "unsorted")
        XCTAssertEqual(first["cleanSeconds"] as? Double, 14)
        XCTAssertEqual(first["overlapRatio"] as? Double, 0)
        XCTAssertEqual(first["transcriptHash"] as? String, SpeakerSort.transcriptHash(in: dir))
        let samples = try XCTUnwrap(first["sampleIntervals"] as? [[String: Any]])
        XCTAssertEqual(samples.map { $0["segmentId"] as? String }, ["c", "b"], "the longest first")
        let candidate = try XCTUnwrap((first["candidates"] as? [[String: Any]])?.first)
        XCTAssertEqual(candidate["name"] as? String, "Priya")
        XCTAssertEqual(candidate["score"] as? Double, 1)
        XCTAssertEqual(items[1]["farFieldRatio"] as? Double, 0.5)
        XCTAssertNil(first["audioPath"])

        try Data([1]).write(to: dir.appendingPathComponent("audio.m4a"))
        let one = try run("queue", "session", "--json")
        let path = try XCTUnwrap((one["speakers"] as? [[String: Any]])?.first?["audioPath"] as? String)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data([1]))

        let shown = try run("show", "session-one:S1")
        XCTAssertEqual((shown["samples"] as? [[String: Any]])?.first?["text"] as? String, "turn c")
        XCTAssertEqual((try run("samples", "session-one", "--cluster", "S1")["samples"] as? [Any])?.count, 2)
        XCTAssertEqual(refusal("show", "S1")?.code, .usage, "a cluster id alone is not unique")
        XCTAssertEqual(refusal("pending", "--nope", "x")?.code, .usage)
    }

    func testAnAgentsNameWaitsForTheUserAndTeachesNothing() async throws {
        let (before, voices) = (transcript, voiceprints)
        let reply = try run("assign", "session-one:S1", "--to", "priya", "--by", "codex")
        XCTAssertEqual(reply["approval"] as? String, "pendingApproval")
        XCTAssertEqual(reply["baseTranscriptHash"] as? String, SyncProvenanceLedger.hash(String(decoding: before, as: UTF8.self)))
        XCTAssertEqual(reply["transcriptHash"] as? String, SpeakerSort.transcriptHash(in: dir))
        XCTAssertEqual(doc.resolvedLabel(for: "S1"), "Priya")
        XCTAssertNotNil(doc.activeSuggestion(for: "S1"), "shown with a ?")
        XCTAssertEqual(doc.agentSpeakerEdits?["S1"]?.agent, "codex")

        // Nothing that learns voices takes it for an answer.
        XCTAssertEqual(voiceprints, voices)
        XCTAssertTrue(doc.mixedVoiceIDs.contains("S1"))
        XCTAssertTrue(MeetingFinalizer.eligibleVoiceTurns(in: doc, matchingIds: ["S1"], reviewedIDs: nil).isEmpty)
        MeetingStore.backfillVoiceprintsFromLabeledSessions(root: root)
        MeetingStore.retroactivelyMatchSavedSessions(root: root)
        let harvested = await MeetingFinalizer.harvestMultiTurnVoiceSamples(sessionId: "session-one", speakerName: "Priya", root: root)
        XCTAssertEqual(harvested, 0)
        XCTAssertEqual(voiceprints, voices)
        XCTAssertEqual(doc.agentSpeakerEdits?["S1"]?.agent, "codex", "still waiting")

        XCTAssertEqual(try run("pending")["count"] as? Int, 1)
        XCTAssertEqual(try run("pending", "--all")["count"] as? Int, 2)

        try run("undo", try XCTUnwrap(reply["operationId"] as? String), "--by", "codex")
        XCTAssertEqual(transcript, before, "exactly as it was")
        XCTAssertEqual(try run("pending")["count"] as? Int, 2)
    }

    func testTheUserApprovesAnAgentsNameByConfirmingIt() throws {
        try run("assign", "session-one", "--cluster", "S1", "--to", "Priya", "--by", "codex")
        try MeetingStore.renameSpeaker(id: "session-one", speakerId: "S1", displayName: "Priya", root: root)
        XCTAssertNil(doc.agentSpeakerEdits)
        XCTAssertNil(doc.activeSuggestion(for: "S1"))
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).first { $0.name == "Priya" }?.samples.count, 2)
        XCTAssertEqual(refusal("assign", "session-one:S1", "--to", "Sam", "--by", "codex")?.code, .refused, "the user said so")
    }

    func testNamingSomebodyElseDoesNotConfirmAnAgentsName() throws {
        try run("assign", "session-one:S1", "--to", "Sam", "--by", "codex")
        try MeetingStore.renameSpeaker(id: "session-one", speakerId: "S2", displayName: "Sam", root: root)
        XCTAssertEqual(Set(doc.speakers.map(\.id)), ["YOU", "S1", "S2", "UNKNOWN"], "the two were not joined")
        XCTAssertNotNil(doc.agentSpeakerEdits?["S1"])
    }

    func testAnAgentMayNotSayThatAVoiceIsTheUser() throws {
        let (before, voices) = (transcript, voiceprints)
        let mine = try XCTUnwrap(SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load(root: root)))
        for name in ["me", "Me", "you", "Raj Sharma", "raj sharma", "Raj"] {
            let refused = refusal("assign", "session-one:S1", "--to", name, "--by", "codex")
            XCTAssertEqual(refused?.code, .refused, name)
            XCTAssertTrue(refused?.message.contains("agent") == true)
        }
        XCTAssertEqual(refusal("assign", "session-one:S1", "--profile", mine.id, "--by", "codex")?.code, .refused)
        XCTAssertEqual(refusal("merge", "session-one", "--keep", "YOU", "--drop", "S1", "--by", "codex")?.code, .refused)
        XCTAssertEqual(refusal("merge", "session-one", "--keep", "S1", "--drop", "YOU", "--by", "codex")?.code, .refused)
        XCTAssertEqual(refusal("assign", "session-one:S1", "--to", "Sam", "--by", " ")?.code, .usage, "an agent has a name")
        XCTAssertEqual(transcript, before)
        XCTAssertEqual(voiceprints, voices)
        XCTAssertTrue(SpeakerOperationJournal.load(in: dir).isEmpty)

        // Somebody else called Raj is not the user.
        SpeakerVoiceprintStore.enroll(name: "Raj", embedding: axis(4), root: root)
        try run("assign", "session-one:S1", "--to", "Raj", "--by", "codex")
        XCTAssertEqual(SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load(root: root)), mine)
    }

    func testTheUsersOwnNameTrainsAndUndoTakesTheVoiceBack() throws {
        let (before, voices) = (doc, SpeakerVoiceprintStore.load(root: root))
        let reply = try run("assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice")
        XCTAssertEqual(reply["approval"] as? String, "applied")
        XCTAssertNil(doc.activeSuggestion(for: "S2"))
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).first { $0.name == "Sam" }?.samples.count, 1)
        let id = try XCTUnwrap(reply["operationId"] as? String)
        XCTAssertEqual(refusal("undo", id, "--by", "codex")?.code, .refused, "an agent does not undo the user")
        XCTAssertEqual(refusal("undo", id)?.code, .refused, "nor does somebody who does not say who they are")
        try run("undo", id, "--by", "user")
        XCTAssertEqual(doc, before)
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root), voices)
        XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), [:])
        XCTAssertEqual(refusal("undo", id, "--by", "user")?.code, .refused, "only once")
    }

    // MARK: A change that cannot be journaled

    /// Makes every write to the journal fail, as a full disk would.
    private func blockJournal() throws {
        let file = dir.appendingPathComponent(SpeakerOperationJournal.fileName)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        } else {
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
    }

    func testAnAssignmentThatCannotBeJournaledLeavesNothingBehind() throws {
        let (before, voices) = (transcript, voiceprints)
        try blockJournal()
        for arguments in [
            ["assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice"],
            ["assign", "session-one:S1", "--to", "Priya", "--by", "user", "--enroll-voice"],
            ["assign", "session-one:S2", "--to", "Sam", "--by", "user"],
            ["assign", "session-one:S2", "--to", "Sam", "--by", "codex"],
            ["merge", "session-one", "--keep", "S1", "--drop", "S2", "--by", "user"],
        ] {
            XCTAssertThrowsError(
                try SpeakersCLI.execute(arguments, sort: SpeakerSort(root: root), caller: terminal), arguments.joined(separator: " "))
            XCTAssertEqual(transcript, before)
            XCTAssertEqual(voiceprints, voices, "no Voice ID learned a voice nobody can take back")
            XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), [:])
        }
    }

    func testAnUndoThatCannotBeJournaledChangesNothing() throws {
        let done = try run("assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice")
        let (named, voices) = (transcript, voiceprints)
        try blockJournal()
        XCTAssertThrowsError(try run("undo", try XCTUnwrap(done["operationId"] as? String), "--by", "user"))
        XCTAssertEqual(transcript, named)
        XCTAssertEqual(voiceprints, voices)
        XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), ["S2": "Sam"])
    }

    func testAVoiceIDThatCannotBeSavedLeavesNothingBehind() throws {
        let (before, voices) = (transcript, voiceprints)
        let journal = dir.appendingPathComponent(SpeakerOperationJournal.fileName)
        func setMode(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: root.path)
        }
        defer { try? setMode(0o700) }
        // The transcript and the journal are in the session's folder, the Voice IDs beside it.
        try setMode(0o500)
        XCTAssertThrowsError(try run("assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice"))
        XCTAssertEqual(transcript, before)
        XCTAssertEqual(voiceprints, voices)
        XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path), "nor does the journal tell of it")

        try setMode(0o700)
        let done = try run("assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice")
        let (named, taught, lines) = (transcript, voiceprints, try Data(contentsOf: journal))
        try setMode(0o500)
        let id = try XCTUnwrap(done["operationId"] as? String)
        XCTAssertThrowsError(try run("undo", id, "--by", "user"))
        XCTAssertEqual(transcript, named)
        XCTAssertEqual(voiceprints, taught)
        XCTAssertEqual(try Data(contentsOf: journal), lines)
        XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), ["S2": "Sam"])
        try setMode(0o700)
        try run("undo", id, "--by", "user")
        XCTAssertEqual(transcript, before)
    }

    func testAnUnreadableVoiceIDFileIsNotTakenForAnEmptyOne() throws {
        let broken = Data("not json".utf8)
        try broken.write(to: SpeakerVoiceprintStore.fileURL(root: root))
        let before = transcript
        XCTAssertThrowsError(try run("assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice"))
        XCTAssertEqual(voiceprints, broken)
        XCTAssertEqual(transcript, before)
        struct Full: Error {}
        XCTAssertThrowsError(try SpeakerVoiceprintStore.proposing([]) { _ in throw Full() })
    }

    // MARK: Somebody who turned out to be the user

    func testUndoLeavesAProfileAloneThatBecameTheUsersOwn() throws {
        for (cluster, name) in [("S2", "Sam"), ("S1", "Priya")] {
            let before = transcript
            let done = try run("assign", "session-one:\(cluster)", "--to", name, "--by", "user", "--enroll-voice")
            SpeakerVoiceprintStore.markSelfProfile(name: name, root: root)
            let mine = voiceprints
            let undone = try run("undo", try XCTUnwrap(done["operationId"] as? String), "--by", "user")
            XCTAssertEqual(voiceprints, mine, "a profile it made, and one it added to")
            XCTAssertEqual(SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load(root: root))?.name, name)
            XCTAssertNotNil(undone["note"], "and says so")
            XCTAssertEqual(transcript, before)
        }
    }

    func testUndoLeavesASpeakerAloneWhoWasConfirmedToBeTheUser() throws {
        for arguments in [["--by", "user", "--enroll-voice"], ["--by", "codex"]] {
            try save()
            let done = try SpeakersCLI.execute(
                ["assign", "session-one:S2", "--to", "Sam"] + arguments, sort: SpeakerSort(root: root), caller: terminal)
            let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(done.json.utf8)) as? [String: Any])
            var changed = doc
            changed.speakers[2].isYou = true
            try MeetingStore.saveTranscript(changed, in: dir)
            SpeakerVoiceprintStore.markSelfProfile(name: "Sam", root: root)
            let (mine, voices, journal) = (transcript, voiceprints, SpeakerOperationJournal.load(in: dir))
            XCTAssertEqual(refusal("undo", try XCTUnwrap(reply["operationId"] as? String), "--by", "user")?.code, .refused)
            XCTAssertEqual(transcript, mine)
            XCTAssertEqual(voiceprints, voices)
            XCTAssertEqual(SpeakerOperationJournal.load(in: dir), journal)
            SpeakerVoiceprintStore.markSelfProfile(name: "Raj Sharma", root: root)
        }
    }

    // MARK: Samples that had to make room

    /// Priya with a full Voice ID, or one sample short of it.
    private func fillPriya(_ count: Int = SpeakerVoiceprintStore.maxSamplesPerProfile) {
        let samples = (0..<count).map { i -> SpeakerVoiceprintStore.VoiceSample in
            var v = axis(0)
            v[1 + i % 8] = 0.1 + Float(i) / 100
            return .init(id: "p\(i)", label: "sample \(i)", embedding: SpeakerVoiceprintStore.normalize(v), createdAt: "2026-01-01T00:00:00Z")
        }
        var entries = SpeakerVoiceprintStore.load(root: root).filter { $0.name != "Priya" }
        entries.append(.init(id: "priya", name: "Priya", centroid: SpeakerVoiceprintStore.recomputeCentroid(from: samples),
                             samples: samples, sampleCount: samples.count, updatedAt: "2026-01-01T00:00:00Z"))
        SpeakerVoiceprintStore.save(entries, root: root)
    }

    private var priya: SpeakerVoiceprintStore.Entry? { SpeakerVoiceprintStore.load(root: root).first { $0.name == "Priya" } }

    private func nameS1Priya() throws -> String {
        try XCTUnwrap(try run("assign", "session-one:S1", "--to", "Priya", "--by", "user", "--enroll-voice")["operationId"] as? String)
    }

    func testUndoBringsBackTheSampleAFullVoiceIDDropped() throws {
        fillPriya()
        let before = try XCTUnwrap(priya)
        XCTAssertEqual(before.samples.count, 24)
        let id = try nameS1Priya()
        XCTAssertEqual(priya?.samples.count, 24)
        XCTAssertFalse(try XCTUnwrap(priya).samples.contains { $0.id == "p0" })
        try run("undo", id, "--by", "user")
        XCTAssertEqual(priya?.samples, before.samples, "in the same order")
        XCTAssertEqual(priya?.centroid, before.centroid)
    }

    func testUndoBringsBackTheSampleThatWasWrittenOver() throws {
        fillPriya(23)
        var older = axis(0)
        older[3] = 0.4
        SpeakerVoiceprintStore.enroll(
            name: "Priya", embedding: older, sourceLabel: "Before", meetingId: "session-one", speakerId: "S1", root: root)
        let before = try XCTUnwrap(priya)
        XCTAssertEqual(before.samples.count, 24)
        var id = try nameS1Priya()
        XCTAssertEqual(priya?.samples.map(\.id), before.samples.map(\.id), "written over, not added")
        XCTAssertNotEqual(priya?.samples, before.samples)
        try run("undo", id, "--by", "user")
        XCTAssertEqual(priya?.samples, before.samples)

        // Written again since: that one is not this operation's to take back.
        id = try nameS1Priya()
        SpeakerVoiceprintStore.enroll(
            name: "Priya", embedding: older, sourceLabel: "After", meetingId: "session-one", speakerId: "S1", root: root)
        let later = priya
        try run("undo", id, "--by", "user")
        XCTAssertEqual(priya, later)
    }

    func testUndoLeavesASampleThatWasRecordedAgainSince() throws {
        // To a profile that was there, and to one the name made. Again with another sound, and with the same one.
        for (cluster, name) in [("S1", "Priya"), ("S2", "Sam")] {
            for sound in [axis(4), nil] {
                fillPriya(1)
                SpeakerVoiceprintStore.save(SpeakerVoiceprintStore.load(root: root).filter { $0.name != "Sam" }, root: root)
                let before = transcript
                let done = try run("assign", "session-one:\(cluster)", "--to", name, "--by", "user", "--enroll-voice")
                let first = try XCTUnwrap(sample(of: cluster, in: name))
                if let sound {
                    SpeakerVoiceprintStore.enroll(
                        name: name, embedding: sound, sourceLabel: "Again", meetingId: "session-one", speakerId: cluster, root: root)
                } else {
                    var entries = SpeakerVoiceprintStore.load(root: root)
                    let i = try XCTUnwrap(entries.firstIndex { $0.name == name })
                    let j = try XCTUnwrap(entries[i].samples.firstIndex { $0.id == first.id })
                    entries[i].samples[j].createdAt = "2027-01-01T00:00:00Z"
                    SpeakerVoiceprintStore.save(entries, root: root)
                }
                let again = try XCTUnwrap(sample(of: cluster, in: name))
                XCTAssertEqual(again.id, first.id, "written in place")
                XCTAssertNotEqual(again, first)
                let voices = voiceprints
                try run("undo", try XCTUnwrap(done["operationId"] as? String), "--by", "user")
                XCTAssertEqual(voiceprints, voices)
                XCTAssertEqual(transcript, before, "the name still goes back")
            }
        }
    }

    private func sample(of cluster: String, in name: String) -> SpeakerVoiceprintStore.VoiceSample? {
        SpeakerVoiceprintStore.load(root: root).first { $0.name == name }?.samples
            .first { $0.meetingId == "session-one" && $0.speakerId == cluster }
    }

    func testUndoDoesNotRefillAVoiceIDTheUserCleared() throws {
        fillPriya()
        let id = try nameS1Priya()
        SpeakerVoiceprintStore.clearVoiceprint(name: "Priya", root: root)
        try run("undo", id, "--by", "user")
        XCTAssertEqual(priya?.samples, [])
    }

    // MARK: A name somebody else already has

    func testUndoingANameThatJoinedTwoVoicesSplitsThemAgain() throws {
        try save { doc in
            // Sam talks over the end of one of S1's turns.
            doc.segments[2].words[1].markOverlap(with: ["S2"])
            doc.segments[2].isOverlap = true
        }
        try run("assign", "session-one:S1", "--to", "Sam", "--by", "user")
        let one = doc
        let joined = try run("assign", "session-one:S2", "--to", "Sam", "--by", "user", "--enroll-voice")
        XCTAssertEqual(joined["clusterIds"] as? [String], ["S2", "S1"], "the one it went into as well")
        XCTAssertEqual(doc.speakers.map(\.id), ["YOU", "S1", "UNKNOWN"])
        XCTAssertEqual(doc.segments.filter { $0.speakerId == "S1" }.map(\.id), ["b", "c", "d"])
        XCTAssertFalse(try XCTUnwrap(doc.segments.first { $0.id == "c" }).isOverlap)
        let entry = try XCTUnwrap(SpeakerOperationJournal.load(in: dir).last)
        XCTAssertEqual(entry.inverse?.movedTurns, [.init(id: "d", from: "S2", to: "S1")])
        XCTAssertEqual(entry.before.map(\.id), ["S2", "S1"])

        // Things that have nothing to do with it, some of them on the speakers it joined.
        var changed = doc
        changed.title = "Renamed since"
        changed.segments[3].text = "turn d, corrected"
        changed.segments[1].speakerId = "UNKNOWN"
        changed.segments[1].speakerLabel = "Unknown"
        changed.speakers[1].participantId = "guest-7"
        try MeetingStore.saveTranscript(changed, in: dir)

        try run("undo", try XCTUnwrap(joined["operationId"] as? String), "--by", "user")
        XCTAssertEqual(doc.speakers.map(\.id), ["YOU", "S1", "S2", "UNKNOWN"])
        let turns = Dictionary(uniqueKeysWithValues: doc.segments.map { ($0.id, $0) })
        XCTAssertEqual(turns["d"]?.speakerId, "S2")
        XCTAssertEqual(turns["d"]?.speakerLabel, one.segments[3].speakerLabel)
        XCTAssertEqual(turns["d"]?.words.map(\.speakerId), ["S2", "S2"])
        XCTAssertEqual(turns["c"]?.speakerId, "S1")
        XCTAssertEqual(turns["c"]?.words, one.segments[2].words, "S2 talks over it again")
        XCTAssertEqual(turns["c"]?.isOverlap, true)
        XCTAssertEqual(doc.resolvedLabel(for: "S1"), "Sam", "named before, and not by this")
        XCTAssertEqual(doc.resolvedLabel(for: "S2"), "Speaker 2")
        XCTAssertEqual(doc.speakers.first { $0.id == "S2" }?.turnCount, 1)
        XCTAssertEqual(doc.speakers.first { $0.id == "S2" }?.embedding, axis(1))
        XCTAssertNil(SpeakerVoiceprintStore.load(root: root).first { $0.name == "Sam" })
        XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), ["S1": "Sam"])

        XCTAssertEqual(doc.title, "Renamed since")
        XCTAssertEqual(turns["d"]?.text, "turn d, corrected")
        XCTAssertEqual(turns["b"]?.speakerId, "UNKNOWN", "moved by somebody since, so it stays there")
        XCTAssertEqual(doc.speakers.first { $0.id == "S1" }?.turnCount, 1)
        XCTAssertEqual(doc.speakers.first { $0.id == "S1" }?.participantId, "guest-7")
    }

    func testANameGoesToTheConfirmedSpeakerAndNotToAnAgentsGuessOfTheSameName() throws {
        try save { doc in
            doc.speakers.append(MeetingSpeaker(id: "S3", displayName: "Speaker 3", totalSpeakingSeconds: 4, turnCount: 1))
            doc.segments.append(MeetingSegment(id: "f", speakerId: "S3", start: 33, end: 37, text: "turn f"))
        }
        try run("assign", "session-one:S3", "--to", "Sam", "--by", "user")
        // Comes first in the transcript, and is only a guess.
        try run("assign", "session-one:S1", "--to", "Sam", "--by", "codex")
        let before = transcript
        let joined = try run("assign", "session-one:S2", "--to", "Sam", "--by", "user")
        XCTAssertEqual(joined["clusterIds"] as? [String], ["S2", "S3"])
        XCTAssertEqual((joined["after"] as? [[String: Any]])?.map { $0["id"] as? String }, ["S3"])
        let entry = try XCTUnwrap(SpeakerOperationJournal.load(in: dir).last)
        XCTAssertEqual(entry.inverse?.movedTurns, [.init(id: "d", from: "S2", to: "S3")])
        XCTAssertEqual(doc.voiceOptOutSpeakers, ["S3"])
        XCTAssertNotNil(doc.agentSpeakerEdits?["S1"], "still only a guess")
        try run("undo", try XCTUnwrap(joined["operationId"] as? String), "--by", "user")
        XCTAssertEqual(transcript, before)
    }

    func testUndoingAJoinWithNothingElseChangedIsExact() throws {
        try run("assign", "session-one:S1", "--to", "Sam", "--by", "user")
        let before = transcript
        let joined = try run("assign", "session-one:S2", "--to", "sam", "--by", "user")
        try run("undo", try XCTUnwrap(joined["operationId"] as? String), "--by", "user")
        XCTAssertEqual(transcript, before)
    }

    func testTheFirstNameCannotBeUndoneWhileAnotherVoiceIsJoinedToIt() throws {
        let first = try run("assign", "session-one:S1", "--to", "Sam", "--by", "user")
        try run("assign", "session-one:S2", "--to", "Sam", "--by", "user")
        XCTAssertEqual(refusal("undo", try XCTUnwrap(first["operationId"] as? String), "--by", "user")?.code, .changed)
    }

    func testMergeSkipAndUndoAreJournaledAndExact() throws {
        let before = transcript
        let merge = try run("merge", "session-one", "--keep", "S1", "--drop", "S2", "--by", "codex", "--reason", "same laugh")
        XCTAssertEqual(doc.speakers.map(\.id), ["YOU", "S1", "UNKNOWN"])
        XCTAssertEqual(doc.segments.filter { $0.speakerId == "S1" }.map(\.id), ["b", "c", "d"])
        XCTAssertTrue(doc.mixedVoiceIDs.contains("S1"), "no Voice ID learns from it until the user agrees")
        XCTAssertEqual(doc.metrics.speakerCount, 2)

        try run("skip", "session-one:S1", "--by", "codex")
        let mergeId = try XCTUnwrap(merge["operationId"] as? String)
        try run("undo", mergeId)
        XCTAssertEqual(transcript, before)
        XCTAssertEqual(try run("pending")["count"] as? Int, 1, "S1 is still skipped")
        XCTAssertEqual(try run("pending", "--all")["count"] as? Int, 2)

        let journal = SpeakerOperationJournal.load(in: dir)
        XCTAssertEqual(journal.map(\.kind), [.merge, .skip, .undo])
        XCTAssertEqual(journal[0].reason, "same laugh")
        XCTAssertEqual(journal[0].before.map(\.id), ["S1", "S2"])
        XCTAssertEqual(journal[0].after.first?.turnIds, ["b", "c", "d"])
        XCTAssertEqual(journal[2].undoes, mergeId)
        let mode = try FileManager.default.attributesOfItem(
            atPath: dir.appendingPathComponent(SpeakerOperationJournal.fileName).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        try run("undo", journal[1].operationId)
        XCTAssertEqual(try run("pending")["count"] as? Int, 2)
    }

    func testUndoAfterOtherChangesTouchesOnlyItsOwnSpeakers() throws {
        let merge = try run("merge", "session-one", "--keep", "S1", "--drop", "S2", "--by", "codex")
        var changed = doc
        changed.title = "Renamed since"
        try MeetingStore.saveTranscript(changed, in: dir)
        try run("undo", try XCTUnwrap(merge["operationId"] as? String))
        XCTAssertEqual(doc.title, "Renamed since")
        XCTAssertEqual(doc.segments.first { $0.id == "d" }?.speakerId, "S2")
        XCTAssertEqual(doc.speakers.first { $0.id == "S1" }?.turnCount, 2)
        XCTAssertNil(doc.agentSpeakerEdits)

        // The user has answered since: there is nothing of the agent's left to take back.
        let assign = try run("assign", "session-one:S1", "--to", "Priya", "--by", "codex")
        try MeetingStore.renameSpeaker(id: "session-one", speakerId: "S1", displayName: "Priya", root: root)
        XCTAssertEqual(refusal("undo", try XCTUnwrap(assign["operationId"] as? String))?.code, .changed)
        XCTAssertEqual(doc.resolvedLabel(for: "S1"), "Priya")
    }

    func testErasingTheJournalLeavesNoCopyOfTheWords() throws {
        let done = try run("assign", "session-one:S1", "--to", "Priya", "--by", "codex")
        let file = dir.appendingPathComponent(SpeakerOperationJournal.fileName)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("turn c"), "undo needs the transcript as it was")
        SpeakerOperationJournal.erase(in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(refusal("undo", try XCTUnwrap(done["operationId"] as? String))?.code, .notFound)
    }

    func testASessionBeingRecordedIsLeftAlone() throws {
        let lock = try XCTUnwrap(MeetingStore.acquireSessionLock(in: dir))
        XCTAssertEqual(refusal("assign", "session-one:S1", "--to", "Priya", "--by", "codex")?.code, .busy)
        XCTAssertEqual(try run("pending")["count"] as? Int, 0)
        lock.release()
        XCTAssertNoThrow(try run("assign", "session-one:S1", "--to", "Priya", "--by", "codex"))
        XCTAssertFalse(MeetingStore.isSessionLocked(dir))
    }
}
