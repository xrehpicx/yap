import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import yap_helper

/// Quick Sort's rules, and Quick Sort against real session folders: naming a voice everywhere,
/// taking it back, what may teach a Voice ID, and what an agent may not do.
final class QuickSortTests: XCTestCase {
    private var root: URL!
    private var desk: QuickSortDesk { QuickSortDesk(root: root, now: { self.now }) }
    private let now = ISO8601DateFormatter().date(from: "2026-12-23T12:00:00Z")!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-quicksort-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        SpeakerVoiceprintStore.upsertSelfSample(name: "Raj Sharma", embedding: axis(9), label: "Voice ID", root: root)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    private func axis(_ i: Int, leaning j: Int? = nil, by amount: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: 16)
        v[i] = 1
        if let j { v[j] = amount }
        return SpeakerVoiceprintStore.normalize(v)
    }

    private struct Speaker {
        var id: String
        var voice: [Float]?
        /// Length of each turn.
        var turns: [Double]
        var overlaps = false
    }

    private func session(
        _ id: String, _ speakers: [Speaker], at: String = "2026-12-22T10:00:00Z", audio: Bool = true, isAmbient: Bool = false
    ) throws {
        var clock = 0.0
        var segments: [MeetingSegment] = []
        for speaker in speakers {
            for (n, length) in speaker.turns.enumerated() {
                let text = "secret words of \(speaker.id) \(n)"
                segments.append(MeetingSegment(
                    id: "\(speaker.id)-\(n)", speakerId: speaker.id, speakerLabel: speaker.id, start: clock, end: clock + length,
                    text: text, words: [MeetingWord(
                        text: text, start: clock, end: clock + length, speakerId: speaker.id, isOverlap: speaker.overlaps)],
                    isOverlap: speaker.overlaps))
                clock += length + 1
            }
        }
        var doc = MeetingTranscriptDocument(
            id: id, title: "Budget of Priya", createdAt: at, captureMode: .singleMic,
            speakers: speakers.enumerated().map { n, speaker in
                MeetingSpeaker(
                    id: speaker.id, displayName: speaker.id == "YOU" ? "You" : "Speaker \(n + 1)", isYou: speaker.id == "YOU",
                    totalSpeakingSeconds: speaker.turns.reduce(0, +), turnCount: speaker.turns.count, embedding: speaker.voice)
            }, segments: segments)
        doc.isAmbient = isAmbient
        try MeetingStore.createSession(id: id, title: doc.title, captureMode: .singleMic, languageMode: .auto, root: root)
        let dir = MeetingStore.sessionDirectory(id: id, root: root)
        try MeetingStore.saveTranscript(doc, in: dir)
        if audio { try Data("audio".utf8).write(to: dir.appendingPathComponent("audio.m4a")) }
    }

    private func transcript(_ id: String) throws -> MeetingTranscriptDocument {
        try XCTUnwrap(MeetingStore.loadTranscript(in: MeetingStore.sessionDirectory(id: id, root: root)))
    }

    private func label(_ session: String, _ speaker: String) throws -> String { try transcript(session).resolvedLabel(for: speaker) }

    private func samples(of name: String) -> Int {
        SpeakerVoiceprintStore.load(root: root).first { $0.name == name }?.samples.count ?? -1
    }

    private func voice(
        _ id: String, _ conversation: String, seconds: Double, _ vector: [Float]? = nil, skips: Int = 0, notAPerson: Bool = false,
        candidates: [YapVoiceCandidate] = []
    ) -> YapUnsortedVoice {
        YapUnsortedVoice(
            id: id, conversationID: conversation, heardAt: now, speechSeconds: seconds, turnCount: 2, vector: vector,
            space: vector == nil ? nil : "16", candidates: candidates, skips: skips, isNotAPerson: notAPerson)
    }

    // MARK: Rules

    func testOneVoiceInThreeConversationsIsOneCard() {
        let cards = YapQuickSort.cards([
            voice("a:S1", "a", seconds: 20, axis(1)), voice("b:S4", "b", seconds: 9, axis(1, leaning: 2, by: 0.3)),
            voice("c:S2", "c", seconds: 7, axis(1, leaning: 3, by: 0.3)), voice("c:S3", "c", seconds: 8, axis(5)),
        ])
        XCTAssertEqual(cards.map { $0.voices.map(\.id) }, [["a:S1", "b:S4", "c:S2"], ["c:S3"]])
        XCTAssertEqual(cards[0].extent, "6 turns in 3 conversations")
        XCTAssertEqual(cards[1].extent, "2 turns")
    }

    func testVoicesToldApartInOneConversationStayApartAndModelsAreNotMixed() {
        XCTAssertEqual(YapQuickSort.cards([voice("a:S1", "a", seconds: 9, axis(1)), voice("a:S2", "a", seconds: 9, axis(1))]).count, 2)
        var other = voice("b:S1", "b", seconds: 9, axis(1))
        other.space = "other"
        XCTAssertEqual(YapQuickSort.cards([voice("a:S1", "a", seconds: 9, axis(1)), other]).count, 2)
        // Alike, and not alike enough to be named with one answer.
        XCTAssertEqual(YapQuickSort.cards([
            voice("a:S1", "a", seconds: 9, axis(1)), voice("b:S1", "b", seconds: 9, axis(1, leaning: 2, by: 1.2)),
        ]).count, 2)
        // Without a voice, each is asked about by itself.
        XCTAssertEqual(YapQuickSort.cards([voice("a:S1", "a", seconds: 9), voice("b:S1", "b", seconds: 9)]).count, 2)
        XCTAssertEqual(YapQuickSort.cards([voice("a:S1", "a", seconds: 9, [.nan, 1])]).count, 1)
    }

    func testShortParkedAndImpersonalVoicesAreNeverAskedAbout() {
        let cards = YapQuickSort.cards([
            voice("a:short", "a", seconds: 5.99), voice("a:just", "a", seconds: 6), voice("a:tv", "a", seconds: 90, notAPerson: true),
            voice("a:parked", "a", seconds: 90, skips: 2), voice("a:once", "a", seconds: 90, skips: 1),
        ])
        XCTAssertEqual(cards.map(\.id), ["a:just", "a:once"])
    }

    func testTheBiggestVoicesComeFirstThenTheSurestGuessesInBatchesOfEight() {
        func maya(_ score: Double) -> [YapVoiceCandidate] { [YapVoiceCandidate(personID: "maya", name: "Maya", score: score)] }
        var voices = (0..<7).map { voice("u:\($0)", "u", seconds: 10 + Double($0)) }
        voices.append(voice("g:low", "g", seconds: 500, candidates: maya(0.62)))
        voices.append(voice("g:high", "g", seconds: 7, candidates: maya(0.84)))
        let cards = YapQuickSort.cards(voices)
        XCTAssertEqual(cards.map(\.id), ["u:6", "u:5", "u:4", "u:3", "u:2", "u:1", "u:0", "g:high", "g:low"])
        XCTAssertEqual(YapQuickSort.batch(cards).count, 8)
        XCTAssertEqual(YapQuickSort.batch(cards).last?.id, "g:high")
        XCTAssertEqual(YapQuickSort.estimatedSeconds(cards: 8), 32)
        XCTAssertEqual(YapQuickSort.bannerTitle(cards: 12), "12 unnamed voices · about 48 sec")
        XCTAssertEqual(YapQuickSort.bannerTitle(cards: 1), "1 unnamed voice · about 4 sec")
        XCTAssertEqual(YapQuickSort.bannerTitle(cards: 45), "45 unnamed voices · about 3 min")
    }

    func testAGuessNeedsSomebodyWhoStandsOut() {
        func card(_ scores: [Double]) -> YapVoiceGroup {
            YapVoiceGroup([voice("a:1", "a", seconds: 9, candidates: scores.enumerated().map {
                YapVoiceCandidate(personID: "\($0.offset)", name: "P\($0.offset)", score: $0.element)
            })])
        }
        XCTAssertEqual(card([0.67, 0.4]).suggestion?.percent, 89)
        XCTAssertEqual(card([0.67, 0.4]).state, .guess)
        XCTAssertNil(card([0.67, 0.66]).suggestion)
        XCTAssertNil(card([0.45]).suggestion)
        XCTAssertEqual(card([]).state, .unsorted)
    }

    func testClipsGoRoundTheConversations() {
        XCTAssertNil(QuickSortDesk.clipIndex(tap: 0, count: 0))
        // Plays by itself, the first tap plays it again, the second another conversation.
        XCTAssertEqual((0...4).map { QuickSortDesk.clipIndex(tap: $0, count: 3) }, [0, 0, 1, 2, 0])
        XCTAssertEqual((0...3).map { QuickSortDesk.clipIndex(tap: $0, count: 1) }, [0, 0, 0, 0])
    }

    func testABatchGoesBackCardByCardAndCountsWhatWasNamed() {
        var batch = YapQuickSortBatch<Int>(cards: (0..<4).map { YapVoiceGroup([voice("v\($0)", "c\($0)", seconds: 9)]) })
        batch.record(.named("Maya"), receipt: 1)
        XCTAssertTrue(batch.mergeCurrent(into: "v3"))
        XCTAssertFalse(batch.mergeCurrent(into: "v0"))
        XCTAssertEqual(batch.cards.count, 3)
        batch.record(.notSure, receipt: 2)
        XCTAssertEqual(batch.current?.turnCount, 4)
        batch.record(.named("Ben"), receipt: 3)
        XCTAssertTrue(batch.isFinished)
        XCTAssertEqual(batch.summary, "2 voices sorted · 6 turns named")
        var receipts: [Int?] = []
        while batch.canUndo {
            receipts.append(batch.lastReceipt)
            batch.takeBackLast()
        }
        XCTAssertEqual(receipts, [3, 2, nil, 1])
        XCTAssertEqual(batch.index, 0)
        XCTAssertEqual(batch.cards.map(\.id), ["v0", "v1", "v2", "v3"])
    }

    func testStrengthAndRecordSayOnlyWhatIsSo() {
        XCTAssertEqual([0, 1, 2, 3, 7, 8].map { YapVoiceStrength(samples: $0).dots }, [0, 1, 1, 2, 2, 3])
        XCTAssertNil(YapRecognitionRecord(answers: []).line)
        XCTAssertEqual(
            YapRecognitionRecord(answers: Array(repeating: true, count: 41) + [false, false, false]).line,
            "Recognised 41 of the last 44 times")
        XCTAssertEqual(YapRecognitionRecord(answers: Array(repeating: false, count: 30) + Array(repeating: true, count: 50)).corrected, 0)
    }

    func testRemindersBackOffAndNeverComeTwiceInADay() {
        func shows(_ state: YapSortReminderState, _ sortable: Int, _ turns: Int = 0, recording: Bool = false, locked: Bool = false, day: Double = 0) -> Bool {
            YapSortReminder.shouldShow(
                state, sortable: sortable, unnamedTurns: turns, isRecording: recording, isLocked: locked,
                now: now.addingTimeInterval(day * 86_400))
        }
        var state = YapSortReminderState()
        XCTAssertFalse(shows(state, 7, 39))
        XCTAssertTrue(shows(state, 8))
        XCTAssertTrue(shows(state, 1, 40))
        XCTAssertFalse(shows(state, 0, 400))
        XCTAssertFalse(shows(state, 8, recording: true))
        XCTAssertFalse(shows(state, 8, locked: true))
        XCTAssertFalse(shows(YapSortReminder.shown(state, now: now), 8, day: 0.9))
        XCTAssertTrue(shows(YapSortReminder.shown(state, now: now), 8, day: 1.1))
        for quiet in [3.0, 7, 30] {
            state = YapSortReminder.dismissed(state, now: now)
            XCTAssertFalse(shows(state, 8, day: quiet - 0.1))
            XCTAssertTrue(shows(state, 8, day: quiet + 0.1))
        }
        XCTAssertFalse(shows(YapSortReminder.dismissed(state, now: now), 8, day: 400))
        XCTAssertTrue(shows(YapSortReminder.finishedBatch(state), 8))
        XCTAssertFalse(shows(YapSortReminder.finishedBatch(YapSortReminder.setOff(state, true)), 8, day: 400))
        XCTAssertEqual(YapSortReminder.meetingLine(newVoices: 3), "3 new voices in this meeting · name them")
        XCTAssertEqual(YapSortReminder.meetingLine(newVoices: 1), "1 new voice in this meeting · name it")
        XCTAssertNil(YapSortReminder.meetingLine(newVoices: 0))
    }

    // MARK: On disk

    func testOneAnswerNamesEveryConversationAndUndoIsExact() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8, 4]), Speaker(id: "YOU", turns: [5])])
        try session("two", [Speaker(id: "S7", voice: axis(1, leaning: 2, by: 0.2), turns: [7])])
        let before = [try transcript("one"), try transcript("two")]
        let contents = desk.load(includingAmbient: true)
        let card = try XCTUnwrap(contents.cards.first)
        XCTAssertEqual(contents.cards.count, 1)
        XCTAssertEqual(card.voices.map(\.id), ["one:S1", "two:S7"])
        XCTAssertEqual(contents.recentUnnamedTurns, 3)
        // The best clip of each conversation comes before a second one of the first.
        XCTAssertEqual(contents.clips(of: card).map(\.voiceId), ["one:S1", "two:S7", "one:S1"])
        XCTAssertEqual(contents.clips(of: card)[0].sample.id, "S1-0")
        XCTAssertEqual(contents.clips(of: card)[0].sample.audioEnd - contents.clips(of: card)[0].sample.audioStart, 3, accuracy: 0.001)

        let receipt = try desk.name(card, "Hitesh", in: contents, heard: ["one:S1"])
        XCTAssertEqual(try label("one", "S1"), "Hitesh")
        XCTAssertEqual(try label("two", "S7"), "Hitesh")
        // Only the voice that was listened to teaches.
        XCTAssertEqual(samples(of: "Hitesh"), 1)
        XCTAssertTrue(desk.load(includingAmbient: true).cards.isEmpty)

        try desk.undo(receipt)
        XCTAssertEqual([try transcript("one"), try transcript("two")], before)
        XCTAssertEqual(samples(of: "Hitesh"), -1)
        XCTAssertEqual(desk.load(includingAmbient: true).cards.count, 1)
    }

    func testOnlyCleanClipsThatWereHeardTeach() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])])
        try session("two", [Speaker(id: "S1", voice: axis(2), turns: [8], overlaps: true), Speaker(id: "S2", voice: axis(3), turns: [9])])
        try session("three", [Speaker(id: "S1", voice: axis(4), turns: [8])], audio: false)
        let contents = desk.load(includingAmbient: true)
        // Nothing but speech over somebody else is not six clean seconds.
        XCTAssertEqual(Set(contents.cards.map(\.id)), ["one:S1", "two:S2", "three:S1"])
        let unheard = try XCTUnwrap(contents.cards.first { $0.id == "one:S1" })
        _ = try desk.name(unheard, "Maya", in: contents, heard: [])
        // Known by name, and not by voice.
        XCTAssertEqual(samples(of: "Maya"), 0)
        let silent = try XCTUnwrap(contents.cards.first { $0.id == "three:S1" })
        XCTAssertTrue(contents.clips(of: silent).isEmpty)
        XCTAssertEqual(contents.voices(in: silent).first?.quotes, ["secret words of S1 0"])
    }

    func testMeIsOnlySaidInTheAppAndCanBeTakenBack() throws {
        try session("one", [Speaker(id: "S1", voice: axis(9, leaning: 1, by: 0.2), turns: [8])])
        let contents = desk.load(includingAmbient: true)
        let card = try XCTUnwrap(contents.cards.first)
        XCTAssertEqual(card.suggestion?.isSelf, true)
        // One's own name typed in is the same as "Me".
        let receipt = try desk.name(card, "raj sharma", in: contents, heard: ["one:S1"])
        XCTAssertTrue(try transcript("one").speakers[0].isYou)
        XCTAssertEqual(samples(of: "Raj Sharma"), 2)
        let operation = try XCTUnwrap(receipt.steps.first?.operationId)
        XCTAssertThrowsError(try SpeakerSort(root: root).undo(operation, by: .user))
        XCTAssertThrowsError(try SpeakerSort(root: root).undo(operation, by: .cli))
        try desk.undo(receipt)
        XCTAssertFalse(try transcript("one").speakers[0].isYou)
        XCTAssertEqual(samples(of: "Raj Sharma"), 1)
    }

    func testAFirstVoiceIDIsNeverMadeFromAConversation() throws {
        SpeakerVoiceprintStore.save([], root: root)
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])])
        let contents = desk.load(includingAmbient: true)
        _ = try desk.name(contents.cards[0], "me", in: contents, heard: ["one:S1"])
        XCTAssertTrue(try transcript("one").speakers[0].isYou)
        XCTAssertNil(SpeakerVoiceprintStore.selfEntry(in: SpeakerVoiceprintStore.load(root: root)))
    }

    func testNotAPersonStaysGoneAndUndoBringsItBack() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])])
        let receipt = try desk.markNotAPerson(desk.load(includingAmbient: true).cards[0])
        XCTAssertTrue(try transcript("one").isMarkedUnknown("S1"))
        XCTAssertTrue(desk.load(includingAmbient: true).cards.isEmpty)
        // Somebody who sounds the same is learned: this voice is still nobody.
        SpeakerVoiceprintStore.enroll(name: "Maya", embedding: axis(1), root: root)
        _ = MeetingStore.retroactivelyMatchSavedSessions(root: root)
        XCTAssertEqual(try label("one", "S1"), "Speaker 1")
        try desk.undo(receipt)
        XCTAssertEqual(desk.load(includingAmbient: true).cards.count, 1)
        _ = MeetingStore.retroactivelyMatchSavedSessions(root: root)
        XCTAssertEqual(try label("one", "S1"), "Maya")
    }

    func testAVoiceSkippedTwiceIsParkedAndAnAgentsSkipDoesNotCount() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])])
        for _ in 0..<3 { _ = try SpeakerSort(root: root).skip("one:S1", by: .agent("codex")) }
        XCTAssertEqual(desk.load(includingAmbient: true).cards.first?.skips, 0)
        _ = try desk.skip(desk.load(includingAmbient: true).cards[0])
        let again = try XCTUnwrap(desk.load(includingAmbient: true).cards.first)
        XCTAssertEqual(again.skips, 1)
        let receipt = try desk.skip(again)
        XCTAssertTrue(desk.load(includingAmbient: true).cards.isEmpty)
        try desk.undo(receipt)
        XCTAssertEqual(desk.load(includingAmbient: true).cards.count, 1)
    }

    func testAnAnswerThatCannotBeGivenEverywhereIsGivenNowhere() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [9])])
        try session("two", [Speaker(id: "S1", voice: axis(1), turns: [8])])
        let contents = desk.load(includingAmbient: true)
        let lock = try XCTUnwrap(MeetingStore.acquireSessionLock(in: MeetingStore.sessionDirectory(id: "two", root: root)))
        defer { lock.release() }
        XCTAssertThrowsError(try desk.name(contents.cards[0], "Maya", in: contents, heard: []))
        XCTAssertEqual(try label("one", "S1"), "Speaker 1")
        XCTAssertEqual(samples(of: "Maya"), -1)
    }

    // MARK: Agents

    func testAnAgentTeachesNothingUntilItsNamesAreApproved() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8]), Speaker(id: "S2", voice: axis(2), turns: [8])])
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(3), root: root)
        let voices = SpeakerVoiceprintStore.load(root: root)
        let sort = SpeakerSort(root: root)
        _ = try sort.assign("one:S1", to: "Priya", by: .agent("claude"))
        _ = try sort.assign("one:S2", to: "Ben", by: .cli)
        for name in ["me", "You", "Raj Sharma", "raj"] {
            XCTAssertThrowsError(try sort.assign("one:S1", to: name, by: .agent("claude")), name)
        }
        XCTAssertThrowsError(try sort.assign("one:S1", to: "Priya", by: .cli, creatingProfile: true))
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root), voices)
        _ = MeetingStore.backfillVoiceprintsFromLabeledSessions(root: root)
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).map(\.samples.count), voices.map(\.samples.count))

        let contents = desk.load(includingAmbient: true)
        XCTAssertTrue(contents.cards.isEmpty)
        XCTAssertEqual(contents.proposals.map(\.name), ["Priya", "Ben"])
        let result = desk.approve(contents.proposals)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(samples(of: "Priya"), 2)
        XCTAssertEqual(samples(of: "Ben"), 1)
        XCTAssertTrue(desk.load(includingAmbient: true).proposals.isEmpty)
        // Approving is itself one thing that can be taken back.
        try desk.undo(result.receipt)
        XCTAssertEqual(samples(of: "Priya"), 1)
        XCTAssertEqual(desk.load(includingAmbient: true).proposals.count, 2)
        XCTAssertEqual(desk.reject(desk.load(includingAmbient: true).proposals), 0)
        XCTAssertEqual(try label("one", "S1"), "Speaker 1")
        XCTAssertEqual(
            SpeakerVoiceprintStore.load(root: root).flatMap(\.samples).sorted { $0.id < $1.id },
            voices.flatMap(\.samples).sorted { $0.id < $1.id })
    }

    func testAMergeByAnAgentIsApprovedOrTakenApart() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8]), Speaker(id: "S2", voice: axis(2), turns: [8])])
        _ = try SpeakerSort(root: root).merge(session: "one", keep: "S1", drop: "S2", by: .agent("claude"))
        let proposals = desk.load(includingAmbient: true).proposals
        XCTAssertEqual(proposals.map(\.kind), [.merge])
        let approved = desk.approve(proposals)
        XCTAssertEqual(approved.failed, 0)
        XCTAssertEqual(desk.load(includingAmbient: true).cards.map(\.turnCount), [2])
        try desk.undo(approved.receipt)
        XCTAssertEqual(desk.reject(desk.load(includingAmbient: true).proposals), 0)
        XCTAssertEqual(try transcript("one").speakers.count, 2)
    }

    func testPromptsCarryIdentifiersAndNothingElse() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])])
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(3), root: root)
        let ids = desk.load(includingAmbient: true).cards.flatMap(\.voices).map(\.id)
        let prompt = AgentReviewPrompt.sortVoices(ids: ids + ["Priya said so", "two words", "naïve", ""])
        XCTAssertTrue(prompt.hasSuffix("Pending (1): one:S1"))
        for command in ["yap speakers pending --json", "yap speakers show <id>", "yap speakers assign <id> --to \"<person>\"", "yap speakers skip <id>"] {
            XCTAssertTrue(prompt.contains(command), command)
        }
        let sync = AgentReviewPrompt.reviewSync(id: "sync-1", items: ["person-abc", "Priya Rao", "vocabulary-1f"])
        XCTAssertTrue(sync.contains("yap sync show sync-1 --json"))
        XCTAssertTrue(sync.hasSuffix("Items (2): person-abc vocabulary-1f"))
        for text in [prompt, sync] {
            for leak in ["secret", "Budget", "Priya", "Raj"] { XCTAssertFalse(text.contains(leak), leak) }
        }
        XCTAssertTrue(AgentReviewPrompt.reviewSync(id: "Raj’s iPhone", items: []).contains("yap sync show <id> --json"))
    }

    // MARK: People

    func testTheRecordCountsAnswersAndNothingElse() throws {
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(1), root: root)
        let priya = try XCTUnwrap(SpeakerVoiceprintStore.load(root: root).first { $0.name == "Priya" }?.id)
        func line() -> String? { desk.load(includingAmbient: true).people.first { $0.id == priya }?.record.line }
        for (n, answer) in ["Priya", "Ben", nil].enumerated() {
            try session("s\(n)", [Speaker(id: "S1", voice: axis(1, leaning: 4 + n, by: 0.5), turns: [8])])
            let contents = desk.load(includingAmbient: true)
            let card = try XCTUnwrap(contents.cards.first)
            XCTAssertEqual(card.suggestion?.name, "Priya")
            let receipt = try answer.map { try desk.name(card, $0, in: contents, heard: []) } ?? desk.markNotAPerson(card)
            if n == 2 {
                XCTAssertEqual(line(), "Recognised 1 of the last 3 times")
                try desk.undo(receipt)
            }
        }
        XCTAssertEqual(line(), "Recognised 1 of the last 2 times")
        // Who was guessed is kept by id, in a private file.
        let file = root.appendingPathComponent(PeopleVoicesStore.fileName)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("Priya"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        SpeakerVoiceprintStore.deleteProfile(name: "Priya", root: root)
        XCTAssertTrue(PeopleVoicesStore(root: root).load().answers.isEmpty)
    }

    func testAnswersInATranscriptCountToo() throws {
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(1), root: root)
        for id in ["one", "two"] {
            try session(id, [Speaker(id: "S1", voice: axis(1, leaning: 2, by: 1.4), turns: [8])])
        }
        _ = MeetingStore.retroactivelyMatchSavedSessions(root: root)
        XCTAssertNotNil(try transcript("one").activeSuggestion(for: "S1"))
        _ = try MeetingStore.renameSpeaker(id: "one", speakerId: "S1", displayName: "priya", root: root)
        MeetingStore.markSpeakerUnknown(speakerId: "S1", in: MeetingStore.sessionDirectory(id: "two", root: root))
        XCTAssertEqual(desk.load(includingAmbient: true).people.first { $0.name == "Priya" }?.record, .init(answers: [true, false]))
    }

    func testSplittingTakesTheVoiceOutOfThePerson() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])], at: "2026-12-20T10:00:00Z")
        try session("two", [Speaker(id: "S1", voice: axis(1, leaning: 2, by: 0.3), turns: [8])], at: "2026-12-21T10:00:00Z")
        let contents = desk.load(includingAmbient: true)
        _ = try desk.name(contents.cards[0], "Maya", in: contents, heard: ["one:S1", "two:S1"])
        let maya = try XCTUnwrap(desk.load(includingAmbient: true).people.first)
        XCTAssertEqual(maya.conversations.map(\.id), ["two", "one"])
        XCTAssertEqual(samples(of: "Maya"), 2)
        XCTAssertEqual(desk.split(maya, conversations: [maya.conversations[0]]), 0)
        XCTAssertEqual(samples(of: "Maya"), 1)
        XCTAssertEqual(try label("two", "S1"), "Speaker 1")
        XCTAssertEqual(try label("one", "S1"), "Maya")
        // Its voice is what misled Yap, so it is asked about and not guessed again.
        _ = MeetingStore.retroactivelyMatchSavedSessions(root: root)
        XCTAssertEqual(try label("two", "S1"), "Speaker 1")
        XCTAssertEqual(desk.load(includingAmbient: true).cards.map(\.id), ["two:S1"])
    }

    // MARK: Privacy

    func testNothingOfAmbientIsReadWhileTheVaultIsOn() throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])], isAmbient: true)
        XCTAssertEqual(desk.load(includingAmbient: true).cards.count, 1)
        let locked = desk.load(includingAmbient: false)
        XCTAssertTrue(locked.cards.isEmpty)
        XCTAssertTrue(locked.voices.isEmpty)
    }

    @MainActor
    func testLockingTheScreenLetsGoOfEverythingAtOnce() async throws {
        try session("one", [Speaker(id: "S1", voice: axis(1), turns: [8])])
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(3), root: root)
        let model = PeopleVoicesModel(root: root, gate: PeoplePrivacyGate(isScreenLocked: false, observing: false))
        await model.reloadNow()
        model.startSorting()
        XCTAssertNotNil(model.batch?.current)
        XCTAssertFalse(model.contents.people.isEmpty)
        XCTAssertNotNil(model.agentPrompt)
        // A read that began before the lock must not bring anything back after it.
        async let late: Void = model.reloadNow()
        model.gate.setScreenLocked(true)
        await late
        XCTAssertEqual(model.contents, QuickSortDesk.Contents())
        XCTAssertNil(model.batch)
        XCTAssertNil(model.playingClip)
        XCTAssertNil(model.agentPrompt)
        await model.reloadNow()
        XCTAssertEqual(model.contents, QuickSortDesk.Contents())
        model.gate.setScreenLocked(false)
        await model.reloadNow()
        XCTAssertEqual(model.contents.cards.count, 1)
        XCTAssertNil(model.batch)
    }

    @MainActor
    func testTheVaultKeepsThePageShutUntilItsOwnerOpensIt() {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        var answer: ((Bool) -> Void)?
        gate.authenticate = { answer = $0 }
        XCTAssertFalse(gate.isShut)
        gate.setVaultOn(true)
        XCTAssertTrue(gate.isShut)
        gate.unlock()
        answer?(false)
        XCTAssertTrue(gate.isShut)
        gate.unlock()
        answer?(true)
        XCTAssertFalse(gate.isShut)
        gate.leave()
        XCTAssertTrue(gate.isShut)
        // Locked while macOS was asking: the answer is too late.
        gate.unlock()
        gate.setScreenLocked(true)
        gate.setScreenLocked(false)
        answer?(true)
        XCTAssertTrue(gate.isShut)
        gate.setVaultOn(false)
        XCTAssertFalse(gate.isShut)
        gate.setUserAway(true)
        XCTAssertTrue(gate.isShut)
    }

    /// The keys, pressed in a real window.
    @MainActor
    func testEveryAnswerHasAKey() async throws {
        try session("a", [Speaker(id: "S1", voice: axis(1), turns: [30])], audio: false)
        try session("b", [Speaker(id: "S1", voice: axis(2), turns: [20])], audio: false)
        try session("c", [Speaker(id: "S1", voice: axis(3, leaning: 4, by: 0.9), turns: [10])], audio: false)
        try session("d", [Speaker(id: "S1", voice: axis(6), turns: [9])], audio: false)
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(3), root: root)
        let model = PeopleVoicesModel(root: root, gate: PeoplePrivacyGate(isScreenLocked: false, observing: false))
        await model.reloadNow()
        model.startSorting()
        let window = NSWindow(
            contentRect: NSRect(x: -4_000, y: -4_000, width: 780, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: QuickSortView(model: model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func settle(_ isDone: @escaping () -> Bool) async {
            for _ in 0..<300 where !isDone() { try? await Task.sleep(for: .milliseconds(20)) }
        }
        func press(_ characters: String, _ code: UInt16) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                    isARepeat: false, keyCode: code)!
                window.sendEvent(event)
            }
        }
        await settle { window.firstResponder !== window }
        try await Task.sleep(for: .milliseconds(200))
        guard window.firstResponder !== window else { throw XCTSkip("no keyboard focus without a screen") }

        press("x", 7)
        await settle { model.batch?.index == 1 && !model.isWorking }
        XCTAssertEqual(model.batch?.answers, [.notAPerson])
        // What the window hands the Undo command to, as `SettingsWindow` does.
        XCTAssertTrue(model.undoManager.canUndo)
        model.undoManager.undo()
        await settle { model.batch?.index == 0 && !model.isWorking }
        XCTAssertEqual(model.batch?.answers, [])
        XCTAssertFalse(model.undoManager.canUndo)
        press("s", 1)
        await settle { model.batch?.index == 1 && !model.isWorking }
        // 1 is Me, 2 the likeliest person.
        press("2", 19)
        await settle { model.batch?.index == 2 && !model.isWorking }
        XCTAssertEqual(model.batch?.answers, [.notSure, .named("Priya")])
        XCTAssertEqual(try label("b", "S1"), "Priya")
        press("1", 18)
        await settle { model.batch?.index == 3 && !model.isWorking }
        XCTAssertEqual(model.batch?.current?.suggestion?.name, "Priya")
        press("\r", 36)
        await settle { model.batch?.isFinished == true && !model.isWorking }
        XCTAssertEqual(try label("c", "S1"), "Priya")
        XCTAssertEqual(model.batch?.summary, "3 voices sorted · 3 turns named")
        model.undoAll()
        await settle { model.batch?.canUndo == false && !model.isWorking }
        for id in ["a", "b", "c", "d"] { XCTAssertEqual(try label(id, "S1"), "Speaker 1") }
    }
}
